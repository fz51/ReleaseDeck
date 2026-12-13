// 手动运行 flutter test --no-pub test/render_offline.dart。
// 使用示例项目包打开实际安装单，截图后取消，不查询 SSH、不复制或保存安装单。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'widget_test.dart' show TestTransport;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadFonts();
    final loader = FontLoader('Segoe UI');
    for (final weight in ['Regular', 'Bold']) {
      final bytes =
          await File('$captureDirectory/NotoSansSC-$weight.otf').readAsBytes();
      loader.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
  });

  const stage = Stage('生产', site: '华东示例', services: [
    Service(
        name: '商城站点',
        host: 'store.example.test',
        user: 'deploy',
        root: '~/apps/store',
        unit: 'store.service',
        healthUrl: 'http://127.0.0.1:8080/health',
        verifyVersion: true),
  ]);
  const project = Project('示例商城', stages: [stage]);
  const deck = Deck(projects: [project]);
  for (final phone in [false, true]) {
    final platform = phone ? 'phone' : 'desktop';
    testWidgets('单机离线安装单确认 $platform', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.save(deck);
      await store.savePreferences(Preferences(
          theme: phone ? ThemeMode.dark : ThemeMode.light,
          textPercent: phone ? 90 : 100,
          autoCheck: false));
      final bundle = (await t.runAsync(() async {
        final file = File('test/fixtures/site-v2.zip');
        final item = await ReleaseItem.fromFile('商城站点', 'v2', file,
            compatibility: '请先确认就绪检查会返回当前运行版本');
        final manifest = ReleaseManifest(
            project: project.name,
            projectId: project.id,
            version: 'v2',
            items: [item]);
        return ReleaseBundle.fromFiles(manifest, {item.name: file});
      }))!;
      addTearDown(bundle.close);
      final transport = TestTransport();
      final key = GlobalKey();
      await t.pumpWidget(RepaintBoundary(
          key: key,
          child:
              ReleaseDeck(store: store, initial: deck, transport: transport)));
      await t.pumpAndSettle();
      Navigator.of(t.element(find.byType(Dashboard))).push(
          MaterialPageRoute<void>(
              builder: (_) => ProjectPage(
                  project: project,
                  stage: stage,
                  store: store,
                  transport: transport,
                  initialBundle: bundle)));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('batch.tools')));
      await t.pumpAndSettle();
      final button = find.byKey(const ValueKey('batch.offline'));
      await t.ensureVisible(button);
      await t.pumpAndSettle();
      await t.tap(button);
      final clock = Stopwatch()..start();
      while (find.text('核对离线安装单').evaluate().isEmpty) {
        if (clock.elapsed.inSeconds > 12) fail('等待本地制品核对超时');
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await t.pump(const Duration(milliseconds: 30));
      }
      await t.pumpAndSettle();
      expect(find.textContaining('生产 · 华东示例').hitTestable(), findsOneWidget);
      expect(
          find.textContaining('安装单 SHA-256', findRichText: true), findsWidgets);
      expect(find.byKey(const ValueKey('offline.copy')).hitTestable(),
          findsOneWidget);
      await capture(t, key, 'tools-offline-$platform');
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(transport.calls, isEmpty);
      expect(store.projectRecords, isEmpty);
      await t.runAsync(bundle.close);
      await t.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }
}
