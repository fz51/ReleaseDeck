import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/interactive_terminal.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

const _a = ServerHost(
    id: '11111111111111111111111111111111',
    name: '开发',
    host: 'a.test',
    user: 'test');
const _b = ServerHost(
    id: '22222222222222222222222222222222',
    name: '备用',
    host: 'b.test',
    user: 'ops');

class _Wire implements ServerSession, TerminalChannel {
  final events = StreamController<String>();
  final end = Completer<void>();
  final typed = <String>[];
  Completer<ServerDirectory>? waiting;
  int reads = 0;
  bool closed = false;
  @override
  Future<void> get done => end.future;
  @override
  Stream<String> get output => events.stream;
  @override
  Future<ServerDirectory> list(String path) async {
    reads++;
    final pending = waiting;
    if (pending != null) return pending.future;
    return const ServerDirectory('/new', []);
  }

  @override
  Future<String> read(String path) async {
    reads++;
    return 'fixture';
  }

  @override
  void send(String line) => typed.add(line);
  @override
  void input(String line) => typed.add(line);
  @override
  void interrupt() => typed.add('\x03');
  @override
  void resize(int columns, int rows, int pixelsWide, int pixelsHigh) {}
  @override
  void close() {
    if (closed) return;
    closed = true;
    if (!end.isCompleted) end.complete();
    unawaited(events.close());
  }
}

class _Transport extends ServerTransport {
  String fingerprint = 'pin';
  final calls = <(String, String)>[];
  final channels = <_Wire>[];
  final checks = <Future<bool> Function(String)>[];
  Completer<void>? hold;
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    calls.add((host.host, auth.password));
    checks.add(verify);
    if (!await verify(fingerprint)) throw const TransportFailure('夹具拒绝');
    final next = _Wire();
    channels.add(next);
    final gate = hold;
    hold = null;
    // 模拟忽略取消、稍后仍返回通道的底层实现。
    if (gate != null) await gate.future;
    return next;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Finder key(String value) => find.byKey(ValueKey(value));
  Future<void> tap(WidgetTester t, Finder button) async {
    await t.ensureVisible(button);
    await t.pumpAndSettle();
    await t.tap(button);
    await t.pumpAndSettle();
  }

  Future<void> ask(WidgetTester t) async {
    await t.ensureVisible(key('server.connect'));
    await t.tap(key('server.connect'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    expect(t.widget<TextField>(find.byType(TextField).last).controller!.text,
        isEmpty);
  }

  Future<void> connect(WidgetTester t, String typed,
      {bool remember = false}) async {
    await ask(t);
    if (remember) await tap(t, key('auth.remember'));
    await t.enterText(find.byType(TextField).last, typed);
    await t.tap(find.text('连接'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.pump();
  }

  Future<(_Transport, ServerRepository)> open(WidgetTester t,
      {bool remember = false, int minutes = 10}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final repository = ServerRepository(prefs);
    await repository.save([_a, _b]);
    for (final host in [_a, _b]) {
      await repository.trust(host.service.pinKey, 'pin');
    }
    final transport = _Transport();
    final store = DeckStore(prefs);
    await store.savePreferences(Preferences(sessionMinutes: minutes));
    await t.pumpWidget(
        MaterialApp(home: ServerWorkspace(store: store, transport: transport)));
    await t.pumpAndSettle();
    await connect(t, 'first-secret', remember: remember);
    await t.pumpAndSettle();
    return (transport, repository);
  }

  LiveTerminal live(WidgetTester t) =>
      t.widget<InteractiveTerminal>(find.byType(InteractiveTerminal)).live;

  testWidgets('勾选后仅同一标签能重连，仍核对指纹，固定时限不会因重连续期', (t) async {
    final (transport, repo) = await open(t, remember: true, minutes: 2);
    expect(key('server.forgetPassword'), findsOneWidget);
    expect(
        repo.preferences.getKeys().any(
            (k) => repo.preferences.get(k).toString().contains('first-secret')),
        isFalse);
    await tap(t, key('sessions.add'));
    await ask(t);
    expect(t.widget<CheckboxListTile>(key('auth.remember')).value, isFalse);
    await tap(t, find.text('取消'));
    await tap(t, key('sessions.select.1'));
    transport.channels.single.end.complete();
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 70));
    expect(transport.calls, hasLength(1));
    await tap(t, key('server.connect'));
    expect(transport.calls,
        [('a.test', 'first-secret'), ('a.test', 'first-secret')]);
    expect(transport.checks, hasLength(2));
    transport.channels.last.end.complete();
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 52));
    await ask(t);
    await tap(t, find.text('取消'));
    expect(transport.calls, hasLength(2));
  });

