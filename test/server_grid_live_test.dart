// Four real isolated SSH PTYs. The fixture accepts only inert ASCII signals.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show FixturePicker;

class _Node {
  _Node(this.home, this.host, this.password, this.pin, this.label);
  final Directory home;
  final ServerHost host;
  final String password, pin, label;

  List<Json> get events {
    final file = File('${home.path}/events.jsonl');
    if (!file.existsSync()) return [];
    final text = file.readAsStringSync();
    // Only complete lines: a concurrent fixture write must not cause a flaky
    // JSON parse or hide an incomplete row from a later read.
    final lines = text.split('\n')..removeLast();
    return [for (final line in lines) jsonDecode(line) as Json];
  }

  List<int> get inputs => [
        for (final e in events)
          if (e['kind'] == 'input') e['code'] as int
      ];
  (int, int) get size {
    final rows =
        events.where((e) => e['kind'] == 'pty' || e['kind'] == 'resize');
    final row = rows.last;
    return (row['width'] as int, row['height'] as int);
  }

  bool get connectionClosed =>
      events.any((e) => e['kind'] == 'closed' && e['scope'] == 'connection');

  static Future<_Node> start(String python, int number) async {
    final created = await Directory.systemTemp.createTemp('rd-grid-live-');
    final home = Directory(await created.resolveSymbolicLinks());
    addTearDown(() => home.delete(recursive: true));
    final label = 'node$number';
    final process = await Process.start(
        python, ['-I', 'test/server_grid_fixture.py', home.path, label]);
    // Fixture failures never print startup JSON or raw diagnostic output.
    final drained = process.stderr.drain<void>();
    addTearDown(() async {
      await process.stdin.close();
      final code = await process.exitCode.timeout(const Duration(seconds: 8),
          onTimeout: () {
        process.kill();
        return -1;
      });
      await drained;
      expect(code == 0, isTrue, reason: '隔离PTY夹具退出异常；原始诊断已抑制。');
    });
    final Json config;
    try {
      config = jsonDecode(await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 10))) as Json;
    } catch (_) {
      fail('隔离PTY夹具未初始化；启动内容已抑制。');
    }
    return _Node(
        home,
        ServerHost(
            id: '$number' * 32,
            name: '订单接口 · 隔离节点 $number',
            host: '127.0.0.1',
            port: config['port'],
            user: 'test'),
        config['password'],
        config['fingerprint'],
        label);
  }
}

class _Transport extends ServerTransport {
  final sessions = <ServerSession>[];
  final verifications = <String, int>{};

  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(host.host, '127.0.0.1');
    final session = await super.open(host, auth, (pin) async {
      verifications.update(host.id, (n) => n + 1, ifAbsent: () => 1);
      return verify(pin);
    }, cancellation: cancellation);
    expect(serverHasTerminal(session), isTrue);
    expect(serverHasSftp(session), isFalse);
    sessions.add(session);
    return session;
  }
}

Finder _id(String key) => find.byKey(ValueKey(key));
Finder _terminal(String label) => find.byWidgetPredicate((w) =>
    w is TerminalView &&
    w.terminal.buffer.getText().contains('GRID $label READY'));
TerminalView _view(WidgetTester t, String label) =>
    t.widget<TerminalView>(_terminal(label));

Future<void> _until(WidgetTester t, String stage, bool Function() ready) async {
  final clock = Stopwatch()..start();
  while (!ready()) {
    if (clock.elapsed > const Duration(seconds: 30)) {
      fail('四终端真实回环等待$stage超时；未输出连接或认证材料。');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 24));
    expect(t.takeException() == null, isTrue, reason: '终端界面发生异常；原始内容已抑制。');
  }
}

Future<void> _tap(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder);
  await t.pump();
  await t.tap(finder);
  await t.pump(const Duration(milliseconds: 100));
}

