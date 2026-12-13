import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/interactive_terminal.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_page.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

const host = ServerHost(
    id: '1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d',
    name: '开发',
    host: 'service.test',
    user: 'app');

class _Pty implements ServerSession, TerminalChannel, ServerCapabilities {
  @override
  bool terminalAvailable;
  @override
  final bool sftpAvailable;
  _Pty(this.terminalAvailable, this.sftpAvailable);
  int listings = 0;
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
  Future<ServerDirectory> list(String path) async {
    expect(sftpAvailable, isTrue);
    listings++;
    return const ServerDirectory(
        '/', [ServerFile(name: 'status.log', path: '/status.log')]);
  }
}

class _Transport extends ServerTransport {
  final _Pty session;
  _Transport(this.session);
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(await verify('known'), isTrue);
    return session;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Finder key(String k) => find.byKey(ValueKey(k));
  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  Future<_Pty> open(WidgetTester t, bool shell, bool files,
      {double width = 1280}) async {
    t.view.physicalSize = Size(width, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final repo = ServerRepository(prefs);
    await repo.save([host]);
    await repo.trust(host.service.pinKey, 'known');
    final wire = _Pty(shell, files);
    await t.pumpWidget(MaterialApp(
        home:
            ServerPage(store: DeckStore(prefs), transport: _Transport(wire))));
    await t.pumpAndSettle();
    await t.tap(key('server.connect'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    await t.enterText(find.byType(TextField).last, 'test-only');
    await t.tap(find.text('连接'));
    await t.pumpAndSettle();
    return wire;
  }

  testWidgets('只开放 SFTP 的账号不打开终端，不预读内容，用户选择后读目录', (t) async {
    final s = await open(t, false, true, width: 390);
    expect(find.byType(TerminalView), findsNothing);
    expect(find.text('终端'), findsNothing);
    expect(find.text('仅 SFTP'), findsOneWidget);
    expect(s.listings, 0);
    await tap(t, find.text('文件'));
    expect(s.listings, 1);
    expect(s.keys, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('只有终端时文件、日志和收藏不可访问', (t) async {
    final s = await open(t, true, false);
    expect(find.text('仅终端'), findsOneWidget);
    expect(find.text('文件'), findsNothing);
    expect(find.text('日志'), findsNothing);
    expect(key('server.split'), findsNothing);
    t
        .widget<InteractiveTerminal>(find.byType(InteractiveTerminal))
        .live
        .terminal
        .textInput('h');
    expect(s.keys, ['h']);
    expect(s.listings, 0);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('并排保持同一 PTY、文件输入不发终端、窄窗与终端退出保留 SFTP', (t) async {
    final s = await open(t, true, true);
    final live =
        t.widget<InteractiveTerminal>(find.byType(InteractiveTerminal)).live;
    s.events.add('ready');
    await t.pumpAndSettle();
    await tap(t, key('server.split'));
    expect(key('server.dualPane'), findsOneWidget);
    expect(s.listings, 1);
    expect(find.byType(TerminalView), findsOneWidget);
    expect(live.terminal.buffer.getText(), contains('ready'));
    await tap(t, key('server.path'));
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyF);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(key('server.file-filter')).focusNode!.hasFocus,
        isTrue);
    expect(s.keys, isEmpty);
    await t.enterText(key('server.path'), '/logs');
    await t.pumpAndSettle();
    expect(s.keys, isEmpty);
    await tap(t, key('tty.expand'));
    expect(key('server.dualPane'), findsNothing);
    await tap(t, key('tty.expand'));
    expect(key('server.dualPane'), findsOneWidget);
    t.view.physicalSize = const Size(390, 740);
    await t.pumpAndSettle();
    expect(key('server.dualPane'), findsNothing);
    expect(find.byType(TerminalView), findsNothing);
    live.terminal.textInput('x');
    expect(s.keys, isEmpty);
    t.view.physicalSize = const Size(1280, 800);
    await t.pumpAndSettle();
    expect(key('server.dualPane'), findsOneWidget);
    expect(t.widget<InteractiveTerminal>(find.byType(InteractiveTerminal)).live,
        same(live));
    expect(s.listings, 1);
    s.terminalAvailable = false;
    unawaited(s.events.close());
    await t.pumpAndSettle();
    expect(live.open, isFalse);
    expect(key('server.split'), findsNothing);
    expect(s.closed, isFalse);
    expect(find.text('仅 SFTP'), findsOneWidget);
    expect(find.textContaining('终端已结束，文件通道仍可使用'), findsOneWidget);
    await tap(t, find.text('读取目录'));
    expect(s.listings, 2);
    await t.pumpWidget(const SizedBox());
    expect(s.closed, isTrue);
  });
}
