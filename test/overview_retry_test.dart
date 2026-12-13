import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_overview.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'widget_test.dart' show TestTransport;

Finder _key(String id) => find.byKey(ValueKey('overview.$id'));

Future<void> _tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

Future<void> _select(WidgetTester t, String menu, String label) async {
  await _tap(t, _key(menu));
  await _tap(t, find.text(label).last);
}

Service _node(int i) => Service(
    // 故意复用端点和服务名，用独立目录核对每次实际查询的目标。
    name: i == 1 ? 'cache' : 'api',
    host: i == 1 ? 'cache.test' : 'pool.test',
    root: '~/site-$i',
    user: 'operator');

Json _status(int i) => {
      'ok': true,
      'current': 'v${i + 1}',
      'revision': 'a' * 32,
      'runtime': 'http_ok',
      'history': []
    };

void main() {
  late DeckStore store;
  late Project project;
  late ProjectLink link;
  late TestTransport ssh;
  late List<Target> targets;
  final request = '7' * 32;
  final credentials = <int>[];
  Future<Auth?> Function(int)? authorize;
  int index(Json r) => targets.indexWhere((t) => t.identity == r['target']);
  List<int> getCalls() => ssh.calls.map(index).toList();

  setUp(() async {
    final a = Stage('生产', site: '华东', services: [_node(0), _node(1)]);
    final b = Stage('生产预演', site: '华东', services: [_node(3)]);
    final c = Stage('开发', services: [_node(5)]);
    final p = Project('商城', stages: [a, b, c]).withAdditionalSite(a, '华东二');
    final both = p.withAdditionalSite(b, '华东二');
    project = p.withStages([
      a,
      p.stages.last.withServices([_node(2)]),
      b,
      both.stages.last.withServices([_node(4)]),
      c
    ]);
    final deck = Deck(
        projects: [project],
        pins: const {'pool.test:22': 'test-key', 'cache.test:22': 'test-key'});
    targets = deck.targets.toList();
    SharedPreferences.setMockInitialValues({});
    store = DeckStore(await SharedPreferences.getInstance());
    await store.save(deck.withReceipt(targets[2], request));
    ssh = TestTransport();
    credentials.clear();
    authorize = null;
    link = ProjectLink(
        store: store,
        transport: ssh,
        auth: (s) async {
          final i = targets.indexWhere((t) => t.service.root == s.root);
          credentials.add(i);
          if (authorize != null) return authorize!(i);
          return const Auth('only-for-tests');
        },
        confirm: (_, __) async => fail('不能覆盖固定的主机指纹'));
    ssh.respond = (r) => _status(index(r));
  });
  tearDown(() {
    link.dispose();
    expect(
        ssh.calls
            .every((r) => r['action'] == 'status' || r['action'] == 'logs'),
        isTrue);
    expect(ssh.calls.every((r) => targets[index(r)].service.root == r['root']),
        isTrue);
    expect(store.load().receiptFor(targets[2]), request);
  });
  Future<void> open(WidgetTester t, {bool small = false}) async {
    t.view.physicalSize = small ? const Size(360, 680) : const Size(1280, 870);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
        theme: small ? ThemeData.dark() : ThemeData.light(),
        home: ProjectOverview(project: project, link: link)));
    await t.pumpAndSettle();
    expect(ssh.calls, isEmpty);
    expect(credentials, isEmpty);
    expect(_key('retry'), findsNothing);
  }

  testWidgets('总览按现场打开独立排障，返回清除旧观察和查询授权', (t) async {
    await open(t);
    await _select(t, 'environment', '生产预演');
    await _select(t, 'site', '华东二');
    await _tap(t, _key('refresh'));
    expect(getCalls(), [4]);
    expect(credentials, [4]);
    final target = targets[4];
    final openRemote =
        _key('remote.${target.stage.id}.${target.service.instanceId}');
    await _tap(t, openRemote);
    expect(find.text(target.caption), findsOneWidget);
    expect(find.textContaining('~/site-4'), findsOneWidget);
    expect(find.textContaining('~/site-0'), findsNothing);
    expect(find.text('连接服务器'), findsOneWidget);
    expect(getCalls(), [4]);
    expect(find.text('only-for-tests'), findsNothing);
    await t.pageBack();
    await t.pumpAndSettle();
    expect(find.text('v5'), findsNothing);
    expect(find.text('查询 1 个实例'), findsOneWidget);
    await _tap(t, _key('refresh'));
    expect(getCalls(), [4, 4]);
    expect(credentials, [4, 4]);
    expect(t.takeException(), isNull);
  });

  testWidgets('跨环境同名服务和同一现场精确取交集，包括未命名现场，选择本身不连接', (t) async {
    await open(t, small: true);
    await _select(t, 'environment', '生产');
    expect(find.text('查询 3 个实例'), findsOneWidget);
    await _select(t, 'site', '华东');
    expect(find.text('查询 2 个实例'), findsOneWidget);
    await _tap(t, _key('refresh'));
    expect(find.textContaining('生产 · 华东 · api'), findsOneWidget);
    expect(find.textContaining('华东二'), findsNothing);
    expect(credentials, isEmpty);
    await _tap(t, find.text('开始查询'));
    expect(getCalls(), [0, 1]);
    await _select(t, 'environment', '生产预演');
    expect(find.text('查询 1 个实例'), findsOneWidget);
    await _tap(t, _key('refresh'));
    expect(getCalls(), [0, 1, 3]);
    expect(credentials, [0, 1, 3], reason: '另一个环境同一端点也要重新授权');
    await _select(t, 'environment', '全部环境');
    expect(find.text('查询 3 个实例'), findsOneWidget);
    await _select(t, 'site', '未命名现场');
    expect(find.text('查询 1 个实例'), findsOneWidget);
    await _select(t, 'environment', '生产');
    expect(find.text('查询 0 个实例'), findsOneWidget);
    expect(t.widget<FilledButton>(_key('refresh')).onPressed, isNull);
    await _select(t, 'environment', '全部环境');
    expect(getCalls(), [0, 1, 3]);
    await _tap(t, _key('refresh'));
    expect(getCalls(), [0, 1, 3, 5]);
    await _select(t, 'site', '全部现场');
    await _tap(t, _key('report'));
    final report = t.widget<Text>(_key('report.text')).data!;
    expect(report, contains('已查询 4'));
    for (final row in [
      '#01 服务 1 · 记录 v1',
      '#02 服务 2 · 记录 v2',
      '#04 服务 1 · 记录 v4',
      '#06 服务 1 · 记录 v6'
    ]) {
      expect(report, contains(row));
    }
    for (final secret in [
      '华东',
      '生产',
      'operator',
      'pool.test',
      'site-',
      'cache.test',
      request
    ]) {
      expect(report, isNot(contains(secret)));
    }
    expect(t.takeException(), isNull);
  });

  testWidgets('窄屏区分保留字与同名配置，可按长现场名的不同尾字选择', (t) async {
    final common = '东区机房' * 8;
    project = project.withStages([
      ...project.stages,
      Stage('全部环境', site: '未命名现场', services: [_node(6)]),
      Stage('分区甲', site: '$common甲', services: [_node(7)]),
      Stage('分区乙', site: '$common乙', services: [_node(8)]),
    ]);
    final deck = Deck(projects: [project], pins: store.load().pins);
    targets = deck.targets.toList();
    await store.save(deck.withReceipt(targets[2], request));
    await open(t, small: true);
    await _select(t, 'environment', '环境「全部环境」');
    await _select(t, 'site', '现场「未命名现场」');
    expect(find.text('查询 1 个实例'), findsOneWidget);
    await _tap(t, _key('refresh'));
    await _select(t, 'environment', '全部环境');
    await _select(t, 'site', '未命名现场');
    await _tap(t, _key('refresh'));
    await _select(t, 'site', '$common乙');
    await _tap(t, _key('refresh'));
    expect(getCalls(), [6, 5, 8]);
    expect(t.takeException(), isNull);
  });

  for (final small in [false, true]) {
    testWidgets('停止后补查严格受当前筛选限制，窄屏 $small，取消、局部补查、查看日志均不扩大范围', (t) async {
      final gate = Completer<Auth?>();
      authorize = (i) async {
        if (i == 1 && !gate.isCompleted) return gate.future;
        return const Auth('test');
      };
      var first = true;
      ssh.respond = (r) {
        final i = index(r);
        if (i == 0 && first) {
          first = false;
          throw const TransportFailure('private failure');
        }
        return {
          ..._status(i),
          if (r['action'] == 'logs') 'logs': 'private-log'
        };
      };
      await open(t, small: small);
      await _tap(t, _key('refresh'));
      await _tap(t, find.text('开始查询'));
      expect(getCalls(), [0]);
      expect(credentials, [0, 1]);
      expect(t.widget<DropdownButton<String>>(_key('site')).onChanged, isNull);
      expect(_key('retry'), findsNothing);
      await _tap(t, _key('stop'));
      gate.complete(const Auth('test'));
      await t.pumpAndSettle();
      expect(getCalls(), [0, 1]);
      expect(find.textContaining('剩余 4 个未查询'), findsOneWidget);
      expect(find.text('补查 5 个实例'), findsOneWidget);
      await _tap(t, find.text('仅异常'));
      expect(find.text('补查 1 个实例'), findsOneWidget);
      await _tap(t, _key('retry'));
      expect(find.textContaining('#01 生产 · 华东 · api'), findsOneWidget);
      expect(find.textContaining('cache.test'), findsNothing);
      await _tap(t, find.text('取消'));
      expect(getCalls(), [0, 1]);
      expect(find.text('补查 1 个实例'), findsOneWidget);
      await _tap(t, _key('retry'));
      await _tap(t, find.text('开始补查'));
      expect(getCalls(), [0, 1, 0]);
      expect(t.widget<OutlinedButton>(_key('retry')).onPressed, isNull);
      expect(find.textContaining('筛选范围外的 4 个'), findsOneWidget);
      await _tap(t, find.text('仅异常'));
      await _tap(t, find.text('记录与日志').first);
      await _tap(t, find.text('查看日志'));
      expect(ssh.calls.last['action'], 'logs');
      await t.scrollUntilVisible(_key('filter'), -300,
          scrollable: find.byType(Scrollable).first);
      await t.pumpAndSettle();
      await _select(t, 'site', '华东二');
      await _select(t, 'environment', '生产');
      expect(find.text('补查 1 个实例'), findsOneWidget);
      await _tap(t, _key('retry'));
      await _tap(t, find.text('开始补查'));
      expect(getCalls(), [0, 1, 0, 0, 2]);
      expect(ssh.calls.last['lookupRequestId'], request);
      expect(find.text('待核对'), findsOneWidget);
      await _select(t, 'environment', '全部环境');
      expect(find.text('补查 1 个实例'), findsOneWidget);
      await _tap(t, _key('retry'));
      await _tap(t, find.text('开始补查'));
      expect(getCalls(), [0, 1, 0, 0, 2, 4]);
      await _select(t, 'site', '全部现场');
      expect(find.text('补查 2 个实例'), findsOneWidget);
      await _tap(t, _key('retry'));
      await _tap(t, find.text('开始补查'));
      expect(getCalls(), [0, 1, 0, 0, 2, 4, 3, 5]);
      expect(_key('retry'), findsNothing);
      await _tap(t, _key('report'));
      final report = t.widget<Text>(_key('report.text')).data!;
      expect(report, contains('已查询 6'));
      expect(report, contains('#02 服务 2 · 记录 v2'));
      expect(report, isNot(contains('private')));
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('补查后同服务另一实例变为异常，不把新异常带进已确认的请求', (t) async {
    final first = project.stages.first;
    project = project.withStages([
      first.withServices([
        _node(0),
        const Service(
            name: 'api',
            instanceName: '副本',
            host: 'cache.test',
            user: 'operator',
            root: '~/site-1'),
      ]),
      ...project.stages.skip(1),
    ]);
    final deck = Deck(projects: [project], pins: store.load().pins);
    targets = deck.targets.toList();
    await store.save(deck.withReceipt(targets[2], request));
    await open(t);
    await _select(t, 'environment', '生产');
    await _select(t, 'site', '华东');
    ssh.respond = (r) => index(r) == 0 ? {'ok': false} : _status(index(r));
    await _tap(t, _key('refresh'));
    await _tap(t, find.text('开始查询'));
    await _tap(t, find.text('仅异常'));
    expect(find.text('查询 1 个实例'), findsOneWidget);
    await _tap(t, _key('retry'));
    expect(find.textContaining('cache.test'), findsNothing);
    ssh.respond = (r) => _status(index(r));
    await _tap(t, find.text('开始补查'));
    expect(find.textContaining('实例版本不同'), findsNWidgets(2));
    expect(find.text('查询 2 个实例'), findsOneWidget);
    expect(getCalls(), [0, 1, 0]);
    expect(_key('retry'), findsNothing);
  });

  testWidgets('取消授权后不再自动连接，新确认的查询不继承旧范围', (t) async {
    authorize = (i) async => null;
    await open(t);
    await _tap(t, _key('refresh'));
    await _tap(t, find.text('开始查询'));
    expect(credentials, [0]);
    expect(ssh.calls, isEmpty);
    expect(find.text('补查 6 个实例'), findsOneWidget);
    await _select(t, 'environment', '开发');
    await _tap(t, _key('refresh'));
    expect(credentials, [0, 5]);
    expect(ssh.calls, isEmpty);
    await _select(t, 'environment', '全部环境');
    expect(find.text('补查 1 个实例'), findsOneWidget);
    authorize = null;
    await _tap(t, _key('retry'));
    await _tap(t, find.text('开始补查'));
    expect(getCalls(), [5]);
    expect(_key('retry'), findsNothing);
  });

  testWidgets('仅补上轮范围内的查询错误，运行异常和未曾选择的实例不在补查范围', (t) async {
    await open(t);
    ssh.respond = (r) => switch (index(r)) {
          0 => {..._status(0), 'runtime': 'unhealthy'},
          1 => {'ok': false, 'error': 'internal'},
          2 => {'ok': false, 'busy': true},
          _ => fail('补查不能越过已确认环境'),
        };
    await _select(t, 'environment', '生产');
    await _tap(t, _key('refresh'));
    await _tap(t, find.text('开始查询'));
    expect(getCalls(), [0, 1, 2]);
    await _select(t, 'environment', '全部环境');
    expect(find.text('查询 6 个实例'), findsOneWidget);
    expect(find.text('补查 1 个实例'), findsOneWidget);
    await t.enterText(_key('filter'), 'pool.test');
    await t.pumpAndSettle();
    expect(t.widget<OutlinedButton>(_key('retry')).onPressed, isNull);
    await _tap(t, find.byTooltip('清空搜索'));
    ssh.fingerprint = 'rotated';
    await _tap(t, _key('retry'));
    await _tap(t, find.text('开始补查'));
    expect(getCalls(), [0, 1, 2]);
    expect(find.text('补查 1 个实例'), findsOneWidget);
    ssh.fingerprint = 'test-key';
    ssh.respond = (r) => _status(index(r));
    await _tap(t, _key('retry'));
    await _tap(t, find.text('开始补查'));
    expect(getCalls(), [0, 1, 2, 1]);
    expect(_key('retry'), findsNothing);
    expect(find.text('就绪检查失败'), findsOneWidget);
    expect(find.text('v2'), findsOneWidget);
    expect(find.text('待核对'), findsOneWidget);
  });
}
