import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_log_view.dart';
import 'package:releasedeck/server_logs.dart';
import 'package:releasedeck/server_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'server_log_fakes.dart';

const _rows = 'INFO ready\nERROR api password=hidden-value\n[warn] api\n'
    'no errors here\nFATAL job\nlevel=WARNING job\nSEVERE api\n';

class _Session extends MemoryLogs implements ServerSession {
  _Session() : super(_rows, block: 65536);
  final ended = Completer<void>();
  final paths = <String>[];
  final events = StreamController<String>();
  Future<void>? waiting;

  @override
  Future<ServerLogRead> readLog(String path, {ServerLogCursor? cursor}) async {
    paths.add(path);
    final delay = waiting;
    waiting = null;
    if (delay != null) await delay;
    return super.readLog(path, cursor: cursor);
  }

  @override
  Stream<String> get output => events.stream;
  @override
  Future<void> get done => ended.future;
  @override
  Future<ServerDirectory> list(String path) async =>
      const ServerDirectory('/', []);
  @override
  Future<String> read(String path) async => throw StateError('不应发起普通读取');
  @override
  void send(String line) => fail('检索不应向终端发送输入');
  @override
  void interrupt() {}
  @override
  void close() {
    if (ended.isCompleted) return;
    ended.complete();
    unawaited(events.close());
  }
}

class _Transport extends ServerTransport {
  final sessions = <_Session>[];
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(await verify('verified-pin'), isTrue);
    final session = _Session();
    sessions.add(session);
    return session;
  }
}

Finder id(String name) => find.byKey(ValueKey('server.$name'));

String output(WidgetTester t) => t
    .widget<RichText>(find
        .descendant(of: id('log-output'), matching: find.byType(RichText))
        .first)
    .text
    .toPlainText();

Future<void> tap(WidgetTester t, String name) async {
  await Scrollable.ensureVisible(t.element(id(name)), alignment: .4);
  await t.pumpAndSettle();
  expect(id(name).hitTestable(), findsOneWidget);
  await t.tap(id(name));
  await t.pumpAndSettle();
}

Future<void> connect(WidgetTester t) async {
  await t.ensureVisible(id('connect'));
  await t.tap(id('connect'));
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
  await t.enterText(find.byType(TextField).last, 'test-password');
  await t.tap(find.text('连接'));
  await t.pumpAndSettle();
  await t.tap(find.text('日志'));
  await t.pumpAndSettle();
}

