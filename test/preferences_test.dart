import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/settings.dart';
import 'package:releasedeck/updates.dart';
import 'package:releasedeck/workbench.dart';
import 'package:releasedeck/workspace_defaults.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../tools/windows_e2e/configuration.dart';
import 'widget_test.dart' as shared;

const _phone = Size(390, 844);
const _desktop = Size(1280, 900);
const _api = Service(
    name: '接口', host: 'api.test', user: 'release', root: '~/orders-api');
const _jobs = Service(
    name: '任务', host: 'api.test', user: 'release', root: '~/orders-jobs');
const _shenzhen = Stage('生产',
    id: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    environmentId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    site: '深圳',
    services: [
      Service(name: '站点', host: 'south.test', user: 'release', root: '~/south')
    ]);
const _beijing = Stage('生产',
    id: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    environmentId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    site: '北京',
    services: [
      Service(name: '站点', host: 'north.test', user: 'release', root: '~/north')
    ]);
const _sites = Project('门店', stages: [
  Stage('测试', services: [_api]),
  _beijing,
  _shenzhen,
]);
const _orders = Project('订单', stages: [
  Stage('测试', services: [_api]),
  Stage('生产', protected: true, services: [_api, _jobs]),
]);
const _deck = Deck(projects: [
  shared.project,
  _orders
], pins: {
  'host.test:22': 'test-key',
  'api.test:22': 'test-key',
});

class _Updates extends ReleaseUpdates {
  int calls = 0;
  String tag = 'v0.1.0-preview-3';
  Object? failure;
  final tags = <String>[];

  @override
  Future<UpdateInfo> check(String currentTag) async {
    calls++;
    tags.add(currentTag);
    if (failure != null) throw failure!;
    return ReleaseUpdates.select([
      {
        'draft': false,
        'prerelease': true,
        'tag_name': tag,
        'html_url': 'https://github.com/fz51/ReleaseDeck/releases/tag/$tag',
        'assets': [],
      }
    ], currentTag, platform: 'other');
  }
}

class _FailingStore extends DeckStore {
  _FailingStore(super.prefs);
  bool fail = false;
  @override
  Future<void> savePreferences(Preferences value) async {
    if (fail) throw StateError('模拟存储失败');
    await super.savePreferences(value);
  }
}

class _HeldTransport extends shared.TestTransport {
  final gate = Completer<void>();
  @override
  Future<Json> run({
    required String host,
    required int port,
    required String user,
    required String password,
    required Future<bool> Function(String fingerprint) verify,
    required Json request,
    String? privateKey,
    String? localPath,
    String? expectedSha256,
    FutureOr<void> Function()? onDispatch,
    void Function(double)? progress,
  }) async {
    final result = await super.run(
        host: host,
        port: port,
        user: user,
        password: password,
        verify: verify,
        request: request,
        privateKey: privateKey,
        localPath: localPath,
        expectedSha256: expectedSha256,
        onDispatch: onDispatch,
        progress: progress);
    await gate.future;
    return result;
  }
}

Future<DeckStore> _start(WidgetTester tester,
    {Size size = _desktop,
    Deck deck = _deck,
    Preferences preferences = const Preferences(),
    shared.TestTransport? transport,
    _Updates? updates,
    bool checkOnLaunch = false,
    DeckStore Function(SharedPreferences)? storeFactory}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(() async => tester.pumpWidget(const SizedBox()));
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final store = storeFactory?.call(prefs) ?? DeckStore(prefs);
  await store.save(deck);
  await store.savePreferences(preferences);
  await _mount(tester, store,
      transport: transport, updates: updates, checkOnLaunch: checkOnLaunch);
  return store;
}

Future<void> _mount(WidgetTester tester, DeckStore store,
    {shared.TestTransport? transport,
    _Updates? updates,
    bool checkOnLaunch = false}) async {
  await tester.pumpWidget(ReleaseDeck(
      store: store,
      initial: store.load(),
      transport: transport ?? shared.TestTransport(),
      updates: updates ?? _Updates(),
      checkOnLaunch: checkOnLaunch));
  await tester.pumpAndSettle();
}

// 重建 SharedPreferences 单例，而非只更改同一个 StatefulWidget 的属性。
Future<DeckStore> _restart(WidgetTester tester,
    {shared.TestTransport? transport,
    _Updates? updates,
    bool checkOnLaunch = false}) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pumpAndSettle();
  SharedPreferences.resetStatic();
  final store = DeckStore(await SharedPreferences.getInstance());
  await _mount(tester, store,
      transport: transport, updates: updates, checkOnLaunch: checkOnLaunch);
  return store;
}

