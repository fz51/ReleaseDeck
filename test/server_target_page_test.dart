import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _endpoint = 'orders.example.test:22';
const _pin = 'target-fixture-pin';
const _password = 'ephemeral-target-auth';
const _log = '/var/log/orders/east/api-blue.log';
const _aliasName = '服务器簿中的另一个名称';

class _TargetRead {
  _TargetRead(this.root, this.current);
  final String root;
  final bool Function() current;
}

class _Session
    implements ServerSession, ServerCapabilities, ServerTargetSession {
  final events = StreamController<String>();
  final ended = Completer<void>();
  final targets = <_TargetRead>[];
  final lists = <String>[];
  final reads = <String>[];
  final commands = <String>[];
  Completer<ServerDirectory>? pendingTarget;
  Completer<String>? pendingLog;
  bool get closed => ended.isCompleted;
  @override
  bool get terminalAvailable => false;
  @override
  bool get sftpAvailable => !closed;
  @override
  Stream<String> get output => events.stream;
  @override
  Future<void> get done => ended.future;
  @override
  Future<ServerDirectory> list(String path) async {
    lists.add(path);
    return ServerDirectory(path == '.' ? '/home/ops' : path, const []);
  }

  @override
  Future<ServerDirectory> listTarget(String root,
      {required bool Function() isCurrent}) {
    expect(isCurrent(), isTrue);
    targets.add(_TargetRead(root, isCurrent));
    final waiting = pendingTarget;
    pendingTarget = null;
    if (waiting != null) return waiting.future;
    return Future.value(ServerDirectory(root, [
      ServerFile(
          name: 'release-info.txt',
          path: '$root/release-info.txt',
          size: 96,
          modified: 1797062400,
          mode: 0x81a4,
          uid: 1000,
          gid: 1000),
    ]));
  }

  @override
  Future<String> read(String path) async {
    reads.add(path);
    final waiting = pendingLog;
    pendingLog = null;
    if (waiting != null) return waiting.future;
    return 'orders-api v2.8.1 ready\nrequests=218\npassword=TARGET-LOG-SECRET\n';
  }

  @override
  void send(String line) => commands.add(line);
  @override
  void interrupt() => commands.add('interrupt');
  @override
  void close() {
    if (!closed) {
      ended.complete();
      unawaited(events.close());
    }
  }
}

class _PtySession extends _Session implements TerminalChannel {
  @override
  bool get terminalAvailable => !closed;
  @override
  void input(String data) => commands.add(data);
  @override
  void resize(int columns, int rows, int pixelsWide, int pixelsHigh) {}
}

class _Transport extends ServerTransport {
  bool withTerminal = false;
  Completer<void>? waitAfterPin;
  final hosts = <ServerHost>[];
  final sessions = <_Session>[];
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(auth.password, _password);
    expect(await verify(_pin), isTrue);
    hosts.add(host);
    final session = withTerminal ? _PtySession() : _Session();
    sessions.add(session);
    await waitAfterPin?.future;
    return session;
  }
}

class _Fixture {
  _Fixture(this.store, this.repository, this.source);
  final DeckStore store;
  final ServerRepository repository;
  final Target source;
  final transport = _Transport();

