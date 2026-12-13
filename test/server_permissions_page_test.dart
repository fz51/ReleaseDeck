import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_entries.dart';
import 'package:releasedeck/server_permissions.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _root = '/srv/api';
const _path = '$_root/ops.txt';
const _endpoint = 'orders.example.test:22';
const _pin = 'permissions-fixture-pin';
const _password = 'ephemeral-permissions-auth';
const _original = 0x81b4; // 普通文件 0664
const _private = 0x180; // 仅提交低九位 0600

class _Session
    implements
        ServerSession,
        ServerCapabilities,
        ServerTargetSession,
        ServerPermissionSession {
  final events = StreamController<String>();
  final ended = Completer<void>();
  final lists = <String>[];
  final snapshots = <ServerFile>[];
  final requests = <({ServerFile file, int mode, bool Function() current})>[];
  final unrelated = <String>[];
  ServerEntryFailure? failure;
  int? reportedMode;
  Completer<void>? hold;
  int mode = _original;

  @override
  bool get terminalAvailable => false;
  @override
  bool get sftpAvailable => !ended.isCompleted;
  @override
  Stream<String> get output => events.stream;
  @override
  Future<void> get done => ended.future;

  @override
  Future<ServerDirectory> listTarget(String root,
      {required bool Function() isCurrent}) {
    expect(isCurrent(), isTrue);
    return list(root);
  }

  @override
  Future<ServerDirectory> list(String path) async {
    final directory = path == '.' ? _root : path;
    lists.add(directory);
    final file = ServerFile(
        name: 'ops.txt',
        path: '$directory/ops.txt',
        size: 1856,
        modified: 1797062400,
        mode: mode,
        uid: 1001,
        gid: 1001);
    snapshots.add(file);
    return ServerDirectory(directory, [file]);
  }

  @override
  Future<ServerEntryResult> restrictPermissions(ServerFile file, int mode,
      {required bool Function() isCurrent}) async {
    requests.add((file: file, mode: mode, current: isCurrent));
    expect(isCurrent(), isTrue);
    expect(file, same(snapshots.last));
    expect(mode, _private);
    // 刻意允许授权失效之后才回包，页面必须自行丢弃过期结果。
    await hold?.future;
    if (failure != null) throw failure!;
    this.mode = 0x8000 | mode;
    return ServerEntryResult(
        path: file.path,
        directory: false,
        size: file.size,
        modified: file.modified,
        mode: reportedMode ?? this.mode);
  }

  @override
  Future<String> read(String path) async {
    unrelated.add('read $path');
    return '';
  }

  @override
  void send(String line) => unrelated.add(line);
  @override
  void interrupt() => unrelated.add('interrupt');
  @override
  void close() {
    if (ended.isCompleted) return;
    ended.complete();
    unawaited(events.close());
  }
}

class _Transport extends ServerTransport {
  final session = _Session();
  final users = <String>[];
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(auth.password, _password);
    expect(await verify(_pin), isTrue);
    users.add(host.user);
    return session;
  }
}

Finder _id(String value) => find.byKey(ValueKey(value));
Finder _control(String name) => _id('server.permissions.$name');
Finder _menu([String path = _path]) => _id('server.entry-menu.$path');

Future<void> _show(WidgetTester t, Finder finder, {bool up = false}) async {
  if (finder.evaluate().isEmpty) {
    await t.scrollUntilVisible(finder, up ? -140 : 140,
        scrollable: find
            .byWidgetPredicate(
                (w) => w is Scrollable && w.axisDirection == AxisDirection.down)
            .first);
  }
  await Scrollable.ensureVisible(t.element(finder), alignment: .5);
  await t.pump(const Duration(milliseconds: 80));
}

Future<void> _tap(WidgetTester t, Finder finder,
    {bool settle = true, bool up = false}) async {
  await _show(t, finder, up: up);
  await t.tap(finder);
  await t.pump();
  if (settle) {
    await t.pumpAndSettle();
  } else {
    await t.pump(const Duration(milliseconds: 400));
  }
}

