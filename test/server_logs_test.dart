import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_logs.dart';
import 'package:releasedeck/transport.dart';
import 'server_log_fakes.dart';

void main() {
  test('跨块字段、UTF-8、多行凭据和私钥从不暴露原值，偏移只前进', () async {
    const raw = 'start\npassword="private-secret"\n中文🧪完成\n'
        'credentials={\n"user":"private-user",\n"password":"second-secret"\n}\n'
        '-----BEGIN OPENSSH PRIVATE KEY-----\nprivate-body\n-----END OPENSSH PRIVATE KEY-----\n'
        '--password "first-secret\nsecond-secret"\nfinish\n';
    final source = MemoryLogs(raw, block: 3);
    final follower = ServerLogFollower()..bind('verified-scope');
    do {
      await follower.poll(source, '/app.log');
      for (final secret in [
        'private-secret',
        'private-user',
        'second-secret',
        'private-body',
        'first-secret'
      ]) {
        expect(follower.text, isNot(contains(secret)));
      }
    } while (follower.cursor!.offset < source.bytes.length);
    expect(follower.text, contains('中文🧪完成'));
    expect(follower.text, contains('password="[REDACTED]"'));
    expect(follower.text, contains('finish'));
    expect(follower.text, isNot(contains('\uFFFD')));
    expect(
        source.offsets,
        orderedEquals(
            List.generate(source.offsets.length, (index) => index * 3)));
  });

  test('断线仅留摘要游标，重连同scope不自动读，未完成行从安全边界显式重读', () async {
    final source = MemoryLogs('safe\npassword="first', block: 65536);
    final follower = ServerLogFollower()..bind('scope-a');
    await follower.poll(source, '/app.log');
    expect(follower.text, 'safe\n');
    expect(follower.cursor!.checkpoint, 5);
    follower.suspend();
    expect(follower.text, isEmpty);
    expect(follower.notice, isEmpty);
    expect(follower.cursor!.offset, 5);
    expect(follower.canResume, isFalse);
    final reads = source.offsets.length;
    follower.bind('scope-a');
    expect(source.offsets.length, reads);
    expect(follower.canResume, isTrue);
    source.bytes.addAll(utf8.encode('-second"\nafter\n'));
    await follower.poll(source, '/app.log');
    expect(source.offsets.last, 5);
    expect(follower.text, 'password="[REDACTED]"\nafter\n');
    expect(follower.text, isNot(contains('first')));
    follower.suspend();
    follower.bind('different-scope');
    expect(follower.cursor, isNull);
    expect(follower.canResume, isFalse);
    final identities = [
      serverLogScope('host', 22, 'user', 'pin'),
      serverLogScope('host', 23, 'user', 'pin'),
      serverLogScope('host', 22, 'other-user', 'pin'),
      serverLogScope('other-host', 22, 'user', 'pin'),
      serverLogScope('host', 22, 'user', 'other-pin'),
    ];
    expect(identities.toSet().length, identities.length);
  });

  test('私钥上下文跨重连重新解析，超长行暂停且不存秘密，旧请求结果不能串会话', () async {
    final source = MemoryLogs(
        'normal\n-----BEGIN PRIVATE KEY-----\nprivate-one\n',
        block: 65536);
    final follower = ServerLogFollower()..bind('scope');
    await follower.poll(source, '/app.log');
    expect(follower.cursor!.checkpoint, 7);
    follower.suspend();
    follower.bind('scope');
    source.bytes
        .addAll(utf8.encode('private-two\n-----END PRIVATE KEY-----\nafter\n'));
    await follower.poll(source, '/app.log');
    expect(follower.text, isNot(contains('private-one')));
    expect(follower.text, isNot(contains('private-two')));
    expect(follower.text, contains('after'));
    final huge = MemoryLogs('password="${'secret' * 12000}', block: 32768);
    follower.clear();
    await follower.poll(huge, '/large.log');
    await follower.poll(huge, '/large.log');
    await follower.poll(huge, '/large.log');
    expect(follower.blocked, isTrue);
    expect(follower.text, isEmpty);
    expect(follower.notice, contains('停止'));
  });

  test('异步旧结果不能覆盖另一端点的日志或游标', () async {
    final follower = ServerLogFollower()..bind('old');
    final source = MemoryLogs('old-secret-output\n', block: 65536);
    final delayed = _DelayedLogs();
    final old = follower.poll(delayed, '/old.log');
    follower.suspend();
    follower.bind('new');
    final next = MemoryLogs('new-safe-output\n', block: 65536);
    await follower.poll(next, '/new.log');
    delayed.result.complete(await source.readLog('/old.log'));
    expect(await old, isFalse);
    expect(follower.text, 'new-safe-output\n');
    expect(follower.cursor!.path, '/new.log');
  });

  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('真实127.0.0.1：有限尾窗、追加偏移、UTF8分片、同指纹重连、截断轮转和大缺口', () async {
    final root = await Directory.systemTemp.createTemp('server-log-fixture-');
    addTearDown(() => root.delete(recursive: true));
    final process =
        await Process.start(python!, ['test/server_fixture.py', root.path]);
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
    final config = jsonDecode(await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first) as Json;
    final host = ServerHost(
        id: 'a' * 32,
        name: '回环日志',
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    Future<ServerSession> connect() async {
      final session = await const ServerTransport().open(
          host,
          Auth(config['password']),
          (pin) async => pin == config['fingerprint']);
      addTearDown(session.close);
      final output = session.output.listen((_) {});
      addTearDown(output.cancel);
      return session;
    }

    final session = await connect();
    final source = session as ServerLogSession;
    final log = File('${root.path}/app.log');
    await log.writeAsString(List.filled(100000, 'normal-entry\n').join());
    final initial = await source.readLog('/app.log');
    expect(initial.start, (await log.length()) - serverLogChunk);
    expect(initial.bytes.length, serverLogChunk);
    expect(initial.prefix.length, lessThanOrEqualTo(serverLogChunk));
    expect(initial.notice, contains('之前'));
    final scope =
        serverLogScope(host.host, host.port, host.user, config['fingerprint']);
    final follower = ServerLogFollower()..bind(scope);
    await follower.poll(source, '/app.log');
    final oldOffset = follower.cursor!.offset;
    await log.writeAsString('password="part', mode: FileMode.append);
    final append = await source.readLog('/app.log', cursor: follower.cursor);
    expect(append.start, oldOffset);
    expect(append.bytes.length, utf8.encode('password="part').length);
    expect(append.prefix.length, 128);
    await follower.poll(source, '/app.log');
    expect(follower.text, isNot(contains('part')));
    final utf8Bytes = utf8.encode('中🧪');
    await log.writeAsBytes([...utf8.encode('-secret"\n'), ...utf8Bytes.take(2)],
        mode: FileMode.append);
    await follower.poll(source, '/app.log');
    expect(follower.text, isNot(contains('part-secret')));
    expect(follower.text, isNot(contains('\uFFFD')));
    follower.suspend();
    session.close();
    expect(follower.text, isEmpty);
    final reconnected = await connect();
    final resumedSource = reconnected as ServerLogSession;
    follower.bind(scope);
    expect(follower.canResume, isTrue);
    await log.writeAsBytes([...utf8Bytes.skip(2), 10], mode: FileMode.append);
    await follower.poll(resumedSource, '/app.log');
    expect(follower.text, contains('中🧪'));
    expect(follower.text, isNot(contains('\uFFFD')));
    await log.writeAsString('new log\n');
    await follower.poll(resumedSource, '/app.log');
    expect(follower.notice, contains('截断'));
    expect(follower.text, 'new log\n');
    await log.rename('${root.path}/rotated.log');
    await log.writeAsString('rotated\n');
    await follower.poll(resumedSource, '/app.log');
    expect(follower.notice, contains('轮转'));
    expect(follower.text, 'rotated\n');
    await log.writeAsString(List.filled(50000, 'gap-entry\n').join(),
        mode: FileMode.append);
    final gap =
        await resumedSource.readLog('/app.log', cursor: follower.cursor);
    expect(gap.bytes.length, serverLogChunk);
    expect(gap.prefix.length, lessThanOrEqualTo(serverLogChunk));
    expect(gap.notice, contains('缺口'));
    await follower.poll(resumedSource, '/app.log');
    expect(follower.notice, contains('缺口'));
    expect(follower.text, isNot(contains('rotated')));
    expect(follower.text.length, lessThanOrEqualTo(128 * 1024));
    await log.writeAsString('password="unfinished\n');
    await follower.poll(resumedSource, '/app.log');
    expect(follower.cursor!.unfinished, isTrue);
    await log.writeAsString(List.filled(40000, 'private-body\n').join(),
        mode: FileMode.append);
    await expectLater(
        resumedSource.readLog('/app.log', cursor: follower.cursor),
        throwsA(isA<TransportFailure>()
            .having((error) => error.message, '敏感上下文过大不能跳过', contains('敏感块'))));
    await expectLater(
        resumedSource.readLog('/link.log'), throwsA(isA<TransportFailure>()));
    await expectLater(resumedSource.readLog('/linked-dir/inside.log'),
        throwsA(isA<TransportFailure>()));
    reconnected.close();
    await expectLater(
        resumedSource.readLog('/app.log', cursor: follower.cursor),
        throwsA(isA<TransportFailure>()));
  },
      skip: python == null ? '需要本机隔离SSH测试环境' : false,
      timeout: const Timeout(Duration(minutes: 2)));
}

class _DelayedLogs implements ServerLogSession {
  final result = Completer<ServerLogRead>();
  @override
  Future<ServerLogRead> readLog(String path, {ServerLogCursor? cursor}) =>
      result.future;
}