  static Future<_Fixture> create({String logFile = _log}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = DeckStore(prefs);
    final blue = Service(
        name: 'API',
        instanceName: '蓝组 01',
        id: '6' * 32,
        instanceId: '7' * 32,
        host: 'orders.example.test',
        user: 'ops',
        root: '/srv/orders/east/api-blue',
        logFile: logFile);
    final green = Service(
        name: 'API',
        instanceName: '绿组 02',
        id: '6' * 32,
        instanceId: '8' * 32,
        host: 'orders.example.test',
        user: 'ops',
        root: '/srv/orders/east/api-green',
        logFile: '/var/log/orders/east/api-green.log');
    final other = Service(
        name: 'API',
        instanceName: '蓝组 01',
        id: '6' * 32,
        instanceId: '7' * 32,
        host: 'orders.example.test',
        user: 'ops',
        root: '/srv/orders/north/api-blue',
        logFile: '/var/log/orders/north/api-blue.log');
    final project = Project('订单平台', id: '1' * 32, stages: [
      Stage('生产',
          id: '2' * 32,
          site: '华东现场',
          siteId: '4' * 32,
          services: [blue, green]),
      Stage('生产',
          id: '3' * 32,
          environmentId: '2' * 32,
          site: '华北现场',
          siteId: '5' * 32,
          services: [other]),
    ]);
    await store.save(Deck(projects: [project], pins: {_endpoint: _pin}));
    final repo = ServerRepository(prefs);
    await repo.save([
      ServerHost(
          id: 'a' * 32,
          name: _aliasName,
          host: 'orders.example.test',
          user: 'ops'),
    ]);
    await repo.trust(_endpoint, _pin);
    final saved = store.load().projects.single;
    return _Fixture(store, repo,
        Target(saved, saved.stages.first, saved.stages.first.services.first));
  }

  Future<void> changeRoot() async {
    final deck = store.load();
    final project = deck.projects.single;
    final stage = project.stages.first;
    final changed = Service.fromJson({
      ...stage.services.first.toJson(),
      'root': '/srv/reassigned/api-blue',
    });
    await store.save(deck.withProjects([
      project.withStages([
        stage.withServices([changed, ...stage.services.skip(1)]),
        ...project.stages.skip(1),
      ])
    ]));
  }