Future<(_Transport, ServerRepository)> open(WidgetTester t) async {
  t.view.physicalSize = const Size(1180, 1120);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({
    ServerRepository.hostKey: jsonEncode([
      const ServerHost(
          id: '11111111111111111111111111111111',
          name: '日志主机',
          host: 'host.test',
          user: 'test'),
    ]),
    ServerRepository.pinKey: jsonEncode({'host.test:22': 'verified-pin'}),
  });
  final prefs = await SharedPreferences.getInstance();
  final transport = _Transport();
  await t.pumpWidget(MaterialApp(
      home: ServerPage(store: DeckStore(prefs), transport: transport)));
  await t.pumpAndSettle();
  await connect(t);
  await t.enterText(id('log-path'), '/app.log');
  await t.pump();
  await tap(t, 'log-incremental');
  return (transport, ServerRepository(prefs));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('只认等级标志：行首、时间戳、顶层 JSON 和键值字段', () {
    for (final row in [
      'ERROR api',
      '[error] foo',
      '(FATAL) service',
      '  2026-01-01T15:10:23.567+08:00 SEVERE: timeout',
      '[15:10:23] ERROR | db',
      '{"message":"failure","level":"error"}',
      'ts=2026-01-01T00:00:00Z severity=FATAL msg="timeout"',
    ]) {
      expect(ServerLogLevel.classify(row), ServerLogLevel.error, reason: row);
    }
    for (final row in [
      'WARN',
      '[WARNING] foo',
      '16:45:22,104 | WARN cache',
      '{"severity":"Warning","message":"[ERROR]"}',
      "service=api level='warn' failure",
      'levelname: WARNING',
      'log.level="WARN"',
    ]) {
      expect(ServerLogLevel.classify(row), ServerLogLevel.warning, reason: row);
    }
    for (final row in [
      'no errors',
      'no error',
      'ERRORS',
      'error_count=3',
      'warning-free',
      'INFO ERROR ignored',
      'INFO [WARN] caught',
      'msg="retry level=ERROR later"',
      '{"nested":{"level":"ERROR"}}',
      '{"severity":"INFO","message":"WARN"}',
      '{"level":"ERROR"',
      '{"level":true}',
      'level=warned',
      '',
    ]) {
      expect(ServerLogLevel.classify(row), isNull, reason: row);
    }
  });

  testWidgets('只筛选脱敏窗口。与关键字取交集，定位上下文和复制都使用原始行号', (t) async {
    final (transport, repo) = await open(t);
    final session = transport.sessions.single;
    await tap(t, 'log-level.error');
    const first = 'ERROR api password=[REDACTED]';
    expect(output(t), '$first\nFATAL job\nSEVERE api');
    expect(find.text('3 / 3 条 · 窗口第 7 行'), findsOneWidget);
    await t.enterText(id('log-filter'), 'API');
    await t.pumpAndSettle();
    expect(output(t), '$first\nSEVERE api');
    await tap(t, 'log-previous');
    expect(find.text('1 / 2 条 · 窗口第 2 行'), findsOneWidget);
    await tap(t, 'log-context');
    expect(output(t), 'INFO ready\n$first\n[warn] api\nno errors here');
    final copied = <String>[];
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add(call.arguments['text']);
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tap(t, 'log-copy');
    expect(copied, [first]);
    await tap(t, 'log-matches');
    await tap(t, 'log-level.warning');
    expect(output(t), '[warn] api');
    await tap(t, 'log-level.all');
    expect(output(t), '$first\n[warn] api\nSEVERE api');
    await tap(t, 'log-level.error');
    await t.enterText(id('log-filter'), 'hidden-value');
    await t.pumpAndSettle();
    expect(find.text('0 条匹配'), findsOneWidget);
    expect(output(t), contains('没有符合条件'));
    expect(t.widget<IconButton>(id('log-copy')).onPressed, isNull);
    await tap(t, 'log-clear');
    expect(output(t), '$first\nFATAL job\nSEVERE api');
    expect(session.paths, ['/app.log']);
    final staleCopy = t.widget<IconButton>(id('log-copy')).onPressed!;
    await repo.forget('host.test:22');
    staleCopy();
    await t.pumpAndSettle();
    expect(copied, [first]);
    expect(id('log-output'), findsNothing);
    expect(session.ended.isCompleted, isTrue);
  });

  testWidgets('选择等级取消跟随中的读取，手动续读保留定位，恢复跟随清空等级和检索', (t) async {
    final (transport, _) = await open(t);
    final session = transport.sessions.single;
    final end = session.bytes.length;
    await tap(t, 'follow');
    final delay = Completer<void>();
    session.waiting = delay.future;
    session.bytes.addAll(utf8.encode('WARNING last\n'));
    await t.pump(const Duration(seconds: 5));
    await t.pump();
    expect(session.waiting, isNull);
    await t.tap(id('log-level.warning'));
    await t.pump();
    delay.complete();
    await t.pumpAndSettle();
    expect(find.text('恢复跟随'), findsOneWidget);
    expect(output(t), '[warn] api\nlevel=WARNING job');
    await t.pump(const Duration(seconds: 10));
    expect(session.offsets, [0, end]);
    await tap(t, 'log-previous');
    await tap(t, 'log-next');
    expect(session.offsets, [0, end, end]);
    expect(find.text('1 / 3 条 · 窗口第 3 行'), findsOneWidget);
    await t.enterText(id('log-filter'), 'last');
    await t.pumpAndSettle();
    expect(output(t), 'WARNING last');
    await tap(t, 'follow');
    expect(t.widget<ChoiceChip>(id('log-level.all')).selected, isTrue);
    expect(t.widget<TextField>(id('log-filter')).controller!.text, isEmpty);
    session.bytes.addAll(utf8.encode('INFO running\n'));
    await t.pump(const Duration(seconds: 5));
    await t.pumpAndSettle();
    expect(output(t), endsWith('INFO running\n'));
    await tap(t, 'follow');
    expect(session.paths, everyElement('/app.log'));
  });

  testWidgets('断开重连仅恢复游标，窄屏切换日志路径清空等级和上下文', (t) async {
    final (transport, _) = await open(t);
    await tap(t, 'log-level.error');
    await tap(t, 'log-context');
    transport.sessions.last.close();
    await t.pumpAndSettle();
    await connect(t);
    final session = transport.sessions.last;
    expect(session.paths, isEmpty);
    session.bytes.addAll(utf8.encode('WARN after reconnect\n'));
    await tap(t, 'log-resume');
    expect(t.widget<ChoiceChip>(id('log-level.all')).selected, isTrue);
    expect(output(t), 'WARN after reconnect\n');
    t.view.physicalSize = const Size(320, 740);
    t.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpAndSettle();
    await t.scrollUntilVisible(id('log-level.warning').hitTestable(), 120,
        scrollable: find.byType(Scrollable).first);
    await tap(t, 'log-level.warning');
    expect(t.widget<ChoiceChip>(id('log-matches')).selected, isTrue);
    expect(output(t), 'WARN after reconnect');
    await t.scrollUntilVisible(id('log-path').hitTestable(), -120,
        scrollable: find.byType(Scrollable).first);
    await t.pumpAndSettle();
    await t.enterText(id('log-path'), '/another.log');
    await t.pumpAndSettle();
    expect(t.widget<ChoiceChip>(id('log-level.all')).selected, isTrue);
    expect(id('log-count'), findsNothing);
    expect(output(t), isNot(contains('WARN')));
    expect(session.paths, ['/app.log']);
    expect(t.takeException(), isNull);
  });
}
