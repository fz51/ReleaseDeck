// 手动对比两个工作区。均使用同一份双环境回环 acceptance.json 和同一组字体。
// flutter test --no-pub test/compare_workbench.dart
// 仅回放已导出的 rollback，示例连接通过 TestTransport 处理，不访问网络。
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
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'widget_test.dart' show TestTransport;

final _project = Project('发布验收', stages: [
  for (final (stage, slug) in [('开发', 'dev'), ('测试', 'test')])
    Stage(stage, services: [
      Service(
        name: 'website',
        host: 'loopback.example.test',
        user: 'demo',
        root: '~/trial/$slug',
        healthUrl: 'https://$slug.example.test/health',
        logFile: '/var/log/$slug.log',
      ),
    ]),
]);

Future<void> _loadWindowsFonts() async {
  await loadFonts();
  // Windows 的 Material 主题默认使用 Segoe UI。让两个工作区使用完全相同的中文字形。
  final loader = FontLoader('Segoe UI');
  for (final weight in ['Regular', 'Bold']) {
    final bytes =
        await File('$captureDirectory/NotoSansSC-$weight.otf').readAsBytes();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
}

Future<void> _tap(WidgetTester tester, String label) async {
  final button = find.text(label);
  if (button.hitTestable().evaluate().isEmpty) {
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
  }
  await tester.tap(button);
  await tester.pumpAndSettle();
}

Future<void> _captureScreen(
    WidgetTester tester, GlobalKey key, String name) async {
  final ratio = tester.view.devicePixelRatio;
  if (ratio == 1) {
    await capture(tester, key, name);
    return;
  }
  // RepaintBoundary 按逻辑像素布局，按实际缩放倍数导出，避免放大低分辨率截图。
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
  final size = tester.view.physicalSize;
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  expect(boundary.size, size / ratio);
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: ratio);
    try {
      expect(image.width, size.width);
      expect(image.height, size.height);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('$captureDirectory/$name.png')
          .writeAsBytes(Uint8List.sublistView(bytes!));
    } finally {
      image.dispose();
    }
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late final Json rollback;
  setUpAll(() async {
    await _loadWindowsFonts();
    final fixture = File('$captureDirectory/acceptance.json');
    final Json data = jsonDecode(await fixture.readAsString());
    rollback = data['rollback'] as Json;
    expect(rollback['ok'], isTrue);
    expect(rollback['current'], 'v1');
    expect(rollback['previous'], 'v2');
    expect(rollback['history'].first['action'], 'rollback');
  });

  for (final (screen, physical, ratio) in const [
    ('1440x900', Size(1440, 900), 1.0),
    ('1280x720', Size(1280, 720), 1.0),
    ('1920x1080-150', Size(1920, 1080), 1.5),
    ('390x844', Size(390, 844), 1.0),
  ]) {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      for (final scene in ['empty', 'rollback']) {
        final name = 'compare-${mode.name}-$scene-$screen';
        testWidgets(name, (tester) async {
          tester.view.devicePixelRatio = ratio;
          tester.view.physicalSize = physical;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          SharedPreferences.setMockInitialValues({});
          final store = DeckStore(await SharedPreferences.getInstance());
          await store.savePreferences(Preferences(
              theme: mode, autoCheck: false, sessionMinutes: 0));
          final ssh = TestTransport()..respond = (_) => rollback;
          final empty = scene == 'empty';
          final deck = empty
              ? const Deck()
              : Deck(projects: [_project]).withPin(
                  _project.stages.first.services.first.pinKey, ssh.fingerprint);
          final key = GlobalKey();
          await tester.pumpWidget(RepaintBoundary(
            key: key,
            child: ReleaseDeck(store: store, initial: deck, transport: ssh),
          ));
          await tester.pumpAndSettle();
          final theme = Theme.of(tester.element(find.byType(Dashboard)));
          expect(theme.platform, TargetPlatform.windows);
          expect(theme.brightness,
              mode == ThemeMode.dark ? Brightness.dark : Brightness.light);
          if (empty) {
            expect(ssh.calls, isEmpty);
          } else {
            await _tap(tester, '连接并查看');
            await tester.enterText(
                find.descendant(
                    of: find.byType(AlertDialog),
                    matching: find.byType(TextField)),
                'fixture');
            await _tap(tester, '连接');
            expect(ssh.calls.single['action'], 'status');
            expect(find.text('发布新版本'), findsOneWidget);
          }
          await _captureScreen(tester, key, name);
          expect(tester.takeException(), isNull);
        }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
      }
    }
  }
}
