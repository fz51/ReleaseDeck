import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/interactive_terminal.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

import 'capture_helpers.dart';

const first = ServerHost(
    id: '11111111111111111111111111111111',
    name: '测试接口',
    host: 'api.example.test',
    user: 'ops');
const second = ServerHost(
    id: '22222222222222222222222222222222',
    name: '测试站点',
    host: 'web.example.test',
    user: 'ops');

class _Pty implements ServerSession, TerminalChannel {
  final events = StreamController<String>();
  final stop = Completer<void>();
  final keys = <String>[];
  final sizes = <(int, int)>[];
  bool get closed => stop.isCompleted;
  @override
  Stream<String> get output => events.stream;
  @override
  Future<void> get done => stop.future;
  @override
  void input(String data) => keys.add(data);
  @override
  void resize(int columns, int rows, int pw, int ph) =>
      sizes.add((columns, rows));
  @override
  void close() {
    if (!closed) {
      stop.complete();
      unawaited(events.close());
    }
  }

  @override
  void interrupt() => input('\x03');
  @override
  void send(String line) => input('$line\r');
  int reads = 0;
  @override
  Future<String> read(String path) async =>
      'sample ${++reads} token=private-test-value';
  @override
  Future<ServerDirectory> list(String path) async =>
      const ServerDirectory('/', []);
}

