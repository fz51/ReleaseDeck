import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/library_diff.dart';
import 'package:releasedeck/library_page.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/release_library.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show waitForUi;
import 'project_preflight_batch_test.dart' show ReadProbe;

const _web =
    Service(name: 'web', host: 'shop.test', user: 'deploy', root: '~/web');
const _stage = Stage('生产', services: [_web]);
const _project = Project('门店', stages: [_stage]);

Finder _key(String name) => find.byKey(ValueKey(name));

Future<void> _tap(WidgetTester t, Finder target) async {
  await t.ensureVisible(target);
  await t.pump();
  await t.tap(target);
  await t.pump();
}

void _window(WidgetTester t, Size size) {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetPhysicalSize);
}

Future<ReleaseBundle> _sample(List<String> allowed,
    {List<String>? jobsFrom}) async {
  final zip = File('test/fixtures/site-v2.zip');
  final items = [
    await ReleaseItem.fromFile('web', 'v2', zip,
        allowedFrom: allowed, compatibility: '先核对门店维护窗口'),
    if (jobsFrom != null)
      await ReleaseItem.fromFile('jobs', 'v2', zip, allowedFrom: jobsFrom),
  ];
  final manifest = ReleaseManifest(
      project: _project.name,
      projectId: _project.id,
      version: 'release-2',
      items: items);
  return ReleaseBundle.fromFiles(
      manifest, {for (final i in items) i.name: zip});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render =
      Platform.environment['RELEASEDECK_CAPTURE_UPGRADE_STARTS'] == '1';
  if (render) setUpAll(loadFonts);

  test('同版本同摘要也能识别升级起点的新增、解除、大小写与顺序变化', () {
    ReleaseManifest plan(List<String> versions) => ReleaseManifest(
            project: _project.name,
            projectId: _project.id,
            version: 'v2',
            items: [
              ReleaseItem(
                  name: 'web',
                  fileName: 'web.zip',
                  version: 'v2',
                  sha256: 'a' * 64,
                  size: 100,
                  allowedFrom: versions)
            ]);
    final restricted = plan(['v1', 'rc']);
    for (final diff in [
      LibraryDifference(plan([]), restricted),
      LibraryDifference(restricted, plan([])),
      LibraryDifference(restricted, plan(['V1', 'rc'])),
    ]) {
      expect(diff.same, isFalse);
      expect(diff.items.single.changes, ['升级起点变化']);
      expect(diff.summary.single, '新增 0 · 删除 0 · 修改 1');
    }
    final sorted = LibraryDifference(restricted, plan(['rc', 'v1']));
    expect(sorted.items.single.changes, ['升级起点顺序变化']);
    expect(LibraryDifference(restricted, plan(['v1', 'rc'])).same, isTrue);
  });

  testWidgets('从版本库选用无限制版本前可核对已解除的原包升级起点', (t) async {
    _window(t, const Size(1280, 720));
    final root = Directory.systemTemp.createTempSync('rd-guard-library-');
    addTearDown(() => root.delete(recursive: true));
    final library = ReleaseLibrary(root: Directory('${root.path}/cache'));
    final (before, after) = (await t.runAsync(() async {
      final prior = await _sample(['v1', 'rc']);
      final candidate = await _sample([]);
      try {
        await library.save(candidate);
        return (prior.manifest, candidate.manifest);
      } finally {
        await prior.close();
        await candidate.close();
      }
    }))!;
    await t.pumpWidget(MaterialApp(
        home: ReleaseLibraryPage(
            project: _project, library: library, current: before)));
    final entry = _key('library.entry.${after.digest}');
    await waitForUi(t, () => entry.evaluate().isNotEmpty);
    await _tap(t, entry);
    await t.pumpAndSettle();
    final item = _key('library.item.web');
    if (item.evaluate().isEmpty) {
      await t.scrollUntilVisible(item, 160,
          scrollable: find
              .descendant(
                  of: _key('library.detail'), matching: find.byType(Scrollable))
              .first);
    }
    expect(find.text('升级起点不限'), findsOneWidget);
    expect(find.text('升级起点变化'), findsOneWidget);
    await _tap(t, find.text('web · v2'));
    await t.pumpAndSettle();
    expect(find.text('原包升级起点  v1、rc'), findsOneWidget);
    expect(find.textContaining('仅供人工核对'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  for (final phone in [false, true]) {
    final mode = phone ? 'phone' : 'desktop';
    testWidgets('项目预览与生产确认 $mode 明确区分实例当前、计划版本与允许的升级起点', (t) async {
      _window(t, phone ? const Size(390, 844) : const Size(1280, 720));
      final source = (await t.runAsync(() => _sample(['v1', 'rc'])))!;
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.save(Deck(
          projects: const [_project],
          pins: {_web.pinKey: 'pin-${_web.pinKey}'}));
      await store.savePreferences(Preferences(
          autoCheck: false, theme: phone ? ThemeMode.dark : ThemeMode.light));
      final screen = GlobalKey();
      final probe = ReadProbe();
      await t.pumpWidget(RepaintBoundary(
          key: screen,
          child: ReleaseDeck(
              store: store, initial: store.load(), transport: probe)));
      await t.pumpAndSettle();
      Navigator.of(t.element(find.byType(Dashboard))).push(
          MaterialPageRoute<void>(
              builder: (_) => ProjectPage(
                  project: _project,
                  stage: _stage,
                  store: store,
                  transport: probe,
                  initialBundle: source)));
      await t.pumpAndSettle();
      expect(
          find.descendant(
              of: find.byType(AppBar),
              matching: find.text(phone ? '门店' : '项目发布   /   门店')),
          findsOneWidget);
      expect(_key('batch.task-history').hitTestable(), findsOneWidget);
      expect(_key('batch.overview').hitTestable(), findsOneWidget);
      expect(find.byTooltip('清除本页认证').hitTestable(), findsOneWidget);
      const summary = '仅允许从 v1、rc 升级';
      expect(find.text(summary), findsOneWidget);
      await _tap(t, _key('batch.check'));
      // 认证期间仍显示进度条，待授权后再等待页面稳定。
      final elapsed = Stopwatch()..start();
      while (find.text('连接服务器').evaluate().isEmpty) {
        if (elapsed.elapsed.inSeconds > 20) fail('未进入项目预检认证');
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await t.pump(const Duration(milliseconds: 40));
      }
      await t.pump(const Duration(milliseconds: 400));
      await t.enterText(find.byType(TextField), 'local-deploy@${_web.pinKey}');
      await _tap(t, find.text('连接'));
      await waitForUi(t, () => find.text('待发布').evaluate().isNotEmpty);
      expect(find.text(phone ? '当前 v1 → 待发 v2' : 'v1 → v2'), findsOneWidget);
      await _tap(t, find.text('1.  web'));
      await t.pumpAndSettle();
      expect(find.textContaining('不允许首次部署'), findsOneWidget);
      expect(find.textContaining('兼容说明（人工核实）'), findsOneWidget);
      if (render) {
        final heading = find.text('release-2  →  生产');
        await Scrollable.ensureVisible(t.element(heading), alignment: .02);
        await t.pumpAndSettle();
        expect(t.getTopLeft(heading).dy,
            greaterThanOrEqualTo(t.getBottomLeft(find.byType(AppBar)).dy));
        await capture(t, screen, 'upgrade-plan-$mode');
      }
      await _tap(t, _key('batch.deploy'));
      await t.pumpAndSettle();
      final dialog = find.byType(AlertDialog);
      expect(find.descendant(of: dialog, matching: find.text(summary)),
          findsOneWidget);
      expect(
          find.descendant(
              of: dialog, matching: find.textContaining('当前 v1 → 待发 v2')),
          findsOneWidget);
      expect(
          find.descendant(of: dialog, matching: find.textContaining('请人工核实')),
          findsOneWidget);
      expect(find.textContaining('确认后将再次核对升级起点'), findsOneWidget);
      expect(_key('batch.guard'), findsOneWidget);
      if (render) await capture(t, screen, 'upgrade-confirm-$mode');
      await _tap(t, _key('batch.confirm'));
      await t.pumpAndSettle();
      expect(find.text('环境名不一致'), findsOneWidget);
      expect(probe.calls, [_web.pinKey]);
      expect(store.projectRecords, isEmpty);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      await waitForUi(t, () => !source.files['web']!.existsSync());
    });
  }

  testWidgets('离线安装单按服务核对不同的升级起点，取消后不连接实例', (t) async {
    _window(t, const Size(390, 844));
    const stage = Stage('测试', services: [
      _web,
      Service(name: 'jobs', host: 'shop.test', user: 'deploy', root: '~/jobs')
    ]);
    const project = Project('门店', stages: [stage]);
    final source =
        (await t.runAsync(() => _sample(['v1'], jobsFrom: ['rc1', 'rc2'])))!;
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await store.save(const Deck(projects: [project]));
    final probe = ReadProbe();
    await t.pumpWidget(MaterialApp(
        home: ProjectPage(
            project: project,
            stage: stage,
            store: store,
            transport: probe,
            initialBundle: source)));
    await t.pumpAndSettle();
    await _tap(t, _key('batch.tools'));
    await t.pumpAndSettle();
    await _tap(t, _key('batch.offline'));
    await waitForUi(t, () => find.text('核对离线安装单').evaluate().isNotEmpty);
    Finder inside(String label) => find.descendant(
        of: find.byType(AlertDialog), matching: find.textContaining(label));
    final rows = [
      inside('1.  web'),
      inside('仅允许从 v1 升级'),
      inside('2.  jobs'),
      inside('仅允许从 rc1、rc2 升级')
    ];
    for (var i = 0; i < rows.length; i++) {
      expect(rows[i], findsOneWidget);
      if (i > 0) {
        expect(t.getTopLeft(rows[i]).dy,
            greaterThan(t.getTopLeft(rows[i - 1]).dy));
      }
    }
    await t.ensureVisible(rows.last);
    await t.pumpAndSettle();
    expect(rows.last.hitTestable(), findsOneWidget);
    await _tap(t, find.text('取消'));
    await t.pumpAndSettle();
    expect(probe.calls, isEmpty);
    expect(store.projectRecords, isEmpty);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
    await waitForUi(t, () => !source.files['web']!.existsSync());
  });

  testWidgets('按服务拆包，窄屏与大字号能展开核对全部升级起点，未选项不带入', (t) async {
    _window(t, const Size(320, 640));
    t.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    const stage = Stage('测试', services: [
      _web,
      Service(name: 'jobs', host: 'jobs.test', user: 'deploy', root: '~/jobs')
    ]);
    const project = Project('门店', stages: [stage]);
    final allowed = [for (var i = 0; i < 16; i++) 'v1.$i-rc.${'b' * 44}'];
    final source =
        (await t.runAsync(() => _sample(allowed, jobsFrom: const [])))!;
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await store.save(const Deck(projects: [project]));
    final probe = ReadProbe();
    await t.pumpWidget(MaterialApp(
        home: ProjectPage(
            project: project,
            stage: stage,
            store: store,
            transport: probe,
            initialBundle: source)));
    await t.pumpAndSettle();
    await _tap(t, _key('batch.split'));
    final pick = _key('split.pick.web');
    await waitForUi(t, () => pick.evaluate().isNotEmpty);
    await _tap(t, pick);
    await t.pumpAndSettle();
    expect(find.textContaining('16 个升级起点'), findsOneWidget);
    expect(_key('split.step.jobs'), findsNothing);
    await _tap(t, _key('split.step.web'));
    await t.pumpAndSettle();
    expect(find.textContaining(allowed.join('、')), findsOneWidget);
    await t.ensureVisible(_key('split.version'));
    await t.pumpAndSettle();
    expect(_key('split.version').hitTestable(), findsOneWidget);
    expect(probe.calls, isEmpty);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
    await waitForUi(t, () => !source.files['web']!.existsSync());
  });
}
