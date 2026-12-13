import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_entries.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/server_logs.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:releasedeck/transport.dart';

final _python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];

class _Fixture {
  _Fixture(this.host, this.password, this.fingerprint, this.events);
  final ServerHost host;
  final String password, fingerprint;
  final File events;
  int checks = 0;

  static Future<_Fixture> start(String policy) async {
    final home = await Directory.systemTemp.createTemp('rd-ssh-policy-');
    addTearDown(() => home.delete(recursive: true));
    final process = await Process.start(_python!, [
      '-I',
      'test/server_capabilities_fixture.py',
      home.path,
      policy,
    ]);
    final errors = process.stderr.transform(utf8.decoder).join();
    addTearDown(() async {
      await process.stdin.close();
      final code = await process.exitCode.timeout(const Duration(seconds: 5),
          onTimeout: () {
        process.kill();
        return -1;
      });
      if (code != 0) fail(await errors);
    });
    final line = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 10));
    final config = jsonDecode(line) as Map<String, dynamic>;
    return _Fixture(
        ServerHost(
            id: '1' * 32,
            name: '回环',
            user: 'test',
            host: '127.0.0.1',
            port: config['port']),
        config['password'],
        config['fingerprint'],
        File('${home.path}/events'));
  }

  Future<ServerSession> open(
      {bool trust = true,
      String? credential,
      ServerCancellation? cancel}) async {
    final session = await const ServerTransport()
        .open(host, Auth(credential ?? password), (actual) async {
      checks++;
      return trust && actual == fingerprint;
    }, cancellation: cancel);
    addTearDown(session.close);
    return session;
  }

  Future<void> verify(List<String> expected) async {
    expect(checks, 1);
    expect(await events.readAsLines(), expected);
  }
}

