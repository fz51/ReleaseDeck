// 手动评审，不属于常规 flutter test。先以 RELEASEDECK_PROJECT_CAPTURE=1
// 运行 project_release_test.dart，再 flutter test --no-pub test/render_project.dart。
// 仅回放本地回环产生的白名单数据。地址、任务和请求编号均为示例，禁止网络操作。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'widget_test.dart' show TestTransport;

const _folder = 'build/review-next';
final _stage = Stage('测试', services: [
  for (final name in ['api', 'web'])
    Service(
      name: name,
      host: '$name.example.test',
      user: 'demo',
      root: '~/apps/$name',
      healthUrl: 'https://$name.example.test/health',
      logFile: '/var/log/$name.log',
    )
]);
final _project = Project('批次验收', stages: [_stage]);

// 通过 ProjectRun 按示例配置生成新的请求编号，使生产中的跨端核对逻辑仍完整执行。
Json _replay(ProjectRun run, Json request, Json source, String scene) {
  expect(request['action'], 'status');
  final step =
      run.steps.singleWhere((s) => s.target.identity == request['target']);
  final name = step.item.name;
  final Json data = source[scene][name];
  if (scene == 'preflight') {
    expect(request['preflight'], isTrue);
    expect(request['artifactSha256'], step.item.sha256);
    return {'ok': true, 'revision': 'a' * 32, ...data};
  }
  final Json latest = data['change'];
  final id = request['lookupRequestId'];
  final Json match = id == run.requestFor(step, 'deploy')
      ? source['reconciled'][name]['change']
      : latest;
  expect(id, run.requestFor(step, match['action']));
  return {
    'ok': true,
    'revision': run.requestFor(step, latest['action']),
    for (final key in [
      'current',
      'previous',
      'sha256',
      'previousSha256',
      'runtime'
    ])
      key: data[key],
    'queriedChange': {
      ...match,
      'requestId': id,
      'batch': {
        'id': run.id,
        'index': step.index,
        'manifest': run.manifest.digest
      },
    },
  };
}

Future<void> _save(WidgetTester tester, GlobalKey key, String name) async {
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  expect(boundary.size, tester.view.physicalSize);
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('$_folder/project-$name.png')
          .writeAsBytes(Uint8List.sublistView(png!));
    } finally {
      image.dispose();
    }
  });
}

Future<void> _press(WidgetTester tester, Finder button) async {
  if (button.hitTestable().evaluate().isEmpty) {
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
  }
  await tester.tap(button);
  await tester.pump();
}

Future<void> _finish(WidgetTester tester) async {
  final elapsed = Stopwatch()..start();
  // 预检要读取真实的测试 ZIP，弹窗和等待指示器则由 Flutter 测试时钟驱动。
  while (find.byType(LinearProgressIndicator).evaluate().isNotEmpty ||
      find.byType(AlertDialog).evaluate().isNotEmpty) {
    if (elapsed.elapsed.inSeconds > 12) fail('等待项目核对超时');
    if (find.text('连接服务器').evaluate().isNotEmpty) {
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(find.byType(TextField), 'example');
      await tester.tap(find.text('连接'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await tester.pump(const Duration(milliseconds: 100));
  }
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late final Json data;
  late final ReleaseManifest manifest;
  final zip = File('test/fixtures/site-v2.zip');
  setUpAll(() async {
    await loadFonts();
    final loader = FontLoader('Segoe UI');
    for (final weight in ['Regular', 'Bold']) {
      final bytes =
          await File('$captureDirectory/NotoSansSC-$weight.otf').readAsBytes();
      loader.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
    data = jsonDecode(await File('$_folder/project.json').readAsString());
    manifest = ReleaseManifest(
        project: _project.name,
        projectId: _project.id,
        version: 'v2',
        items: [
          await ReleaseItem.fromFile('api', 'v2', zip),
          await ReleaseItem.fromFile('web', 'v2', zip,
              dependsOn: const ['api']),
        ]);
    expect(data['manifest'], manifest.digest);
  });

  for (final (screen, size, platform) in const [
    ('desktop', Size(1440, 960), TargetPlatform.windows),
    ('phone', Size(390, 844), TargetPlatform.android),
  ]) {
    testWidgets('回放真实双机预检、跨端核对与回退 $screen', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.savePreferences(
          const Preferences(autoCheck: false, theme: ThemeMode.light));
      final ssh = TestTransport()..fingerprint = '示例指纹';
      final deck = Deck(projects: [
        _project
      ], pins: {
        for (final service in _stage.services) service.pinKey: ssh.fingerprint
      });
      await store.save(deck);
      final link = ProjectLink(
          store: store,
          transport: ssh,
          auth: (_) async => null,
          confirm: (_, __) async => false);
      addTearDown(link.dispose);
      final run = ProjectRun(
          project: _project,
          stage: _stage,
          manifest: manifest,
          files: const {},
          id: '0123456789abcdef0123456789abcdef',
          link: link);
      var scene = 'preflight';
      ssh.respond = (command) => _replay(run, command, data, scene);
      final bundle = (await tester.runAsync(
          () => ReleaseBundle.fromFiles(manifest, {'api': zip, 'web': zip})))!;
      addTearDown(bundle.close);
      final key = GlobalKey();
      await tester.pumpWidget(RepaintBoundary(
          key: key,
          child: ReleaseDeck(store: store, initial: deck, transport: ssh)));
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(Dashboard))).push(
          MaterialPageRoute<void>(
              builder: (_) => ProjectPage(
                  project: _project,
                  stage: _stage,
                  store: store,
                  transport: ssh,
                  initialBundle: bundle)));
      await tester.pumpAndSettle();

      await _press(tester, find.byKey(const ValueKey('batch.check')));
      await _finish(tester);
      expect(find.text('待发布'), findsNWidgets(2));
      await _save(tester, key, '$screen-$scene');
      if (platform == TargetPlatform.windows) {
        final first = find.byType(ExpansionTile).first;
        await _press(tester, first);
        await tester.pumpAndSettle();
        expect(find.text('发布前预检'), findsOneWidget);
        await _save(tester, key, '$screen-checks');
        await _press(tester, find.text('待发布').first);
        await tester.pumpAndSettle();
      }

      scene = 'reconciled';
      await _press(tester, find.byKey(const ValueKey('batch.tools')));
      await tester.pumpAndSettle();
      await _press(tester, find.text('跨设备核对'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(find.byKey(const ValueKey('batch.code')), run.id);
      await _press(tester, find.text('核对'));
      await _finish(tester);
      expect(find.text('已切换'), findsOneWidget);
      expect(find.text('失败，已恢复'), findsOneWidget);
      await _save(tester, key, '$screen-$scene');

      scene = 'rollback';
      await _press(tester, find.text('重新核对'));
      await _finish(tester);
      expect(find.text('已回退'), findsOneWidget);
      expect(find.text('失败，已恢复'), findsOneWidget);
      await _save(tester, key, '$screen-$scene');
      expect(ssh.calls.map((r) => r['action']), everyElement('status'));
      // 文件系统操作需在真实事件循环中收尾，避免页面 dispose 时留下等待中的删除任务。
      await tester.runAsync(bundle.close);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(platform));
  }
}
