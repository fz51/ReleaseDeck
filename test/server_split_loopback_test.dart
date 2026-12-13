import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/interactive_terminal.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:releasedeck/transport.dart';
import 'package:xterm/xterm.dart';

const _limit = Duration(seconds: 10);

class _Pane {
  _Pane(this.session, this.live, this.fingerprint, this.authLog);
  final ServerSession session;
  final LiveTerminal live;
  final String fingerprint;
  final File authLog;
  final ended = Completer<void>();
  final received = StringBuffer();
  String get screen => live.terminal.buffer.getText();

  static Future<_Pane> open(String python, String side, String id) async {
    final home = await Directory.systemTemp.createTemp('rd-split-$side-');
    addTearDown(() => home.delete(recursive: true));
    await File('${home.path}/$side.fixture').create();
    // 夹具仅监听回环，PTY 逐字解释固定测试词，不执行系统命令。
    final process = await Process.start(
        python, ['-I', 'test/server_fixture.py', home.path]);
    final errors = process.stderr.transform(utf8.decoder).join();
    addTearDown(() async {
      await process.stdin.close();
      final code = await process.exitCode.timeout(_limit, onTimeout: () {
        process.kill();
        return -1;
      });
      if (code != 0) fail(await errors);
    });
    final line = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(_limit);
    final config = jsonDecode(line) as Map<String, dynamic>;
    final host = ServerHost(
        id: id,
        name: side,
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    final fingerprint = config['fingerprint'] as String;
    var checks = 0;
    final session = await const ServerTransport()
        .open(host, Auth(config['password']), (actual) async {
      checks++;
      return actual == fingerprint;
    });
    addTearDown(session.close);
    expect(checks, 1);
    expect(serverHasTerminal(session), isTrue);
    final live =
        LiveTerminal(session as TerminalChannel, () => fail('$side 的终端通道异常关闭'));
    addTearDown(live.close);
    final pane = _Pane(session, live, fingerprint, File('${home.path}/auth'));
    final stream = session.output.listen((data) {
      pane.received.write(data);
      live.receive(data);
    }, onDone: () {
      live.close();
      pane.ended.complete();
    });
    addTearDown(stream.cancel);
    await pane.waitFor('connected xterm-256color');
    return pane;
  }

  // 经真实 xterm 单键入口投递，不直接写 SSH 通道。
  void type(String ascii, {bool enter = true}) {
    for (final char in ascii.split('')) {
      live.terminal.textInput(char);
    }
    if (enter) live.terminal.keyInput(TerminalKey.enter);
  }

  Future<void> waitFor(String marker) async {
    final ready = Completer<void>();
    void check() {
      if (!ready.isCompleted && screen.contains(marker)) ready.complete();
    }

    live.terminal.addListener(check);
    try {
      check();
      await ready.future.timeout(_limit);
    } finally {
      live.terminal.removeListener(check);
    }
    expect(received.toString(), contains(marker));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('真实双 SSH 回环：前台独占按键，交换时保留各自输入，单侧退出不影响另一侧', () async {
    final executable = python!;
    final panes = await Future.wait([
      _Pane.open(executable, 'left', 'a' * 32),
      _Pane.open(executable, 'right', 'b' * 32),
    ]);
    final left = panes.first, right = panes.last;
    expect(left.fingerprint, isNot(right.fingerprint));
    void foreground(_Pane active, _Pane inactive) {
      inactive.live.enableInput(false);
      active.live.enableInput(true);
    }

    // 两边都发起往返后再等待。切走时左侧 PTY 已有半行，只有切回才能完成。
    foreground(left, right);
    left.type('ls');
    left.type('echo LEFT-', enter: false);
    right.type('echo BLOCKED-RIGHT');
    foreground(right, left);
    left.type('echo BLOCKED-LEFT');
    right.type('ls');
    right.type('echo RIGHT-READY');
    foreground(left, right);
    left.type('READY');
    await Future.wait([
      left.waitFor('LEFT-READY'),
      right.waitFor('RIGHT-READY'),
    ]);
    expect(left.screen, contains('left.fixture'));
    expect(right.screen, contains('right.fixture'));

    // 在前台结束左侧 PTY，右侧仍能收发。PTY 结束和关闭整条 SSH 连接分开核对。
    left.type('exit');
    foreground(right, left);
    right.type('echo RIGHT-ALIVE');
    await Future.wait([
      left.ended.future.timeout(_limit),
      right.waitFor('RIGHT-ALIVE'),
    ]);
    expect(left.live.open, isFalse);
    expect(left.live.terminal.onOutput, isNull);
    expect(serverHasTerminal(left.session), isFalse);
    expect(serverHasSftp(left.session), isTrue);
    left.session.close();
    await left.session.done.timeout(_limit);
    expect(serverHasSftp(left.session), isFalse);
    expect(() => (left.session as TerminalChannel).input('x'),
        throwsA(isA<TransportFailure>()));
    left.type('echo BLOCKED-CLOSED');
    right.type('echo RIGHT-AFTER-CLOSE');
    await right.waitFor('RIGHT-AFTER-CLOSE');
    expect(right.live.open, isTrue);
    expect(serverHasTerminal(right.session), isTrue);
    expect(right.ended.isCompleted, isFalse);

    for (final pane in panes) {
      expect(await pane.authLog.readAsLines(), ['password']);
      for (final text in [pane.received.toString(), pane.screen]) {
        expect(text, isNot(contains('BLOCKED')));
        expect(text, isNot(contains('fixture command rejected')));
        expect(text, isNot(contains(pane == left ? 'RIGHT-' : 'LEFT-')));
        expect(text,
            isNot(contains(pane == left ? 'right.fixture' : 'left.fixture')));
      }
    }
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);
}
