import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

const dev =
    Service(name: '站点', host: 'host.test', user: 'release', root: '~/site-dev');
const prod = Service(
    name: '站点', host: 'host.test', user: 'release', root: '~/site-prod');
const project = Project('商品', stages: [
  Stage('开发', services: [dev]),
  Stage('生产', protected: true, services: [prod])
]);

/// 使用固定状态验证人机确认和请求路由，另有真实 SSH 集成测试。
class TestTransport extends SshTransport {
  final List<Json> calls = [];
  String fingerprint = 'test-key';
  Json Function(Json request)? respond;
  @override
  Future<Json> run(
      {required String host,
      required int port,
      required String user,
      required String password,
      required Future<bool> Function(String fingerprint) verify,
      required Json request,
      String? privateKey,
      String? localPath,
      String? expectedSha256,
      FutureOr<void> Function()? onDispatch,
      void Function(double)? progress}) async {
    if (!await verify(fingerprint)) throw const TransportFailure('拒绝未知指纹');
    await onDispatch?.call();
    calls.add(request);
    if (respond != null) return respond!(request);
    return {
      'ok': true,
      'revision': 'a' * 32,
      'current': request['action'] == 'rollback' ? 'v1' : 'v2',
      'previous': 'v1',
      'history': [],
      if (request['action'] == 'logs') 'logs': 'site healthy'
    };
  }
}