void _noSecrets(WidgetTester t, List<_Node> nodes) {
  final visible = [
    for (final w in t.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
    for (final w in t.widgetList<SelectableText>(find.byType(SelectableText)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
    for (final w in t.widgetList<TerminalView>(find.byType(TerminalView)))
      w.terminal.buffer.getText(),
  ].join('\n');
  expect(
      nodes.any((n) =>
          visible.contains(n.password) ||
          visible.contains(n.pin) ||
          visible.contains(n.home.path)),
      isFalse,
      reason: '四会话画面不得包含认证材料、指纹或本机临时目录。');
}

void _singleInput(WidgetTester t, String active, int count) {
  final views = t.widgetList<TerminalView>(find.byType(TerminalView)).toList();
  expect(views, hasLength(count));
  expect(views.where((v) => !v.readOnly), hasLength(1));
  expect(_view(t, active).readOnly, isFalse);
  for (final view in views) {
    final own = view.terminal.buffer.getText();
    final label = RegExp(r'GRID (node[1-4]) READY').firstMatch(own)!.group(1)!;
    expect(view.readOnly, label != active);
    expect(_terminal(label).hitTestable(),
        label == active ? findsOneWidget : findsNothing);
  }
}

void _connections(List<_Node> nodes, _Transport transport) {
  expect(transport.sessions, hasLength(4));
  for (final node in nodes) {
    expect(transport.verifications[node.host.id], 1);
    expect(node.events.where((e) => e['kind'] == 'connect'), hasLength(1));
    expect(
        node.events.where((e) => e['kind'] == 'auth' && e['accepted'] == true),
        hasLength(1));
    expect(node.events.where((e) => e['kind'] == 'pty'), hasLength(1));
  }
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final render = Platform.environment['RELEASEDECK_CAPTURE_GRID_LIVE'] == '1';
  final tabs = Platform.environment['RELEASEDECK_CAPTURE_TABS'] == '1';
  if (render || tabs) setUpAll(() => loadFonts(terminal: true));

  testWidgets('工作台真实回环 · SSH 保活、手动重连、后台加密传输与回执互不干扰', (t) async {
    t.view.physicalSize = const Size(1280, 720);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final node = (await t.runAsync(() => _Node.start(python!, 1)))!;
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = DeckStore(prefs);
    final repository = ServerRepository(prefs);
    await repository.save([node.host]);
    await repository.trust(node.host.service.pinKey, node.pin);
    final root = node.home;
    final inbox = Directory('${root.path}/inbox')..createSync();
    final source = File('${root.path}/app-build.bin')
      ..writeAsBytesSync(List<int>.generate(512 * 1024, (i) => i % 251));
    final digest = sha256.convert(source.readAsBytesSync()).toString();
    final initial = FilePicker.platform;
    FilePicker.platform = FixturePicker()..files.add(source);
    addTearDown(() => FilePicker.platform = initial);
    final receiver = DirectTransfer();
    addTearDown(receiver.cancel);
    List<TransferOffer>? offered;
    late Completer<Directory?> approve;
    final code = (await t.runAsync(() async {
      approve = Completer<Directory?>();
      return receiver.listenBatch(InternetAddress.loopbackIPv4,
          accept: (items) {
        offered = items;
        return approve.future;
      });
    }))!;
    final screen = GlobalKey();
    await t.pumpWidget(RepaintBoundary(
        key: screen, child: ReleaseDeck(store: store, initial: store.load())));
    await t.pumpAndSettle();
    await _tap(t, _id('work.remote'));
    await t.pumpAndSettle();
    await _tap(t, _id('server.connect'));
    await t.pump(const Duration(milliseconds: 350));
    await _tap(t, _id('auth.remember'));
    await t.enterText(find.byKey(const ValueKey(false)), node.password);
    await _tap(t, find.text('连接'));
    bool ready() => _terminal(node.label).evaluate().isNotEmpty;
    await _until(t, '首次登录', ready);
    await t.pumpAndSettle();
    final terminal = _view(t, node.label).terminal;
    terminal.textInput('A');
    await _until(
        t, '输入回显', () => terminal.buffer.getText().contains('INPUT A'));
    await _tap(t, _id('work.direct'));
    await t.pumpAndSettle();
    terminal.textInput('X');
    await _tap(t, _id('direct.pick'));
    await _until(t, '文件入队',
        () => find.textContaining('app-build.bin').evaluate().isNotEmpty);
    await t.pumpAndSettle();
    if (tabs) {
      _noSecrets(t, [node]);
      await capture(t, screen, 'tabs-direct-1280');
    }
    await t.enterText(_id('direct.code'), code);
    await _tap(t, _id('direct.send'));
    await _until(t, '接收端等待确认', () => offered != null);
    expect(inbox.listSync(), isEmpty);
    expect(offered!.single.sha256, digest);
    await _tap(t, _id('work.remote'));
    await t.pumpAndSettle();
    expect(_view(t, node.label).terminal, same(terminal));
    expect(node.inputs, [65]);
    expect(node.events.where((e) => e['kind'] == 'auth'), hasLength(1));
    expect(find.text('进行中'), findsOneWidget);
    if (tabs) {
      _noSecrets(t, [node]);
      await capture(t, screen, 'tabs-remote-1280');
    }
    terminal.textInput('B');
    await _until(t, '恢复交互', () => node.inputs.length == 2);
    expect(node.inputs, [65, 66]);
    approve.complete(inbox);
    await _until(t, '后台落盘与回执', () => find.text('已发送').evaluate().isNotEmpty);
    final received = (await t.runAsync(() => receiver.received))!;
    expect(sha256.convert(received.readAsBytesSync()).toString(), digest);
    expect(_view(t, node.label).terminal, same(terminal));
    terminal.textInput('Q');
    await _until(
        t, 'PTY 已退出', () => _id('server.disconnected').evaluate().isNotEmpty);
    await t.pumpAndSettle();
    await _tap(t, _id('server.connect'));
    await _until(t, '使用原标签限时密码重新握手', ready);
    expect(find.byType(AlertDialog), findsNothing);
    expect(
        node.events.where((e) => e['kind'] == 'auth' && e['accepted'] == true),
        hasLength(2));
    expect(node.inputs, [65, 66, 81]);
    expect(_view(t, node.label).terminal.buffer.getText(),
        isNot(contains('INPUT A')));
    await _tap(t, _id('work.direct'));
    await t.pumpAndSettle();
    expect(find.textContaining('已发送  app-build.bin'), findsOneWidget);
    final persisted = prefs.getKeys().map((k) => prefs.get(k)).join();
    expect([node.password, code, root.path].any(persisted.contains), isFalse);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
  }, skip: python == null, timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('四终端真实回环 · 首次信任、单一输入、PTY缩放和断线后不接管', (t) async {
    t.view.physicalSize = const Size(1440, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final nodes = (await t.runAsync(() async =>
        [for (var i = 1; i <= 4; i++) await _Node.start(python!, i)]))!;
    expect(nodes.map((n) => n.home.path).toSet(), hasLength(4));
    expect(nodes.map((n) => n.host.port).toSet(), hasLength(4));
    expect(nodes.map((n) => n.pin).toSet().length == 4, isTrue);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = DeckStore(prefs);
    await store.savePreferences(const Preferences(
        theme: ThemeMode.light, autoCheck: false, terminalFontSize: 14));
    final repository = ServerRepository(prefs);
    await repository.save([for (final n in nodes) n.host]);
    expect(repository.pins, isEmpty);
    expect(store.load().projects, isEmpty);
    final transport = _Transport();
    addTearDown(() {
      for (final session in transport.sessions) {
        session.close();
      }
    });
    await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
    await t.pumpAndSettle();
    final theme = t
        .widget<MaterialApp>(find.byType(MaterialApp))
        .theme
        ?.copyWith(platform: TargetPlatform.windows);
    final screen = GlobalKey();
    await t.pumpWidget(RepaintBoundary(
        key: screen,
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: theme,
            home: ServerWorkspace(store: store, transport: transport))));
    await t.pumpAndSettle();
    for (final (i, node) in nodes.indexed) {
      if (i != 0) {
        await _tap(t, _id('sessions.add'));
        await t.pumpAndSettle();
        await _tap(t, _id('server.host'));
        await t.pumpAndSettle();
        await _tap(t, find.textContaining(node.host.name).last);
        await t.pumpAndSettle();
      }
      await _tap(t, _id('server.connect'));
      await t.pump(const Duration(milliseconds: 350));
      await t.enterText(find.byType(TextField).last, node.password);
      await _tap(t, find.text('连接'));
      await _until(
          t, '首次指纹确认', () => find.text('核对主机指纹').evaluate().isNotEmpty);
      final pin = find.descendant(
          of: find.byType(AlertDialog), matching: find.byType(SelectableText));
      expect(t.widget<SelectableText>(pin).data == node.pin, isTrue,
          reason: '必须逐一核对当前夹具实际首次指纹，值不写入日志。');
      expect(node.events.where((e) => e['kind'] == 'auth'), isEmpty);
      await _tap(t, find.text('已核对，信任'));
      await _until(
          t,
          '已认证的独立PTY及窗口尺寸',
          () =>
              _terminal(node.label).evaluate().isNotEmpty &&
              node.events.any((e) => e['kind'] == 'resize'));
      await t.pumpAndSettle();
      expect(transport.sessions, hasLength(i + 1));
      expect(node.inputs, isEmpty);
    }
    _connections(nodes, transport);
    final fullSizes = [for (final n in nodes) n.size];
    await _tap(t, _id('sessions.grid'));
    await _until(t, '四格选择', () => _id('sessions.pick.1').evaluate().isNotEmpty);
    for (final i in [1, 2, 3]) {
      await _tap(t, _id('sessions.pick.$i'));
    }
    await _tap(t, _id('sessions.applyGrid'));
    await _until(
        t, '四棵终端同时可见', () => find.byType(TerminalView).evaluate().length == 4);
    await t.pumpAndSettle();
    _singleInput(t, 'node4', 4);
    final terminals = [for (final n in nodes) _view(t, n.label).terminal];
    final rects = [for (final n in nodes) t.getRect(_terminal(n.label))];
    for (var i = 0; i < rects.length; i++) {
      expect(rects[i].width, greaterThan(250));
      expect(rects[i].height, greaterThan(100));
      expect(rects[i].left, greaterThanOrEqualTo(0));
      expect(rects[i].top, greaterThanOrEqualTo(0));
      expect(rects[i].right, lessThanOrEqualTo(1440));
      expect(rects[i].bottom, lessThanOrEqualTo(900));
      for (var j = i + 1; j < rects.length; j++) {
        expect(rects[i].overlaps(rects[j]), isFalse);
      }
    }
    await _until(
        t,
        '当前PTY收到四格尺寸',
        () =>
            nodes[3].size.$1 < fullSizes[3].$1 &&
            nodes[3].size.$2 < fullSizes[3].$2);
    for (var i = 0; i < 3; i++) {
      terminals[i].textInput('x');
    }
    terminals[3].textInput('D');
    await _until(t, '仅第四端收单字符', () => nodes[3].inputs.length == 1);
    expect(nodes[3].inputs, [68]);
    for (var i = 0; i < 3; i++) {
      expect(nodes[i].inputs, isEmpty);
    }

    await _tap(t, _id('sessions.activate.1'));
    await _until(t, '第一端显式接管', () => !_view(t, 'node1').readOnly);
    _singleInput(t, 'node1', 4);
    terminals[3].textInput('x');
    terminals[0].textInput('A');
    await _until(t, '第一端实际收字母', () => nodes[0].inputs.length == 1);
    await _until(
        t,
        '接管时同步原PTY最后视口',
        () =>
            nodes[0].size.$1 < fullSizes[0].$1 &&
            nodes[0].size.$2 < fullSizes[0].$2);
    for (var i = 1; i <= 3; i++) {
      await t.tap(_terminal('node$i'));
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _until(
          t, 'Ctrl+Tab按标签顺序切换', () => !_view(t, 'node${i + 1}').readOnly);
      _singleInput(t, 'node${i + 1}', 4);
      terminals[i - 1].textInput('x');
      terminals[i].textInput(i == 1
          ? 'B'
          : i == 2
              ? 'C'
              : 'E');
      await _until(
          t, '当前端实际收字母', () => nodes[i].inputs.length == (i == 3 ? 2 : 1));
    }
    expect(nodes.map((n) => n.inputs).toList(), [
      [65],
      [66],
      [67],
      [68, 69]
    ]);
    for (final node in nodes) {
      final text = _view(t, node.label).terminal.buffer.getText();
      for (final other in nodes.where((n) => n != node)) {
        expect(text.contains('GRID ${other.label} '), isFalse);
      }
    }
    _connections(nodes, transport);
    _noSecrets(t, nodes);
    if (render) await capture(t, screen, 'grid-live');

    // Q ends only the active fixture PTY. Do not automatically send input to
    // another still-connected session or move the active page away from node4.
    terminals[3].textInput('Q');
    await _until(
        t,
        '当前PTY退出并收起平铺',
        () =>
            _id('sessions.disconnected.4').evaluate().isNotEmpty &&
            find.byType(TerminalView).evaluate().isEmpty);
    for (var i = 0; i < 3; i++) {
      terminals[i].textInput('x');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await t.pump();
    expect(nodes.map((n) => n.inputs).toList(), [
      [65],
      [66],
      [67],
      [68, 69, 81]
    ]);
    for (var i = 0; i < 3; i++) {
      expect(nodes[i].connectionClosed, isFalse);
    }
    _connections(nodes, transport);

    // Closing the disconnected current tab may select its existing successor;
    // this is an explicit user action, and must neither reconnect nor type.
    await _tap(t, _id('sessions.close.4'));
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await _until(
        t, '已有第三端重新可见', () => _terminal('node3').evaluate().isNotEmpty);
    terminals[0].textInput('x');
    terminals[1].textInput('x');
    _view(t, 'node3').terminal.textInput('F');
    await _until(t, '明确输入仅发第三端', () => nodes[2].inputs.length == 2);
    expect(nodes.map((n) => n.inputs).toList(), [
      [65],
      [66],
      [67, 70],
      [68, 69, 81]
    ]);
    await _tap(t, _id('sessions.close.1'));
    await _until(
        t, '关闭另一已登录PTY确认', () => find.text('断开并关闭').evaluate().isNotEmpty);
    await _tap(t, find.text('断开并关闭'));
    await _until(t, '仅第一连接关闭', () => nodes[0].connectionClosed);
    await t.pumpAndSettle();
    await _until(t, '关闭确认退场后恢复第三端输入', () => !_view(t, 'node3').readOnly);
    expect(nodes[1].connectionClosed, isFalse);
    expect(nodes[2].connectionClosed, isFalse);
    expect(nodes.map((n) => n.inputs).toList(), [
      [65],
      [66],
      [67, 70],
      [68, 69, 81]
    ]);
    _connections(nodes, transport);
    _view(t, 'node3').terminal.textInput('G');
    await _until(t, '关闭后第三端仍独立输入', () => nodes[2].inputs.length == 3);
    expect(nodes.map((n) => n.inputs).toList(), [
      [65],
      [66],
      [67, 70, 71],
      [68, 69, 81]
    ]);
    expect(store.load().projects, isEmpty);
    expect(store.projectRecords, isEmpty);
    final persisted = prefs.getKeys().map(prefs.get).join();
    expect(nodes.any((n) => persisted.contains(n.password)), isFalse);
    expect(persisted.contains('GRID node'), isFalse);
    _noSecrets(t, nodes);
    expect(t.takeException() == null, isTrue);
    stdout.writeln(jsonEncode({
      'serverGridLive': true,
      'independentPtys': 4,
      'firstTrustChecks': 4,
      'singleInput': true,
      'nativeResizeObserved': true,
      'reopenedConnections': 0,
      'activeDisconnectDidNotTakeOver': true,
      'inputSignalCounts': [for (final n in nodes) n.inputs.length],
    }));
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
  }, skip: python == null, timeout: const Timeout(Duration(minutes: 4)));
}