Future<(_Session, ServerRepository)> _open(WidgetTester t,
    {bool protected = false,
    bool alias = false,
    bool dark = false,
    GlobalKey? screen}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final store = DeckStore(prefs);
  const service = Service(
      name: 'API',
      instanceName: '蓝组 01',
      host: 'orders.example.test',
      user: 'ops',
      root: _root);
  final project = Project('订单平台', stages: [
    Stage(protected ? '生产' : '测试', site: '华东现场', services: const [service])
  ]);
  await store.save(Deck(projects: [project], pins: const {_endpoint: _pin}));
  final source = store.load().targets.single;
  final repository = ServerRepository(prefs);
  if (alias) {
    await repository.save([
      ServerHost(
          id: 'a' * 32, name: '审计账号', host: service.host, user: 'auditor')
    ]);
  }
  await repository.trust(_endpoint, _pin);
  final transport = _Transport();
  final session = transport.session;
  addTearDown(() {
    session.close();
    expect(session.unrelated, isEmpty);
    final persisted = prefs.getKeys().map(prefs.get).join();
    expect(persisted, isNot(contains(_password)));
    expect(persisted, isNot(contains('ops.txt')));
  });
  ThemeData? theme;
  if (screen != null) {
    await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
    await t.pumpAndSettle();
    final app = t.widget<MaterialApp>(find.byType(MaterialApp));
    theme = dark ? app.darkTheme : app.theme;
  }
  final page = MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      home: ServerWorkspace(
          store: store, source: alias ? null : source, transport: transport));
  await t.pumpWidget(
      screen == null ? page : RepaintBoundary(key: screen, child: page));
  await t.pumpAndSettle();
  await _tap(t, _id('server.connect'), settle: false);
  await t.enterText(
      find.byWidgetPredicate((w) => w is TextField && w.obscureText),
      _password);
  await t.tap(find.text('连接'));
  await t.pumpAndSettle();
  expect(transport.users, [alias ? 'auditor' : 'ops']);
  await _tap(t, alias ? find.text('文件') : _id('server.target.root'));
  expect(session.lists, [_root]);
  expect(session.requests, isEmpty);
  return (session, repository);
}

Future<void> _choose(WidgetTester t) async {
  await _tap(t, _menu());
  await _tap(t, find.text('收紧权限'));
  expect(_control('cancel'), findsOneWidget);
  expect(_control('confirm'), findsOneWidget);
  await _tap(t, _control('private'));
}

Future<void> _typeName(WidgetTester t, String name) async {
  final field = _control('name');
  await _show(t, field);
  await t.enterText(field, name);
  FocusManager.instance.primaryFocus?.unfocus();
  await t.pumpAndSettle();
}

bool _canSubmit(WidgetTester t) =>
    t.widget<ButtonStyleButton>(_control('confirm')).onPressed != null;