class _Transport extends ServerTransport {
  final sessions = <_Pty>[];
  final targets = <String>[];
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    if (!await verify('mock-${host.id}')) throw const TransportFailure('指纹不符');
    targets.add(host.name);
    final ch = _Pty();
    sessions.add(ch);
    return ch;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final renderSplit = Platform.environment['RELEASEDECK_CAPTURE_SPLIT'] == '1';
  if (renderSplit) setUpAll(() => loadFonts(terminal: true));
  test('VT 备用屏幕、颜色与按键送达当前会话，断开后不再发送', () {
    final wire = _Pty();
    final live = LiveTerminal(wire, () => fail('terminal error'));
    live.receive('normal\r\n\x1b[?1049h\x1b[32mgreen\x1b[0m');
    expect(live.terminal.buffer.getText(), contains('green'));
    live.receive('\x1b[?1049l');
    expect(live.terminal.buffer.getText(), contains('normal'));
    expect(live.terminal.buffer.getText(), isNot(contains('green')));
    live.terminal.textInput('h');
    expect(wire.keys, isEmpty);
    live.enableInput(true);
    // 没有前台确认控件时，多字提交不会退化成直接输入。
    live.terminal.textInput('你好');
    expect(wire.keys, isEmpty);
    live.terminal.textInput('你');
    live.terminal.keyInput(TerminalKey.keyC, ctrl: true);
    live.terminal.textInput('unsafe\nnext');
    expect(wire.keys, ['你', '\x03']);
    live.close();
    live.terminal.textInput('x');
    expect(wire.keys, hasLength(2));
    expect(safeTerminalText('echo 1\r'), isFalse);
    expect(safeTerminalText('\x1b[200~paste'), isFalse);
    expect(safeTerminalText('ls -l'), isTrue);
  });
  Finder id(String name) => find.byKey(ValueKey(name));
  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  Future<void> connect(WidgetTester t) async {
    await t.tap(id('server.connect'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    await t.enterText(find.byType(TextField).last, 'not-persisted');
    await t.tap(find.text('连接'));
    await t.pumpAndSettle();
    expect(find.byType(TerminalView), findsOneWidget);
  }

  for (final size in [const Size(390, 844), const Size(1280, 720)]) {
    testWidgets('$size 双会话独立缓冲、键盘与关闭确认，最大化后同步 PTY 尺寸', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = DeckStore(prefs);
      await store.savePreferences(const Preferences(terminalFontSize: 18));
      final repo = ServerRepository(prefs);
      await repo.save([first, second]);
      for (final host in [first, second]) {
        await repo.trust(host.service.pinKey, 'mock-${host.id}');
      }
      final transport = _Transport();
      await t.pumpWidget(MaterialApp(
          home: Builder(
              builder: (context) => Scaffold(
                  body: TextButton(
                      onPressed: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => ServerWorkspace(
                                  store: store, transport: transport))),
                      child: const Text('打开'))))));
      await tap(t, find.text('打开'));
      await connect(t);
      final a = transport.sessions.single;
      expect(a.sizes, isNotEmpty);
      a.events.add('host A');
      await t.pumpAndSettle();
      TerminalView active() =>
          t.widget<TerminalView>(find.byType(TerminalView));
      expect(active().terminal.buffer.getText(), contains('host A'));
      expect(active().textStyle.fontSize, 18);
      await tap(t, id('tty.expand'));
      expect(a.sizes.length, greaterThan(1));
      await tap(t, id('sessions.add'));
      expect(a.closed, isFalse);
      expect(find.byType(TerminalView), findsNothing);
      expect(transport.sessions, hasLength(1));
      await tap(t, id('server.host'));
      await tap(t, find.textContaining('web.example.test').last);
      await connect(t);
      final b = transport.sessions.last;
      expect(transport.targets, [first.name, second.name]);
      a.events.add(' background');
      b.events.add('host B');
      await t.pumpAndSettle();
      expect(active().terminal.buffer.getText(), contains('host B'));
      expect(active().terminal.buffer.getText(), isNot(contains('host A')));
      await tap(t, id('tty.key.Ctrl+C'));
      expect(b.keys, ['\x03']);
      expect(a.keys, isEmpty);
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
      expect(active().terminal.buffer.getText(), contains('background'));
      await tap(t, id('tty.key.Tab'));
      expect(a.keys, ['\t']);
      expect(b.keys, hasLength(1));
      await tap(t, id('sessions.close.2'));
      await tap(t, find.text('取消'));
      expect(b.closed, isFalse);
      await tap(t, id('sessions.close.2'));
      await tap(t, find.text('断开并关闭'));
      expect(b.closed, isTrue);
      expect(a.closed, isFalse);
      await tap(t, id('tty.expand'));
      await tap(t, find.text('日志'));
      await t.ensureVisible(id('server.log-path'));
      await t.enterText(id('server.log-path'), '/logs/api.log');
      await tap(t, find.text('读取日志'));
      expect(a.reads, 1);
      await tap(t, id('server.follow'));
      await t.pump(const Duration(seconds: 5));
      await t.pumpAndSettle();
      expect(a.reads, 2);
      await t.ensureVisible(id('server.log-output'));
      await t.pumpAndSettle();
      expect(find.textContaining('sample 2', findRichText: true), findsWidgets);
      expect(find.textContaining('private-test-value', findRichText: true),
          findsNothing);
      await tap(t, id('sessions.add'));
      await t.pump(const Duration(seconds: 6));
      expect(a.reads, 2);
      await t.pageBack();
      await t.pumpAndSettle();
      await tap(t, find.text('全部断开'));
      expect(a.closed, isTrue);
      expect(find.text('打开'), findsOneWidget);
      expect(jsonEncode(prefs.getKeys().map((k) => prefs.get(k)).toList()),
          isNot(contains('not-persisted')));
      expect(t.takeException(), isNull);
    });
  }

  const blue = ServerHost(
      id: '11111111111111111111111111111111',
      name: '订单平台 · API 蓝组',
      host: 'api-blue.example.test',
      user: 'ops');
  const green = ServerHost(
      id: '22222222222222222222222222222222',
      name: '订单平台 · API 绿组',
      host: 'api-green.example.test',
      user: 'ops');
  Future<(_Transport, SharedPreferences)> pair(WidgetTester t,
      {bool dark = false, GlobalKey? screen}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = DeckStore(prefs);
    await store.savePreferences(const Preferences(terminalFontSize: 14));
    final repo = ServerRepository(prefs);
    await repo.save([blue, green]);
    for (final host in [blue, green]) {
      await repo.trust(host.service.pinKey, 'mock-${host.id}');
    }
    final transport = _Transport();
    addTearDown(() {
      for (final wire in transport.sessions) {
        wire.close();
      }
    });
    // Use this version's real app theme, not a separate screenshot-only shell.
    await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
    await t.pumpAndSettle();
    final app = t.widget<MaterialApp>(find.byType(MaterialApp));
    final page = MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: (dark ? app.darkTheme : app.theme)
            ?.copyWith(platform: TargetPlatform.windows),
        home: Builder(
            builder: (context) => Scaffold(
                body: TextButton(
                    onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => ServerWorkspace(
                                store: store, transport: transport))),
                    child: const Text('打开对照工作区')))));
    await t.pumpWidget(
        screen == null ? page : RepaintBoundary(key: screen, child: page));
    await tap(t, find.text('打开对照工作区'));
    await connect(t);
    await tap(t, id('sessions.add'));
    await tap(t, id('server.host'));
    await tap(t, find.textContaining(green.host).last);
    await connect(t);
    expect(transport.targets, [blue.name, green.name]);
    String output(bool isBlue) {
      final name = isBlue ? 'blue' : 'green';
      final build = isBlue ? '1.8.4' : '1.8.5';
      final timing = isBlue ? [12, 15, 18, 14, 12] : [9, 12, 16, 13, 10];
      return '\x1b[36mops@api-$name\x1b[0m:~\$ orders-status\r\n'
          '${name.toUpperCase()} READY    orders-api    v$build\r\n\r\n'
          '  environment   production\r\n'
          '  rollout       ${isBlue ? 'stable' : 'canary'}\r\n'
          '  state         \x1b[32mactive (running)\x1b[0m\r\n'
          '  health        GET /ready   200 OK\r\n'
          '  process       ${isBlue ? 2418 : 2541}   :8080\r\n\r\n'
          '\x1b[36mops@api-$name\x1b[0m:~\$ orders-trace\r\n'
          'TIME      METHOD  ROUTE              CODE   TIME\r\n'
          '${List.generate(timing.length, (i) => "10:24:1$i  GET     /orders/${87111 + i}      \x1b[32m200\x1b[0m    ${timing[i]}ms\r\n").join()}'
          '\r\n\x1b[36mops@api-$name\x1b[0m:~\$ ';
    }

    transport.sessions[0].events.add(output(true));
    transport.sessions[1].events.add(output(false));
    await t.pumpAndSettle();
    return (transport, prefs);
  }

  Finder terminal(String marker) => find.byWidgetPredicate((widget) =>
      widget is TerminalView &&
      widget.terminal.buffer.getText().contains(marker));
  TerminalView view(WidgetTester t, String marker) =>
      t.widget<TerminalView>(terminal(marker));
  Future<void> controlKey(WidgetTester t, LogicalKeyboardKey key,
      {bool shift = false}) async {
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    if (shift) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(key);
    if (shift) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
  }

  for (final dark in [false, true]) {
    final size = dark ? const Size(1440, 900) : const Size(1280, 720);
    testWidgets('平铺终端 ${dark ? 'dark' : 'light'} 双缓冲与单一输入、接管、键盘和收回', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      final screen = GlobalKey();
      final (transport, prefs) = await pair(t, dark: dark, screen: screen);
      final a = transport.sessions[0], b = transport.sessions[1];
      await tap(t, id('sessions.split'));
      expect(find.byType(TerminalView), findsNWidgets(2));
      expect(terminal('BLUE READY').hitTestable(), findsNothing);
      expect(terminal('GREEN READY').hitTestable(), findsOneWidget);
      expect(find.text('当前输入'), findsOneWidget);
      expect(find.text('切换输入'), findsOneWidget);
      expect(view(t, 'BLUE READY').readOnly, isTrue);
      expect(view(t, 'GREEN READY').readOnly, isFalse);
      final left = t.getRect(terminal('BLUE READY'));
      final right = t.getRect(terminal('GREEN READY'));
      expect(left.right <= right.left || right.right <= left.left, isTrue);
      expect(left.width, greaterThan(350));
      expect(right.bottom, lessThanOrEqualTo(size.height));
      if (renderSplit) {
        await capture(t, screen, dark ? 'terminals-dark' : 'terminals-light');
      }
      // Merely clicking the spectator cannot silently transfer keyboard input.
      await t.tap(terminal('BLUE READY'), warnIfMissed: false);
      await t.pumpAndSettle();
      view(t, 'BLUE READY').terminal.textInput('x');
      view(t, 'BLUE READY').terminal.keyInput(TerminalKey.keyC, ctrl: true);
      view(t, 'GREEN READY').terminal.textInput('b');
      expect(a.keys, isEmpty);
      expect(b.keys, ['b']);
      await tap(t, id('sessions.activate.1'));
      expect(view(t, 'BLUE READY').readOnly, isFalse);
      expect(view(t, 'GREEN READY').readOnly, isTrue);
      view(t, 'BLUE READY').terminal.textInput('a');
      view(t, 'GREEN READY').terminal.textInput('y');
      expect(a.keys, ['a']);
      expect(b.keys, ['b']);
      await t.tap(terminal('BLUE READY'));
      await controlKey(t, LogicalKeyboardKey.tab);
      expect(view(t, 'BLUE READY').readOnly, isTrue);
      expect(view(t, 'GREEN READY').readOnly, isFalse);
      view(t, 'GREEN READY').terminal.keyInput(TerminalKey.keyC, ctrl: true);
      expect(a.keys, ['a']);
      expect(b.keys, ['b', '\x03']);
      a.events.add('\r\nblue background observation\r\n');
      b.events.add('\r\ngreen foreground observation\r\n');
      await t.pumpAndSettle();
      expect(view(t, 'BLUE READY').terminal.buffer.getText(),
          contains('blue background observation'));
      expect(view(t, 'BLUE READY').terminal.buffer.getText(),
          isNot(contains('GREEN READY')));
      expect(view(t, 'GREEN READY').terminal.buffer.getText(),
          isNot(contains('BLUE READY')));
      // Large text and a narrow window keep sessions alive and never resume
      // split mode implicitly when the window becomes wide again.
      t.platformDispatcher.textScaleFactorTestValue = 2;
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      t.view.physicalSize = const Size(900, 900);
      await t.pumpAndSettle();
      expect(find.byType(TerminalView), findsOneWidget);
      expect(view(t, 'GREEN READY').readOnly, isFalse);
      expect(a.closed, isFalse);
      expect(b.closed, isFalse);
      t.platformDispatcher.clearTextScaleFactorTestValue();
      t.view.physicalSize = size;
      await t.pumpAndSettle();
      expect(find.byType(TerminalView), findsOneWidget);
      await tap(t, id('sessions.split'));
      expect(find.byType(TerminalView), findsNWidgets(2));
      await tap(t, id('sessions.split'));
      expect(find.byType(TerminalView), findsOneWidget);
      expect(a.closed, isFalse);
      expect(b.closed, isFalse);
      await tap(t, id('sessions.split'));
      await tap(t, id('sessions.add'));
      expect(find.byType(TerminalView), findsNothing);
      expect(a.closed, isFalse);
      expect(b.closed, isFalse);
      await tap(t, id('sessions.select.2'));
      expect(find.byType(TerminalView), findsOneWidget);
      await tap(t, id('sessions.split'));
      expect(find.byType(TerminalView), findsNWidgets(2));
      await tap(t, id('sessions.close.1'));
      await tap(t, find.text('断开并关闭'));
      expect(a.closed, isTrue);
      expect(b.closed, isFalse);
      expect(find.byType(TerminalView), findsOneWidget);
      expect(view(t, 'GREEN READY').readOnly, isFalse);
      await t.tap(terminal('GREEN READY'));
      await controlKey(t, LogicalKeyboardKey.keyW, shift: true);
      await tap(t, find.text('取消'));
      expect(b.closed, isFalse);
      await t.tap(terminal('GREEN READY'));
      await controlKey(t, LogicalKeyboardKey.keyW, shift: true);
      await tap(t, find.text('断开并关闭'));
      expect(b.closed, isTrue);
      expect(find.byType(TerminalView), findsNothing);
      expect(jsonEncode(prefs.getKeys().map((k) => prefs.get(k)).toList()),
          isNot(contains('not-persisted')));
      expect(jsonEncode(prefs.getKeys().map((k) => prefs.get(k)).toList()),
          isNot(contains('background observation')));
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('平铺中旁观连接断开即回单页，保留另一连接和输入边界', (t) async {
    t.view.physicalSize = const Size(1280, 720);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final (transport, _) = await pair(t);
    final a = transport.sessions[0], b = transport.sessions[1];
    await tap(t, id('sessions.split'));
    expect(find.byType(TerminalView), findsNWidgets(2));
    a.close();
    await t.pumpAndSettle();
    expect(find.byType(TerminalView), findsOneWidget);
    expect(view(t, 'GREEN READY').readOnly, isFalse);
    expect(b.closed, isFalse);
    expect(id('sessions.split'), findsNothing);
    view(t, 'GREEN READY').terminal.textInput('z');
    expect(b.keys, ['z']);
    expect(a.keys, isEmpty);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  test('旁观端不回复状态查询，激活后只同步最后的视口尺寸', () {
    final wire = _Pty();
    var allowed = true;
    final live =
        LiveTerminal(wire, () => fail('终端异常'), canWrite: () => allowed);
    addTearDown(live.close);
    live.enableInput(true);
    live.receive('\x1b[5n');
    expect(wire.keys, ['\x1b[0n']);
    live.enableInput(false);
    live.receive('background\x1b[5n');
    live.terminal.resize(77, 20);
    live.terminal.resize(92, 32);
    expect(wire.sizes, isEmpty);
    expect(live.terminal.buffer.getText(), contains('background'));
    allowed = false;
    live.enableInput(true);
    live.terminal.textInput('z');
    live.receive('\x1b[5n');
    expect(wire.sizes, isEmpty);
    expect(wire.keys, ['\x1b[0n']);
    allowed = true;
    live.enableInput(true);
    live.enableInput(true);
    expect(wire.sizes, [(92, 32)]);
    live.terminal.textInput('s');
    expect(wire.keys, ['\x1b[0n', 's']);
  });

  void desktop(WidgetTester t) {
    t.view.physicalSize = const Size(1280, 720);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
  }

  testWidgets('平铺接管立即冻结旧键盘，挂起期间不接受输入或迟到的粘贴确认', (t) async {
    desktop(t);
    final (transport, _) = await pair(t);
    await tap(t, id('sessions.split'));
    final a = transport.sessions.first, b = transport.sessions.last;
    final left = view(t, 'BLUE READY').terminal;
    final right = view(t, 'GREEN READY').terminal;
    final before = a.sizes.length;
    a.events.add('\x1b[5n');
    await t.pump();
    expect(a.keys, isEmpty);
    await t.tap(id('sessions.activate.1'));
    right.textInput('x');
    expect(b.keys, isEmpty);
    await t.pumpAndSettle();
    expect(a.sizes.length, greaterThan(before));
    left.paste('confirm');
    await t.pumpAndSettle();
    expect(find.text('粘贴至当前终端'), findsOneWidget);
    left.textInput('x');
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    left.textInput('y');
    await t.pumpAndSettle();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    await tap(t, find.text('粘贴'));
    expect(a.keys, isEmpty);
    left.textInput('q');
    expect(a.keys, ['q']);
    left.paste('ready');
    await t.pumpAndSettle();
    await tap(t, find.text('粘贴'));
    expect(a.keys, ['q', 'ready']);
    expect(b.keys, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  for (final revoke in [true, false]) {
    testWidgets('平铺冻结失效会话，不将输入自动交给另一个终端 · 撤权=$revoke', (t) async {
      desktop(t);
      final (transport, prefs) = await pair(t);
      final repo = ServerRepository(prefs);
      final a = transport.sessions.first, b = transport.sessions.last;
      await tap(t, id('sessions.split'));
      final left = view(t, 'BLUE READY').terminal,
          right = view(t, 'GREEN READY').terminal;
      if (revoke) {
        await repo.forget(green.service.pinKey);
        await repo.trust(green.service.pinKey, 'mock-${green.id}');
      } else {
        await repo.save([blue]);
      }
      left.textInput('a');
      right.textInput('b');
      await t.pumpAndSettle();
      expect(a.keys, isEmpty);
      expect(b.keys, isEmpty);
      expect(a.closed, isFalse);
      expect(b.closed, isTrue);
      expect(id('sessions.split'), findsNothing);
      expect(find.byType(TerminalView), findsNothing);
      await tap(t, id('sessions.select.1'));
      left.textInput('c');
      right.textInput('d');
      expect(a.keys, ['c']);
      expect(b.keys, isEmpty);
      expect(transport.sessions, hasLength(2));
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('三个在线终端需明确选择，取消或对端断开不能默认接入另一台', (t) async {
    desktop(t);
    final (transport, _) = await pair(t);
    await tap(t, id('sessions.add'));
    await connect(t);
    final c = transport.sessions.last;
    c.events.add('THIRD READY');
    await t.pumpAndSettle();
    await tap(t, id('sessions.split'));
    expect(find.text('选择对照终端'), findsOneWidget);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(find.byType(TerminalView), findsOneWidget);
    await tap(t, id('sessions.split'));
    await tap(t, id('sessions.compare.2'));
    expect(terminal('GREEN READY'), findsOneWidget);
    expect(terminal('THIRD READY'), findsOneWidget);
    expect(terminal('BLUE READY'), findsNothing);
    await tap(t, id('sessions.split'));
    await tap(t, id('sessions.split'));
    transport.sessions[1].close();
    await t.pumpAndSettle();
    await tap(t, id('sessions.compare.2'));
    expect(find.byType(TerminalView), findsOneWidget);
    expect(terminal('THIRD READY'), findsOneWidget);
    expect(c.closed, isFalse);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('接管前再次核对本机指纹，单侧记录变化不能接收按键', (t) async {
    desktop(t);
    final (transport, prefs) = await pair(t);
    final a = transport.sessions.first, b = transport.sessions.last;
    await tap(t, id('sessions.split'));
    final left = view(t, 'BLUE READY').terminal;
    await prefs.setString(
        ServerRepository.pinKey,
        jsonEncode(
            {...ServerRepository(prefs).pins, blue.service.pinKey: 'changed'}));
    await tap(t, id('sessions.activate.1'));
    left.textInput('k');
    expect(a.keys, isEmpty);
    expect(b.keys, isEmpty);
    expect(a.closed, isTrue);
    expect(b.closed, isFalse);
    expect(find.byType(TerminalView), findsNothing);
    expect(id('sessions.split'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  Future<(_Transport, SharedPreferences)> gridSessions(WidgetTester t,
      {int count = 5, bool dark = false, GlobalKey? screen}) async {
    desktop(t);
    t.view.physicalSize = const Size(1440, 900);
    final (transport, prefs) = await pair(t, dark: dark, screen: screen);
    for (var i = 3; i <= count; i++) {
      await tap(t, id('sessions.add'));
      await connect(t);
    }
    // Several tabs intentionally share a host. Selection and keyboard routing
    // must use the tab identity, not its caption or endpoint.
    for (var i = 0; i < count; i++) {
      transport.sessions[i].events.add('\r\nPANEL ${i + 1}\r\n');
    }
    await t.pumpAndSettle();
    return (transport, prefs);
  }

  void checkGrid(WidgetTester t, List<int> visible, int active) {
    expect(find.byType(TerminalView), findsNWidgets(visible.length));
    for (final n in visible) {
      expect(view(t, 'PANEL $n').readOnly, n != active);
      expect(terminal('PANEL $n').hitTestable(),
          n == active ? findsOneWidget : findsNothing);
    }
  }

  testWidgets('三端平铺按标签顺序双向循环，跳过未选终端，缩窗后不自行恢复', (t) async {
    final (transport, _) = await gridSessions(t);
    await tap(t, id('sessions.grid'));
    expect(id('sessions.pick.5'), findsNothing);
    await tap(t, id('sessions.pick.3'));
    await tap(t, id('sessions.pick.1'));
    await tap(t, id('sessions.applyGrid'));
    const selected = [1, 3, 5];
    checkGrid(t, selected, 5);
    expect(terminal('PANEL 2'), findsNothing);
    expect(terminal('PANEL 4'), findsNothing);
    var current = 5;
    for (final (next, reverse) in [
      (1, false),
      (3, false),
      (1, true),
      (5, true)
    ]) {
      await t.tap(terminal('PANEL $current'));
      await controlKey(t, LogicalKeyboardKey.tab, shift: reverse);
      checkGrid(t, selected, next);
      current = next;
    }
    final observer = view(t, 'PANEL 3').terminal;
    t.view.physicalSize = const Size(900, 900);
    await t.pumpAndSettle();
    expect(find.byType(TerminalView), findsOneWidget);
    expect(view(t, 'PANEL 5').readOnly, isFalse);
    t.view.physicalSize = const Size(1440, 900);
    await t.pumpAndSettle();
    expect(find.byType(TerminalView), findsOneWidget);
    observer.textInput('x');
    for (final wire in transport.sessions) {
      expect(wire.keys, isEmpty);
      expect(wire.closed, isFalse);
    }
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('四端平铺最多三名旁观者，接管即冻结旧键盘，收起只保留当前输入', (t) async {
    final (transport, _) = await gridSessions(t);
    final wires = transport.sessions;
    await tap(t, id('sessions.grid'));
    for (final n in [4, 1, 2]) {
      await tap(t, id('sessions.pick.$n'));
    }
    // Choosing three peers disables the remaining one.
    await t.tap(id('sessions.pick.3'), warnIfMissed: false);
    await t.pumpAndSettle();
    await tap(t, id('sessions.applyGrid'));
    const selected = [1, 2, 4, 5];
    checkGrid(t, selected, 5);
    expect(terminal('PANEL 3'), findsNothing);
    final rects = [for (final n in selected) t.getRect(terminal('PANEL $n'))];
    for (var i = 0; i < rects.length; i++) {
      expect(rects[i].width, greaterThan(350));
      for (final other in rects.skip(i + 1)) {
        expect(rects[i].overlaps(other), isFalse);
      }
    }
    final old = view(t, 'PANEL 5').terminal;
    await t.tap(id('sessions.activate.2'));
    old.textInput('x');
    expect(wires[4].keys, isEmpty);
    await t.pumpAndSettle();
    checkGrid(t, selected, 2);
    for (final n in selected) {
      view(t, 'PANEL $n').terminal.textInput('a');
    }
    for (var i = 0; i < wires.length; i++) {
      expect(wires[i].keys, i == 1 ? ['a'] : isEmpty);
    }
    await tap(t, id('sessions.split'));
    expect(find.byType(TerminalView), findsOneWidget);
    expect(view(t, 'PANEL 2').readOnly, isFalse);
    old.textInput('z');
    expect(wires[4].keys, isEmpty);
    expect(wires.every((wire) => !wire.closed), isTrue);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('选择后对端断开不补入未选标签，平铺中旁观断开收回当前页', (t) async {
    final (transport, _) = await gridSessions(t, count: 4);
    final wires = transport.sessions;
    await tap(t, id('sessions.grid'));
    await tap(t, id('sessions.pick.1'));
    await tap(t, id('sessions.pick.2'));
    wires[1].close();
    await t.pumpAndSettle();
    if (id('sessions.applyGrid').evaluate().isNotEmpty) {
      await t.tap(id('sessions.applyGrid'), warnIfMissed: false);
      await t.pumpAndSettle();
      if (id('sessions.applyGrid').evaluate().isNotEmpty) {
        await tap(t, find.text('取消'));
      }
    }
    expect(find.byType(TerminalView), findsOneWidget);
    expect(view(t, 'PANEL 4').readOnly, isFalse);
    await tap(t, id('sessions.grid'));
    expect(id('sessions.pick.2'), findsNothing);
    await tap(t, id('sessions.pick.1'));
    await tap(t, id('sessions.pick.3'));
    await tap(t, id('sessions.applyGrid'));
    checkGrid(t, [1, 3, 4], 4);
    final peer = view(t, 'PANEL 1').terminal;
    wires[2].close();
    await t.pumpAndSettle();
    expect(find.byType(TerminalView), findsOneWidget);
    peer.textInput('s');
    view(t, 'PANEL 4').terminal.textInput('q');
    expect(wires.first.keys, isEmpty);
    expect(wires.first.closed, isFalse);
    expect(wires.last.keys, ['q']);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('四端平铺接管时信任已变，拒绝旧键盘且不自动选中其他终端', (t) async {
    final (transport, prefs) = await gridSessions(t, count: 4);
    await tap(t, id('sessions.grid'));
    for (final n in [1, 2, 3]) {
      await tap(t, id('sessions.pick.$n'));
    }
    await tap(t, id('sessions.applyGrid'));
    checkGrid(t, [1, 2, 3, 4], 4);
    final handles = [
      for (final n in [1, 2, 3, 4]) view(t, 'PANEL $n').terminal
    ];
    await prefs.setString(
        ServerRepository.pinKey,
        jsonEncode({
          ...ServerRepository(prefs).pins,
          green.service.pinKey: 'changed'
        }));
    await tap(t, id('sessions.activate.2'));
    for (final handle in handles) {
      handle.textInput('k');
    }
    await t.pumpAndSettle();
    expect(find.byType(TerminalView), findsNothing);
    final wires = transport.sessions;
    for (var i = 0; i < wires.length; i++) {
      expect(wires[i].keys, isEmpty);
      expect(wires[i].closed, i == 1);
    }
    await tap(t, id('sessions.select.3'));
    handles[2].textInput('v');
    expect(wires[2].keys, ['v']);
    expect(wires, hasLength(4));
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('四端平铺在高像素比下区分同址终端，缩短可用高度时安全收起', (t) async {
    final screen = GlobalKey();
    final (transport, _) =
        await gridSessions(t, count: 4, dark: true, screen: screen);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    t.view.devicePixelRatio = 1.5;
    t.view.physicalSize = const Size(1920, 1080);
    await t.pumpAndSettle();
    final wires = transport.sessions;
    wires[2].events.add('\r\n  queue depth     3\r\n  workers         4\r\n'
        '  last dispatch   10:24:13   \x1b[32mOK\x1b[0m\r\n');
    wires[3].events.add('\r\n  orders-api   GET /ready\r\n'
        '  10:24:11     200    12ms\r\n'
        '  10:24:12     200    13ms\r\n'
        '  10:24:13     200    12ms\r\n');
    await tap(t, id('sessions.grid'));
    expect(t.widget<FilledButton>(id('sessions.applyGrid')).onPressed, isNull);
    for (final n in [1, 2, 3]) {
      await tap(t, id('sessions.pick.$n'));
      if (n == 1) {
        expect(
            t.widget<FilledButton>(id('sessions.applyGrid')).onPressed, isNull);
      }
    }
    if (renderSplit) await capture(t, screen, 'grid-picker');
    await tap(t, id('sessions.applyGrid'));
    checkGrid(t, [1, 2, 3, 4], 4);
    for (final n in [1, 2, 3, 4]) {
      final host = n == 2 ? green : blue;
      expect(find.text('$n  ${host.service.endpoint}'), findsOneWidget);
    }
    if (renderSplit) await capture(t, screen, 'grid-scaled-dark');
    t.platformDispatcher.textScaleFactorTestValue = 1.5;
    t.view.physicalSize = const Size(1500, 1080);
    await t.pumpAndSettle();
    checkGrid(t, [1, 2, 3, 4], 4);
    await tap(t, id('tty.search.open'));
    expect(t.takeException(), isNull);
    t.view.physicalSize = const Size(1920, 840);
    await t.pumpAndSettle();
    expect(id('sessions.grid'), findsNothing);
    expect(find.byType(TerminalView), findsOneWidget);
    expect(view(t, 'PANEL 4').readOnly, isTrue); // 本地查找仍然打开
    expect(
        transport.sessions.every((w) => w.keys.isEmpty && !w.closed), isTrue);
    t.view.physicalSize = const Size(1920, 1080);
    await t.pumpAndSettle();
    expect(id('sessions.grid'), findsOneWidget);
    expect(find.byType(TerminalView), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('选中三端后窗口缩小，旧选择不能套用；展开后可显式重选', (t) async {
    final screen = GlobalKey();
    final (transport, _) = await gridSessions(t, count: 3, screen: screen);
    await tap(t, id('sessions.grid'));
    await tap(t, id('sessions.pick.1'));
    await tap(t, id('sessions.pick.2'));
    t.view.physicalSize = const Size(860, 520);
    await t.pumpAndSettle();
    await tap(t, id('sessions.applyGrid'));
    expect(find.byType(TerminalView), findsOneWidget);
    expect(find.textContaining('会话或窗口已变化'), findsOneWidget);
    t.view.physicalSize = const Size(1280, 720);
    await t.pump(const Duration(seconds: 5));
    await t.pumpAndSettle();
    expect(find.byType(TerminalView), findsOneWidget);
    await tap(t, id('sessions.grid'));
    await tap(t, id('sessions.pick.2'));
    await tap(t, id('sessions.pick.1'));
    await tap(t, id('sessions.applyGrid'));
    checkGrid(t, [1, 2, 3], 3);
    final left = t.getRect(terminal('PANEL 1'));
    final upper = t.getRect(terminal('PANEL 2'));
    final lower = t.getRect(terminal('PANEL 3'));
    expect(left.right, lessThanOrEqualTo(upper.left));
    expect(upper.bottom, lessThanOrEqualTo(lower.top));
    expect(left.height, greaterThanOrEqualTo(upper.height + lower.height));
    expect(transport.sessions.length, 3);
    if (renderSplit) await capture(t, screen, 'grid-three');
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
}
