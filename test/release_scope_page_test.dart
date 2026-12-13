import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/release_library.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show press, waitForUi;
import 'widget_test.dart' show TestTransport;

const _stage = Stage('灰度', site: '华东', services: [
  Service(name: 'web', host: 'web.example.test', user: 'deploy', root: '~/web'),
  Service(
      name: 'api',
      instanceName: '节点 A',
      host: 'a.example.test',
      user: 'deploy',
      root: '~/api'),
  Service(
      name: 'api',
      instanceName: '节点 B',
      host: 'b.example.test',
      user: 'deploy',
      root: '~/api'),
  Service(
      name: 'reports',
      host: 'reports.example.test',
      user: 'deploy',
      root: '~/reports'),
  Service(
      name: 'worker',
      host: 'jobs.example.test',
      user: 'deploy',
      root: '~/worker'),
]);
const _project = Project('订单中心', stages: [_stage]);
const _original = '2.8.0';
const _version = '2.8.1-web';

Future<ReleaseBundle> _bundle() async {
  final first = File('test/fixtures/site-v1.zip');
  final second = File('test/fixtures/site-v2.zip');
  // 声明顺序与执行顺序不同，两个 API 实例共用一件制品。
  final items = [
    await ReleaseItem.fromFile('web', '2.8.0', second,
        dependsOn: ['api'], compatibility: '使用 API v2'),
    await ReleaseItem.fromFile('api', '2.7.3', first),
    await ReleaseItem.fromFile('reports', '1.9.0', first,
        dependsOn: ['web'], compatibility: '保留原有报表入口'),
    await ReleaseItem.fromFile('worker', '1.6.2', second),
  ];
  return ReleaseBundle.fromFiles(
      ReleaseManifest(
          project: _project.name,
          projectId: _project.id,
          version: _original,
          items: items),
      {'web': second, 'api': first, 'reports': first, 'worker': second});
}

Finder _id(String id) => find.byKey(ValueKey(id));
Finder _pick(String service) => _id('split.pick.$service');
bool? _checked(WidgetTester t, Finder finder) =>
    t.widget<CheckboxListTile>(finder).value;
bool _ready(WidgetTester t) =>
    t.widget<FilledButton>(_id('split.create')).onPressed != null;

Future<void> _tap(WidgetTester t, Finder finder) async {
  await press(t, finder);
  await t.pumpAndSettle();
}

