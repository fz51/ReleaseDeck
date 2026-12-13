import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/release_library.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/release_revision.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show FixturePicker, press, waitForUi;
import 'widget_test.dart' show TestTransport;

const _stage = Stage('灰度', site: '华东', services: [
  Service(name: 'web', host: 'web.example.test', user: 'deploy', root: '~/web'),
  Service(
      name: 'api',
      instanceName: '主节点',
      host: 'a.example.test',
      user: 'deploy',
      root: '~/api'),
  Service(
      name: 'api',
      instanceName: '副节点',
      host: 'b.example.test',
      user: 'deploy',
      root: '~/api'),
  Service(
      name: 'worker', host: 'job.example.test', user: 'deploy', root: '~/job'),
]);
const _project = Project('订单中心', stages: [_stage]);
const _deck = Deck(projects: [_project]);

Future<ReleaseBundle> _bundle() async {
  final file = File('test/fixtures/site-v1.zip');
  final api = await ReleaseItem.fromFile('api', 'v1', file);
  final web = await ReleaseItem.fromFile('web', 'v1', file,
      dependsOn: ['api'], compatibility: '兼容 API v1');
  return ReleaseBundle.fromFiles(
      ReleaseManifest(
          project: _project.name,
          projectId: _project.id,
          version: 'v1',
          items: [api, web]),
      {'api': file, 'web': file});
}

