import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/settings.dart';
import 'package:releasedeck/updates.dart';
import 'package:releasedeck/workbench.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'widget_test.dart' as shared;

const _phone = Size(390, 844);
const _desktop = Size(1280, 900);
const _api = Service(
    name: '接口', host: 'api.test', user: 'release', root: '~/orders-api');
const _jobs = Service(
    name: '任务', host: 'api.test', user: 'release', root: '~/orders-jobs');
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
  final field = find.byType(DropdownButtonFormField<T>);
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

  testWidgets('重启保留上次发现的新版提示，须重新联网核对才能下载', (tester) async {
    final updates = _Updates()..tag = 'v2.0.0-preview-7';
    await _start(tester, updates: updates, checkOnLaunch: true);
    expect(find.text('有新版本'), findsOneWidget);
    await _restart(tester, updates: updates, checkOnLaunch: true);
    expect(updates.calls, 1);
    expect(find.text('有新版本'), findsOneWidget);
    await _settings(tester);
    expect(find.textContaining('上次发现 v2.0.0-preview-7'), findsOneWidget);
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