Future<void> _type(WidgetTester t, String value) async {
  final field = _id('split.version');
  await t.ensureVisible(field);
  await t.enterText(field, value);
  FocusManager.instance.primaryFocus?.unfocus();
  await t.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_SCOPE'] == '1';
  setUpAll(() async {
    if (!render) return;
    await loadFonts();
    final loader = FontLoader('Segoe UI');
    for (final weight in ['Regular', 'Bold']) {
      final data =
          await File('$captureDirectory/NotoSansSC-$weight.otf').readAsBytes();
      loader.addFont(Future.value(ByteData.sublistView(data)));
    }
    await loader.load();
  });

  final split = _id('batch.split');
  final restore = _id('batch.restoreSource');
  final ack = _id('split.ack');
  final create = _id('split.create');
  late TestTransport transport;
  late DeckStore store;
  late ReleaseLibrary library;
  late ReleaseBundle original;
  late GlobalKey screen;

  Future<void> openScope(WidgetTester t) async {
    await press(t, split);
    // 按钮与页面标题同名。等 Go 依赖图就绪且真实服务列表挂载。
    await waitForUi(t, () => _pick('web').evaluate().isNotEmpty);
    for (final name in ['web', 'api', 'reports', 'worker']) {
      expect(_checked(t, _pick(name)), isFalse);
    }
    expect(find.text('灰度 · 华东'), findsOneWidget);
    expect(_ready(t), isFalse);
    expect(ack, findsNothing);
  }

  Future<void> mount(WidgetTester t, {bool phone = false}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = phone ? const Size(390, 844) : const Size(1280, 720);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final root = Directory.systemTemp.createTempSync('rd-scope-page-');
    addTearDown(() => root.delete(recursive: true));
    library = ReleaseLibrary(root: Directory('${root.path}/library'));
    await t.runAsync(() async {
      final seed = await _bundle();
      try {
        await library.save(seed);
      } finally {
        await seed.close();
      }
      original = await library.open((await library.entries(_project)).single);
    });
    SharedPreferences.setMockInitialValues({});
    store = DeckStore(await SharedPreferences.getInstance());
    await store.save(const Deck(projects: [_project]));
    await store.savePreferences(Preferences(
        autoCheck: false, theme: phone ? ThemeMode.dark : ThemeMode.light));
    final deck = store.load();
    final project = deck.projects.single;
    transport = TestTransport();
    screen = GlobalKey();
    await t.pumpWidget(RepaintBoundary(
        key: screen,
        child: ReleaseDeck(store: store, initial: deck, transport: transport)));
    await t.pumpAndSettle();
    Navigator.of(t.element(find.byType(Dashboard))).push(
        MaterialPageRoute<void>(
            builder: (_) => ProjectPage(
                project: project,
                stage: project.stages.single,
                store: store,
                transport: transport,
                initialBundle: original,
                library: library)));
    await t.pumpAndSettle();
    await openScope(t);
  }

  Future<void> finish(WidgetTester t) async {
    expect(transport.calls, isEmpty);
    expect(store.projectRecords, isEmpty);
    expect(find.byWidgetPredicate((w) => w is TextField && w.obscureText),
        findsNothing);
    expect(t.takeException(), isNull);
    // 页面负责关闭所持项目包。等待真实文件清理，不跨 FakeAsync 区域重复 close。
    await t.pumpWidget(const SizedBox.shrink());
    await waitForUi(
        t, () => original.files.values.every((file) => !file.existsSync()));
  }

  Future<void> selectWeb(WidgetTester t) async {
    await _tap(t, _pick('web'));
    expect(_checked(t, _pick('web')), isTrue);
    expect(_checked(t, _pick('api')), isNull);
    expect(_checked(t, _pick('reports')), isFalse);
    expect(_checked(t, _pick('worker')), isFalse);
    expect(t.getTopLeft(_id('split.step.api')).dy,
        lessThan(t.getTopLeft(_id('split.step.web')).dy));
    expect(find.textContaining('2 项服务  ·  3 个实例'), findsOneWidget);
    expect(find.textContaining('reports · 保留原有报表入口'), findsOneWidget);
    await _type(t, _version);
    expect(_checked(t, ack), isFalse);
    expect(_ready(t), isFalse);
    await _tap(t, ack);
    expect(_checked(t, ack), isTrue);
    expect(_ready(t), isTrue);
  }

  Future<void> verifyLibrary(WidgetTester t) async {
    await t.runAsync(() async {
      final entries = await library.entries(_project);
      expect(entries, hasLength(2));
      final full = await library
          .open(entries.singleWhere((e) => e.manifest.version == _original));
      try {
        expect(full.manifest.digest, original.manifest.digest);
        expect(full.files.keys, ['web', 'api', 'reports', 'worker']);
        final part = await library
            .open(entries.singleWhere((e) => e.manifest.version == _version));
        try {
          expect(part.manifest.projectId, full.manifest.projectId);
          expect(part.manifest.digest, isNot(full.manifest.digest));
          expect(part.manifest.items.map((i) => i.toJson()),
              full.manifest.items.take(2).map((i) => i.toJson()));
          expect(part.manifest.ordered.map((i) => i.name), ['api', 'web']);
          expect(part.files.keys, ['web', 'api']);
          for (final name in part.files.keys) {
            expect(await part.files[name]!.readAsBytes(),
                await full.files[name]!.readAsBytes());
          }
        } finally {
          await part.close();
        }
      } finally {
        await full.close();
      }
    });
  }

  for (final phone in [false, true]) {
    final platform = phone ? 'phone' : 'desktop';
    testWidgets('按服务拆包样图 $platform，保存独立项目包并换回完整包', (t) async {
      await mount(t, phone: phone);
      await selectWeb(t);
      await Scrollable.ensureVisible(t.element(find.text('执行顺序')),
          alignment: .04);
      await t.pumpAndSettle();
      expect(find.text('灰度 · 华东').hitTestable(), findsOneWidget);
      if (render) await capture(t, screen, 'scope-$platform');
      await press(t, create);
      await waitForUi(t, () => restore.evaluate().isNotEmpty);
      expect(split, findsNothing);
      expect(find.text('2 项服务  ·  3 个实例'), findsOneWidget);
      expect(original.files.values.every((file) => file.existsSync()), isTrue);
      await press(t, find.text('保存 $_version 到版本库'));
      await waitForUi(
          t, () => find.textContaining('已保存到本地版本库').evaluate().isNotEmpty);
      await press(t, restore);
      await waitForUi(
          t,
          () =>
              split.evaluate().isNotEmpty &&
              t.widget<TextButton>(split).onPressed != null);
      expect(restore, findsNothing);
      expect(find.text('保存 $_original 到版本库'), findsOneWidget);
      expect(find.text('4 项服务  ·  5 个实例'), findsOneWidget);
      // 重新打开版本库，而不是读取页面刚才生成、现已释放的临时包。
      await verifyLibrary(t);
      await openScope(t);
      await _tap(t, find.byType(CloseButton));
      await finish(t);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }

  testWidgets('变更版本或范围重置下游确认，自动依赖可显式保留，关闭后重开无旧选择', (t) async {
    await mount(t);
    await selectWeb(t);
    await _type(t, _original);
    expect(find.textContaining('与原包不同'), findsOneWidget);
    expect(_checked(t, ack), isFalse);
    await _tap(t, ack);
    expect(_ready(t), isFalse);
    await _type(t, '2.8.2-web');
    expect(_checked(t, ack), isFalse);
    await _tap(t, ack);
    expect(_ready(t), isTrue);
    await _tap(t, _pick('worker'));
    expect(_checked(t, ack), isFalse);
    expect(_ready(t), isFalse);
    await _tap(t, _pick('api'));
    expect(_checked(t, _pick('api')), isTrue);
    await _tap(t, _pick('web'));
    expect(_checked(t, _pick('api')), isTrue);
    expect(find.textContaining('web、reports'), findsWidgets);
    await _tap(t, _pick('api'));
    expect(ack, findsNothing);
    expect(_ready(t), isTrue, reason: '独立 worker 没有下游风险');
    await _tap(t, find.byType(CloseButton));
    expect(restore, findsNothing);
    expect(find.text('保存 $_original 到版本库'), findsOneWidget);
    await openScope(t);
    await _tap(t, _pick('worker'));
    expect(t.widget<TextField>(_id('split.version')).controller!.text, isEmpty);
    await _tap(t, find.byType(CloseButton));
    await t.runAsync(() async {
      final saved = (await library.entries(_project)).single;
      expect(saved.manifest.digest, original.manifest.digest);
    });
    await finish(t);
  });

  testWidgets('窄窗放大字号时传递依赖和全量范围仍受约束，独立版本可滚动核对', (t) async {
    await mount(t);
    t.view.physicalSize = const Size(320, 600);
    t.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpAndSettle();
    await _tap(t, _pick('reports'));
    expect(_checked(t, _pick('web')), isNull);
    expect(_checked(t, _pick('api')), isNull);
    expect(ack, findsNothing);
    await _type(t, '../2.8.1');
    expect(_ready(t), isFalse);
    await _type(t, '2.8.1-reports');
    expect(_ready(t), isTrue);
    await _tap(t, _pick('worker'));
    expect(_ready(t), isFalse);
    expect(find.textContaining('已包含整个项目'), findsOneWidget);
    await t.ensureVisible(create);
    await t.pumpAndSettle();
    expect(create.hitTestable(), findsOneWidget);
    await finish(t);
  });

  testWidgets('预览后依赖被等长替换，核验失败且不换包、不保存、不预检', (t) async {
    await mount(t);
    await selectWeb(t);
    final api = original.files['api']!;
    final before = api.lastModifiedSync();
    final bytes = api.readAsBytesSync();
    bytes.last ^= 1;
    api.writeAsBytesSync(bytes, flush: true);
    api.setLastModifiedSync(before);
    await press(t, create);
    await waitForUi(
        t, () => find.textContaining('SHA-256 不匹配').evaluate().isNotEmpty);
    expect(_pick('web'), findsOneWidget);
    await _tap(t, find.byType(CloseButton));
    expect(restore, findsNothing);
    expect(find.text('保存 $_original 到版本库'), findsOneWidget);
    await t.runAsync(() async {
      final full = await library.open((await library.entries(_project)).single);
      try {
        expect(await full.files['api']!.readAsBytes(), isNot(equals(bytes)));
      } finally {
        await full.close();
      }
    });
    await finish(t);
  });

  testWidgets('生成期间当前项目配置改变，不采用旧范围副本或自动发起任务', (t) async {
    await mount(t);
    await selectWeb(t);
    final changed = _project.withSiteName(_stage, '华北');
    await store.save(Deck(projects: [changed]));
    await press(t, create);
    await waitForUi(
        t, () => find.textContaining('未选用新包').evaluate().isNotEmpty);
    expect(restore, findsNothing);
    expect(find.text('保存 $_original 到版本库'), findsOneWidget);
    expect(original.files.values.every((file) => file.existsSync()), isTrue);
    await finish(t);
  });
}
