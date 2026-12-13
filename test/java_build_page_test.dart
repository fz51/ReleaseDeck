import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/manifest_editor.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show FixturePicker, press;

const _stage = Stage('集成测试', services: [
  Service(
      name: 'orders',
      user: 'deploy',
      host: 'a.test',
      root: '~/orders',
      template: 'jar'),
  Service(
      name: 'orders',
      user: 'deploy',
      host: 'b.test',
      root: '~/orders',
      instanceName: 'B',
      template: 'jar'),
]);
const _project = Project('订单中心', stages: [_stage]);
Finder _id(String label) => find.byKey(ValueKey(label));

Future<void> _until(WidgetTester t, bool Function() ready) async {
  final sw = Stopwatch()..start();
  while (!ready()) {
    if (sw.elapsed.inSeconds > 100) fail('构建对话框未在预期时间内完成');
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await t.pump(const Duration(milliseconds: 20));
    expect(t.takeException(), isNull);
  }
  await t.pumpAndSettle();
}

void main() {
  final java = Platform.environment['RELEASEDECK_TEST_JAVA'];
  final render = Platform.environment['RELEASEDECK_CAPTURE_JAVA'] == '1';
  if (render) setUpAll(loadFonts);
  for (final narrow in [false, true]) {
    final device = narrow ? 'phone' : 'desktop';
    testWidgets('项目包构建 JAR · 审阅、取消、过期拦截与实际制品 $device', (t) async {
      final key = GlobalKey();
      final original = FilePicker.platform;
      final temp = Directory.systemTemp.createTempSync('rd-orders-');
      final code = Directory('${temp.path}/src/demo')
        ..createSync(recursive: true);
      final main = File('${code.path}/Main.java')
        ..writeAsStringSync(
            'package demo; public class Main { public static void main(String[] args) { System.out.println("orders"); } }');
      File('${code.path}/Helper.java')
          .writeAsStringSync('package demo; final class Helper {}');
      final picker = FixturePicker()..folder = code.parent.path;
      FilePicker.platform = picker;
      ReleaseBundle? result;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize =
          narrow ? const Size(390, 844) : const Size(1280, 720);
      addTearDown(() async {
        FilePicker.platform = original;
        t.view.resetPhysicalSize();
        t.view.resetDevicePixelRatio();
        await result?.close();
        temp.deleteSync(recursive: true);
      });
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
      await t.pumpAndSettle();
      final app = t.widget<MaterialApp>(find.byType(MaterialApp));
      await t.pumpWidget(RepaintBoundary(
          key: key,
          child: MaterialApp(
              theme: narrow ? app.darkTheme : app.theme,
              debugShowCheckedModeBanner: false,
              home: Scaffold(
                  body: Builder(
                      builder: (ctx) => TextButton(
                          onPressed: () async {
                            result = await createProjectRelease(
                                ctx, _project, _stage);
                          },
                          child: const Text('新建项目包')))))));
      await press(t, find.text('新建项目包'));
      await t.pumpAndSettle();
      await t.enterText(_id('manifest.version'), 'v2.4.1');
      await t.enterText(_id('manifest.note.orders'), '保留现有配置');
      final old = File('${temp.path}/existing.jar')
        ..writeAsStringSync('existing');
      picker.files.add(old);
      await press(t, _id('manifest.pick.orders'));
      await t.pumpAndSettle();
      bool visible(String s) => _id(s).evaluate().isNotEmpty;
      String? reason(String s) =>
          visible(s) ? t.widget<Text>(_id(s)).data : null;
      Future<void> review() async {
        await press(t, _id('manifest.java.orders'));
        await _until(
            t, () => visible('java.build') || visible('manifest.error'));
        expect(reason('manifest.error'), isNull);
        expect(_id('java.main'), findsOneWidget);
        expect(find.text('demo.Main'), findsOneWidget);
        expect(_id('java.release'), findsOneWidget);
      }

      await review();
      await press(t, _id('java.cancel'));
      await t.pumpAndSettle();
      expect(find.text('existing.jar'), findsOneWidget);
      await review();
      main.writeAsStringSync('\n', mode: FileMode.append);
      await press(t, _id('java.build'));
      await _until(t,
          () => visible('java.error') || visible('manifest.compiled.orders'));
      expect(_id('java.error'), findsOneWidget);
      expect(reason('java.error'), isNot(contains(temp.path)));
      await press(t, _id('java.rescan'));
      await _until(t, () => visible('java.updated') || visible('java.error'));
      expect(_id('java.updated'), findsOneWidget);
      expect(visible('manifest.compiled.orders'), isFalse);
      expect(visible('java.build'), isTrue);
      await t.ensureVisible(_id('java.release'));
      if (render) await capture(t, key, 'java-review-$device');
      await press(t, _id('java.build'));
      await _until(
          t,
          () =>
              visible('manifest.compiled.orders') ||
              visible('java.error') ||
              visible('manifest.error'));
      expect(reason('java.error'), isNull);
      expect(reason('manifest.error'), isNull);
      expect(find.textContaining('Java 17 · demo.Main · 2 个类'), findsOneWidget);
      await t.ensureVisible(_id('manifest.compiled.orders'));
      if (render) await capture(t, key, 'java-built-$device');
      await t.enterText(_id('manifest.note.orders'), 'Java 11 或更高版本。保留现有配置');
      await press(t, _id('manifest.check'));
      await _until(
          t, () => visible('manifest.error') || visible('manifest.use'));
      expect(reason('manifest.error'), contains('兼容说明与构建目标不一致'));
      await t.enterText(_id('manifest.note.orders'), '保留现有配置');
      await press(t, _id('manifest.check'));
      await _until(
          t, () => visible('manifest.use') || visible('manifest.error'));
      expect(reason('manifest.error'), isNull);
      if (render) await capture(t, key, 'java-manifest-$device');
      await press(t, _id('manifest.use'));
      await _until(t, () => result != null || visible('manifest.error'));
      expect(reason('manifest.error'), isNull);
      final item = result!.manifest.items.single;
      expect(item.fileName, 'app.jar');
      expect(item.compatibility, 'Java 17 或更高版本。保留现有配置');
      expect(item.version, 'v2.4.1');
      expect(
          item.sha256,
          sha256
              .convert(result!.files['orders']!.readAsBytesSync())
              .toString());
      expect(old.readAsStringSync(), 'existing');
      expect(code.listSync(), hasLength(2));
      await t.pumpWidget(const SizedBox());
    },
        skip: !Platform.isLinux || java == null || java.isEmpty,
        timeout: const Timeout(Duration(minutes: 3)));
  }
}