  for (final event in [
    '忘记密码',
    '转入后台',
    '清除会话',
    '更改时限',
    '同指纹重新信任',
    '主机变更后还原',
    '握手失败'
  ]) {
    testWidgets('已记住密码 · $event 后不能沿用', (t) async {
      final (transport, repo) = await open(t, remember: true);
      final store =
          t.widget<ServerWorkspace>(find.byType(ServerWorkspace)).store;
      transport.channels.single.end.complete();
      await t.pumpAndSettle();
      expect(key('server.forgetPassword'), findsOneWidget);
      switch (event) {
        case '忘记密码':
          await tap(t, key('server.forgetPassword'));
        case '转入后台':
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        case '清除会话':
          store.forgetRemotePasswords();
        case '更改时限':
          await store.savePreferences(const Preferences(sessionMinutes: 2));
          await store.savePreferences(const Preferences(sessionMinutes: 10));
        case '同指纹重新信任':
          await repo.forget(_a.service.pinKey);
          await repo.trust(_a.service.pinKey, 'pin');
        case '主机变更后还原':
          await repo.save([_b]);
          await repo.save([_a, _b]);
        case '握手失败':
          transport.fingerprint = 'wrong';
          await tap(t, key('server.connect'));
          expect(transport.channels, hasLength(1));
      }
      await t.pumpAndSettle();
      expect(key('server.forgetPassword'), findsNothing);
      await ask(t);
      await tap(t, find.text('取消'));
      expect(transport.calls, hasLength(event == '握手失败' ? 2 : 1));
    });
  }

  testWidgets('禁用缓存和切换到私钥均不提供记住密码选项', (t) async {
    final (transport, _) = await open(t, minutes: 0);
    transport.channels.single.end.complete();
    await t.pumpAndSettle();
    await ask(t);
    expect(key('auth.remember'), findsNothing);
    expect(find.textContaining('每次重连都需输入'), findsOneWidget);
    await tap(t, find.text('取消'));
    final store = t.widget<ServerWorkspace>(find.byType(ServerWorkspace)).store;
    await store.savePreferences(const Preferences(sessionMinutes: 5));
    await ask(t);
    await tap(t, key('auth.remember'));
    await tap(t, find.text('私钥'));
    expect(key('auth.remember'), findsNothing);
    await tap(t, find.text('密码'));
    expect(t.widget<CheckboxListTile>(key('auth.remember')).value, isFalse);
    await tap(t, find.text('取消'));
  });