void main() {
  test('名称、端口、服务冲突与配置持久化', () {
    final saved = Deck.parse(jsonEncode(const Deck(projects: [project])));
    final targets = saved.targets.toList();
    expect(targets.length, 2);
    expect(targets[0].identity, isNot(targets[1].identity));
    expect(targets[1].stage.protected, isTrue);
    expect(targets[1].identity,
        const Target(project, projectStage, prod).identity);
    expect(dev.conflicts(prod), isFalse);
    expect(
        dev.conflicts(const Service(
            name: 'api',
            host: 'HOST.test',
            user: 'release',
            root: '~/site-dev/releases/')),
        isTrue);
    expect(labelError('TEST', ['test']), isNotNull);
    expect(versionError('../prod'), isNotNull);
    expect(versionError('v1.0.2-rc1'), isNull);
    expect(requestId(), isNot(requestId()));
  });
  for (final size in [const Size(360, 700), const Size(1200, 780)]) {
    testWidgets('$size 下新建项目与自定义受保护环境', (tester) async {
      final store = await setup(tester, size, const Deck(), TestTransport());
      await tap(tester, '新建项目');
      await tester.enterText(find.byType(TextFormField), '电商');
      await tap(tester, '创建');
      for (final e in ['开发', '测试', '灰度', '生产']) {
        expect(find.text(e), findsOneWidget);
      }
      await tap(tester, '灰度');
      expect(find.text('为灰度环境添加服务'), findsOneWidget);
      await tester.tap(find.byTooltip('新建环境'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '验收');
      await tap(tester, '操作保护');
      await tap(tester, '创建');
      expect(find.text('为验收环境添加服务'), findsOneWidget);
      final created = store.load().projects.single;
      expect(created.id, matches(RegExp(r'^[a-f0-9]{32}$')));
      expect(created.id, isNot(const Project('电商').id));
      expect(store.load().projects.single.id, created.id);
      final stages = created.stages;
      expect(stages.map((v) => v.protected), [false, false, true, true, true]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('从工作台进入同一 SSH 端点的生产实例，不自动连接或沿用发布认证', (t) async {
    final ssh = TestTransport();
    final deck =
        const Deck(projects: [project]).withPin(prod.pinKey, ssh.fingerprint);
    final store = await setup(t, const Size(1280, 800), deck, ssh);
    await store.save(deck);
    await tap(t, '生产');
    await tap(t, '连接并查看');
    await t.enterText(find.byType(TextField), 'only-for-workbench');
    await tap(t, '连接');
    expect(ssh.calls.single['root'], prod.root);
    await t.tap(find.byTooltip('管理配置'));
    await t.pumpAndSettle();
    await tap(t, '打开此主机终端');
    expect(find.text('商品 / 生产 / 站点'), findsOneWidget);
    expect(find.textContaining(prod.root), findsOneWidget);
    expect(find.textContaining(dev.root), findsNothing);
    expect(find.text('连接服务器'), findsOneWidget);
    expect(find.text('only-for-workbench'), findsNothing);
    await t.pageBack();
    await t.pumpAndSettle();
    expect(find.text('回退'), findsNothing);
    await tap(t, '连接并查看');
    expect(find.byType(TextField), findsOneWidget);
    expect(ssh.calls, hasLength(1));
    expect(t.takeException(), isNull);
  });

  testWidgets('切换后强制重查，生产回退校验环境名、当前版本与目标版本', (tester) async {
    final ssh = TestTransport();
    final store = await setup(
        tester, const Size(390, 844), const Deck(projects: [project]), ssh);
    await tap(tester, '连接并查看');
    await tester.enterText(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.byType(EditableText)),
        'not-persisted');
    await tap(tester, '连接');
    await tap(tester, '已核对，信任');
    expect(ssh.calls.single['root'], dev.root);
    expect(jsonEncode(store.load()), isNot(contains('not-persisted')));
    await tap(tester, '生产');
    expect(find.text('发布新版本'), findsNothing);
    await tap(tester, '连接并查看');
    await tap(tester, '回退');
    await tester.enterText(find.byType(TextFormField), '开发');
    await tap(tester, '确认回退');
    expect(find.text('环境名不一致'), findsOneWidget);
    expect(ssh.calls.length, 2);
    await tester.enterText(find.byType(TextFormField), '生产');
    await tap(tester, '确认回退');
    final request = ssh.calls.last;
    expect(request['root'], prod.root);
    expect(request['expected'], 'v2');
    expect(request['expectedRevision'], 'a' * 32);
    expect(request['version'], 'v1');
    expect(request['action'], 'rollback');
    ssh.fingerprint = 'different';
    await tester.tap(find.byTooltip('刷新状态'));
    await tester.pumpAndSettle();
    expect(find.textContaining('指纹已改变', findRichText: true), findsOneWidget);
    expect(ssh.calls.length, 3);
    expect(tester.takeException(), isNull);
  });

  testWidgets('生产回退断线后只读核对原请求，切换环境不串用，下一次确认采用最新修订', (tester) async {
    final ssh = TestTransport();
    await setup(
        tester,
        const Size(390, 844),
        const Deck(projects: [project]).withPin(prod.pinKey, ssh.fingerprint),
        ssh);
    Future<void> login() async {
      await tap(tester, '连接并查看');
      await tester.enterText(find.byType(TextField), 'test-password');
      await tap(tester, '连接');
    }

    Future<void> rollback() async {
      await tap(tester, '回退');
      await tester.enterText(find.byType(TextFormField), '生产');
      await tap(tester, '确认回退');
    }

    await tap(tester, '生产');
    await login();
    ssh.respond = (_) => throw const TransportFailure('响应丢失');
    await rollback();
    final lost = ssh.calls.last;
    expect(find.textContaining('请先刷新状态', findRichText: true), findsOneWidget);
    expect(find.textContaining(lost['requestId'], findRichText: true),
        findsOneWidget);
    expect(find.text('发布新版本'), findsNothing);
    expect(find.text('回退'), findsNothing);
    expect(find.text('重新查询'), findsOneWidget);

    ssh.respond = null;
    await tap(tester, '开发');
    await login();
    expect(ssh.calls.last['root'], dev.root);
    expect(ssh.calls.last.containsKey('lookupRequestId'), isFalse);
    expect(find.textContaining(lost['requestId'], findRichText: true),
        findsNothing);

    // 维护其他环境的配置时不能清掉生产环境仍待核对的请求。
    await tester.tap(find.byTooltip('管理配置'));
    await tester.pumpAndSettle();
    await tap(tester, '移除当前服务');
    await tap(tester, '从本机移除');
    expect(find.text('为开发环境添加服务'), findsOneWidget);

    await tap(tester, '生产');
    // 另一台设备已再次切换，不能按当前版本推测断线前的结果。
    final refreshed = {
      'ok': true,
      'current': 'v3',
      'previous': 'v1',
      'revision': 'b' * 32,
      'history': [],
    };
    ssh.respond = (_) => refreshed;
    await login();
    expect(ssh.calls.last['lookupRequestId'], lost['requestId']);
    expect(
        find.textContaining('尚未查到断线前的请求', findRichText: true), findsOneWidget);
    ssh.respond = (_) => {
          ...refreshed,
          'queriedChange': {
            'requestId': lost['requestId'],
            'action': 'rollback',
            'version': 'v1',
            'ok': true
          },
        };
    await tester.tap(find.byTooltip('刷新状态'));
    await tester.pumpAndSettle();
    expect(ssh.calls.last['lookupRequestId'], lost['requestId']);
    expect(find.textContaining('断线前的回退 v1 成功', findRichText: true),
        findsOneWidget);
    expect(ssh.calls.map((c) => c['action']),
        ['status', 'rollback', 'status', 'status', 'status']);
    ssh.respond = null;
    await rollback();
    final fresh = ssh.calls.last;
    expect(fresh['root'], prod.root);
    expect(fresh['requestId'], isNot(lost['requestId']));
    expect(fresh.containsKey('lookupRequestId'), isFalse);
    expect(fresh['expectedRevision'], 'b' * 32);
    expect(fresh['expected'], 'v3');
    expect(fresh['version'], 'v1');
    expect(tester.takeException(), isNull);
  });
}

const projectStage = Stage('生产', protected: true, services: [prod]);
Future<DeckStore> setup(
    WidgetTester tester, Size size, Deck deck, TestTransport transport) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({});
  final store = DeckStore(await SharedPreferences.getInstance());
  await tester.pumpWidget(
      ReleaseDeck(store: store, initial: deck, transport: transport));
  await tester.pumpAndSettle();
  return store;
}

Future<void> tap(WidgetTester tester, String text) async {
  final item = ['开发', '灰度', '生产'].contains(text)
      ? find.widgetWithText(ChoiceChip, text)
      : find.text(text);
  await tester.ensureVisible(item);
  await tester.tap(item);
  await tester.pumpAndSettle();
}
