import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/dialogs.dart';
import 'package:releasedeck/project_overview.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/service_form.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'widget_test.dart' show TestTransport, setup;

const origin = Stage('生产', site: '华东', services: [
  Service(
      name: 'api',
      host: 'east.test',
      user: 'ops',
      root: '~/east',
      logFile: '/logs/east')
]);
const initial = Project('批次', stages: [origin]);
Project sites() {
  final next = initial.withAdditionalSite(origin, '华南');
  return next.withStages([
    origin,
    next.stages.last.withServices(const [
      Service(
          name: 'api',
          host: 'south.test',
          user: 'ops',
          root: '~/south',
          logFile: '/logs/south')
    ])
  ]);
}

Finder key(String name) => find.byKey(ValueKey(name));
Future<void> tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pump();
  await t.tap(f);
  await t.pump();
  await t.pump(const Duration(milliseconds: 420));
  await t.pump();
}

void size(WidgetTester t, Size v) {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = v;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
}

void main() {
  testWidgets('工作台从项目页面新增独立生产现场和实例，返回仍选中该现场，原实例绑定不变', (t) async {
    final transport = TestTransport();
    const deck = Deck(projects: [initial]);
    final store = await setup(t, const Size(1280, 720), deck, transport);
    await store.save(deck);
    await tap(t, key('project.open'));
    await tap(t, key('batch.add-site'));
    await t.enterText(key('site.name'), '华东');
    await tap(t, key('site.save'));
    expect(find.textContaining('同名现场'), findsWidgets);
    await t.enterText(key('site.name'), '华南');
    await tap(t, key('site.save'));
    final site = store.load().projects.single.stages.last;
    expect(site.name, '生产');
    expect(site.site, '华南');
    expect(site.protected, isTrue);
    expect(site.services, isEmpty);
    expect(find.textContaining('生产 · 华南'), findsWidgets);
    await tap(t, key('batch.add-instance'));
    for (final e in {
      'name': 'api',
      'host': 'south.test',
      'user': 'ops',
      'root': '~/south'
    }.entries) {
      final input = key('service.${e.key}');
      await t.ensureVisible(input);
      await t.enterText(input, e.value);
      await t.pump();
    }
    await tap(t, find.text('保存服务'));
    final targets = store.load().targets.toList();
    expect(targets, hasLength(2));
    expect(targets.first.identity, deck.targets.single.identity);
    expect(targets.last.identity, isNot(targets.first.identity));
    expect(targets.last.service.host, 'south.test');
    await t.pageBack();
    await t.pumpAndSettle();
    expect(find.textContaining('south.test'), findsWidgets);
    await tap(t, key('site.select'));
    await tap(t, find.text('华东').last);
    expect(find.textContaining('east.test'), findsWidgets);
    expect(find.textContaining('south.test'), findsNothing);
    expect(transport.calls, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('同一 SSH 登录端点切换客户必须重新认证，保留已验证的主机指纹', (t) async {
    final ssh = TestTransport();
    final current = sites();
    final next = current.withStages([
      origin,
      current.stages.last.withServices(const [
        Service(name: 'api', host: 'east.test', user: 'ops', root: '~/south')
      ])
    ]);
    final deck =
        Deck(projects: [next], pins: const {'east.test:22': 'test-key'});
    final store = await setup(t, const Size(1280, 720), deck, ssh);
    await store.save(deck);
    await tap(t, find.text('连接并查看'));
    await t.enterText(find.byType(TextField), 'isolated-session-a');
    await tap(t, find.text('连接'));
    await t.pumpAndSettle();
    expect(ssh.calls.single['root'], '~/east');
    await tap(t, key('site.select'));
    await tap(t, find.text('华南').last);
    await tap(t, find.text('连接并查看'));
    expect(find.text('连接服务器'), findsOneWidget);
    expect(ssh.calls, hasLength(1));
    await t.enterText(find.byType(TextField), 'isolated-session-b');
    await tap(t, find.text('连接'));
    await t.pumpAndSettle();
    expect(ssh.calls.last['root'], '~/south');
    expect(t.takeException(), isNull);
  });

  testWidgets('跨现场参考只复用逻辑服务，单实例回退须确认完整生产现场', (t) async {
    size(t, const Size(390, 844));
    final project = sites();
    final dest = project.stages.last;
    final template = project.stages.first.services.single;
    final target = Target(project, dest, dest.services.single);
    String? confirmed;
    await t.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (ctx) => Column(children: [
                      TextButton(
                          onPressed: () => editService(
                              ctx, Deck(projects: [project]), dest,
                              template: template),
                          child: const Text('参考')),
                      TextButton(
                          onPressed: () async {
                            confirmed = await confirmChange(
                                ctx, target, 'v2', 'v1', null);
                          },
                          child: const Text('回退')),
                    ])))));
    await tap(t, find.text('参考'));
    for (final name in ['host', 'user', 'root', 'logFile']) {
      expect(
          t.widget<TextField>(key('service.$name')).controller!.text, isEmpty);
    }
    expect(t.widget<TextField>(key('service.name')).controller!.text,
        template.name);
    await tap(t, find.text('取消'));
    await tap(t, find.text('回退'));
    await t.enterText(find.byType(TextFormField), '生产');
    await tap(t, find.text('确认回退'));
    expect(confirmed, isNull);
    expect(find.text('环境或现场名不一致'), findsOneWidget);
    await t.enterText(find.byType(TextFormField), '生产 · 华南');
    await tap(t, find.text('确认回退'));
    expect(confirmed, 'v1');
    expect(t.takeException(), isNull);
  });

  for (final viewport in [const Size(360, 720), const Size(1280, 720)]) {
    testWidgets('$viewport 总览主动查验、逐现场状态、日志和筛选互不污染，不触发发布', (t) async {
      size(t, viewport);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      final p = sites();
      await store.save(Deck(projects: [p]));
      final transport = TestTransport();
      final auth = <String>[];
      transport.respond = (r) {
        final east = r['root'] == '~/east';
        return {
          'ok': true,
          'revision': '1' * 32,
          'current': east ? 'v2' : 'v1',
          'history': [],
          'runtime': east ? 'version_ok' : 'version_mismatch',
          if (r['action'] == 'logs')
            'logs': '${east ? "east" : "south"} marker token=private-value'
        };
      };
      final link = ProjectLink(
          store: store,
          transport: transport,
          auth: (s) async {
            auth.add(s.host);
            return const Auth('test-placeholder');
          },
          confirm: (_, __) async => true);
      addTearDown(link.dispose);
      await t.pumpWidget(
          MaterialApp(home: ProjectOverview(project: p, link: link)));
      await t.pumpAndSettle();
      expect(transport.calls, isEmpty);
      await tap(t, key('overview.refresh'));
      await tap(t, find.text('取消'));
      expect(transport.calls, isEmpty);
      await tap(t, key('overview.refresh'));
      await tap(t, find.text('开始查询'));
      expect(auth, ['east.test', 'south.test']);
      expect(transport.calls.map((r) => r['action']), ['status', 'status']);
      expect(find.text('运行版本匹配'), findsOneWidget);
      expect(find.textContaining('实例版本不同'), findsNothing);
      expect(find.text('运行版本缺失或不匹配'), findsOneWidget);
      await tap(t, find.text('异常与待核对'));
      expect(find.text('生产 · 华东'), findsNothing);
      expect(find.text('生产 · 华南'), findsOneWidget);
      await tap(t, find.text('记录与日志'));
      await tap(t, find.text('查看日志'));
      expect(transport.calls.last['root'], '~/south');
      expect(find.textContaining('south marker', findRichText: true),
          findsWidgets);
      expect(find.textContaining('private-value', findRichText: true),
          findsNothing);
      await t.enterText(key('overview.filter'), 'east.test');
      await t.pumpAndSettle();
      expect(find.textContaining('south marker', findRichText: true),
          findsNothing);
      await tap(t, find.text('异常与待核对'));
      expect(find.text('生产 · 华东'), findsOneWidget);
      expect(transport.calls.map((r) => r['action']),
          ['status', 'status', 'logs']);
      // 另一端开始变更，修订号还没变。读取日志必须让原有就绪标记失效。
      final reply = transport.respond!;
      transport.respond =
          (req) => {...reply(req), 'ok': false, 'pending': true, 'busy': false};
      await tap(t, find.text('记录与日志'));
      await tap(t, find.text('查看日志'));
      expect(find.text('待核对'), findsWidgets);
      expect(find.text('运行版本匹配'), findsNothing);
      expect(find.textContaining('就绪 0'), findsWidgets);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('总览仅对同现场同服务提示实例版本与摘要差异，可用摘要定位', (t) async {
    size(t, const Size(1280, 900));
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    const stage = Stage('测试', site: '甲', services: [
      Service(
          name: 'web',
          host: 'a.test',
          user: 'deploy',
          root: '~/web',
          instanceName: '东'),
      Service(
          name: 'web',
          host: 'b.test',
          user: 'deploy',
          root: '~/web',
          instanceName: '西')
    ]);
    const project = Project('商店', stages: [stage]);
    await store.save(const Deck(projects: [project]));
    final ssh = TestTransport();
    var split = true;
    ssh.respond = (r) {
      final east = r['target'] ==
          const Target(
                  project,
                  stage,
                  Service(
                      name: 'web',
                      host: 'a.test',
                      user: 'deploy',
                      root: '~/web',
                      instanceName: '东'))
              .identity;
      return {
        'ok': true,
        'current': east && split ? 'v1' : 'v2',
        'sha256': (east ? 'a' : 'b') * 64,
        'revision': '6' * 32,
        'runtime': 'http_ok',
        'history': []
      };
    };
    final link = ProjectLink(
        store: store,
        transport: ssh,
        auth: (_) async => const Auth('test-only'),
        confirm: (_, __) async => true);
    addTearDown(link.dispose);
    await t.pumpWidget(
        MaterialApp(home: ProjectOverview(project: project, link: link)));
    for (final label in ['实例版本不同', '同版摘要不同']) {
      await tap(t, key('overview.refresh'));
      await tap(t, find.text('开始查询'));
      expect(find.textContaining(label), findsNWidgets(2));
      split = false;
    }
    await tap(t, find.text('异常与待核对'));
    await t.enterText(key('overview.filter'), 'aaaaaaa');
    await t.pumpAndSettle();
    expect(find.textContaining('deploy@a.test'), findsOneWidget);
    expect(find.textContaining('deploy@b.test'), findsNothing);
    expect(ssh.calls, hasLength(4));
    expect(t.takeException(), isNull);
  });

  testWidgets('项目页检查状态保留本机待核对请求并查询原编号，不把就绪等同于已核对', (t) async {
    size(t, const Size(1280, 900));
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    const deck = Deck(projects: [initial], pins: {'east.test:22': 'test-key'});
    final req = 'f' * 32;
    await store.save(deck.withReceipt(deck.targets.single, req));
    final ssh = TestTransport();
    ssh.respond = (_) => {
          'ok': true,
          'current': 'v1',
          'runtime': 'http_ok',
          'revision': '1' * 32,
          'history': []
        };
    await t.pumpWidget(MaterialApp(
        home: ProjectPage(
            project: initial, stage: origin, store: store, transport: ssh)));
    await t.pumpAndSettle();
    await tap(t, find.text('查询全部实例'));
    await t.enterText(find.byType(TextField), 'testing-only');
    await tap(t, find.text('连接'));
    await t.pumpAndSettle();
    expect(ssh.calls.single['action'], 'status');
    expect(ssh.calls.single['lookupRequestId'], req);
    expect(find.textContaining('本机请求待核对'), findsOneWidget);
    expect(find.textContaining('HTTP 正常'), findsNothing);
    expect(store.load().receiptFor(deck.targets.single), req);
    expect(t.takeException(), isNull);
  });

  testWidgets('窄屏从项目进入总览，选中另一个现场后保留当前上下文', (t) async {
    size(t, const Size(365, 720));
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    final p = sites();
    await store.save(Deck(projects: [p]));
    final transport = TestTransport();
    String? site;
    await t.pumpWidget(MaterialApp(
        home: ProjectPage(
            project: p,
            stage: p.stages.first,
            store: store,
            transport: transport,
            onScope: (s, _) => site = s.site)));
    await t.pumpAndSettle();
    await tap(t, key('batch.overview'));
    await tap(t, find.text('进入此目标').last);
    expect(site, '华南');
    expect(find.textContaining('生产 · 华南'), findsWidgets);
    expect(transport.calls, isEmpty);
    expect(t.takeException(), isNull);
  });
}
