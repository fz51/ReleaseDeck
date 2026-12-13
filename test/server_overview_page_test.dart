import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_overview.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

ServerOverview _sample(int sequence) => ServerOverview.parse(
    loadavg: '0.84 0.72 0.59 3/289 99999',
    uptime: '${(86400 * 18 + 3600 * 4 + 1287) + sequence * 5}.00 123456.00',
    meminfo: 'MemTotal: 16777216 kB\nMemAvailable: 6291456 kB\n',
    stat:
        'cpu ${100 + sequence * 25} 0 ${50 + sequence * 10} ${200 + sequence * 65} 0 0 0 0 0 0\n');

class _Session
    implements ServerSession, ServerOverviewSession, ServerCapabilities {
  final end = Completer<void>();
  Completer<ServerOverview>? pending;
  int reads = 0;
  bool failNext = false;
  bool Function()? lastGuard;
  @override
  bool get terminalAvailable => false;
  @override
  bool get sftpAvailable => !end.isCompleted;
  @override
  Future<void> get done => end.future;
  @override
  Future<ServerOverview> readOverview(
      {required bool Function() isCurrent}) async {
    expect(isCurrent(), isTrue);
    lastGuard = isCurrent;
    reads++;
    if (failNext) throw StateError('sensitive-fixture-only');
    if (pending != null) return pending!.future;
    return _sample(reads);
  }

  @override
  void close() {
    if (!end.isCompleted) end.complete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      fail('unexpected file or terminal access: $invocation');
}

class _Transport extends ServerTransport {
  final session = _Session();
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(await verify('verified'), isTrue);
    return session;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render =
      Platform.environment['RELEASEDECK_CAPTURE_SERVER_OVERVIEW'] == '1';
  if (render) setUpAll(loadFonts);
  Finder id(String key) => find.byKey(ValueKey(key));
  final refresh = id('server.overview-refresh'),
      auto = id('server.overview-auto');
  Future<void> tap(WidgetTester t, Finder target) async {
    if (target.evaluate().isEmpty) {
      await t.scrollUntilVisible(target, 120,
          scrollable: find
              .byWidgetPredicate((w) =>
                  w is Scrollable && w.axisDirection == AxisDirection.down)
              .first);
    }
    await Scrollable.ensureVisible(t.element(target), alignment: 0.5);
    await t.pumpAndSettle();
    await t.tap(target);
    await t.pumpAndSettle();
  }

  Future<(_Session, ServerRepository)> open(WidgetTester t,
      {GlobalKey? screen, bool dark = false}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final repository = ServerRepository(prefs);
    await repository.save([
      ServerHost(
          id: 'a' * 32, name: '订单服务', host: 'orders.example.test', user: 'ops')
    ]);
    await repository.trust('orders.example.test:22', 'verified');
    final store = DeckStore(prefs);
    ThemeData? theme;
    if (screen != null) {
      await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
      await t.pumpAndSettle();
      final app = t.widget<MaterialApp>(find.byType(MaterialApp));
      theme = dark ? app.darkTheme : app.theme;
    }
    final transport = _Transport();
    final page = MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        home: ServerWorkspace(store: store, transport: transport));
    await t.pumpWidget(
        screen == null ? page : RepaintBoundary(key: screen, child: page));
    await t.pumpAndSettle();
    expect(find.text('概况'), findsNothing);
    await t.tap(id('server.connect'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 320));
    await t.enterText(find.byType(TextField).last, 'one-time');
    await t.tap(find.text('连接'));
    await t.pumpAndSettle();
    await tap(t, find.text('概况'));
    expect(transport.session.reads, 0);
    expect(find.text('Linux 运行概况'), findsOneWidget);
    return (transport.session, repository);
  }

  for (final phone in [false, true]) {
    final device = phone ? 'phone' : 'desktop';
    testWidgets('服务器概况样图 $device · 手动读取与区间指标', (t) async {
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final screen = GlobalKey();
      final (session, _) = await open(t, screen: screen, dark: phone);
      await tap(t, refresh);
      expect(find.text('待再采样'), findsOneWidget);
      await t.pump(const Duration(seconds: 7));
      expect(session.reads, 1);
      await tap(t, refresh);
      expect(session.reads, 2);
      expect(find.text('35.0%'), findsOneWidget);
      expect(find.text('62.5%'), findsOneWidget);
      expect(find.text('0.84'), findsOneWidget);
      expect(find.text('18 天 4 时'), findsOneWidget);
      expect(find.textContaining('99999'), findsNothing);
      await Scrollable.ensureVisible(t.element(find.text('Linux 运行概况')),
          alignment: 0.18);
      await t.pumpAndSettle();
      if (render) await capture(t, screen, 'server-overview-$device');
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('概况 F5 刷新，不启用定时就不再读取，过期隐藏', (t) async {
    final (session, _) = await open(t);
    await t.sendKeyEvent(LogicalKeyboardKey.f5);
    await t.pumpAndSettle();
    expect(session.reads, 1);
    expect(find.text('0.84'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.f5);
    await t.pumpAndSettle();
    expect(session.reads, 2);
    await t.pump(const Duration(seconds: 61));
    await t.pumpAndSettle();
    expect(session.reads, 2);
    expect(find.text('0.84'), findsNothing);
    expect(find.textContaining('快照已过期'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('概况定时不叠加，挂起、切换标签与日志立即停止且不自动恢复', (t) async {
    final (session, _) = await open(t);
    await tap(t, auto);
    expect(session.reads, 1);
    await t.pump(const Duration(seconds: 5));
    await t.pumpAndSettle();
    expect(session.reads, 2);
    session.pending = Completer<ServerOverview>();
    await t.pump(const Duration(seconds: 5));
    await t.pump(const Duration(seconds: 7));
    expect(session.reads, 3);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(session.lastGuard!(), isFalse);
    session.pending!.complete(_sample(3));
    session.pending = null;
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump(const Duration(seconds: 10));
    expect(session.reads, 3);
    expect(find.text('0.84'), findsNothing);
    await tap(t, auto);
    await tap(t, id('sessions.add'));
    expect(session.lastGuard!(), isFalse);
    await t.pump(const Duration(seconds: 10));
    await tap(t, id('sessions.select.1'));
    expect(find.text('0.84'), findsNothing);
    expect(session.reads, 4);
    await tap(t, auto);
    await tap(t, find.text('日志'));
    await t.pump(const Duration(seconds: 10));
    expect(session.reads, 5);
    await tap(t, find.text('概况'));
    expect(find.text('0.84'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  for (final revoke in [true, false]) {
    testWidgets('${revoke ? "撤信再信相同指纹" : "移除当前账号"}立即清屏，读取期间的旧回包失效', (t) async {
      final (session, repository) = await open(t);
      await tap(t, auto);
      expect(find.text('0.84'), findsOneWidget);
      session.pending = Completer<ServerOverview>();
      await t.pump(const Duration(seconds: 5));
      expect(session.reads, 2);
      if (revoke) {
        await repository.forget('orders.example.test:22');
        await repository.trust('orders.example.test:22', 'verified');
      } else {
        await repository.save([]);
      }
      expect(session.lastGuard!(), isFalse);
      await t.pump();
      expect(find.text('0.84'), findsNothing);
      session.pending!.complete(_sample(2));
      await t.pump(const Duration(seconds: 10));
      await t.pumpAndSettle();
      expect(find.textContaining('授权已变化'), findsOneWidget);
      expect(session.reads, 2);
      expect(find.text('35.0%'), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('远端异常即清空旧值并停表，不输出原始异常，销毁后不再读取', (t) async {
    final (session, _) = await open(t);
    await tap(t, auto);
    session.failNext = true;
    await t.pump(const Duration(seconds: 5));
    await t.pumpAndSettle();
    expect(find.text('0.84'), findsNothing);
    expect(find.textContaining('sensitive-fixture'), findsNothing);
    expect(find.textContaining('读取失败'), findsOneWidget);
    await t.pump(const Duration(seconds: 10));
    expect(session.reads, 2);
    session.failNext = false;
    await tap(t, auto);
    expect(session.reads, 3);
    await t.pumpWidget(const SizedBox());
    expect(session.lastGuard!(), isFalse);
    await t.pump(const Duration(seconds: 10));
    expect(session.reads, 3);
  });
}
