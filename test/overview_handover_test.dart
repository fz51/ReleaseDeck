import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_overview.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'widget_test.dart' show TestTransport;

Service _service(String id, String name, {bool strict = false}) => Service(
    name: name,
    instanceName: '节点$id',
    host: '$id.internal.test',
    user: 'private-user',
    root: '~/private/$id',
    healthUrl: 'https://$id.internal.test/health?token=private',
    verifyVersion: strict,
    logFile: '/var/log/private');

ReleaseItem _item(String name, String version, {String template = 'static'}) =>
    ReleaseItem(
        name: name,
        version: version,
        template: template,
        sha256: 'a' * 64,
        size: 10,
        fileName: 'private.zip');

Finder _key(String name) => find.byKey(ValueKey('overview.$name'));
Future<void> _tap(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder);
  await t.pumpAndSettle();
  await t.tap(finder);
  await t.pumpAndSettle();
}

Future<void> _search(WidgetTester t, String text) async {
  await t.scrollUntilVisible(_key('filter'), -300,
      scrollable: find.byType(Scrollable).first);
  await t.enterText(_key('filter'), text);
  await t.pumpAndSettle();
}

void main() {
  late Project project;
  late DeckStore store;
  late ProjectLink link;
  late TestTransport ssh;
  late List<Target> targets;
  final request = 'f' * 32;
  final first = Stage('生产', site: '甲客户', services: [
    _service('east', 'frontend'),
    _service('east-api', 'backend', strict: true),
  ]);
  final sites =
      Project('专用商城', stages: [first]).withAdditionalSite(first, '乙客户');
  final manifest = ReleaseManifest(
      project: '改名前的商城',
      projectId: sites.id,
      version: 'r99',
      items: [_item('frontend', 'v2'), _item('backend', 'v7')]);

  setUp(() async {
    project = sites.withStages([
      first,
      sites.stages.last.withServices([
        _service('west', 'frontend'),
        _service('west-api', 'backend', strict: true),
        _service('worker', 'automation'),
      ])
    ]);
    final raw = Deck(projects: [project]);
    final deck = Deck(projects: [
      project
    ], pins: {
      for (final target in raw.targets) target.service.pinKey: 'test-key',
    });
    targets = deck.targets.toList();
    SharedPreferences.setMockInitialValues({});
    store = DeckStore(await SharedPreferences.getInstance());
    await store.save(deck.withReceipt(targets[2], request));
    ssh = TestTransport();
    link = ProjectLink(
        store: store,
        transport: ssh,
        auth: (_) async => const Auth('secret-not-reported'),
        confirm: (_, __) async => fail('已固定测试主机'));
    ssh.respond = (r) {
      final index = targets.indexWhere((t) => r['target'] == t.identity);
      if (index == 4) {
        throw const TransportFailure('内部异常 password=private-value');
      }
      return {
        'ok': true,
        'current': ['v1', 'v7', 'v4', 'v7'][index],
        'sha256': (index == 3 ? 'b' : 'a') * 64,
        'runtime': ['http_ok', 'version_ok', 'version_ok', 'unhealthy'][index],
        'history': [
          {'error': 'private-event'}
        ],
        'revision': '9' * 32,
        if (r['action'] == 'logs') 'logs': 'PRIVATE-LOG internal.test',
      };
    };
  });
  tearDown(() {
    link.dispose();
    expect(
        ssh.calls.every((r) => const {'status', 'logs'}.contains(r['action'])),
        isTrue);
  });

  Future<void> open(WidgetTester t,
      {Size size = const Size(1280, 850), ReleaseManifest? package}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
        home: ProjectOverview(
            project: project, link: link, manifest: package ?? manifest)));
    await t.pumpAndSettle();
    expect(ssh.calls, isEmpty);
  }

  Future<void> query(WidgetTester t) async {
    await _tap(t, _key('refresh'));
    expect(ssh.calls, isEmpty);
    await _tap(t, find.text('开始查询'));
    expect(ssh.calls, hasLength(5));
    expect(ssh.calls[2]['lookupRequestId'], request);
    expect(store.load().receiptFor(targets[2]), request);
  }

  testWidgets('筛选只查询选中实例，按服务目标版本对比，未核实或不在包内均不混入', (t) async {
    await open(t);
    await _tap(t, _key('off-target'));
    expect(find.text('查询 0 个实例'), findsOneWidget);
    await _tap(t, _key('off-target'));
    await query(t);
    expect(find.textContaining('运行版本匹配 1'), findsOneWidget);
    expect(find.textContaining('与目标摘要不同'), findsOneWidget);
    await _tap(t, _key('off-target'));
    expect(find.text('查询 1 个实例'), findsOneWidget);
    expect(find.text('目标 v2 · 版本不同'), findsOneWidget);
    expect(find.text('#01'), findsOneWidget);
    expect(find.text('#02'), findsNothing);
    expect(find.text('生产 · 乙客户'), findsNothing);
    await _search(t, '甲客户 EAST.internal.test Frontend v1');
    expect(find.text('查询 1 个实例'), findsOneWidget);
    await _search(t, 'west');
    expect(find.text('查询 0 个实例'), findsOneWidget);
    await _tap(t, find.byTooltip('清空搜索'));
    expect(ssh.calls, hasLength(5));
    await _tap(t, _key('refresh'));
    expect(ssh.calls.last['target'], targets[0].identity);
    expect(ssh.calls, hasLength(6));
    await _tap(t, _key('off-target'));
    await _tap(t, find.text('仅异常'));
    expect(find.text('查询 2 个实例'), findsOneWidget);
    expect(find.text('生产 · 甲客户'), findsNothing);
    await _tap(t, find.text('仅待核对'));
    expect(find.text('查询 1 个实例'), findsOneWidget);
    expect(find.text('#03'), findsOneWidget);
    expect(find.text('待核对'), findsOneWidget);
    await _tap(t, _key('refresh'));
    expect(ssh.calls, hasLength(7));
    expect(ssh.calls.last['target'], targets[2].identity);
    expect(ssh.calls.last['lookupRequestId'], request);
    expect(store.load().receiptFor(targets[2]), request);
    expect(t.takeException(), isNull);
  });

  testWidgets('窄屏交接报告仅含当前可见范围，预览和取消均不复制，显式复制逐字一致', (t) async {
    String? copied;
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await open(t, size: const Size(390, 844));
    Future<String> preview() async {
      await _tap(t, _key('report'));
      return t.widget<Text>(_key('report.text')).data!;
    }

    final empty = await preview();
    expect(empty, contains('已查询 0'));
    expect(empty, contains('待核对 1'));
    expect(empty, contains('待查询'));
    await _tap(t, find.text('取消'));
    expect(copied, isNull);
    await query(t);
    await _tap(t, find.text('记录与日志').first);
    await _tap(t, find.text('查看日志'));
    expect(ssh.calls, hasLength(6));
    expect(ssh.calls.last['action'], 'logs');
    expect(
        find.textContaining('PRIVATE-LOG', findRichText: true), findsWidgets);
    final report = await preview();
    expect(report, contains('当前范围 5 / 5'));
    expect(report, contains('异常 2 · 待核对 1 · 运行版本匹配 1'));
    expect(report, contains('已对比目标 3 · 部署版本不同 1'));
    expect(report, contains('记录 v1 · 目标 v2（不同） · HTTP 正常'));
    expect(report, contains('记录 v7 · 目标 v7 · 运行版本匹配'));
    expect(report, contains('#03 服务 1 · 待核对'));
    expect(report, contains('环境 1 · 现场 2'));
    expect(report, contains('查询失败'));
    for (final secret in [
      'private',
      'internal',
      'token',
      'test-key',
      'secret',
      'password',
      '内部异常',
      '专用商城',
      '甲客户',
      '乙客户',
      '节点',
      'frontend',
      'backend',
      'v4',
      request,
      'a' * 64,
      '9' * 32,
      '~/'
    ]) {
      expect(report.toLowerCase(), isNot(contains(secret)));
    }
    await _tap(t, find.text('取消'));
    expect(copied, isNull);
    await _search(t, '#03');
    final filtered = await preview();
    expect(filtered, contains('当前范围 1 / 5'));
    expect(filtered, contains('#03 服务 1 · 待核对'));
    expect(filtered, isNot(contains('#01')));
    expect(filtered, isNot(contains('现场 1')));
    expect(copied, isNull);
    await _tap(t, _key('report.copy'));
    expect(copied, filtered);
    expect(ssh.calls, hasLength(6));
    expect(t.takeException(), isNull);
  });

  testWidgets('旧版 HTTP 就绪、未发布、远端处理中和未核实状态分开，报告不透传可疑版本', (t) async {
    await store.save(store.load().withReceipt(targets[2], null));
    ssh.respond = (r) {
      final i = targets.indexWhere((t) => t.identity == r['target']);
      return {
        'ok': true,
        'current': ['', 'v7', '10.0.0.2', 'v3', 'token_secret.key'][i],
        'runtime': [
          'unverified',
          'http_ok',
          'unverified',
          'version_ok',
          'untrusted_runtime'
        ][i],
        'busy': i == 3,
        'logs': 'secret',
        'error': 'internal-error'
      };
    };
    await open(t);
    await _tap(t, _key('refresh'));
    await _tap(t, find.text('开始查询'));
    await _tap(t, _key('report'));
    final report = t.widget<Text>(_key('report.text')).data!;
    expect(report, contains('运行版本匹配 0'));
    expect(report, contains('HTTP 正常 · 运行版本未核实'));
    expect(report, contains('尚未发布'));
    expect(report, contains('待核对 1'));
    expect(report, contains('部署版本不同 2'));
    expect(report, contains('版本已隐藏'));
    for (final secret in [
      'token',
      'secret',
      '10.0.0.2',
      'v3',
      'untrusted_runtime',
      'internal-error'
    ]) {
      expect(report, isNot(contains(secret)));
    }
    await _tap(t, find.text('取消'));
    await _tap(t, _key('off-target'));
    expect(find.text('查询 2 个实例'), findsOneWidget);
  });

  for (final differentProject in [true, false]) {
    testWidgets('同名项目标识不同或服务模板不符不对比 $differentProject', (t) async {
      await open(t,
          package: ReleaseManifest(
              project: project.name,
              projectId: differentProject ? 'd' * 32 : project.id,
              version: 'v2',
              items: [
                _item('frontend', 'v2',
                    template: differentProject ? 'static' : 'jar')
              ]));
      expect(_key('off-target'), findsNothing);
      expect(ssh.calls, isEmpty);
    });
  }
}
