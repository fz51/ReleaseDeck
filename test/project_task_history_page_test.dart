import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' hide StepState;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/project_task_history.dart';
import 'package:releasedeck/project_task_history_page.dart';

import 'capture_helpers.dart';
import 'project_task_history_fixtures.dart';

Finder id(String key) => find.byKey(ValueKey(key));
Future<void> idle(WidgetTester t) async {
  for (var i = 0; i < 500; i++) {
    await t.pump(const Duration(milliseconds: 40));
    if (find.byType(LinearProgressIndicator).evaluate().isEmpty) {
      await t.pumpAndSettle();
      return;
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  }
  fail('本机任务记录读取超时');
}

Future<void> tap(WidgetTester t, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    await t.scrollUntilVisible(finder, 180,
        scrollable: find.byType(Scrollable).first);
  }
  if (finder.hitTestable().evaluate().isEmpty) {
    await t.ensureVisible(finder);
    await t.pumpAndSettle();
  }
  await t.tap(finder);
  await t.pump();
  await idle(t);
}

Future<void> mount(WidgetTester t, HistoryFixture f,
    {bool dark = false, GlobalKey? screen}) async {
  await t.pumpWidget(ReleaseDeck(store: f.store, initial: f.store.load()));
  await t.pumpAndSettle();
  final app = t.widget<MaterialApp>(find.byType(MaterialApp));
  final page = MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: dark ? app.darkTheme : app.theme,
      home: ProjectTaskHistoryPage(
          project: f.project,
          store: f.store,
          link: f.link,
          history: f.history));
  await t.pumpWidget(
      screen == null ? page : RepaintBoundary(key: screen, child: page));
  await idle(t);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render =
      Platform.environment['RELEASEDECK_CAPTURE_TASK_HISTORY'] == '1';
  if (render) setUpAll(loadFonts);
  final copied = <String>[];
  setUp(() {
    copied.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add(call.arguments['text'] as String);
      }
      return null;
    });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(SystemChannels.platform, null));
  for (final phone in [false, true]) {
    final name = phone ? 'phone' : 'desktop';
    testWidgets('项目任务记录 $name 跨批次筛选、实例定位与显式脱敏交接', (t) async {
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final f = (await t.runAsync(HistoryFixture.create))!;
      addTearDown(f.link.dispose);
      await t.runAsync(() async {
        await f.task('a' * 32,
            version: 'v2', states: [StepState.changed, StepState.unknown]);
        await f.task('b' * 32,
            version: 'v3', states: [StepState.failed, StepState.waiting]);
      });
      final screen = GlobalKey();
      await mount(t, f, dark: phone, screen: screen);
      expect(find.text('项目任务记录'), findsOneWidget);
      expect(f.transport.calls, isEmpty);
      await t.enterText(id('task-history.search'), '#01 v3');
      await t.pumpAndSettle();
      expect(find.textContaining('显示 1 / 2 个任务'), findsOneWidget);
      expect(find.textContaining('1 条实例观察'), findsOneWidget);
      await t.enterText(id('task-history.search'), '');
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pumpAndSettle();
      await tap(t, id('task-history.filter.failed'));
      expect(find.textContaining('显示 1 / 2 个任务'), findsOneWidget);
      await tap(t, id('task-history.filter.pending'));
      expect(find.textContaining('显示 1 / 2 个任务'), findsOneWidget);
      await tap(t, id('task-history.filter.all'));
      if (render) await capture(t, screen, 'task-history-$name');
      await tap(t, id('task-history.by-instance'));
      expect(find.text('实例 #01'), findsOneWidget);
      // 分组卡片展开后，下一台实例可能在惰性列表的缓存窗口之外。
      final scroll = find
          .descendant(
              of: id('task-history.list'), matching: find.byType(Scrollable))
          .first;
      await t.scrollUntilVisible(find.text('实例 #02'), 160, scrollable: scroll);
      await t.pumpAndSettle();
      expect(find.text('实例 #02'), findsOneWidget);
      t.state<ScrollableState>(scroll).position.jumpTo(0);
      await t.pumpAndSettle();
      await tap(t, id('task-history.report'));
      expect(copied, isEmpty);
      final preview = t.widget<Text>(id('task-history.report.text')).data!;
      for (final value in [
        'PRIVATE',
        '订单平台',
        '实例 A',
        '~/',
        'password',
        'API',
        '恢复证明 PRIVATE'
      ]) {
        expect(preview, isNot(contains(value)));
      }
      expect(preview, contains('不授予发布、回退或续发权限'));
      expect(
          find.byWidgetPredicate(
              (w) => w is ModalBarrier && w.color?.alpha == 255),
          findsWidgets);
      await tap(t, id('task-history.report.copy'));
      expect(copied, [preview]);
      expect(f.transport.calls, isEmpty);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('摘要预览后撤销/移除原任务，复制必须阻断且保留匿名屏障', (t) async {
    final f = (await t.runAsync(HistoryFixture.create))!;
    addTearDown(f.link.dispose);
    await t.runAsync(
        () => f.task('a' * 32, states: [StepState.unknown, StepState.failed]));
    await mount(t, f);
    t
        .widget<DropdownButtonFormField<int>>(
            id('task-history.instance-filter'))
        .onChanged!(1);
    await t.pumpAndSettle();
    await tap(t, id('task-history.report'));
    expect(
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(SelectableText)),
        findsNothing);
    await f.store.saveProjectRecords([]);
    await tap(t, id('task-history.report.copy'));
    expect(copied, isEmpty);
    expect(
        t.state<FormFieldState<int>>(id('task-history.instance-filter')).value,
        isNull);
    expect(t.takeException(), isNull);
    expect(find.textContaining('记录或授权已变化'), findsOneWidget);
    expect(f.transport.calls, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('空态和损坏文档不显示旧结果、不自动核对或复制', (t) async {
    final f = (await t.runAsync(HistoryFixture.create))!;
    addTearDown(f.link.dispose);
    await mount(t, f);
    expect(find.textContaining('暂无可用任务记录'), findsOneWidget);
    expect(
        t.widget<OutlinedButton>(id('task-history.report')).onPressed, isNull);
    await f.preferences
        .setString(ProjectTaskHistoryStore.key, 'BROKEN-PRIVATE');
    await tap(t, id('task-history.refresh'));
    expect(find.textContaining('本机观察记录不可读取'), findsOneWidget);
    expect(copied, isEmpty);
    expect(f.transport.calls, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('预览后核验方式变化，不能复制旧限制；只用受检复制按钮', (t) async {
    final f = (await t.runAsync(HistoryFixture.create))!;
    addTearDown(f.link.dispose);
    await t.runAsync(() => f.task('a' * 32));
    await mount(t, f);
    await tap(t, id('task-history.report'));
    expect(
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(SelectableText)),
        findsNothing);
    final raw =
        jsonDecode(f.preferences.getString(ProjectTaskHistoryStore.key)!)
            as Map<String, dynamic>;
    for (final value in (raw['rows'][0]['items'] as Map).values) {
      value['mode'] = 'http';
    }
    await f.preferences.setString(ProjectTaskHistoryStore.key, jsonEncode(raw));
    await tap(t, id('task-history.report.copy'));
    expect(copied, isEmpty);
    expect(find.textContaining('记录或授权已变化'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('桌面首次无需滚动即可扫读两批实例，搜索清空保留键盘焦点', (t) async {
    t.view.physicalSize = const Size(1280, 720);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final f = (await t.runAsync(HistoryFixture.create))!;
    addTearDown(f.link.dispose);
    await t.runAsync(() async {
      await f.task('a' * 32,
          version: 'v2',
          at: DateTime.utc(2026, 12, 12, 9),
          states: [StepState.changed, StepState.unknown]);
      await f.task('b' * 32,
          version: 'v3',
          at: DateTime.utc(2026, 12, 12, 10),
          states: [StepState.failed, StepState.waiting]);
    });
    await mount(t, f);
    final latest = id('task-history.record.${'b' * 32}');
    final older = id('task-history.record.${'a' * 32}');
    expect(t.getRect(latest).top, greaterThanOrEqualTo(56));
    expect(t.getRect(latest).bottom, lessThanOrEqualTo(720));
    expect(t.getRect(older).bottom, lessThanOrEqualTo(720));
    expect(t.getRect(latest).top, lessThan(t.getRect(older).top));
    expect(find.text('上次本机结果'), findsNWidgets(2));
    await t.enterText(id('task-history.search'), '#01 v3');
    await t.pumpAndSettle();
    await tap(t, id('task-history.search.clear'));
    final input = t.widget<EditableText>(find.descendant(
        of: id('task-history.search'), matching: find.byType(EditableText)));
    expect(input.focusNode.hasFocus, isTrue);
    expect(find.textContaining('显示 2 / 2 个任务'), findsOneWidget);
    await t.enterText(id('task-history.search'), '不存在的观察');
    await t.pumpAndSettle();
    expect(find.textContaining('没有匹配的实例观察'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(input.focusNode.hasFocus, isTrue);
    expect(find.textContaining('4 条实例观察'), findsOneWidget);
    await t.enterText(id('task-history.search'), '不存在的观察');
    await t.pumpAndSettle();
    await tap(t, id('task-history.empty.reset'));
    expect(find.textContaining('显示 2 / 2 个任务'), findsOneWidget);
    expect(input.focusNode.hasFocus, isTrue);
    expect(f.transport.calls, isEmpty);
    expect(copied, isEmpty);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('窄窗双倍字号仍可筛选恢复和访问原任务入口', (t) async {
    t.view.physicalSize = const Size(390, 720);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final f = (await t.runAsync(HistoryFixture.create))!;
    addTearDown(f.link.dispose);
    await t.runAsync(
        () => f.task('a' * 32, states: [StepState.unknown, StepState.failed]));
    await mount(t, f, dark: true);
    await t.enterText(id('task-history.search'), '无匹配');
    await t.pumpAndSettle();
    await tap(t, id('task-history.empty.reset'));
    expect(t.takeException(), isNull);
    await t.ensureVisible(id('task-history.reconcile.${'a' * 32}'));
    await t.pumpAndSettle();
    expect(
        id('task-history.reconcile.${'a' * 32}').hitTestable(), findsOneWidget);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyF);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
    expect(id('task-history.search').hitTestable(), findsOneWidget);
    expect(
        t
            .widget<EditableText>(find.descendant(
                of: id('task-history.search'),
                matching: find.byType(EditableText)))
            .focusNode
            .hasFocus,
        isTrue);
    expect(t.takeException(), isNull);
    expect(f.transport.calls, isEmpty);
    expect(copied, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
}