Finder _k(String label) => find.byKey(ValueKey('manifest.$label'));
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_REVISION'] == '1';
  setUpAll(() async {
    if (!render) return;
    await loadFonts();
    final loader = FontLoader('Segoe UI');
    for (final weight in ['Regular', 'Bold']) {
      final font =
          await File('$captureDirectory/NotoSansSC-$weight.otf').readAsBytes();
      loader.addFont(Future.value(ByteData.sublistView(font)));
    }
    await loader.load();
  });

  test('派生包核对项目与目标模板，身份相同改名仍能复用，拒绝把旧版本绑定到新文件', () async {
    final source = await _bundle();
    addTearDown(source.close);
    expect(
        () => ReleaseRevision(
            source, const Project('其他', stages: [_stage]), _stage),
        throwsFormatException);
    expect(() => ReleaseRevision(source, _project, const Stage('不存在')),
        throwsFormatException);
    final missing = _stage.withServices(_stage.services.take(1).toList());
    expect(
        () => ReleaseRevision(source, _project.withStages([missing]), missing),
        throwsFormatException);
    final wrong = _stage.withServices([
      ..._stage.services,
      const Service(
          name: 'api',
          host: 'other.test',
          user: 'deploy',
          root: '~/api',
          template: 'jar')
    ]);
    expect(() => ReleaseRevision(source, _project.withStages([wrong]), wrong),
        throwsFormatException);
    final revision = ReleaseRevision(source,
        Project('重命名', id: _project.id, stages: const [_stage]), _stage);
    final old = source.manifest.items.first;
    revision.check(old, reuse: true);
    for (final change in [
      {'sha256': '0' * 64},
      {'fileName': 'other.zip'},
      {'size': 1},
      {'template': 'custom'}
    ]) {
      final modified = ReleaseItem.fromJson({...old.toJson(), ...change});
      for (final reuse in [true, false]) {
        expect(() => revision.check(modified, reuse: reuse),
            throwsFormatException);
      }
    }
    expect(revision.items.keys, ['api', 'web']);
    expect(() => revision.items.clear(), throwsUnsupportedError);
  });

  late Directory root;
  late FixturePicker picker;
  late ReleaseBundle base;
  late TestTransport transport;
  late ReleaseLibrary library;
  late GlobalKey screen;
  late DeckStore store;
  Future<void> mount(WidgetTester t, bool phone) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = phone ? const Size(390, 844) : const Size(1280, 720);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final original = FilePicker.platform;
    addTearDown(() => FilePicker.platform = original);
    await t.runAsync(() async {
      root = await Directory.systemTemp.createTemp('rd-edit-');
      library = ReleaseLibrary(root: Directory('${root.path}/library'));
      final seed = await _bundle();
      await library.save(seed);
      await seed.close();
      final restarted = ReleaseLibrary(root: Directory('${root.path}/library'));
      base = await restarted.open((await restarted.entries(_project)).single);
    });
    addTearDown(() async {
      // ProjectPage 持有并关闭打开的项目包，不跨测试的 FakeAsync 区域再次等待同一个 Future。
      await root.delete(recursive: true);
    });
    picker = FixturePicker()..folder = root.path;
    FilePicker.platform = picker;
    SharedPreferences.setMockInitialValues({});
    store = DeckStore(await SharedPreferences.getInstance());
    await store.save(_deck);
    await store.savePreferences(Preferences(
        theme: phone ? ThemeMode.dark : ThemeMode.light, autoCheck: false));
    transport = TestTransport();
    screen = GlobalKey();
    await t.pumpWidget(RepaintBoundary(
        key: screen,
        child:
            ReleaseDeck(store: store, initial: _deck, transport: transport)));
    await t.pumpAndSettle();
    Navigator.of(t.element(find.byType(Dashboard))).push(
        MaterialPageRoute<void>(
            builder: (_) => ProjectPage(
                project: _project,
                stage: _stage,
                store: store,
                transport: transport,
                library: library,
                initialBundle: base)));
    await t.pumpAndSettle();
    await press(t, find.byKey(const ValueKey('batch.revise')));
    await t.pumpAndSettle();
    expect(_k('pick.worker'), findsNothing);
    expect(find.textContaining('本次仅包含原包'), findsOneWidget);
    expect(find.textContaining('2 个实例'), findsOneWidget);
  }

  Future<void> replace(WidgetTester t) async {
    picker.files.add(File('test/fixtures/site-v2.zip'));
    await press(t, _k('pick.web'));
    await waitForUi(t, () => _k('restore.web').evaluate().isNotEmpty);
    expect(t.widget<TextFormField>(_k('version.web')).initialValue, '');
  }

  for (final phone in [false, true]) {
    final platform = phone ? 'phone' : 'desktop';
    testWidgets('重启后只更换 web，恢复和取消不污染源包，复用服务和依赖并获得独立副本 $platform', (t) async {
      await mount(t, phone);
      await press(t, find.text('取消'));
      await t.pumpAndSettle();
      expect(base.files.values.every((f) => f.existsSync()), isTrue);
      await press(t, find.byKey(const ValueKey('batch.revise')));
      await t.pumpAndSettle();
      await t.enterText(_k('version'), 'v1');
      await press(t, _k('check'));
      expect(find.textContaining('与原包不同'), findsOneWidget);
      await t.enterText(_k('version'), 'v2');
      await press(t, _k('check'));
      await waitForUi(
          t, () => find.textContaining('没有服务变化').evaluate().isNotEmpty);
      await replace(t);
      await t.enterText(_k('note.web'), '测试说明');
      await press(t, _k('restore.web'));
      await t.pumpAndSettle();
      expect(t.widget<TextFormField>(_k('version.web')).initialValue, 'v1');
      expect(t.widget<TextFormField>(_k('note.web')).initialValue, '兼容 API v1');
      expect(_k('restore.web'), findsNothing);
      await replace(t);
      await t.enterText(_k('version.web'), 'v1');
      await press(t, _k('check'));
      await waitForUi(
          t, () => find.textContaining('请使用新的服务版本').evaluate().isNotEmpty);
      await t.enterText(_k('version.web'), 'v2');
      await press(t, _k('check'));
      await waitForUi(t, () => _k('use').evaluate().isNotEmpty);
      expect(find.text('沿用原版'), findsOneWidget);
      expect(find.textContaining('v1 → v2'), findsOneWidget);
      expect(find.textContaining('更换制品 1 件'), findsOneWidget);
      expect(find.textContaining('兼容 API v1'), findsOneWidget);
      expect(find.textContaining('前置服务  api'), findsOneWidget);
      if (render) await capture(t, screen, 'tools-revision-$platform');
      await press(t, _k('export'));
      await waitForUi(t, () => find.text('保存 v2 到版本库').evaluate().isNotEmpty);
      await waitForUi(t, () => !base.files.values.first.existsSync());
      expect(find.text('基于 v1 创建'), findsOneWidget);
      expect(transport.calls, isEmpty);
      expect(store.projectRecords, isEmpty);
      await t.runAsync(() async {
        final output = (await root
            .list()
            .where((e) => e.path.endsWith('.rdbundle'))
            .single) as File;
        final updated = await ReleaseBundle.open(output);
        try {
          expect(updated.manifest.ordered.map((i) => i.name), ['api', 'web']);
          expect(updated.manifest.items.first.toJson(),
              base.manifest.items.first.toJson());
          expect(updated.manifest.items.last.version, 'v2');
          expect(updated.manifest.items.last.dependsOn, ['api']);
          expect(updated.manifest.items.last.sha256,
              isNot(base.manifest.items.last.sha256));
          final old =
              await library.open((await library.entries(_project)).single);
          expect(old.manifest.digest, base.manifest.digest);
          expect(await old.files['api']!.readAsBytes(),
              await updated.files['api']!.readAsBytes());
          await old.close();
        } finally {
          await updated.close();
        }
      });
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }

  testWidgets('版本库重开后可以独立导出完整包，取消、同名占用、确认后篡改均不写入', (t) async {
    await mount(t, false);
    await press(t, find.text('取消'));
    await t.pumpAndSettle();
    await press(t, find.byKey(const ValueKey('batch.tools')));
    await t.pumpAndSettle();
    final open = find.byKey(const ValueKey('batch.export'));
    final yes = find.byKey(const ValueKey('batch.export-confirm'));
    Future<void> preview() async {
      await press(t, open);
      await waitForUi(t, () => yes.evaluate().isNotEmpty);
      expect(
          find.descendant(
              of: find.byType(AlertDialog),
              matching: find.textContaining(base.manifest.digest)),
          findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(AlertDialog),
              matching: find.textContaining('a.example.test')),
          findsNothing);
    }

    List<File> packages() => root
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.rdbundle'))
        .toList();
    await preview();
    await press(t, find.text('取消'));
    await t.pumpAndSettle();
    expect(packages(), isEmpty);
    await preview();
    await press(t, yes);
    await waitForUi(
        t, () => find.textContaining('已核验并导出').evaluate().isNotEmpty);
    final file = packages().single;
    await t.runAsync(() async {
      final exported = await ReleaseBundle.open(file);
      expect(exported.manifest.digest, base.manifest.digest);
      await exported.close();
    });
    final prior = file.readAsBytesSync();
    await preview();
    await press(t, yes);
    await waitForUi(
        t, () => find.textContaining('已有同名项目包').evaluate().isNotEmpty);
    expect(file.readAsBytesSync(), prior);
    file.deleteSync();
    await preview();
    final api = base.files['api']!;
    final bytes = api.readAsBytesSync();
    bytes.last ^= 1;
    api.writeAsBytesSync(bytes);
    await press(t, yes);
    await waitForUi(
        t, () => find.textContaining('制品 SHA-256 不匹配').evaluate().isNotEmpty);
    expect(packages(), isEmpty);
    expect(transport.calls, isEmpty);
    expect(store.projectRecords, isEmpty);
    await t.runAsync(base.close);
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final after in [false, true]) {
    testWidgets('派生项目包拒绝复用制品等长篡改，不能把新摘要当成可信原摘要 after=$after', (t) async {
      await mount(t, false);
      await t.enterText(_k('version'), 'v2');
      await replace(t);
      if (after) {
        await press(t, _k('check'));
        await waitForUi(t, () => _k('use').evaluate().isNotEmpty);
      }
      final original = base.files['api']!;
      final bytes = original.readAsBytesSync();
      bytes[0] ^= 1;
      original.writeAsBytesSync(bytes);
      await press(t, _k(after ? 'use' : 'check'));
      await waitForUi(t, () => _k('error').evaluate().isNotEmpty);
      expect(find.textContaining(after ? 'SHA-256 不匹配' : '原制品与清单不符'),
          findsOneWidget);
      expect(transport.calls, isEmpty);
      expect(store.projectRecords, isEmpty);
      await t.runAsync(base.close);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}
