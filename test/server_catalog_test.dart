import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';
import 'server_workspace_test.dart' show first, second;

class _Wire implements ServerSession, TerminalChannel {
  final keys = <String>[];
  bool closed = false;
  @override
  Stream<String> get output => const Stream.empty();
  @override
  Future<void> get done => Completer<void>().future;
  @override
  void input(String data) => keys.add(data);
  @override
  void resize(int columns, int rows, int pw, int ph) {}
  @override
  void send(String line) => fail('不应发送命令');
  @override
  void interrupt() => fail('不应中断');
  @override
  Future<ServerDirectory> list(String path) async => fail('不应读取目录');
  @override
  Future<String> read(String path) async => fail('不应读取文件');
  @override
  void close() {
    closed = true;
  }
}

class _Transport extends ServerTransport {
  final sessions = <_Wire>[];
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(host.id, first.id);
    expect(await verify('mock-fingerprint'), isTrue);
    final session = _Wire();
    sessions.add(session);
    return session;
  }
}

Finder _key(String key) => find.byKey(ValueKey(key));
Future<void> _tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ServerRepository repo;
  late DeckStore store;
  late SharedPreferences prefs;
  ServerCatalog catalog() => ServerCatalog(repo, store);
  setUp(() async {
    SharedPreferences.setMockInitialValues({
      ServerRepository.hostKey: jsonEncode([first, second]),
      ServerRepository.pinKey:
          jsonEncode({first.service.pinKey: 'mock-fingerprint'})
    });
    prefs = await SharedPreferences.getInstance();
    repo = ServerRepository(prefs);
    store = DeckStore(prefs);
  });

  test('置顶仅写摘要，改名保留，换账号或原标识重建均不复用，旧面板不能修改新定义', () async {
    final old = prefs.getString(ServerRepository.hostKey);
    final start = catalog();
    await start.toggle(start.hosts.last);
    await prefs.reload();
    expect(catalog().search('').first.host.id, second.id);
    expect(prefs.getString(ServerRepository.hostKey), old);
    final data = prefs.getString(ServerCatalog.key)!;
    for (final value in [
      second.id,
      second.name,
      second.host,
      second.user,
      'mock-fingerprint'
    ]) {
      expect(data, isNot(contains(value)));
    }
    final stale = catalog();
    final renamed = ServerHost.fromJson({...second.toJson(), 'name': '新名称'});
    await repo.save([first, renamed]);
    expect(catalog().search('', pinnedOnly: true).single.host.name, '新名称');
    await expectLater(stale.checked(stale.hosts.last), throwsFormatException);
    final before = catalog();
    await repo.save([
      first,
      ServerHost.fromJson({...second.toJson(), 'user': 'another'})
    ]);
    await expectLater(before.toggle(before.hosts.last), throwsFormatException);
    expect(catalog().search('', pinnedOnly: true), isEmpty);
    await repo.save([first, second]);
    expect(catalog().search('', pinnedOnly: true), isEmpty);
    final next = catalog();
    await next.toggle(next.hosts.last);
    await repo.save([first]);
    await repo.save([first, second]);
    expect(catalog().search('', pinnedOnly: true), isEmpty);
    await catalog().toggle(catalog().hosts.first);
    await repo.forget(first.service.pinKey);
    await repo.trust(first.service.pinKey, 'mock-fingerprint');
    expect(catalog().search('', pinnedOnly: true), isEmpty);
  });
  test('按登录端点合并项目，保留多现场关键字，完整身份不同不共享置顶', () async {
    const other = Service(
        name: '独立应用', user: 'jobs', host: 'web.example.test', root: '~/jobs');
    final stage = Stage('测试', site: '甲现场', services: [second.service, other]);
    final p = Project('示例商城', stages: [stage]).withAdditionalSite(stage, '乙现场');
    final project = p.withStages([
      stage,
      p.stages.last.withServices([second.service])
    ]);
    await store.save(Deck(projects: [project]));
    final list = catalog();
    expect(list.hosts, hasLength(3));
    expect(list.search('乙现场 商城 OPS Web').single.host.id, second.id);
    expect(
        list.search('甲现场 jobs').single.host.service.endpoint, other.endpoint);
    await list.toggle(list.search('乙现场').single);
    await repo.save([first]);
    expect(catalog().search('乙现场', pinnedOnly: true), isEmpty);
    final changed = catalog();
    await changed.toggle(changed.search('乙现场').single);
    await store.save(Deck(projects: [
      Project(project.name, id: 'd' * 32, stages: project.stages)
    ]));
    expect(catalog().search('', pinnedOnly: true), isEmpty);
  });

  test('首次信任绑定已置顶主机，更换指纹即撤销且不随原指纹恢复', () async {
    await catalog().toggle(catalog().hosts.last);
    await repo.trust(second.service.pinKey, 'fp-first');
    expect(catalog().search('', pinnedOnly: true).single.host.id, second.id);
    expect(prefs.getString(ServerCatalog.key), isNot(contains('fp-first')));
    await repo.trust(second.service.pinKey, 'fp-replaced');
    await repo.trust(second.service.pinKey, 'fp-first');
    expect(catalog().search('', pinnedOnly: true), isEmpty);
  });

  test('损坏置顶不覆盖任何已有连接和信任数据', () async {
    await prefs.setString(ServerCatalog.key, 'broken');
    final original = prefs.getString(ServerRepository.hostKey);
    expect(catalog, throwsFormatException);
    expect(prefs.getString(ServerCatalog.key), 'broken');
    expect(prefs.getString(ServerRepository.hostKey), original);
    expect(repo.pins[first.service.pinKey], 'mock-fingerprint');
  });

  for (final size in [const Size(360, 640), const Size(1280, 720)]) {
    testWidgets('$size 主机簿独占搜索焦点，选择后仅新开标签，切换与删除不影响原会话', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final transport = _Transport();
      await t.pumpWidget(MaterialApp(
          home: ServerWorkspace(store: store, transport: transport)));
      await t.pumpAndSettle();
      await t.tap(_key('server.connect'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      await t.enterText(find.byType(TextField).last, 'test-only-password');
      await t.tap(find.text('连接'));
      await t.pumpAndSettle();
      final firstSession = transport.sessions.single;
      expect(find.byType(TerminalView), findsOneWidget);
      await _tap(t, _key('sessions.catalog'));
      final search = _key('catalog.search');
      expect(
          t
              .widget<EditableText>(find.descendant(
                  of: search, matching: find.byType(EditableText)))
              .focusNode
              .hasFocus,
          isTrue);
      await t.enterText(search, 'OPS WEB.example');
      await t.pumpAndSettle();
      expect(_key('catalog.open.${first.id}'), findsNothing);
      await _tap(t, _key('catalog.pin.${second.id}'));
      expect(catalog().search('', pinnedOnly: true).single.host.id, second.id);
      await t.enterText(search, 'WEB.example');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pumpAndSettle();
      String? selected() =>
          t.widget<DropdownButton<String>>(_key('server.host')).value;
      expect(selected(), second.id);
      expect(transport.sessions, hasLength(1));
      expect(firstSession.keys, isEmpty);
      expect(firstSession.closed, isFalse);
      await _tap(t, _key('sessions.catalog'));
      await _tap(t, _key('catalog.recent'));
      expect(_key('catalog.open.${second.id}'), findsOneWidget);
      expect(_key('catalog.open.${first.id}'), findsNothing);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(search, findsNothing);
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
      expect(find.byType(TerminalView), findsOneWidget);
      expect(firstSession.keys, isEmpty);
      await repo.save([first]);
      await _tap(t, _key('sessions.select.2'));
      expect(selected(), first.id);
      expect(find.textContaining(second.host), findsNothing);
      expect(firstSession.closed, isFalse);
      expect(transport.sessions, hasLength(1));
      final saved =
          jsonEncode(prefs.getKeys().map((k) => prefs.get(k)).toList());
      expect(saved, isNot(contains('test-only-password')));
      expect(saved, isNot(contains('WEB.example')));
      await t.pumpWidget(const SizedBox.shrink());
      expect(firstSession.closed, isTrue);
      expect(t.takeException(), isNull);
    });
  }
}
