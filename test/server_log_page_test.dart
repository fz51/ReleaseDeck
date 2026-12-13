import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_logs.dart';
import 'package:releasedeck/server_page.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'server_log_fakes.dart';

class _LogSession implements ServerSession, ServerLogSession {
  _LogSession(this.logs);
  final MemoryLogs logs;
  final outputController = StreamController<String>();
  final ended = Completer<void>();
  bool closed = false, failNext = false;
  int windows = 0;
  Future<void>? waitFor;
  @override
  Stream<String> get output => outputController.stream;
  @override
  Future<void> get done => ended.future;
  @override
  Future<ServerDirectory> list(String path) async =>
      const ServerDirectory('/', []);
  @override
  Future<String> read(String path) async {
    windows++;
    return 'normal-window\n';
  }

  @override
  Future<ServerLogRead> readLog(String path, {ServerLogCursor? cursor}) async {
    final waiting = waitFor;
    waitFor = null;
    if (waiting != null) await waiting;
    if (failNext) {
      failNext = false;
      throw const TransportFailure('读取中断，测试夹具');
    }
    return logs.readLog(path, cursor: cursor);
  }

  @override
  void send(String line) {}
  @override
  void interrupt() {}
  @override
  void close() {
    if (closed) return;
    closed = true;
    ended.complete();
    unawaited(outputController.close());
  }
}