  Future<void> moveToOtherScope() async {
    final deck = store.load();
    final project = deck.projects.single;
    // The same endpoint, logical service and instance id remain in the other
    // site. The old exact scope must never resolve to that surviving target.
    await store.save(deck.withProjects([
      project.withStages([
        project.stages.first
            .withServices(project.stages.first.services.skip(1).toList()),
        ...project.stages.skip(1),
      ])
    ]));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_TARGET'] == '1';
  if (render) setUpAll(loadFonts);
  Finder id(String value) => find.byKey(ValueKey(value));
  final root = id('server.target.root');
  final log = id('server.target.log');
  Finder authField() =>
      find.byWidgetPredicate((w) => w is TextField && w.obscureText);

  Future<void> show(WidgetTester t, Finder finder) async {
    if (finder.evaluate().isEmpty) {
      await t.scrollUntilVisible(finder, 160,
          scrollable: find
              .byWidgetPredicate((w) =>
                  w is Scrollable && w.axisDirection == AxisDirection.down)
              .first);
    }
    await Scrollable.ensureVisible(t.element(finder), alignment: .5);
    await t.pump(const Duration(milliseconds: 80));
  }

  Future<void> tap(WidgetTester t, Finder finder, {bool settle = true}) async {
    await show(t, finder);
    await t.tap(finder);
    await t.pump();
    if (settle) {
      await t.pumpAndSettle();
    } else {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> mount(WidgetTester t, _Fixture f,
      {bool dark = false, GlobalKey? screen}) async {
    addTearDown(() {
      for (final session in f.transport.sessions) {
        session.close();
      }
    });
    ThemeData? theme;
    if (screen != null) {
      await t.pumpWidget(ReleaseDeck(store: f.store, initial: f.store.load()));
      await t.pumpAndSettle();
      final app = t.widget<MaterialApp>(find.byType(MaterialApp));
      theme = dark ? app.darkTheme : app.theme;
    }
    final page = MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        home: ServerWorkspace(
            store: f.store, source: f.source, transport: f.transport));
    await t.pumpWidget(
        screen == null ? page : RepaintBoundary(key: screen, child: page));
    await t.pumpAndSettle();
  }

  Future<void> beginAuth(WidgetTester t) async {
    await tap(t, id('server.connect'), settle: false);
    await t.pump(const Duration(milliseconds: 300));
    expect(authField(), findsOneWidget);
  }

  Future<void> connect(WidgetTester t) async {
    await beginAuth(t);
    await t.enterText(authField(), _password);
    await t.tap(find.text('连接'));
    await t.pumpAndSettle();
  }

  void noPersistedOutput(_Fixture f) {
    final prefs = f.repository.preferences;
    final encoded = prefs.getKeys().map(prefs.get).join();
    for (final value in [
      _password,
      'TARGET-LOG-SECRET',
      'LATE-TARGET-CANARY'
    ]) {
      expect(encoded, isNot(contains(value)));
    }
    for (final session in f.transport.sessions) {
      expect(session.commands, isEmpty);
    }
  }

  Future<void> assertInert(WidgetTester t, _Fixture f) async {
    if (id('server.connect').evaluate().isNotEmpty) {
      await tap(t, id('server.connect'));
    }
    expect(authField(), findsNothing);
    expect(root, findsNothing);
    expect(log, findsNothing);
    expect(f.transport.hosts, hasLength(1));
    noPersistedOutput(f);
  }

  for (final phone in [false, true]) {
    final device = phone ? 'phone' : 'desktop';
    testWidgets('实例排障样图 $device 精确实例上下文与只读入口', (t) async {
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final f = await _Fixture.create();
      final screen = GlobalKey();
      await mount(t, f, dark: phone, screen: screen);
      expect(find.textContaining(f.source.caption, findRichText: true),
          findsWidgets);
      expect(id('server.host'), findsNothing);
      expect(f.transport.hosts, isEmpty);
      expect(authField(), findsNothing);
      await connect(t);
      final session = f.transport.sessions.single;
      expect(f.transport.hosts.single.name, isNot(_aliasName));
      expect(
          f.transport.hosts.single.service.endpoint, f.source.service.endpoint);
      expect(session.targets, isEmpty);
      expect(session.reads, isEmpty);
      await show(t, root);
      expect(root.hitTestable(), findsOneWidget);
      expect(log, findsOneWidget);
      noPersistedOutput(f);
      await tap(t, root);
      expect(session.targets.map((r) => r.root), [f.source.service.root]);
      expect(session.lists, isNot(contains(f.source.service.root)));
      if (find.text('release-info.txt').evaluate().isEmpty) {
        await show(t, find.text('release-info.txt'));
      }
      expect(find.text('release-info.txt'), findsOneWidget);
      if (render) await capture(t, screen, 'target-entry-$device');
      await tap(t, log);
      expect(session.reads, [f.source.service.logFile]);
      expect(find.textContaining('TARGET-LOG-SECRET', findRichText: true),
          findsNothing);
      expect(f.transport.hosts, hasLength(1));
      noPersistedOutput(f);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('宽屏项目终端平铺仅显示受保护实例来源，收起后恢复目录与日志入口', (t) async {
    t.view.physicalSize = const Size(1920, 1080);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final f = await _Fixture.create();
    f.transport.withTerminal = true;
    await mount(t, f);
    await connect(t);

    void checkSource({required bool tiled}) {
      expect(
          t.widget<Text>(id('server.target.caption')).data, f.source.caption);
      expect(find.text('受保护'), findsOneWidget);
      if (tiled) {
        expect(root, findsNothing);
        expect(log, findsNothing);
        expect(find.text('打开部署目录'), findsNothing);
        expect(find.text('读取服务日志'), findsNothing);
      } else {
        expect(root.hitTestable(), findsOneWidget);
        expect(log.hitTestable(), findsOneWidget);
      }
    }

    checkSource(tiled: false);
    await tap(t, id('sessions.add'));
    await connect(t);
    expect(f.transport.sessions, hasLength(2));
    await tap(t, id('sessions.split'));
    final activate = id('sessions.activate.1');
    expect(t.widget<TextButton>(activate).onPressed, isNotNull);
    checkSource(tiled: true);
    await tap(t, activate);
    expect(t.widget<TextButton>(activate).onPressed, isNull);
    checkSource(tiled: true);
    await tap(t, id('sessions.split'));
    checkSource(tiled: false);
    for (final session in f.transport.sessions) {
      expect(session.closed, isFalse);
      expect(session.targets, isEmpty);
      expect(session.lists, isEmpty);
      expect(session.reads, isEmpty);
    }
    noPersistedOutput(f);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('普通新标签不继承来源实例，返回首标签才恢复该实例入口', (t) async {
    final f = await _Fixture.create();
    await mount(t, f);
    await connect(t);
    final session = f.transport.sessions.single;
    await tap(t, id('sessions.add'));
    expect(root, findsNothing);
    expect(log, findsNothing);
    expect(id('server.host'), findsOneWidget);
    expect(authField(), findsNothing);
    expect(f.transport.hosts, hasLength(1));
    expect(session.targets, isEmpty);
    await tap(t, id('sessions.select.1'));
    expect(root, findsOneWidget);
    expect(log, findsOneWidget);
    expect(session.closed, isFalse);
    expect(f.transport.hosts, hasLength(1));
    noPersistedOutput(f);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('来源实例打开前失效，同端点主机簿和其他现场都不能代替它', (t) async {
    final f = await _Fixture.create();
    await f.moveToOtherScope();
    await mount(t, f);
    expect(f.transport.hosts, isEmpty);
    if (id('server.connect').evaluate().isNotEmpty) {
      await tap(t, id('server.connect'));
    }
    expect(authField(), findsNothing);
    expect(f.transport.sessions, isEmpty);
    expect(id('server.host'), findsNothing);
    expect(root, findsNothing);
    expect(log, findsNothing);
    noPersistedOutput(f);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('认证对话框打开后目录绑定改变，迟到认证不能打开新范围', (t) async {
    final f = await _Fixture.create();
    await mount(t, f);
    await beginAuth(t);
    await t.enterText(authField(), _password);
    await f.changeRoot();
    await t.pumpAndSettle();
    expect(f.transport.hosts, isEmpty);
    expect(f.transport.sessions, isEmpty);
    expect(authField(), findsNothing);
    expect(root, findsNothing);
    expect(log, findsNothing);
    noPersistedOutput(f);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('无历史指纹时须单独核对，首次建信不会使自己的目标失效', (t) async {
    final f = await _Fixture.create();
    await f.repository.forget(_endpoint);
    await f.store.save(f.store.load().withPin(_endpoint, null));
    await mount(t, f);
    await beginAuth(t);
    expect(
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text(f.source.caption)),
        findsOneWidget);
    await t.enterText(authField(), _password);
    await t.tap(find.text('连接'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text('核对主机指纹'), findsOneWidget);
    expect(f.transport.sessions, isEmpty);
    await t.tap(find.text('已核对，信任'));
    await t.pumpAndSettle();
    expect(f.repository.pins[_endpoint], _pin);
    expect(f.transport.sessions, hasLength(1));
    await tap(t, root);
    expect(f.transport.sessions.single.targets, hasLength(1));
    await tap(t, find.byTooltip('刷新当前目录'));
    expect(f.transport.sessions.single.targets, hasLength(2));
    expect(f.transport.sessions.single.lists, isEmpty);
    await tap(t, id('server.target.tools'));
    expect(id('server.directory-back'), findsOneWidget);
    await tap(t, id('server.target.tools'));
    expect(id('server.directory-back'), findsNothing);
    noPersistedOutput(f);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('握手已通过指纹但通道尚未打开时撤销重信，旧认证不能获得会话', (t) async {
    final f = await _Fixture.create();
    final gate = f.transport.waitAfterPin = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    await mount(t, f);
    await beginAuth(t);
    await t.enterText(authField(), _password);
    await t.tap(find.text('连接'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    final pending = f.transport.sessions.single;
    await f.repository.forget(_endpoint);
    await f.repository.trust(_endpoint, _pin);
    gate.complete();
    await t.pumpAndSettle();
    expect(pending.closed, isTrue);
    expect(root, findsNothing);
    expect(log, findsNothing);
    expect(authField(), findsNothing);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  for (final revokeProject in [false, true]) {
    testWidgets('撤销${revokeProject ? '项目' : '服务器'}信任后 SFTP 不借另一来源继续',
        (t) async {
      final f = await _Fixture.create();
      await mount(t, f);
      await connect(t);
      final session = f.transport.sessions.single;
      final pending = session.pendingTarget = Completer<ServerDirectory>();
      addTearDown(() {
        if (!pending.isCompleted) {
          pending.complete(const ServerDirectory('/late', []));
        }
      });
      await tap(t, root, settle: false);
      expect(session.targets, hasLength(1));
      if (revokeProject) {
        await f.store.save(f.store.load().withPin(_endpoint, null));
      } else {
        await f.repository.forget(_endpoint);
      }
      await t.pump(const Duration(seconds: 3));
      expect(session.closed, isTrue);
      expect(session.targets.single.current(), isFalse);
      pending.complete(const ServerDirectory('/late', [
        ServerFile(
            name: 'LATE-TARGET-CANARY', path: '/late/LATE-TARGET-CANARY'),
      ]));
      await t.pumpAndSettle();
      expect(find.textContaining('LATE-TARGET-CANARY'), findsNothing);
      await assertInert(t, f);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  for (final logRead in [false, true]) {
    testWidgets('同地址换现场使${logRead ? '日志' : '目录'}迟到回包作废且不自动认证', (t) async {
      final f = await _Fixture.create();
      await mount(t, f);
      await connect(t);
      final session = f.transport.sessions.single;
      final target = Completer<ServerDirectory>();
      final logs = Completer<String>();
      addTearDown(() {
        if (!target.isCompleted) {
          target.complete(const ServerDirectory('/late', []));
        }
        if (!logs.isCompleted) logs.complete('LATE-TARGET-CANARY');
      });
      if (logRead) {
        session.pendingLog = logs;
        await tap(t, log, settle: false);
        expect(session.reads, [f.source.service.logFile]);
      } else {
        session.pendingTarget = target;
        await tap(t, root, settle: false);
        expect(session.targets.single.root, f.source.service.root);
      }
      await f.moveToOtherScope();
      await t.pump(const Duration(seconds: 3));
      expect(session.closed, isTrue);
      if (logRead) {
        logs.complete('LATE-TARGET-CANARY');
      } else {
        expect(session.targets.single.current(), isFalse);
        target.complete(const ServerDirectory('/late', [
          ServerFile(
              name: 'LATE-TARGET-CANARY', path: '/late/LATE-TARGET-CANARY'),
        ]));
      }
      await t.pumpAndSettle();
      expect(find.textContaining('LATE-TARGET-CANARY', findRichText: true),
          findsNothing);
      await assertInert(t, f);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  for (final path in ['', 'relative/service.log', '~/logs/service.log']) {
    testWidgets('无可用绝对日志路径“$path”时没有日志快捷入口', (t) async {
      final f = await _Fixture.create(logFile: path);
      await mount(t, f);
      await connect(t);
      expect(root, findsOneWidget);
      expect(log, findsNothing);
      expect(f.transport.sessions.single.reads, isEmpty);
      noPersistedOutput(f);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('窄窗双倍文字可访问实例目录和日志，无溢出也不执行 shell', (t) async {
    t.view.physicalSize = const Size(390, 720);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final f = await _Fixture.create();
    await mount(t, f);
    await connect(t);
    await tap(t, root);
    expect(
        f.transport.sessions.single.targets.single.root, f.source.service.root);
    await tap(t, log);
    expect(f.transport.sessions.single.reads, [f.source.service.logFile]);
    expect(find.textContaining('TARGET-LOG-SECRET', findRichText: true),
        findsNothing);
    noPersistedOutput(f);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
}