Future<void> _blocked(WidgetTester t, _Session session) async {
  final menu = _menu(session.snapshots.last.path);
  await _show(t, menu);
  await _tap(t, menu);
  final action = find.widgetWithText(PopupMenuItem<String>, '收紧权限');
  expect(t.widget<PopupMenuItem<String>>(action).enabled, isFalse);
  await t.sendKeyEvent(LogicalKeyboardKey.escape);
  await t.pumpAndSettle();
  expect(_control('confirm'), findsNothing);
  expect(session.requests, hasLength(1));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_PERMISSIONS'] == '1';
  if (render) setUpAll(loadFonts);

  for (final phone in [false, true]) {
    final device = phone ? 'phone' : 'desktop';
    testWidgets('文件权限样图 $device', (t) async {
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final screen = GlobalKey();
      final (session, _) =
          await _open(t, protected: true, dark: phone, screen: screen);
      await _choose(t);
      expect(_control('name'), findsOneWidget);
      expect(_canSubmit(t), isFalse);
      await _typeName(t, 'ops.txt');
      expect(_canSubmit(t), isTrue);
      expect(find.textContaining('0664 → 0600'), findsWidgets);
      expect(find.textContaining(_path, findRichText: true), findsWidgets);
      expect(session.requests, isEmpty);
      if (render) await capture(t, screen, 'server-permissions-$device');
      await _tap(t, _control('cancel'));
      expect(session.requests, isEmpty);
      expect(session.lists, [_root]);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('普通实例只收紧当前文件的低九位，成功后刷新目录并显示 0600', (t) async {
    final (session, _) = await _open(t);
    final original = session.snapshots.single;
    await _choose(t);
    expect(_control('name'), findsNothing);
    expect(_canSubmit(t), isTrue);
    expect(session.requests, isEmpty);
    await _tap(t, _control('confirm'));
    final request = session.requests.single;
    expect(request.file, same(original));
    expect(request.file.path, _path);
    expect(request.file.mode, _original);
    expect(request.mode, _private);
    expect(session.lists, [_root, _root]);
    expect(session.snapshots.last.mode, 0x8180);
    expect(find.textContaining('权限已收紧', findRichText: true), findsWidgets);
    final row = _id('server.file.$_path');
    await _show(t, row);
    expect(find.descendant(of: row, matching: find.textContaining('权限 0600')),
        findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  for (final alias in [false, true]) {
    testWidgets('${alias ? '同主机另一账号的普通标签' : '受保护实例'}须精确输入文件名且明确选择预设',
        (t) async {
      final (session, _) = await _open(t, protected: true, alias: alias);
      await _tap(t, _menu());
      await _tap(t, find.text('收紧权限'));
      expect(find.textContaining('受保护实例 · '), findsOneWidget);
      if (alias) {
        expect(find.textContaining('订单平台', findRichText: true), findsNothing);
      }
      await _typeName(t, 'ops.txt');
      expect(_canSubmit(t), isFalse, reason: '仅输入名称不能代替选择目标权限');
      await _typeName(t, 'OPS.txt');
      await _tap(t, _control('private'));
      for (final invalid in ['OPS.txt', _path, 'ops.txt.bak', '']) {
        await _typeName(t, invalid);
        expect(_canSubmit(t), isFalse, reason: invalid);
        expect(session.requests, isEmpty);
      }
      await _typeName(t, 'ops.txt');
      expect(_canSubmit(t), isTrue);
      await _tap(t, _control('confirm'));
      expect(session.requests.single.mode, _private);
      expect(session.lists, [_root, _root]);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('回执只有低九位，未确认普通文件类型时不显示成功', (t) async {
    final (session, _) = await _open(t);
    session.reportedMode = _private;
    await _choose(t);
    await _tap(t, _control('confirm'));
    expect(session.requests, hasLength(1));
    expect(session.lists, [_root]);
    expect(find.textContaining('权限已收紧', findRichText: true), findsNothing);
    await _show(t, _id('server.entry-review'), up: true);
    await _tap(t, _id('server.entry-review-refresh'));
    expect(session.lists, [_root, _root]);
    expect(session.snapshots.last.mode, 0x8180);
    expect(session.requests, hasLength(1));
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('回执未核实必须核对原目录，浏览其他目录不能解除写入限制', (t) async {
    final (session, _) = await _open(t);
    session.failure = const ServerEntryFailure('权限结果未核实。', uncertain: true);
    await _choose(t);
    await _tap(t, _control('confirm'));
    expect(session.lists, [_root]);
    expect(session.requests, hasLength(1));
    expect(find.textContaining('权限已收紧', findRichText: true), findsNothing);
    final warning = _id('server.entry-review');
    await _show(t, warning, up: true);
    expect(t.widget<Text>(warning).data, contains(_root));
    await _blocked(t, session);
    await _tap(t, find.text('上级目录'), up: true);
    expect(session.lists, [_root, '/srv']);
    await _show(t, warning, up: true);
    expect(t.widget<Text>(warning).data, contains(_root));
    await _blocked(t, session);
    session.failure = null;
    await _tap(t, _id('server.entry-review-refresh'), up: true);
    expect(session.lists, [_root, '/srv', _root]);
    expect(warning, findsNothing);
    expect(session.requests, hasLength(1), reason: '刷新不自动重试写入');
    final fresh = session.snapshots.last;
    await _choose(t);
    await _tap(t, _control('confirm'));
    expect(session.requests, hasLength(2));
    expect(session.requests.last.file, same(fresh));
    expect(
        session.requests.last.file, isNot(same(session.requests.first.file)));
    expect(session.snapshots.last.mode, 0x8180);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  for (final pending in [false, true]) {
    testWidgets('撤销再信任同一指纹，${pending ? '迟到回执' : '已填写的权限确认'}不可复用', (t) async {
      final (session, repo) = await _open(t, protected: true);
      await _choose(t);
      await _typeName(t, 'ops.txt');
      expect(_canSubmit(t), isTrue);
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      if (pending) {
        session.hold = gate;
        await _tap(t, _control('confirm'), settle: false);
        expect(session.requests.single.current(), isTrue);
      }
      await repo.forget(_endpoint);
      await repo.trust(_endpoint, _pin);
      await t.pump(const Duration(seconds: 3));
      expect(session.ended.isCompleted, isTrue);
      if (pending) expect(session.requests.single.current(), isFalse);
      gate.complete();
      await t.pumpAndSettle();
      expect(_control('confirm'), findsNothing);
      expect(session.requests, hasLength(pending ? 1 : 0));
      expect(session.lists, [_root]);
      expect(find.textContaining('权限已收紧', findRichText: true), findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }
}