void main() {
  final denied = throwsA(isA<TransportFailure>());
  group('独立服务器能力协商 · 真实 SSH 回环', () {
    test('SFTP 可用、shell 被拒绝，浏览与日志不依赖终端', () async {
      final fixture = await _Fixture.start('files');
      final cancel = ServerCancellation();
      final session = await fixture.open(cancel: cancel);
      expect(serverHasTerminal(session), isFalse);
      expect(serverHasSftp(session), isTrue);
      expect(session, isNot(isA<TerminalChannel>()));
      expect(session, isA<ServerEntrySession>());
      expect(session, isA<ServerFileSession>());
      expect(() => session.send('pwd'), denied);
      expect(session.interrupt, denied);
      expect((await session.list('.')).files.map((f) => f.name),
          contains('test.log'));
      expect(await session.read('/test.log'), 'only fixture\n');
      final log = await (session as ServerLogSession).readLog('/test.log');
      expect(utf8.decode(log.bytes), 'only fixture\n');
      await fixture.verify(['connect', 'password', 'sftp']);
      cancel.cancel();
      await session.done.timeout(const Duration(seconds: 2));
      expect(serverHasSftp(session), isFalse);
      await expectLater(session.list('.'), denied);
    });

    test('仅终端服务拒绝 SFTP 握手，不暴露文件能力且终端仍可交互', () async {
      final fixture = await _Fixture.start('terminal');
      final session = await fixture.open();
      expect(serverHasTerminal(session), isTrue);
      expect(serverHasSftp(session), isFalse);
      expect(session, isNot(isA<ServerEntrySession>()));
      expect(session, isNot(isA<ServerFileSession>()));
      expect(session, isNot(isA<ServerLogSession>()));
      await expectLater(session.list('.'), denied);
      await expectLater(session.read('/test.log'), denied);
      final response =
          session.output.firstWhere((s) => s.contains('fixture received'));
      (session as TerminalChannel).input('abc');
      session.send('d');
      await response.timeout(const Duration(seconds: 5));
      session.send('exit');
      await session.done.timeout(const Duration(seconds: 5));
      expect(serverHasTerminal(session), isFalse);
      await fixture.verify(['connect', 'password', 'shell']);
    });

    for (final policy in ['both', 'forced']) {
      test('shell ${policy == 'both' ? '主动退出' : '被强制立即退出'}，同一连接仍可使用文件',
          () async {
        final fixture = await _Fixture.start(policy);
        final session = await fixture.open();
        expect(serverHasSftp(session), isTrue);
        final ended = session.output.drain<void>();
        if (policy == 'both') {
          expect(serverHasTerminal(session), isTrue);
          session.send('exit');
        }
        await ended.timeout(const Duration(seconds: 5));
        expect(serverHasTerminal(session), isFalse);
        expect(() => session.send('pwd'), denied);
        expect(() => (session as TerminalChannel).input('x'), denied);
        expect(await session.read('/test.log'), 'only fixture\n');
        await fixture.verify(['connect', 'password', 'sftp', 'shell']);
      });
    }

    test('PTY 首行、跨包中文和退出前末行完整，同一连接继续读取 SFTP', () async {
      final fixture = await _Fixture.start('utf8-tail');
      final session = await fixture.open();
      expect(serverHasTerminal(session), isTrue);
      expect(serverHasSftp(session), isTrue);
      // 先完成一次 SFTP 往返，再订阅已开始输出的终端。
      expect(await session.read('/test.log'), 'only fixture\n');
      final output = StringBuffer();
      var acknowledged = false;
      session.send('fixture-ready');
      await for (final chunk
          in session.output.timeout(const Duration(seconds: 5))) {
        output.write(chunk);
        if (!acknowledged && output.toString().contains('split:')) {
          acknowledged = true;
          session.send('fixture-next');
        }
      }
      expect(acknowledged, isTrue);
      expect(output.toString(), 'BEGIN\r\nsplit:跨包中文\r\n最后一行\r\n');
      expect(serverHasTerminal(session), isFalse);
      expect(serverHasSftp(session), isTrue);
      expect(() => session.send('fixture-ready'), denied);
      expect(() => (session as TerminalChannel).input('x'), denied);
      expect(await session.read('/test.log'), 'only fixture\n');
      await fixture.verify(['connect', 'password', 'sftp', 'shell', 'split']);
      session.close();
      await session.done.timeout(const Duration(seconds: 2));
      expect(serverHasSftp(session), isFalse);
    });

    test('两个通道都被拒绝，明确报错且不重试', () async {
      final fixture = await _Fixture.start('none');
      await expectLater(
          fixture.open(),
          throwsA(isA<TransportFailure>()
              .having((e) => e.message, 'message', contains('终端和 SFTP 均不可用'))));
      await fixture.verify(['connect', 'password']);
    });

    test('等待 SFTP 握手时取消，立即停止，不向同一连接追加 shell 请求', () async {
      final fixture = await _Fixture.start('pending');
      final cancel = ServerCancellation();
      addTearDown(cancel.cancel);
      final cancelled = expectLater(
          fixture.open(cancel: cancel),
          throwsA(isA<TransportFailure>()
              .having((e) => e.message, 'message', contains('已取消'))));
      final deadline = DateTime.now().add(const Duration(seconds: 8));
      while (DateTime.now().isBefore(deadline)) {
        if (await fixture.events.exists() &&
            (await fixture.events.readAsLines()).contains('pending')) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      cancel.cancel();
      await cancelled.timeout(const Duration(seconds: 2));
      await fixture.verify(['connect', 'password', 'pending']);
    });

    test('拒绝指纹后不发送凭据或探测能力', () async {
      final fixture = await _Fixture.start('both');
      await expectLater(fixture.open(trust: false), denied);
      await fixture.verify(['connect']);
    });

    test('终端结束后显式重连，每轮独立验证指纹和密码，旧通道不再可用', () async {
      final fixture = await _Fixture.start('terminal');
      final initial = await fixture.open();
      initial.send('exit');
      await initial.done.timeout(const Duration(seconds: 5));
      await fixture.verify(['connect', 'password', 'shell']);
      await expectLater(fixture.open(trust: false), denied);
      await expectLater(fixture.open(credential: 'incorrect'), denied);
      final fresh = await fixture.open();
      expect(() => initial.send('test'), denied);
      final reply =
          fresh.output.firstWhere((s) => s.contains('fixture received'));
      fresh.send('test');
      await reply.timeout(const Duration(seconds: 5));
      expect(fixture.checks, 4);
      expect(await fixture.events.readAsLines(), [
        'connect',
        'password',
        'shell',
        'connect',
        'connect',
        'password',
        'connect',
        'password',
        'shell',
      ]);
      fresh.send('exit');
      await fresh.done.timeout(const Duration(seconds: 5));
    });

    test('错误密码仅尝试一次，不以另一能力自动重连', () async {
      final fixture = await _Fixture.start('both');
      await expectLater(fixture.open(credential: 'incorrect'), denied);
      await fixture.verify(['connect', 'password']);
    });
  }, skip: _python == null ? '需要隔离回环 Python 环境' : false);
}
