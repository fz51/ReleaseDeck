import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/library_page.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/release_library.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

class _Sample {
  _Sample(this.root, this.library, this.current, this.next);
  final Directory root;
  final ReleaseLibrary library;
  final ReleaseManifest current, next;
  final project = const Project('订单服务');
  LibraryEntry? chosen;
  File package(ReleaseManifest plan) => File(
      '${root.path}/cache/${plan.projectId}/${plan.digest}/release.rdbundle');
}

class _DelayedLibrary extends ReleaseLibrary {
  _DelayedLibrary(Directory root) : super(root: root);
  final pending = Completer<LibraryVerification>();
  Future<void>? signal;
  @override
  Future<LibraryVerification> verify(LibraryEntry entry,
      {Future<void>? cancel}) {
    signal = cancel;
    return pending.future;
  }
}

Future<_Sample> _sample() async {
  final root = await Directory.systemTemp.createTemp('rd-library-page-');
  const project = Project('订单服务');
  final library = ReleaseLibrary(root: Directory('${root.path}/cache'));
  final bundles = <ReleaseBundle>[];
  addTearDown(() async {
    for (final bundle in bundles) {
      await bundle.close();
    }
    await root.delete(recursive: true);
  });
  Future<ReleaseBundle> version(String tag, bool next) async {
    final a = await File('${root.path}/api-${next ? 'new' : 'old'}.zip')
        .writeAsString(next ? 'api-new' : 'api-old');
    final b = await File('${root.path}/${next ? 'web' : 'legacy'}.zip')
        .writeAsString(next ? 'web-content' : 'legacy-content');
    final api = await ReleaseItem.fromFile('网关 API', next ? 'v2' : 'v1', a,
        compatibility: next ? 'Java 17' : '');
    final second = await ReleaseItem.fromFile(
        next ? '管理前端' : '旧任务', next ? 'v2' : 'v1', b,
        dependsOn: next ? ['网关 API'] : []);
    final manifest = ReleaseManifest(
        project: project.name,
        projectId: project.id,
        version: tag,
        items: [api, second]);
    final bundle =
        await ReleaseBundle.fromFiles(manifest, {api.name: a, second.name: b});
    bundles.add(bundle);
    await library.save(bundle);
    final file = File(
        '${root.path}/cache/${project.id}/${manifest.digest}/manifest.json');
    await file.setLastModified(DateTime.utc(
        2026,
        11,
        next
            ? 22
            : tag == 'v0'
                ? 18
                : 20,
        9,
        30));
    return bundle;
  }

  final old = await version('v1', false);
  final next = await version('v2', true);
  final missing = await version('v0', false);
  await File(
          '${root.path}/cache/${project.id}/${missing.manifest.digest}/release.rdbundle')
      .delete();
  return _Sample(root, library, old.manifest, next.manifest);
}

Future<void> _idle(WidgetTester t) async {
  for (var i = 0; i < 1000; i++) {
    await t.pump(const Duration(milliseconds: 40));
    if (find.byType(LinearProgressIndicator).evaluate().isEmpty) {
      await t.pumpAndSettle();
      return;
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
  }
  fail('本地缓存操作未结束');
}

Finder id(String key) => find.byKey(ValueKey(key));
Future<void> _tap(WidgetTester t, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    await t.scrollUntilVisible(finder, 160,
        scrollable: find
            .descendant(
                of: id('library.detail'), matching: find.byType(Scrollable))
            .first);
  }
  await t.ensureVisible(finder);
  await t.tap(finder);
  await t.pump();
  await _idle(t);
}