Target _selected(WidgetTester tester) =>
    tester.widget<WorkbenchSummary>(find.byType(WorkbenchSummary)).target;

Brightness _brightness(WidgetTester tester) =>
    Theme.of(tester.element(find.byType(SettingsPage).evaluate().isNotEmpty
            ? find.byType(SettingsPage)
            : find.byType(Dashboard)))
        .brightness;

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(finder, 200,
        scrollable: find
            .descendant(
                of: find.byType(SettingsPage),
                matching: find.byType(Scrollable))
            .first);
  }
  await Scrollable.ensureVisible(tester.element(finder), alignment: 0.5);
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String text) async {
  var finder = find.text(text);
  final chip = find.ancestor(of: finder, matching: find.byType(ChoiceChip));
  if (chip.evaluate().isNotEmpty) finder = chip;
  await _reveal(tester, finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _settings(WidgetTester tester, {bool drawer = false}) async {
  if (drawer) {
    await tester.tap(find.byTooltip('项目列表'));
    await tester.pumpAndSettle();
    await _tap(tester, '设置与更新');
  } else {
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
  }
  expect(find.byType(SettingsPage), findsOneWidget);
}

Future<void> _choose<T>(WidgetTester tester, String text) async {
  final field = T == int
      ? find.byKey(const ValueKey('settings.session'))
      : find.byType(DropdownButtonFormField<T>);
  await _reveal(tester, field);
  await tester.tap(field);
  await tester.pumpAndSettle();
  await tester.tap(find.text(text).last);
  await tester.pumpAndSettle();
}

Future<void> _login(WidgetTester tester, {bool held = false}) async {
  await _tap(tester, '连接并查看');
  expect(find.text('连接服务器'), findsOneWidget);
  await tester.enterText(find.byType(TextField), 'only-in-memory');
  await tester.tap(find.widgetWithText(FilledButton, '连接'));
  if (held) {
    await tester.pump(const Duration(milliseconds: 350));
  } else {
    await tester.pumpAndSettle();
  }
}

Future<void> _shortcut(WidgetTester tester,
    {bool meta = false, bool settle = true}) async {
  final modifier =
      meta ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(LogicalKeyboardKey.comma);
  await tester.sendKeyUpEvent(modifier);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

void main() {
  test('旧偏好和格式异常仍显示远程隐藏项，只有布尔值 false 才隐藏', () {
    expect(const Preferences().showHiddenRemote, isTrue);
    expect(Preferences.parse(null).showHiddenRemote, isTrue);
    expect(
        Preferences.parse('{"terminalFontSize":18}').showHiddenRemote, isTrue);
    for (final value in [
      true,
      null,
      'false',
      0,
      [],
      {'value': false}
    ]) {
      final options = Preferences.parse(jsonEncode({
        'showHiddenRemote': value,
        'terminalFontSize': 18,
        'theme': 'dark',
      }));
      expect(options.showHiddenRemote, isTrue, reason: '$value');
      expect(options.terminalFontSize, 18);
      expect(options.theme, ThemeMode.dark);
    }
    for (final value in [true, false]) {
      final options = Preferences(showHiddenRemote: value);
      expect(Preferences.parse(jsonEncode(options)).showHiddenRemote, value);
      expect(options.toJson().containsKey('showHiddenRemote'), !value);
    }
  });

  test('预检仅接受整数 1、2、4，旧偏好和异常值默认串行', () {
    expect(const Preferences().preflightParallelism, 1);
    expect(Preferences.parse(null).preflightParallelism, 1);
    expect(Preferences.parse('{"sessionMinutes":10}').preflightParallelism, 1);
    expect(const Preferences(preflightParallelism: 3).preflightParallelism, 1);
    for (final invalid in [
      null,
      false,
      '4',
      1.0,
      2.0,
      4.0,
      -1,
      0,
      3,
      8,
      [4],
      {'value': 2}
    ]) {
      final parsed = Preferences.parse(jsonEncode({
        'preflightParallelism': invalid,
        'sessionMinutes': 5,
        'theme': 'dark'
      }));
      expect(parsed.preflightParallelism, 1, reason: '$invalid');
      expect(parsed.sessionMinutes, 5);
      expect(parsed.theme, ThemeMode.dark);
    }
    for (final n in [1, 2, 4]) {
      for (final minutes in [0, 2, 5, 10]) {
        final value =
            Preferences(sessionMinutes: minutes, preflightParallelism: n);
        final parsed = Preferences.parse(jsonEncode(value));
        expect(parsed.preflightParallelism, n);
        expect(parsed.effectivePreflightParallelism, minutes == 0 ? 1 : n);
      }
    }
  });

  test('旧偏好仅按唯一名称解析，同名现场、重建的项目和已移除现场不接管默认值', () {
    final legacy =
        Preferences.parse('{"project":"门店","stage":"生产","service":"站点"}');
    expect([legacy.projectId, legacy.stageId], ['', '']);
    final project = defaultProject(const Deck(projects: [_sites]), legacy);
    expect(project, same(_sites));
    expect(defaultStage(project, legacy), isNull);
    final one = _sites.withStages([_beijing]);
    expect(defaultStage(one, legacy), same(_beijing));
    expect(defaultService(_beijing, legacy), same(_beijing.services.single));
    expect(defaultStage(const Project('其他项目'), legacy), isNull);
    expect(defaultService(Stage('开发', services: _beijing.services), legacy),
        isNull);
    final instance = Preferences(
        project: _sites.name,
        projectId: _sites.id,
        stage: _shenzhen.name,
        stageId: _shenzhen.id,
        service: _shenzhen.services.single.name,
        instanceId: _shenzhen.services.single.instanceId);
    expect(defaultStage(one, instance), isNull);
    expect(defaultService(_beijing, instance), isNull);
    final replacement = Project('门店', id: 'c' * 32, stages: _sites.stages);
    expect(defaultProject(Deck(projects: [replacement]), instance), isNull);
    expect(defaultStage(replacement, instance), isNull);
    expect(
        defaultProject(Deck(projects: [_sites, replacement]), legacy), isNull);
    final renamed = Project('门店组', id: _sites.id, stages: [
      _shenzhen.withSite('深圳南山'),
      _beijing,
    ]);
    expect(defaultProject(Deck(projects: [renamed]), instance), same(renamed));
    expect(defaultStage(renamed, instance)?.site, '深圳南山');
  });

  test('Windows 配置验收兼容原有的名称快照，并严格比对新增的项目与现场标识', () {
    final single = Deck(projects: [
      _sites.withStages([_beijing])
    ]);
    const multi = Deck(projects: [_sites]);
    expect(single.toJson()['schema'], 1);
    expect(multi.toJson()['schema'], 2);
    final old = const Preferences(project: '门店', stage: '生产').toJson()
      ..remove('projectId')
      ..remove('stageId');
    bool matches(Map<String, dynamic> source, Map<String, dynamic> saved,
            {Deck deck = multi}) =>
        matchesConfigurationSnapshot(
            deck: Deck.parse(jsonEncode(deck)),
            preferences: Preferences.parse(jsonEncode(source)),
            deckJSON: jsonEncode(deck),
            preferencesJSON: jsonEncode(saved));
    expect(matches(old, old, deck: single), isTrue);
    expect(matches(old, old), isTrue);
    final parallel = {...old, 'preflightParallelism': 4};
    expect(matches(parallel, parallel), isTrue);
    expect(matches(parallel, old), isFalse);
    final hidden = {...old, 'showHiddenRemote': false};
    expect(matches(hidden, hidden), isTrue);
    expect(matches(hidden, old), isFalse);
    final identified = {
      ...old,
      'projectId': _sites.id,
      'stageId': _shenzhen.id
    };
    expect(matches(identified, identified), isTrue);
    expect(
        matches(identified, {...identified, 'stageId': _beijing.id}), isFalse);
    expect(
        matches(identified, {...identified, 'projectId': '0' * 32}), isFalse);
    expect(matches(identified, old), isFalse);
    expect(
        matchesConfigurationSnapshot(
            deck: Deck.parse(jsonEncode(multi)),
            preferences: Preferences.parse(jsonEncode(identified)),
            deckJSON: jsonEncode(single),
            preferencesJSON: jsonEncode(identified)),
        isFalse);
  });

  testWidgets('旧单现场保存后补齐默认标识，升级到多现场后仍定位原现场', (tester) async {
    final ssh = shared.TestTransport();
    final single = _sites.withStages([_beijing]);
    final store = await _start(tester,
        deck: Deck(projects: [single]),
        transport: ssh,
        preferences:
            const Preferences(project: '门店', stage: '生产', service: '站点'));
    expect(store.preferences().stageId, isEmpty);
    expect(_selected(tester).stage.id, _beijing.id);
    await _settings(tester);
    await _tap(tester, '保存设置');
    expect(store.preferences().projectId, single.id);
    expect(store.preferences().stageId, _beijing.id);
    final migrated = _sites.withStages([_shenzhen, _beijing]);
    await store.save(Deck(projects: [migrated]));
    final reopened = await _restart(tester, transport: ssh);
    expect(reopened.load().toJson()['schema'], 2);
    expect(_selected(tester).stage.id, _beijing.id);
    expect(_selected(tester).service.host, 'north.test');
    expect(ssh.calls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏旧偏好遇同名环境不自动选现场，长现场名可换行完整选择', (tester) async {
    final ssh = shared.TestTransport();
    const site = '深圳南山区域华南数据中心第二业务处理集群';
    final project = _sites.withSiteName(_shenzhen, site);
    final store = await _start(tester,
        size: _phone,
        deck: Deck(projects: [project]),
        transport: ssh,
        preferences:
            const Preferences(project: '门店', stage: '生产', service: '站点'));
    expect(_selected(tester).stage.name, '测试');
    await _settings(tester, drawer: true);
    final field = find.byType(DropdownButtonFormField<Stage>);
    await _reveal(tester, field);
    expect(tester.widget<DropdownButtonFormField<Stage>>(field).initialValue,
        isNull);
    await _choose<Stage>(tester, '生产 · $site');
    expect(tester.getSize(find.text('生产 · $site')).height, greaterThan(30));
    await _tap(tester, '保存设置');
    expect(store.preferences().stageId, _shenzhen.id);
    expect(ssh.calls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('多现场默认环境显示现场全名，重启后按标识定位，切换与移除会清空下级', (tester) async {
    final ssh = shared.TestTransport();
    final store = await _start(tester,
        deck: const Deck(projects: [_sites]), transport: ssh);
    await _settings(tester);
    await _choose<Project>(tester, '门店');
    await _choose<Stage>(tester, '生产 · 深圳');
    await _choose<Service>(tester, '站点');
    await _tap(tester, '保存设置');
    final prefs = store.preferences();
    expect([prefs.project, prefs.projectId, prefs.stage, prefs.stageId],
        [_sites.name, _sites.id, _shenzhen.name, _shenzhen.id]);
    expect(prefs.instanceId, _shenzhen.services.single.instanceId);
    final reopened = await _restart(tester, transport: ssh);
    expect(_selected(tester).stage.id, _shenzhen.id);
    expect(_selected(tester).service.host, 'south.test');
    await _settings(tester);
    expect(find.text('生产 · 深圳'), findsOneWidget);
    await _choose<Stage>(tester, '生产 · 北京');
    await _tap(tester, '保存设置');
    final updated = reopened.preferences();
    expect(updated.stageId, _beijing.id);
    expect([updated.service, updated.instanceId], ['', '']);
    await reopened.savePreferences(prefs);
    await reopened.save(Deck(projects: [
      _sites.withStages([_sites.stages.first, _beijing])
    ]));
    await _restart(tester, transport: ssh);
    expect(_selected(tester).stage.name, '测试');
    await _settings(tester);
    expect(
        tester
            .widget<DropdownButtonFormField<Stage>>(
                find.byType(DropdownButtonFormField<Stage>))
            .initialValue,
        isNull);
    expect(ssh.calls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  test('开发版不能把自身发布基线当成新版本', () {
    if (releaseTag.isEmpty) {
      expect(
          ReleaseUpdates.newerTag('v0.1.0-preview-4', comparisonTag), isFalse);
      expect(
          ReleaseUpdates.newerTag('v0.1.0-preview.4', comparisonTag), isFalse);
    } else {
      expect(comparisonTag, releaseTag);
    }
  });

  for (final size in [_phone, _desktop]) {
    testWidgets('$size 设置默认启动层级和主题，保存生效并在重启后恢复', (tester) async {
      final ssh = shared.TestTransport();
      final store = await _start(tester, size: size, transport: ssh);
      expect(_selected(tester).service.root, shared.dev.root);
      await _settings(tester, drawer: size == _phone);
      await _tap(tester, '深色');
      await _choose<Project>(tester, '订单');
      await _choose<Stage>(tester, '生产');
      await _choose<Service>(tester, '任务');
      await _tap(tester, '保存设置');
      expect(_brightness(tester), Brightness.dark);
      // 启动目标只能在下次启动应用，不能因保存设置而静默切换当前目标。
      expect(_selected(tester).service.root, shared.dev.root);
      expect(store.preferences().service, '任务');
      expect(ssh.calls, isEmpty);
      final reopened = await _restart(tester, transport: ssh);
      final target = _selected(tester);
      expect([target.project.name, target.stage.name, target.service.name],
          ['订单', '生产', '任务']);
      expect(_brightness(tester), Brightness.dark);
      expect(reopened.preferences().theme, ThemeMode.dark);
      expect(ssh.calls, isEmpty);
      await _settings(tester);
      await _tap(tester, '浅色');
      await _tap(tester, '保存设置');
      expect(_brightness(tester), Brightness.light);
      await _restart(tester);
      expect(_brightness(tester), Brightness.light);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('设置跟随系统主题，并可取消尚未保存的变更', (tester) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    final store = await _start(tester);
    expect(_brightness(tester), Brightness.dark);
    await _settings(tester);
    await _tap(tester, '浅色');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(store.preferences().theme, ThemeMode.system);
    expect(_brightness(tester), Brightness.dark);
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    await tester.pumpAndSettle();
    expect(_brightness(tester), Brightness.light);
  });

  testWidgets('更改默认项目清空下属选择，已删除的启动目标安全回到列表首项', (tester) async {
    final store = await _start(tester,
        preferences:
            const Preferences(project: '订单', stage: '生产', service: '任务'));
    await _settings(tester);
    await _choose<Project>(tester, '商品');
    await _tap(tester, '保存设置');
    final prefs = store.preferences();
    expect([prefs.project, prefs.stage, prefs.service], ['商品', '', '']);
    expect([prefs.projectId, prefs.stageId, prefs.instanceId],
        [shared.project.id, '', '']);
    await _restart(tester);
    expect(_selected(tester).service.root, shared.dev.root);
    await store.savePreferences(
        const Preferences(project: '已删除项目', stage: '生产', service: '任务'));
    await _restart(tester);
    expect(_selected(tester).service.root, shared.dev.root);
    await store.savePreferences(
        const Preferences(project: '订单', stage: '已删除环境', service: '任务'));
    await _restart(tester);
    expect(_selected(tester).service.root, _api.root);
    expect(_selected(tester).stage.name, '测试');
    expect(tester.takeException(), isNull);
  });

  testWidgets('空工作区的手机设置可保存且不会出现空下拉或越界', (tester) async {
    final store =
        await _start(tester, size: const Size(360, 640), deck: const Deck());
    await _settings(tester);
    expect(find.text('新建项目后，可指定启动时打开的项目、环境和服务。'), findsOneWidget);
    expect(find.byType(DropdownButtonFormField<Project>), findsNothing);
    await _tap(tester, '深色');
    await _tap(tester, '保存设置');
    expect(store.load().projects, isEmpty);
    expect(store.preferences().theme, ThemeMode.dark);
    expect(tester.takeException(), isNull);
  });

  testWidgets('凭据缓存时限改为每次验证后立即失效，每次连接及重启都重新认证', (tester) async {
    final ssh = shared.TestTransport();
    final store = await _start(tester, transport: ssh);
    await _login(tester);
    await tester.tap(find.byTooltip('刷新状态'));
    await tester.pumpAndSettle();
    expect(ssh.calls.length, 2);
    expect(find.text('连接服务器'), findsNothing);
    await _settings(tester);
    await _choose<int>(tester, '每次连接都验证');
    await _tap(tester, '保存设置');
    expect(store.preferences().sessionMinutes, 0);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('刷新状态'));
      await tester.pumpAndSettle();
      expect(find.text('连接服务器'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'only-in-memory');
      await _tap(tester, '连接');
    }
    expect(ssh.calls.length, 4);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().map((key) => prefs.get(key)).join(),
        isNot(contains('only-in-memory')));
    await _restart(tester, transport: ssh);
    await _tap(tester, '连接并查看');
    expect(find.text('连接服务器'), findsOneWidget);
    expect(ssh.calls.length, 4);
    await _tap(tester, '取消');
  });

  testWidgets('配置两分钟时限后到期清除会话，刷新不能继续复用凭据', (tester) async {
    final ssh = shared.TestTransport();
    await _start(tester,
        transport: ssh, preferences: const Preferences(sessionMinutes: 2));
    await _login(tester);
    await tester.pump(const Duration(minutes: 2));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('刷新状态'));
    await tester.pumpAndSettle();
    expect(find.text('连接服务器'), findsOneWidget);
    expect(ssh.calls.length, 1);
    await _tap(tester, '取消');
  });

  testWidgets('窄屏保存远程隐藏项偏好，重启后修改终端字号不重置列表选项', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final ssh = shared.TestTransport();
    final store = await _start(tester,
        size: const Size(360, 640),
        transport: ssh,
        preferences: const Preferences(theme: ThemeMode.dark));
    final toggle = find.byKey(const ValueKey('settings.showHiddenRemote'));
    await _settings(tester, drawer: true);
    await _reveal(tester, toggle);
    expect(find.text('默认显示远程隐藏项'), findsOneWidget);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    expect(store.preferences().showHiddenRemote, isTrue);
    await _tap(tester, '保存设置');
    expect(store.preferences().showHiddenRemote, isFalse);

    final reopened = await _restart(tester, transport: ssh);
    expect(reopened.preferences().showHiddenRemote, isFalse);
    await _settings(tester, drawer: true);
    await _reveal(tester, toggle);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    final size = find.byKey(const ValueKey('settings.terminalSize'));
    await _reveal(tester, size);
    await tester.tap(size);
    await tester.pumpAndSettle();
    await tester.tap(find.text('18 px').last);
    await tester.pumpAndSettle();
    await _tap(tester, '保存设置');
    final saved = (await _restart(tester, transport: ssh)).preferences();
    expect(saved.terminalFontSize, 18);
    expect(saved.showHiddenRemote, isFalse);
    expect(ssh.calls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏深色大字体可设置预检并行数，逐次验证保留选项但只串行预检', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final ssh = shared.TestTransport();
    final store = await _start(tester,
        size: const Size(360, 640),
        transport: ssh,
        preferences: const Preferences(theme: ThemeMode.dark));
    final field = find.byKey(const ValueKey('settings.preflightParallelism'));
    final inactive = find.textContaining('预检始终串行');
    await _settings(tester, drawer: true);
    await _reveal(tester, field);
    expect(_brightness(tester), Brightness.dark);
    expect(find.text('1 台（串行）'), findsOneWidget);
    expect(find.textContaining('同一发布范围内已授权的不同主机'), findsOneWidget);
    expect(inactive, findsNothing);
    await tester.tap(field);
    await tester.pumpAndSettle();
    expect(find.text('最多 2 台'), findsOneWidget);
    await tester.tap(find.text('最多 4 台').last);
    await tester.pumpAndSettle();
    await _choose<int>(tester, '每次连接都验证');
    await _reveal(tester, inactive);
    expect(find.text('最多 4 台'), findsOneWidget);
    expect(store.preferences().preflightParallelism, 1);
    await _tap(tester, '保存设置');
    expect(store.preferences().preflightParallelism, 4);
    expect(store.preferences().effectivePreflightParallelism, 1);
    final reopened = await _restart(tester, transport: ssh);
    await _settings(tester, drawer: true);
    await _reveal(tester, field);
    expect(find.text('最多 4 台'), findsOneWidget);
    expect(inactive, findsOneWidget);
    await _choose<int>(tester, '2 分钟');
    await _reveal(tester, field);
    expect(inactive, findsNothing);
    await _tap(tester, '保存设置');
    expect(reopened.preferences().effectivePreflightParallelism, 4);
    expect(ssh.calls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('启动更新开关从设置保存，重启实际生效，24小时内不会重复查询', (tester) async {
    final updates = _Updates();
    var store = await _start(tester,
        updates: updates, preferences: const Preferences(autoCheck: false));
    await _settings(tester);
    await _tap(tester, '启动时自动检查更新');
    await _tap(tester, '保存设置');
    expect(store.preferences().autoCheck, isTrue);
    expect(updates.calls, 0);
    store = await _restart(tester, updates: updates, checkOnLaunch: true);
    expect(updates.calls, 1);
    expect(updates.tags.single, comparisonTag);
    expect(store.lastCheck, isNotNull);
    store = await _restart(tester, updates: updates, checkOnLaunch: true);
    expect(updates.calls, 1);
    await store.recordCheck(DateTime.now().subtract(const Duration(hours: 25)));
    store = await _restart(tester, updates: updates, checkOnLaunch: true);
    expect(updates.calls, 2);
    await _settings(tester);
    await _tap(tester, '启动时自动检查更新');
    await _tap(tester, '保存设置');
    await store.recordCheck(DateTime.now().subtract(const Duration(days: 2)));
    await _restart(tester, updates: updates, checkOnLaunch: true);
    expect(updates.calls, 2);
  });

  test('旧设置和关闭启动检查时均不允许定时复查', () {
    expect(Preferences.parse('{"autoCheck":true}').dailyCheck, isFalse);
    expect(
        Preferences.parse('{"autoCheck":false,"dailyCheck":true}').dailyCheck,
        isFalse);
    expect(
        Preferences.parse('{"autoCheck":true,"dailyCheck":"true"}').dailyCheck,
        isFalse);
    expect(Preferences.parse('{"autoCheck":true,"dailyCheck":true}').dailyCheck,
        isTrue);
  });

  testWidgets('工作台定时复查显式开启才会生效，保存并重启沿用上次检查时间，取消后停止', (tester) async {
    final updates = _Updates();
    var store = await _start(tester, updates: updates, checkOnLaunch: true);
    expect(updates.calls, 1);
    expect(store.preferences().dailyCheck, isFalse);
    await tester.pump(const Duration(days: 2));
    expect(updates.calls, 1);
    await _settings(tester);
    await _tap(tester, '保持打开时每天复查');
    await _tap(tester, '保存设置');
    expect(store.preferences().dailyCheck, isTrue);
    store = await _restart(tester, updates: updates, checkOnLaunch: true);
    expect(store.preferences().dailyCheck, isTrue);
    expect(updates.calls, 1);
    await tester.pump(const Duration(hours: 23));
    expect(updates.calls, 1);
    await tester.pump(const Duration(hours: 1, seconds: 1));
    await tester.pumpAndSettle();
    expect(updates.calls, 2);
    await _settings(tester);
    await _tap(tester, '启动时自动检查更新');
    expect(find.text('保持打开时每天复查'), findsNothing);
    await _tap(tester, '保存设置');
    expect(store.preferences().dailyCheck, isFalse);
    await tester.pump(const Duration(days: 2));
    expect(updates.calls, 2);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('定时复查不在后台运行，设置中推迟，手动成功后重新计时，销毁停止', (tester) async {
    final updates = _Updates();
    await _start(tester,
        updates: updates,
        checkOnLaunch: true,
        preferences: const Preferences(dailyCheck: true));
    expect(updates.calls, 1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(days: 2));
    expect(updates.calls, 1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await _settings(tester);
    await tester.pump(const Duration(hours: 24, minutes: 1));
    expect(updates.calls, 1);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(minutes: 16));
    await tester.pumpAndSettle();
    expect(updates.calls, 2);
    await tester.pump(const Duration(hours: 21));
    await _settings(tester);
    await _tap(tester, '检查更新');
    expect(updates.calls, 3);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(hours: 5));
    expect(updates.calls, 3);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(days: 2));
    expect(updates.calls, 3);
  });

  testWidgets('重启保留上次发现的新版提示，须重新联网核对才能下载', (tester) async {
    final updates = _Updates()..tag = 'v2.0.0-preview-7';
    await _start(tester, updates: updates, checkOnLaunch: true);
    expect(find.text('有新版本'), findsOneWidget);
    await _restart(tester, updates: updates, checkOnLaunch: true);
    expect(updates.calls, 1);
    expect(find.text('有新版本'), findsOneWidget);
    await _settings(tester);
    final reminder = find.textContaining('上次发现 v2.0.0-preview-7');
    await _reveal(tester, reminder);
    expect(reminder, findsOneWidget);
    expect(find.text('选择目录并下载'), findsNothing);
    updates.tag = 'v0.1.0-preview-3';
    await _tap(tester, '检查更新');
    await _restart(tester, updates: updates, checkOnLaunch: true);
    expect(find.text('有新版本'), findsNothing);
  });

  testWidgets('未来检查时间不会永久阻止自动检查，失败会记时且手动检查仍可重试', (tester) async {
    final updates = _Updates()..failure = const UpdateFailure('模拟离线');
    var store = await _start(tester, updates: updates);
    await store.recordCheck(DateTime.now().add(const Duration(days: 1)));
    store = await _restart(tester, updates: updates, checkOnLaunch: true);
    expect(updates.calls, 1);
    expect(store.lastCheck!.isAfter(DateTime.now()), isFalse);
    await _settings(tester);
    await _reveal(tester, find.text('模拟离线'));
    expect(find.text('模拟离线'), findsOneWidget);
    await _tap(tester, '检查更新');
    expect(updates.calls, 2);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await _restart(tester, updates: updates, checkOnLaunch: true);
    expect(updates.calls, 2);
  });

  for (final corrupt in ['{', '[]', '{"project":3}']) {
    testWidgets('损坏偏好 $corrupt 不破坏项目工作台，可从设置重新保存', (tester) async {
      await _start(tester);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('releaseDeck.preferences.v1', corrupt);
      final updates = _Updates();
      final store =
          await _restart(tester, updates: updates, checkOnLaunch: true);
      expect(tester.takeException(), isNull);
      expect(find.text('偏好设置无法读取。已暂停自动检查与凭据缓存，请打开设置重新保存。'), findsOneWidget);
      expect(store.preferences().autoCheck, isFalse);
      expect(store.preferences().sessionMinutes, 0);
      expect(updates.calls, 0);
      expect(
          (await SharedPreferences.getInstance())
              .getString('releaseDeck.preferences.v1'),
          corrupt);
      expect(store.load().projects.length, 2);
      expect(_selected(tester).service.root, shared.dev.root);
      await _settings(tester);
      await _tap(tester, '保存设置');
      expect(store.preferences().theme, ThemeMode.system);
      expect(store.preferences().recovered, isFalse);
      expect(store.load().projects.length, 2);
    });
  }

  testWidgets('区分同名服务的不同实例，重启后相对字号和默认实例生效', (tester) async {
    const first = Service(
        name: 'web',
        host: 'first.test',
        user: 'tester',
        root: '~/web',
        instanceName: '主站');
    const second = Service(
        name: 'web',
        host: 'second.test',
        user: 'tester',
        root: '~/web',
        instanceName: '备站');
    const deck = Deck(projects: [
      Project('站群', stages: [
        Stage('测试', services: [first, second])
      ])
    ]);
    final store = await _start(tester, deck: deck);
    await _settings(tester);
    final scale = find.byKey(const ValueKey('settings.textScale'));
    await _reveal(tester, scale);
    await tester.tap(scale);
    await tester.pumpAndSettle();
    await tester.tap(find.text('120%').last);
    await tester.pumpAndSettle();
    await _choose<Project>(tester, '站群');
    await _choose<Stage>(tester, '测试');
    await _choose<Service>(tester, 'web · 备站');
    await _tap(tester, '保存设置');
    expect(store.preferences().instanceId, second.instanceId);
    final reopened = await _restart(tester);
    expect(reopened.preferences().textPercent, 120);
    expect(_selected(tester).service.host, second.host);
    final context = tester.element(find.byType(WorkbenchSummary));
    expect(MediaQuery.textScalerOf(context).scale(20), 24);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机大字体可滚动访问并保存所有设置', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final store = await _start(tester, size: const Size(360, 640));
    await _settings(tester, drawer: true);
    await _tap(tester, '深色');
    await _choose<Project>(tester, '订单');
    await _choose<Stage>(tester, '生产');
    await _choose<Service>(tester, '任务');
    await _choose<int>(tester, '每次连接都验证');
    await _tap(tester, '启动时自动检查更新');
    await _tap(tester, '保存设置');
    expect(store.preferences().service, '任务');
    expect(store.preferences().sessionMinutes, 0);
    expect(store.preferences().autoCheck, isFalse);
    expect(_brightness(tester), Brightness.dark);
    expect(tester.takeException(), isNull);
  });

  testWidgets('存储失败保留设置编辑页和原主题，可恢复后重试保存', (tester) async {
    final store =
        await _start(tester, storeFactory: (prefs) => _FailingStore(prefs));
    final failing = store as _FailingStore;
    failing.fail = true;
    await _settings(tester);
    await _tap(tester, '深色');
    await _tap(tester, '保存设置');
    expect(find.byType(SettingsPage), findsOneWidget);
    await _reveal(tester, find.text('保存失败，请检查设备存储空间。'));
    expect(find.text('保存失败，请检查设备存储空间。'), findsOneWidget);
    expect(_brightness(tester), Brightness.light);
    expect(store.preferences().theme, ThemeMode.system);
    failing.fail = false;
    await _tap(tester, '保存设置');
    expect(find.byType(SettingsPage), findsNothing);
    expect(_brightness(tester), Brightness.dark);
    await _restart(tester);
    expect(_brightness(tester), Brightness.dark);
  });

  testWidgets('Ctrl/Cmd加逗号只开一页设置，F5在设置和认证对话框内不触发远端', (tester) async {
    final ssh = shared.TestTransport();
    await _start(tester, transport: ssh);
    await _shortcut(tester);
    expect(find.byType(SettingsPage), findsOneWidget);
    await _shortcut(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(ssh.calls, isEmpty);
    expect(find.text('连接服务器'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await _shortcut(tester, meta: true);
    expect(find.byType(SettingsPage), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pumpAndSettle();
    expect(find.text('连接服务器'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await _shortcut(tester);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.byType(SettingsPage), findsNothing);
    expect(ssh.calls, isEmpty);
    await _tap(tester, '取消');
  });

  testWidgets('工作台进入后台后迟到的响应不再写回临时认证', (tester) async {
    final ssh = _HeldTransport();
    await _start(tester, transport: ssh);
    await _login(tester, held: true);
    expect(ssh.calls, hasLength(1));
    final binding = tester.binding;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    ssh.gate.complete();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pumpAndSettle();
    expect(find.text('连接服务器'), findsOneWidget);
    expect(ssh.calls, hasLength(1));
    await _tap(tester, '取消');
  });

  testWidgets('远端操作未返回时设置与F5快捷键不能穿透执行', (tester) async {
    final ssh = _HeldTransport();
    await _start(tester, transport: ssh);
    await _login(tester, held: true);
    expect(ssh.calls.length, 1);
    await _shortcut(tester, settle: false);
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pump();
    expect(find.byType(SettingsPage), findsNothing);
    expect(ssh.calls.length, 1);
    ssh.gate.complete();
    await tester.pumpAndSettle();
    await _shortcut(tester);
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