  for (final size in [const Size(360, 740), const Size(1250, 800)]) {
    testWidgets('$size 非前台标签断线后用户须主动重新授权，其他终端继续工作且不重发输入', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final (transport, repo) = await open(t);
      final old = live(t);
      old.terminal.textInput('x');
      final dropped = transport.channels.single;
      dropped.events.add('previous-message');
      await t.pumpAndSettle();
      expect(old.terminal.buffer.getText(), contains('previous-message'));
      await tap(t, key('sessions.add'));
      await tap(t, key('server.host'));
      await tap(t, find.textContaining('b.test').last);
      await connect(t, 'second-secret');
      await t.pumpAndSettle();
      final sibling = transport.channels.last;
      sibling.events.add('other-tab');
      dropped.end.complete();
      await t.pumpAndSettle();
      await t.pump(const Duration(minutes: 1));
      expect(key('sessions.disconnected.1'), findsOneWidget);
      expect(dropped.closed, isTrue);
      expect(sibling.closed, isFalse);
      expect(live(t).terminal.buffer.getText(), contains('other-tab'));
      await tap(t, key('sessions.select.1'));
      expect(find.text('重新连接'), findsOneWidget);
      expect(find.textContaining('已断开 · test@a.test:22'), findsOneWidget);
      expect(find.byType(TerminalView), findsNothing);
      await ask(t);
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(transport.calls, hasLength(2));
      await connect(t, 'fresh-secret');
      await t.pumpAndSettle();
      expect(transport.calls, [
        ('a.test', 'first-secret'),
        ('b.test', 'second-secret'),
        ('a.test', 'fresh-secret')
      ]);
      final active = transport.channels.last;
      expect(active.reads, 0);
      expect(active.typed, isEmpty);
      expect(live(t).terminal.buffer.getText(),
          isNot(contains('previous-message')));
      expect(key('sessions.disconnected.1'), findsNothing);
      old.terminal.textInput('z');
      expect(dropped.typed, ['x']);
      expect(active.typed, isEmpty);
      live(t).terminal.textInput('y');
      expect(active.typed, ['y']);
      await tap(t, key('sessions.select.2'));
      expect(live(t).terminal.buffer.getText(), contains('other-tab'));
      expect(sibling.typed, isEmpty);
      final prefs = repo.preferences;
      expect(prefs.getKeys().map(prefs.get).join(), isNot(contains('-secret')));
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('取消后旧握手和旧目录晚到都不能接管新连接', (t) async {
    final (transport, _) = await open(t);
    final old = transport.channels.single;
    old.waiting = Completer<ServerDirectory>();
    await t.tap(find.text('文件'));
    await t.pump();
    expect(old.reads, 1);
    old.end.complete();
    await t.pumpAndSettle();
    final hold = transport.hold = Completer<void>();
    await connect(t, 'obsolete');
    expect(transport.channels, hasLength(2));
    final obsolete = transport.channels.last;
    final verify = transport.checks.last;
    await t.tap(key('server.cancel-opening'));
    await t.pumpAndSettle();
    expect(await verify('pin'), isFalse);
    await connect(t, 'approved');
    await t.pumpAndSettle();
    final latest = transport.channels.last;
    expect(latest, same(live(t).channel));
    hold.complete();
    old.waiting!.complete(const ServerDirectory(
        '/old', [ServerFile(name: 'stale.log', path: '/old/stale.log')]));
    await t.pumpAndSettle();
    expect(obsolete.closed, isTrue);
    expect(latest.closed, isFalse);
    expect(latest.typed, isEmpty);
    await tap(t, find.text('文件'));
    expect(find.text('stale.log'), findsNothing);
    expect(latest.reads, 1);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('认证框打开时撤销再信任相同指纹，旧口令不得交给传输层', (t) async {
    final (transport, repo) = await open(t);
    await tap(t, key('server.connect'));
    await ask(t);
    await t.enterText(find.byType(TextField).last, 'obsolete');
    await repo.forget(_a.service.pinKey);
    await repo.trust(_a.service.pinKey, 'pin');
    await t.tap(find.text('连接'));
    await t.pumpAndSettle();
    expect(transport.calls, [('a.test', 'first-secret')]);
    expect(find.byType(TerminalView), findsNothing);
    expect(find.textContaining('授权已撤销'), findsOneWidget);
    await connect(t, 'fresh');
    await t.pumpAndSettle();
    expect(transport.calls, [('a.test', 'first-secret'), ('a.test', 'fresh')]);
    expect(live(t).channel, same(transport.channels.last));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('已核对指纹但握手未结束时撤销重信，旧核验回调和迟到通道一并失效', (t) async {
    final (transport, repo) = await open(t);
    await tap(t, key('server.connect'));
    final hold = transport.hold = Completer<void>();
    addTearDown(() {
      if (!hold.isCompleted) hold.complete();
    });
    await connect(t, 'in-flight');
    expect(transport.channels, hasLength(2));
    final pending = transport.channels.last;
    final verify = transport.checks.last;
    expect(pending.closed, isFalse);
    await repo.forget(_a.service.pinKey);
    await repo.trust(_a.service.pinKey, 'pin');
    expect(await verify('pin'), isFalse);
    hold.complete();
    await t.pumpAndSettle();
    expect(pending.closed, isTrue);
    expect(pending.reads, 0);
    expect(pending.typed, isEmpty);
    expect(find.byType(TerminalView), findsNothing);
    expect(transport.calls, hasLength(2));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('复核握手结束前改变的信任，拒绝改动后仍返回的通道', (t) async {
    final (transport, repo) = await open(t);
    await tap(t, key('server.connect'));
    final hold = transport.hold = Completer<void>();
    await connect(t, 'in-flight');
    final pending = transport.channels.last;
    expect(pending.closed, isFalse);
    await repo.trust(_a.service.pinKey, 'rotated');
    hold.complete();
    await t.pumpAndSettle();
    expect(pending.closed, isTrue);
    expect(find.byType(TerminalView), findsNothing);
    expect(find.textContaining('主机指纹已改变', findRichText: true), findsOneWidget);
    await connect(t, 'wrong-pin');
    await t.pumpAndSettle();
    expect(transport.channels, hasLength(2));
    transport.fingerprint = 'rotated';
    await connect(t, 'new-pin');
    await t.pumpAndSettle();
    expect(live(t).channel, same(transport.channels.last));
    expect(transport.channels, hasLength(3));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('认证弹窗期间修改目标，拒绝使用旧凭据并要求显式选主机', (t) async {
    final (transport, repo) = await open(t);
    await tap(t, key('server.connect'));
    await ask(t);
    await t.enterText(find.byType(TextField).last, 'obsolete');
    final moved = ServerHost.fromJson({..._a.toJson(), 'user': 'different'});
    await repo.save([moved, _b]);
    await t.tap(find.text('连接'));
    await t.pumpAndSettle();
    expect(transport.calls, hasLength(1));
    expect(find.textContaining('主机配置已变更', findRichText: true), findsOneWidget);
    expect(t.widget<DropdownButton<String>>(key('server.host')).value, isNull);
    expect(t.widget<FilledButton>(key('server.connect')).onPressed, isNull);
    expect(find.text('重新连接'), findsNothing);
    expect(transport.calls, hasLength(1));
  });

  testWidgets('重新信任时旧弹窗不能覆盖另一个标签刚确认的新指纹', (t) async {
    final (transport, repo) = await open(t);
    await tap(t, key('server.connect'));
    final keyA = _a.service.pinKey;
    await repo.forget(keyA);
    await connect(t, 'new-authorization');
    expect(find.text('核对主机指纹'), findsOneWidget);
    await repo.trust(keyA, 'rotated');
    await t.tap(find.text('已核对，信任'));
    await t.pumpAndSettle();
    expect(repo.pins[keyA], 'rotated');
    expect(find.textContaining('主机指纹已改变', findRichText: true), findsOneWidget);
    expect(transport.channels, hasLength(1));
    expect(find.byType(TerminalView), findsNothing);
  });
}
