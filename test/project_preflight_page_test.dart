import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/release_library.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'project_preflight_batch_test.dart' show ReadProbe;

Finder _id(String key) => find.byKey(ValueKey('batch.$key'));

Future<void> _wait(WidgetTester t, bool Function() found) async {
  final elapsed = Stopwatch()..start();
  while (!found()) {
    if (elapsed.elapsed.inSeconds > 30) fail('等待项目预检超时');
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 18)));
    await t.pump(const Duration(milliseconds: 35));
    expect(t.takeException(), isNull);
  }
  await t.pump(const Duration(milliseconds: 400));
}

Future<void> _tap(WidgetTester t, Finder button) async {
  if (button.evaluate().isEmpty) {
    await t.scrollUntilVisible(button, 180,
        scrollable: find.byType(Scrollable).first);
  }
  await t.ensureVisible(button);
  await t.pump();
  await t.tap(button);
  await t.pump();
}

void main() {
  final render = Platform.environment['RELEASEDECK_CAPTURE_PREFLIGHT'] == '1';
  if (render) setUpAll(loadFonts);
  for (final small in [false, true]) {
    final device = small ? 'phone' : 'desktop';
    testWidgets('预检摘要和按失败筛选 $device', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize =
          small ? const Size(390, 844) : const Size(1280, 720);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      const stage = Stage('预发布', services: [
        Service(name: 'api', host: 'api.test', user: 'deploy', root: '~/api'),
        Service(name: 'web', host: 'web.test', user: 'deploy', root: '~/web'),
      ]);
      const project = Project('门店系统', stages: [stage]);
      await store.save(Deck(projects: const [
        project
      ], pins: {
        for (final svc in stage.services) svc.pinKey: 'pin-${svc.pinKey}'
      }));
      await store.savePreferences(const Preferences(preflightParallelism: 2));
      final b = (await t.runAsync(() async {
        final file = File('test/fixtures/site-v2.zip');
        final manifest = ReleaseManifest(
            project: project.name,
            projectId: project.id,
            version: 'v2',
            items: [
              await ReleaseItem.fromFile('api', 'v2', file),
              await ReleaseItem.fromFile('web', 'v2', file, dependsOn: ['api']),
            ]);
        return ReleaseBundle.fromFiles(manifest, {'api': file, 'web': file});
      }))!;

      final key = GlobalKey();
      final probe = ReadProbe();
      await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
      await t.pumpAndSettle();
      final app = t.widget<MaterialApp>(find.byType(MaterialApp));
      await t.pumpWidget(RepaintBoundary(
          key: key,
          child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: small ? app.darkTheme : app.theme,
              home: ProjectPage(
                  project: project,
                  stage: stage,
                  store: store,
                  transport: probe,
                  initialBundle: b))));
      await t.pumpAndSettle();
      await _tap(t, _id('check'));
      for (final s in stage.services) {
        await _wait(t, () => find.text('连接服务器').evaluate().isNotEmpty);
        await t.enterText(find.byType(TextField), 'local-deploy@${s.pinKey}');
        await _tap(t, find.text('连接'));
        await t.pump(const Duration(milliseconds: 400));
      }
      await _wait(t, () => find.text('预检已通过').evaluate().isNotEmpty);
      await t.pumpAndSettle();
      expect(probe.peak, 1);
      expect(probe.calls, hasLength(2));
      probe.denied.add('web.test:22');
      await _tap(t, _id('check'));
      await _wait(t, () => _id('onlyFailures').evaluate().isNotEmpty);
      await t.pumpAndSettle();
      expect(probe.peak, 2);
      expect(probe.calls, hasLength(4));
      expect(find.textContaining('最多同时检查 2 个地址'), findsOneWidget);
      await _tap(t, _id('onlyFailures'));
      await t.pumpAndSettle();
      expect(t.widget<FilledButton>(_id('deploy')).onPressed, isNull);
      expect(find.text('1.  api'), findsNothing);
      expect(find.text('2.  web'), findsOneWidget);
      expect(find.textContaining('目录无权限'), findsOneWidget);
      expect(probe.calls, hasLength(4));
      await t.ensureVisible(_id('check'));
      if (render) await capture(t, key, 'preflight-blocked-$device');
      await _tap(t, _id('onlyFailures'));
      await t.pumpAndSettle();
      expect(find.text('1.  api'), findsOneWidget);
      probe.denied.clear();
      await _tap(t, _id('check'));
      await _wait(t, () => find.text('预检已通过').evaluate().isNotEmpty);
      await t.pumpAndSettle();
      expect(_id('onlyFailures'), findsNothing);
      expect(find.textContaining('2 份制品一致'), findsOneWidget);
      expect(find.textContaining('解压 4 个文件 1.2 KiB'), findsOneWidget);
      if (_id('deploy').evaluate().isEmpty) {
        await t.scrollUntilVisible(_id('deploy'), 130,
            scrollable: find.byType(Scrollable).first);
      }
      expect(t.widget<FilledButton>(_id('deploy')).onPressed, isNotNull);
      expect(probe.calls, hasLength(6));
      expect(store.projectRecords, isEmpty);
      await t.ensureVisible(_id('check'));
      if (render) await capture(t, key, 'preflight-ready-$device');
      // 目录排障可能涉及全部已授权主机，离开后不能再用此前的预检发布。
      await _tap(t, find.text('2.  web'));
      await t.pumpAndSettle();
      await _tap(t, find.text('打开此主机终端'));
      await t.pumpAndSettle();
      expect(find.text('门店系统 / 预发布 / web'), findsOneWidget);
      expect(find.textContaining('~/web'), findsOneWidget);
      expect(find.text('连接服务器'), findsOneWidget);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(t.widget<FilledButton>(_id('deploy')).onPressed, isNull);
      expect(probe.calls, hasLength(6));
      expect(store.projectRecords, isEmpty);
      await t.runAsync(b.close);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    });
  }
  for (final small in [false, true]) {
    final device = small ? 'phone' : 'desktop';
    testWidgets('项目差异筛选 $device 多词检索不影响发版范围，返回全量才允许提交', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize =
          small ? const Size(390, 844) : const Size(1280, 720);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      const names = ['api', 'web', 'worker', 'gateway'];
      final target = Stage('生产', services: [
        for (final name in names)
          Service(
              name: name,
              user: 'deploy',
              host: '$name.test',
              root: '~/apps/$name')
      ]);
      final project = Project('门店系统', stages: [target]);
      await store.save(Deck(projects: [
        project
      ], pins: {
        for (final svc in target.services) svc.pinKey: 'pin-${svc.pinKey}'
      }));
      final b = (await t.runAsync(() async {
        final file = File('test/fixtures/site-v2.zip');
        final plan = ReleaseManifest(
            project: project.name,
            projectId: project.id,
            version: '2026.12.1',
            items: [
              for (final name in names)
                await ReleaseItem.fromFile(name, 'v2', file,
                    dependsOn: name == 'api' ? [] : ['api'])
            ]);
        return ReleaseBundle.fromFiles(
            plan, {for (final name in names) name: file});
      }))!;
      final probe = ReadProbe()
        ..matching['api.test:22'] = b.manifest.items.first.sha256;
      await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
      await t.pumpAndSettle();
      final app = t.widget<MaterialApp>(find.byType(MaterialApp));
      final key = GlobalKey();
      await t.pumpWidget(RepaintBoundary(
          key: key,
          child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: small ? app.darkTheme : app.theme,
              home: ProjectPage(
                  project: project,
                  stage: target,
                  store: store,
                  transport: probe,
                  initialBundle: b))));
      await t.pumpAndSettle();
      expect(find.text('跨设备核对'), findsNothing);
      expect(_id('tools'), findsOneWidget);
      await _tap(t, _id('check'));
      for (final svc in target.services) {
        await _wait(t, () => find.text('连接服务器').evaluate().isNotEmpty);
        await t.enterText(
            find.byType(TextField).last, 'local-deploy@${svc.pinKey}');
        await _tap(t, find.text('连接'));
        await t.pump(const Duration(milliseconds: 400));
      }
      bool enabled() => t.widget<FilledButton>(_id('deploy')).onPressed != null;
      await _wait(t, enabled);
      await t.pumpAndSettle();
      expect(find.textContaining('预计上传 1.9 KiB'), findsOneWidget);
      expect(find.text('内容一致'), findsOneWidget);
      final bottom = t.getRect(_id('deploy'));
      await _tap(t, _id('onlyChanges'));
      await t.pumpAndSettle();
      expect(enabled(), isFalse);
      expect(find.textContaining('显示 3 / 4'), findsOneWidget);
      expect(find.text('1.  api'), findsNothing);
      expect(find.text('2.  web'), findsOneWidget);
      await t.enterText(_id('search'), '  WEB.test  v1 ');
      await t.pumpAndSettle();
      expect(find.textContaining('显示 1 / 4'), findsOneWidget);
      expect(find.text('2.  web'), findsOneWidget);
      expect(find.text('3.  worker'), findsNothing);
      expect(enabled(), isFalse);
      if (render) await capture(t, key, 'plan-filter-$device');
      await t.enterText(_id('search'), '无此实例');
      await t.pumpAndSettle();
      expect(find.textContaining('没有匹配的实例'), findsOneWidget);
      expect(enabled(), isFalse);
      await _tap(t, _id('resetFilters'));
      await t.pumpAndSettle();
      expect(enabled(), isTrue);
      expect(find.text('1.  api'), findsOneWidget);
      expect(find.text('4.  gateway'), findsOneWidget);
      expect(probe.calls, hasLength(4));
      expect(store.projectRecords, isEmpty);
      expect(t.getRect(_id('deploy')), bottom);
      await t.drag(find.byType(ListView).first, const Offset(0, -400));
      await t.pumpAndSettle();
      expect(t.getRect(_id('deploy')), bottom);
      // The title may have left the lazy list's cache after a phone scroll.
      final scroll = find.descendant(
          of: find.byType(ListView).first, matching: find.byType(Scrollable));
      t.state<ScrollableState>(scroll.first).position.jumpTo(0);
      await t.pumpAndSettle();
      expect(find.text('2026.12.1  →  生产'), findsOneWidget);
      await t.ensureVisible(find.text('2026.12.1  →  生产'));
      await t.pumpAndSettle();
      if (render) await capture(t, key, 'plan-full-$device');
      await _tap(t, _id('deploy'));
      await _wait(t, () => _id('guard').evaluate().isNotEmpty);
      expect(find.textContaining('生产'), findsWidgets);
      expect(probe.calls, hasLength(4));
      await _tap(t, find.text('取消'));
      await t.pumpAndSettle();
      expect(store.projectRecords, isEmpty);
      await t.runAsync(b.close);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    });
  }
  testWidgets('生产版本库接入：核验后同长改包不能选用，恢复原包再选用不发起连接', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 720);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    const stage = Stage('生产', services: [
      Service(name: 'web', host: 'web.test', user: 'deploy', root: '~/web')
    ]);
    const project = Project('门店系统', stages: [stage]);
    await store.save(const Deck(projects: [project]));
    final sample = (await t.runAsync(() async {
      final temp = await Directory.systemTemp.createTemp('rd-plan-');
      final root = Directory('${temp.path}/versions');
      final source = File('test/fixtures/site-v2.zip');
      final item = await ReleaseItem.fromFile('web', 'v2', source);
      final manifest = ReleaseManifest(
          project: project.name,
          projectId: project.id,
          version: 'v2',
          items: [item]);
      final pack = await ReleaseBundle.fromFiles(manifest, {'web': source});
      try {
        await ReleaseLibrary(root: root).save(pack);
      } finally {
        await pack.close();
      }
      final file = File(
          '${root.path}/${project.id}/${manifest.digest}/release.rdbundle');
      return (
        temp: temp,
        root: root,
        file: file,
        bytes: await file.readAsBytes(),
        digest: manifest.digest
      );
    }))!;
    addTearDown(() async => sample.temp.delete(recursive: true));
    final probe = ReadProbe();
    final entry = find.byKey(ValueKey('library.entry.${sample.digest}'));
    final verify = find.byKey(const ValueKey('library.verify'));
    final choose = find.byKey(const ValueKey('library.choose'));
    await t.pumpWidget(MaterialApp(
        home: ProjectPage(
            project: project,
            stage: stage,
            store: store,
            transport: probe,
            library: ReleaseLibrary(root: sample.root))));
    await t.pumpAndSettle();
    Future<void> inspect() async {
      await _tap(t, find.text('本地版本库'));
      await _wait(t, () => entry.evaluate().isNotEmpty);
      await _tap(t, entry);
      await t.pumpAndSettle();
      expect(t.widget<FilledButton>(choose).onPressed, isNull);
      await _tap(t, verify);
      await _wait(
          t,
          () =>
              choose.evaluate().isNotEmpty &&
              t.widget<FilledButton>(choose).onPressed != null);
    }

    await inspect();
    await t.runAsync(() => sample.file.writeAsBytes(
        [...sample.bytes]..[sample.bytes.length - 1] ^= 1,
        flush: true));
    await _tap(t, choose);
    await _wait(
        t, () => find.textContaining('包内制品 SHA-256').evaluate().isNotEmpty);
    expect(_id('check'), findsNothing);
    expect(probe.calls, isEmpty);
    await t.runAsync(() => sample.file.writeAsBytes(sample.bytes, flush: true));
    await inspect();
    await _tap(t, choose);
    await _wait(t, () => _id('check').evaluate().isNotEmpty);
    expect(find.text('v2  →  生产'), findsOneWidget);
    expect(find.text('本机版本库'), findsOneWidget);
    expect(t.widget<FilledButton>(_id('deploy')).onPressed, isNull);
    expect(probe.calls, isEmpty);
    expect(store.projectRecords, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
  });
}