Future<void> _open(WidgetTester t, _Sample sample,
    {GlobalKey? screen, bool dark = false}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final store = DeckStore(prefs);
  await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
  await t.pumpAndSettle();
  final app = t.widget<MaterialApp>(find.byType(MaterialApp));
  final page = MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: dark ? app.darkTheme : app.theme,
      home: Builder(
          builder: (context) => Scaffold(
              body: Center(
                  child: FilledButton(
                      key: const ValueKey('open.library'),
                      onPressed: () async {
                        sample.chosen = await showReleaseLibrary(context,
                            library: sample.library,
                            project: sample.project,
                            current: sample.current);
                      },
                      child: const Text('打开本地版本库'))))));
  await t.pumpWidget(
      screen == null ? page : RepaintBoundary(key: screen, child: page));
  await t.tap(id('open.library'));
  await t.pump();
  await _idle(t);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_LIBRARY'] == '1';
  if (render) setUpAll(loadFonts);
  for (final phone in [false, true]) {
    final name = phone ? 'phone' : 'desktop';
    testWidgets('真实本机样包 $name 检索、可用性、核验、清单差异和选用', (t) async {
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final sample = (await t.runAsync(_sample))!;
      final screen = GlobalKey();
      await _open(t, sample, screen: screen, dark: phone);
      expect(find.textContaining('包缺失或长度异常'), findsOneWidget);
      await t.enterText(id('library.search'), '网关 v2');
      await t.pumpAndSettle();
      expect(id('library.entry.${sample.current.digest}'), findsNothing);
      expect(id('library.entry.${sample.next.digest}'), findsOneWidget);
      await t.enterText(id('library.search'), '');
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pumpAndSettle();
      await _tap(t, id('library.entry.${sample.next.digest}'));
      expect(t.widget<FilledButton>(id('library.choose')).onPressed, isNull);
      expect(find.textContaining('来源：本机缓存'), findsOneWidget);
      expect(find.textContaining('新增 1 · 删除 1 · 修改 1'), findsOneWidget);
      expect(find.textContaining('删除：旧任务'), findsOneWidget);
      await _tap(t, id('library.verify'));
      expect(find.textContaining('全部制品 SHA-256 通过'), findsOneWidget);
      expect(t.widget<FilledButton>(id('library.choose')).onPressed, isNotNull);
      if (render) await capture(t, screen, 'library-$name');
      expect(t.takeException(), isNull);
      await _tap(t, id('library.choose'));
      expect(sample.chosen?.manifest.digest, sample.next.digest);
      await t.runAsync(() async {
        final opened = await sample.library.open(sample.chosen!);
        expect(opened.manifest.digest, sample.next.digest);
        await opened.close();
      });
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('重新核验等长篡改会撤销选用，逐件显示摘要错误，刷新清除旧核验报告', (t) async {
    final sample = (await t.runAsync(_sample))!;
    await _open(t, sample);
    await _tap(t, id('library.entry.${sample.next.digest}'));
    await _tap(t, id('library.verify'));
    expect(t.widget<FilledButton>(id('library.choose')).onPressed, isNotNull);
    await t.runAsync(() async {
      final bytes = await sample.package(sample.next).readAsBytes();
      bytes.last ^= 1;
      await sample.package(sample.next).writeAsBytes(bytes, flush: true);
    });
    await _tap(t, id('library.verify'));
    expect(t.widget<FilledButton>(id('library.choose')).onPressed, isNull);
    await _tap(t, id('library.item.管理前端'));
    expect(find.text('SHA-256 不符'), findsOneWidget);
    await _tap(t, id('library.refresh'));
    await t.drag(id('library.detail'), const Offset(0, 1200));
    await t.pumpAndSettle();
    expect(t.widget<FilledButton>(id('library.choose')).onPressed, isNull);
    expect(find.textContaining('实际 SHA-256：'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('移除只在显式确认后执行，未知目录条目阻断删除并保留所有缓存', (t) async {
    final sample = (await t.runAsync(_sample))!;
    await _open(t, sample);
    await _tap(t, id('library.entry.${sample.next.digest}'));
    await _tap(t, id('library.remove'));
    expect(find.text('移除本机缓存'), findsOneWidget);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(
        (await t.runAsync(() => sample.library.entries(sample.project)))!
            .length,
        3);
    final unknown = File('${sample.package(sample.next).parent.path}/keep');
    await t.runAsync(() => unknown.writeAsString('untouched'));
    await _tap(t, id('library.remove'));
    await _tap(t, id('library.delete.confirm'));
    expect(find.textContaining('无法读取或修改本机缓存'), findsOneWidget);
    expect(await t.runAsync(() => unknown.readAsString()), 'untouched');
    expect(
        await t.runAsync(() => sample.package(sample.next).exists()), isTrue);
    await t.runAsync(unknown.delete);
    await _tap(t, id('library.remove'));
    await _tap(t, id('library.delete.confirm'));
    expect(
        (await t.runAsync(() => sample.library.entries(sample.project)))!
            .length,
        2);
    expect(sample.current.items.length, 2);
    expect(await t.runAsync(() => sample.package(sample.current).exists()),
        isTrue);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('取消后迟到的成功报告不得重新启用选用，也不保留旧核验权限', (t) async {
    final original = (await t.runAsync(_sample))!;
    final delayed = _DelayedLibrary(Directory('${original.root.path}/cache'));
    final sample =
        _Sample(original.root, delayed, original.current, original.next);
    await _open(t, sample);
    await _tap(t, id('library.entry.${sample.next.digest}'));
    await t.tap(id('library.verify'));
    await t.pump();
    expect(id('library.cancel'), findsOneWidget);
    await t.tap(id('library.cancel'));
    await t.pump();
    var cancelled = false;
    delayed.signal!.then((_) => cancelled = true);
    await t.pump();
    expect(cancelled, isTrue);
    delayed.pending.complete(LibraryVerification(true, '迟到成功报告', [
      for (final item in sample.next.items)
        LibraryItemVerification(item, LibraryItemState.verified,
            actualSha256: item.sha256)
    ]));
    await _idle(t);
    expect(t.widget<FilledButton>(id('library.choose')).onPressed, isNull);
    expect(find.text('迟到成功报告'), findsNothing);
    expect(find.textContaining('核验已取消'), findsOneWidget);
    expect(sample.chosen, isNull);
    await t.pumpWidget(const SizedBox());
  });
}