class _Transport extends ServerTransport {
  final logs =
      MemoryLogs('initial-line\npassword=private-value\n', block: 65536);
  final sessions = <_LogSession>[];
  String fingerprint = 'verified-pin';
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    if (!await verify(fingerprint)) throw const TransportFailure('指纹拒绝');
    final session = _LogSession(logs);
    sessions.add(session);
    return session;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Future<(_Transport, SharedPreferences)> open(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      ServerRepository.hostKey: jsonEncode([
        const ServerHost(
            id: '11111111111111111111111111111111',
            name: '日志主机',
            host: 'host.test',
            user: 'test'),
        const ServerHost(
            id: '22222222222222222222222222222222',
            name: '另一主机',
            host: 'other.test',
            user: 'test'),
      ]),
      ServerRepository.pinKey: jsonEncode(
          {'host.test:22': 'verified-pin', 'other.test:22': 'verified-pin'}),
    });
    final prefs = await SharedPreferences.getInstance();
    final transport = _Transport();
    await tester.pumpWidget(MaterialApp(
        home: ServerPage(store: DeckStore(prefs), transport: transport)));
    await tester.pumpAndSettle();
    return (transport, prefs);
  }

  Future<void> visible(WidgetTester tester, Finder finder,
          [double delta = 180]) async =>
      tester.scrollUntilVisible(finder, delta,
          scrollable: find.byType(Scrollable).first);
  Future<void> connect(WidgetTester tester) async {
    final button = find.byKey(const ValueKey('server.connect'));
    await visible(tester, button, -200);
    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, 'auth-secret');
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
  }

  Future<void> logs(WidgetTester tester) async {
    await visible(tester, find.text('日志'));
    await tester.tap(find.text('日志'));
    await tester.pumpAndSettle();
  }

  Future<void> click(WidgetTester tester, String key,
      [double delta = 180]) async {
    // 路径输入后须等按钮按新路径重建，不能点击空路径时的禁用控件。
    await tester.pump();
    final finder = find.byKey(ValueKey(key));
    await visible(tester, finder, delta);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets('真正增量跟随追加、搜索脱敏、失败保留结果，暂停前台不再轮询', (tester) async {
    final (transport, prefs) = await open(tester);
    await connect(tester);
    await logs(tester);
    await visible(tester, find.byKey(const ValueKey('server.log-path')));
    expect(
        tester
            .widget<OutlinedButton>(
                find.byKey(const ValueKey('server.log-incremental')))
            .onPressed,
        isNull);
    await tester.enterText(
        find.byKey(const ValueKey('server.log-path')), '/app.log');
    await click(tester, 'server.log-incremental');
    expect(transport.logs.offsets, [0]);
    await visible(tester, find.byKey(const ValueKey('server.log-output')));
    expect(find.textContaining('initial-line', findRichText: true),
        findsOneWidget);
    expect(
        find.textContaining('private-value', findRichText: true), findsNothing);
    final before = transport.logs.bytes.length;
    transport.logs.bytes.addAll(utf8.encode('中文新增\n'));
    await click(tester, 'server.log-next', -180);
    expect(transport.logs.offsets.last, before);
    await visible(tester, find.byKey(const ValueKey('server.log-output')));
    expect(find.textContaining('initial-line', findRichText: true),
        findsOneWidget);
    expect(find.textContaining('中文新增', findRichText: true), findsOneWidget);
    await click(tester, 'server.follow', -180);
    transport.logs.bytes.addAll(utf8.encode('follow-added\n'));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(transport.logs.offsets.length, 3);
    await visible(tester, find.byKey(const ValueKey('server.log-output')));
    expect(find.textContaining('follow-added', findRichText: true),
        findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(seconds: 12));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 10));
    expect(transport.logs.offsets, hasLength(3));
    await click(tester, 'server.follow', -180);
    transport.sessions.single.failNext = true;
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    final reads = transport.logs.offsets.length;
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(transport.logs.offsets.length, reads);
    await visible(tester, find.byKey(const ValueKey('server.log-output')));
    expect(find.textContaining('follow-added', findRichText: true),
        findsOneWidget);
    final persisted = prefs.getKeys().map((key) => prefs.get(key)).join();
    expect(persisted, isNot(contains('private-value')));
    expect(persisted, isNot(contains('initial-line')));
    expect(persisted, isNot(contains('/app.log')));
  });

  testWidgets('同账号端点指纹重连后显式续看，不自动读；改指纹或换主机清游标', (tester) async {
    final (transport, prefs) = await open(tester);
    await connect(tester);
    await logs(tester);
    await visible(tester, find.byKey(const ValueKey('server.log-path')));
    await tester.enterText(
        find.byKey(const ValueKey('server.log-path')), '/app.log');
    await click(tester, 'server.log-incremental');
    await visible(tester, find.byKey(const ValueKey('server.log-filter')));
    await tester.enterText(
        find.byKey(const ValueKey('server.log-filter')), 'private-search');
    transport.sessions.last.close();
    await tester.pumpAndSettle();
    transport.logs.bytes.addAll(utf8.encode('offline-added\n'));
    await connect(tester);
    expect(transport.logs.offsets.length, 1);
    await logs(tester);
    await visible(tester, find.byKey(const ValueKey('server.log-resume')));
    expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('server.log-path')))
            .controller!
            .text,
        isEmpty);
    await click(tester, 'server.log-resume');
    expect(transport.logs.offsets.length, 2);
    await visible(tester, find.byKey(const ValueKey('server.log-output')));
    expect(find.textContaining('offline-added', findRichText: true),
        findsOneWidget);
    expect(
        find.textContaining('initial-line', findRichText: true), findsNothing);
    expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('server.log-filter')))
            .controller!
            .text,
        isEmpty);
    transport.sessions.last.close();
    await tester.pumpAndSettle();
    transport.fingerprint = 'rotated-pin';
    await prefs.setString(
        ServerRepository.pinKey,
        jsonEncode(
            {'host.test:22': 'rotated-pin', 'other.test:22': 'rotated-pin'}));
    await connect(tester);
    await logs(tester);
    expect(transport.logs.offsets.length, 2);
    expect(find.byKey(const ValueKey('server.log-resume')), findsNothing);
    await visible(tester, find.byKey(const ValueKey('server.log-path')));
    await tester.enterText(
        find.byKey(const ValueKey('server.log-path')), '/app.log');
    await click(tester, 'server.log-incremental');
    await visible(tester, find.byKey(const ValueKey('server.host')), -250);
    await tester.tap(find.byKey(const ValueKey('server.host')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('另一主机').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('断开并切换'));
    await tester.pumpAndSettle();
    await connect(tester);
    await logs(tester);
    expect(find.byKey(const ValueKey('server.log-resume')), findsNothing);
    expect(prefs.getKeys().map((key) => prefs.get(key)).join(),
        isNot(contains('private-search')));
  });

  Finder id(String name) => find.byKey(ValueKey('server.$name'));

  String displayed(WidgetTester tester) => tester
      .widget<RichText>(find
          .descendant(of: id('log-output'), matching: find.byType(RichText))
          .first)
      .text
      .toPlainText();

  Future<_Transport> openLog(
      WidgetTester tester, String redactionFixture) async {
    final (transport, _) = await open(tester);
    transport.logs.bytes = utf8.encode(redactionFixture).toList(growable: true);
    await connect(tester);
    await logs(tester);
    await visible(tester, id('log-path'));
    await tester.enterText(id('log-path'), '/app.log');
    await click(tester, 'server.log-incremental');
    await visible(tester, id('log-filter'));
    return transport;
  }

  Future<void> query(WidgetTester tester, String value) async {
    await tester.enterText(id('log-filter'), value);
    await tester.pumpAndSettle();
  }

  testWidgets('按脱敏后的行计数、循环定位、上下文与复制，变更关键词不泄露原文', (tester) async {
    await openLog(
        tester,
        'not-in-first-context\nbefore-a\nbefore-b\n'
        'Error A error password=hidden-A\nnext-a\nnext-b\nnot-in-either\n'
        'request-B\ntoken=hidden-B\nERROR B\nnext-c\nnext-d\nend\n');
    await query(tester, 'errOR');
    expect(find.text('2 / 2 条 · 窗口第 10 行'), findsOneWidget);
    expect(displayed(tester), 'Error A error password=[REDACTED]\nERROR B');
    expect(
        tester.widget<TextField>(id('log-filter')).focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.f3);
    await tester.pumpAndSettle();
    expect(find.text('1 / 2 条 · 窗口第 4 行'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('2 / 2 条 · 窗口第 10 行'), findsOneWidget);
    expect(
        tester.widget<TextField>(id('log-filter')).focusNode!.hasFocus, isTrue);
    await click(tester, 'server.log-context');
    expect(displayed(tester),
        'request-B\ntoken=[REDACTED]\nERROR B\nnext-c\nnext-d');
    await click(tester, 'server.log-previous');
    expect(displayed(tester),
        'before-a\nbefore-b\nError A error password=[REDACTED]\nnext-a\nnext-b');
    String? copied;
    final binary = tester.binding.defaultBinaryMessenger;
    binary.setMockMethodCallHandler(SystemChannels.platform, (method) async {
      if (method.method == 'Clipboard.setData') {
        copied = method.arguments['text'];
      }
      return null;
    });
    addTearDown(
        () => binary.setMockMethodCallHandler(SystemChannels.platform, null));
    await click(tester, 'server.log-copy');
    expect(copied, 'Error A error password=[REDACTED]');
    final selection = tester.state<SelectableRegionState>(find.descendant(
        of: id('log-output'), matching: find.byType(SelectableRegion)));
    selection.selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    selection.contextMenuButtonItems
        .singleWhere((item) => item.type == ContextMenuButtonType.copy)
        .onPressed!();
    await tester.pump();
    expect(copied, displayed(tester));
    expect(copied, isNot(contains('hidden-A')));
    await click(tester, 'server.log-forward');
    expect(displayed(tester), contains('ERROR B'));
    await click(tester, 'server.log-matches');
    expect(displayed(tester), isNot(contains('request-B')));
    await query(tester, 'hidden-A');
    expect(find.text('0 条匹配'), findsOneWidget);
    expect(displayed(tester), '没有匹配的日志。');
    expect(tester.widget<IconButton>(id('log-copy')).onPressed, isNull);
    await query(tester, 'request-b');
    expect(find.text('1 / 1 条 · 窗口第 8 行'), findsOneWidget);
    expect(tester.widget<IconButton>(id('log-previous')).onPressed, isNull);
    expect(displayed(tester), 'request-B');
    await click(tester, 'server.log-clear');
    expect(id('log-count'), findsNothing);
    expect(displayed(tester), contains('not-in-either'));
    expect(displayed(tester), isNot(contains('hidden-')));
  });

  testWidgets('检索停止跟随并忽略在途读取，手动恢复追尾，停止后及换文件无残留', (tester) async {
    final transport = await openLog(tester, 'ERROR 1\nERROR 2\n');
    await click(tester, 'server.follow', -140);
    final waiting = Completer<void>();
    transport.sessions.single.waitFor = waiting.future;
    transport.logs.bytes.addAll(utf8.encode('ERROR 3\n'));
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(transport.sessions.single.waitFor, isNull);
    await tester.enterText(id('log-filter'), 'ERROR');
    await tester.pump();
    waiting.complete();
    await tester.pumpAndSettle();
    expect(find.text('恢复跟随'), findsOneWidget);
    expect(displayed(tester), 'ERROR 1\nERROR 2');
    await click(tester, 'server.log-previous');
    await tester.pump(const Duration(seconds: 12));
    expect(transport.logs.offsets, [0, 16]);
    expect(find.text('1 / 2 条 · 窗口第 1 行'), findsOneWidget);
    await click(tester, 'server.log-next', -140);
    expect(transport.logs.offsets, [0, 16, 16]);
    expect(find.text('1 / 3 条 · 窗口第 1 行'), findsOneWidget);
    await click(tester, 'server.follow', -140);
    expect(
        tester.widget<TextField>(id('log-filter')).controller!.text, isEmpty);
    transport.logs.bytes.addAll(utf8.encode('latest\n'));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(displayed(tester), endsWith('latest\n'));
    await click(tester, 'server.follow', -140);
    final count = transport.logs.offsets.length;
    await tester.pump(const Duration(seconds: 12));
    expect(transport.logs.offsets, hasLength(count));
    await query(tester, 'error');
    await click(tester, 'server.log-context');
    await visible(tester, id('log-path'), -120);
    await tester.enterText(id('log-path'), '/new.log');
    await tester.pumpAndSettle();
    expect(
        tester.widget<TextField>(id('log-filter')).controller!.text, isEmpty);
    expect(id('log-count'), findsNothing);
    expect(displayed(tester), isNot(contains('ERROR')));
    transport.logs.bytes = utf8.encode('ERROR other\n').toList();
    await click(tester, 'server.log-incremental');
    await query(tester, 'error');
    expect(displayed(tester), 'ERROR other');
    expect(tester.widget<ChoiceChip>(id('log-matches')).selected, isTrue);
  });

  testWidgets('窄屏长行定位使用真实换行坐标，切换上下文和输入不丢焦点', (tester) async {
    await openLog(tester,
        List.generate(36, (n) => 'ERROR $n 多字节长行 ${'X' * 36}\n').join());
    tester.view.physicalSize = const Size(320, 660);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.platformDispatcher.textScaleFactorTestValue = 1.45;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    await visible(tester, id('log-filter'));
    await query(tester, 'Error');
    ScrollController controller() => tester
        .widget<SingleChildScrollView>(find.descendant(
            of: id('log-output'), matching: find.byType(SingleChildScrollView)))
        .controller!;
    expect(controller().offset, greaterThan(300));
    await tester.sendKeyEvent(LogicalKeyboardKey.f3);
    await tester.pumpAndSettle();
    expect(controller().offset, 0);
    expect(find.text('1 / 36 条 · 窗口第 1 行'), findsOneWidget);
    await click(tester, 'server.log-context');
    expect(displayed(tester), contains('ERROR 2 '));
    expect(displayed(tester), isNot(contains('ERROR 3 ')));
    expect(
        tester.widget<TextField>(id('log-filter')).focusNode!.hasFocus, isTrue);
    await click(tester, 'server.log-previous');
    expect(displayed(tester), contains('ERROR 35 '));
    expect(displayed(tester), isNot(contains('ERROR 2 ')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('上滚或选取暂停跟随，恢复后回到底部，尚未加载的行不影响位置', (tester) async {
    final transport = await openLog(
        tester, List.generate(90, (i) => 'sample row $i\n').join());
    ScrollPosition position() => tester
        .widget<SingleChildScrollView>(find.descendant(
            of: id('log-output'), matching: find.byType(SingleChildScrollView)))
        .controller!
        .position;
    await click(tester, 'server.follow', -100);
    await visible(tester, id('log-output'));
    expect(position().pixels, position().maxScrollExtent);
    await tester.drag(id('log-output'), const Offset(0, 130));
    await tester.pumpAndSettle();
    final paused = position().pixels;
    expect(paused, lessThan(position().maxScrollExtent));
    await tester.pump(const Duration(seconds: 11));
    expect(transport.logs.offsets, [0]);
    expect(position().pixels, paused);
    await click(tester, 'server.follow', -100);
    expect(position().pixels, position().maxScrollExtent);
    expect(find.text('停止跟随'), findsOneWidget);
    final selection = tester.state<SelectableRegionState>(find.descendant(
        of: id('log-output'), matching: find.byType(SelectableRegion)));
    selection.selectAll(SelectionChangedCause.keyboard);
    await tester.pumpAndSettle();
    expect(find.text('停止跟随'), findsNothing);
    await tester.pump(const Duration(seconds: 11));
    expect(transport.logs.offsets, [0]);
  });

  testWidgets('撤销信任后再授权相同指纹也不能复用上次日志游标', (tester) async {
    final (transport, prefs) = await open(tester);
    await connect(tester);
    await logs(tester);
    await visible(tester, id('log-path'));
    await tester.enterText(id('log-path'), '/private-location.log');
    await click(tester, 'server.log-incremental');
    transport.sessions.single.close();
    await tester.pumpAndSettle();
    final repo = ServerRepository(prefs);
    await repo.forget('host.test:22');
    await repo.trust('host.test:22', 'verified-pin');
    await connect(tester);
    await logs(tester);
    await visible(tester, id('log-path'));
    expect(id('log-resume'), findsNothing);
    expect(find.textContaining('/private-location'), findsNothing);
    expect(transport.logs.offsets, [0]);
  });
}
