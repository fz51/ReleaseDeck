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
      void Function(double)? progress}) async {
    if (!await verify(fingerprint)) throw const TransportFailure('拒绝未知指纹');
    calls.add(request);
    return {
      'ok': true,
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
      final stages = store.load().projects.single.stages;
      expect(stages.map((v) => v.protected), [false, false, true, true, true]);
      expect(tester.takeException(), isNull);
    });
  }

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
    expect(request['version'], 'v1');
    expect(request['action'], 'rollback');
    ssh.fingerprint = 'different';
    await tester.tap(find.byTooltip('刷新状态'));
    await tester.pumpAndSettle();
    expect(find.textContaining('指纹已改变', findRichText: true), findsOneWidget);
    expect(ssh.calls.length, 3);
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
  final item = ['灰度', '生产'].contains(text)
      ? find.widgetWithText(ChoiceChip, text)
      : find.text(text);
  await tester.ensureVisible(item);
  await tester.tap(item);
  await tester.pumpAndSettle();
}
