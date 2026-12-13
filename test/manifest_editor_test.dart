import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/library_page.dart' show libraryBytes;
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/manifest_editor.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_page.dart' show ProjectPage;
import 'package:releasedeck/release_manifest.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

// 只替换系统选文件面板，清单、摘要、提取和导出均运行实际实现。
class FixturePicker extends FilePicker {
  final files = <File>[];
  List<File>? nextBatch;
  String? folder;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    final batch = nextBatch;
    if (batch != null) {
      nextBatch = null;
      expect(allowMultiple, isTrue);
      return FilePickerResult([
        for (final item in batch)
          PlatformFile(
              name: item.uri.pathSegments.last,
              path: item.path,
              size: item.lengthSync())
      ]);
    }
    if (files.isEmpty) return null;
    final file = files.removeAt(0);
    return FilePickerResult([
      PlatformFile(
          name: file.uri.pathSegments.last,
          path: file.path,
          size: file.lengthSync())
    ]);
  }

  @override
  Future<String?> getDirectoryPath(
          {String? dialogTitle,
          bool lockParentWindow = false,
          String? initialDirectory}) async =>
      folder;
}

Future<void> waitForUi(WidgetTester tester, bool Function() ready) async {
  final elapsed = Stopwatch()..start();
  while (!ready()) {
    if (elapsed.elapsed.inSeconds > 10) fail('等待文件操作超时');
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pumpAndSettle();
}

Future<void> press(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pump();
}

const _stage = Stage('测试', services: [
  Service(
      name: 'api',
      user: 'deploy',
      host: 'a.test',
      root: '~/api',
      template: 'jar'),
  Service(
      name: 'api',
      user: 'deploy',
      host: 'b.test',
      root: '~/api',
      instanceName: 'B',
      template: 'jar'),
  Service(name: 'ui', user: 'deploy', host: 'c.test', root: '~/ui'),
]);
const _project = Project('商城', stages: [_stage]);
Finder _id(String value) => find.byKey(ValueKey('manifest.$value'));

void main() {
  late FixturePicker picker;
  late Directory temp;
  ReleaseBundle? opened;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('manifest-editor-');
    final original = FilePicker.platform;
    picker = FixturePicker()..folder = temp.path;
    FilePicker.platform = picker;
    opened = null;
    addTearDown(() async {
      FilePicker.platform = original;
      await opened?.close();
      temp.deleteSync(recursive: true);
    });
  });

  Future<void> mount(WidgetTester tester, {bool phone = false}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize =
        phone ? const Size(360, 740) : const Size(1280, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (ctx) => Wrap(children: [
                      TextButton(
                          onPressed: () async {
                            opened = await createProjectRelease(
                                ctx, _project, _stage);
                          },
                          child: const Text('新建')),
                      TextButton(
                          onPressed: () async {
                            opened = await importProjectRelease(ctx, _project);
                          },
                          child: const Text('导入')),
                      TextButton(
                          onPressed: () async {
                            opened = await importProjectRelease(
                                ctx, const Project('其他'));
                          },
                          child: const Text('其他项目')),
                    ])))));
    await press(tester, find.text('新建'));
    await tester.pumpAndSettle();
  }

  Future<void> dependency(WidgetTester t, String name, String prior) async {
    await press(t, _id('dependencies.$name'));
    await t.pumpAndSettle();
    await press(t, find.widgetWithText(CheckboxListTile, prior));
    await press(t, find.text('确定'));
    await t.pumpAndSettle();
  }

  Future<void> fill(WidgetTester t) async {
    expect(_id('pick.api'), findsOneWidget);
    expect(find.textContaining('2 个实例'), findsOneWidget);
    expect(find.textContaining('systemd'), findsOneWidget);
    await t.enterText(_id('version'), 'v2');
    await t.enterText(_id('version.api'), 'v5');
    await t.enterText(_id('note.api'), 'JDK 17');
    for (final name in ['api', 'ui']) {
      picker.files.add(File('${temp.path}/$name.bin')..writeAsStringSync(name));
      await press(t, _id('pick.$name'));
      await t.pumpAndSettle();
    }
    await dependency(t, 'api', 'ui');
  }

  Future<void> review(WidgetTester t) async {
    await press(t, _id('check'));
    await waitForUi(t, () => _id('use').evaluate().isNotEmpty);
    expect(find.textContaining('1.  ui'), findsOneWidget);
    expect(find.textContaining('2.  api'), findsOneWidget);
  }

  const largeSize = 1024 * 1024 + 17;
  final cancel = find.byKey(const ValueKey('bundle.cancel'));
  final progress = find.byKey(const ValueKey('bundle.progress'));

  Future<Directory> reviewLarge(WidgetTester t) async {
    await mount(t);
    await fill(t);
    File('${temp.path}/api.bin')
        .writeAsBytesSync(Uint8List(largeSize)..last = 71);
    final output = Directory.fromUri(temp.uri.resolve('out'))..createSync();
    picker.folder = output.path;
    await review(t);
    return output;
  }

  Future<void> cancelCopy(WidgetTester t) async {
    // 首帧已经挂载。这时不能用 press 或 pumpAndSettle 等待进度条停下。
    expect(progress, findsOneWidget);
    expect(cancel, findsOneWidget);
    await t.tap(cancel);
    await t.pump();
  }

  testWidgets('取消导入返回空结果，清理临时副本，原项目包仍可重新导入', (t) async {
    final output = await reviewLarge(t);
    await press(t, _id('export'));
    await waitForUi(t, () => opened != null);
    final package = output.listSync().single as File;
    final digest = opened!.manifest.digest;
    await t.runAsync(opened!.close);
    // 保留已关闭的对象，直到导入按钮回调明确返回 null。
    picker.files.addAll([package, package]);
    final copies = Directory('${temp.path}/copies')..createSync();
    final owner = Zone.current;
    Future<void> startImport() => IOOverrides.runZoned(() async {
          await press(t, find.text('导入'));
          // 只推进对话框的入场动画，不让真实文件 I/O 抢先完成。
          await t.pump(const Duration(milliseconds: 220));
        },
            getSystemTempDirectory: () => copies,
            fseGetType: (path, follow) => owner
                .run(() => FileSystemEntity.type(path, followLinks: follow)),
            fseGetTypeSync: (path, follow) => owner.run(
                () => FileSystemEntity.typeSync(path, followLinks: follow)));

    await startImport();
    await cancelCopy(t);
    await waitForUi(t, () => opened == null);
    expect(find.byType(AlertDialog), findsNothing);
    expect(copies.listSync(), isEmpty);
    expect(package.existsSync(), isTrue);

    await startImport();
    await waitForUi(t, () => opened != null);
    expect(opened!.manifest.digest, digest);
    expect(opened!.files['api']!.lengthSync(), largeSize);
    // 确认检查的就是本次导入所使用的隔离临时目录。
    expect(copies.listSync(), hasLength(1));
    await t.runAsync(opened!.close);
    expect(copies.listSync(), isEmpty);
  }, skip: !Platform.isLinux && !Platform.isWindows);

  testWidgets('取消导出并打开留在核对页，无成品或暂存残留，同一目录可重试', (t) async {
    final output = await reviewLarge(t);
    await press(t, _id('export'));
    await cancelCopy(t);
    await waitForUi(t, () => _id('export').evaluate().isNotEmpty);
    expect(opened, isNull);
    expect(progress, findsNothing);
    expect(_id('use'), findsOneWidget);
    expect(output.listSync(), isEmpty);
    expect(File('${temp.path}/api.bin').lengthSync(), largeSize);

    await press(t, _id('export'));
    await waitForUi(t, () => opened != null);
    expect(output.listSync().single.path, endsWith('.rdbundle'));
    expect(opened!.files['api']!.lengthSync(), largeSize);
    expect(opened!.manifest.ordered.map((s) => s.version), ['v2', 'v5']);
  }, skip: !Platform.isLinux && !Platform.isWindows);

  testWidgets('导出完成后取消打开，保留已落盘且能完整导入的项目包', (t) async {
    final output = await reviewLarge(t);
    final owner = Zone.current;
    final resume = Completer<void>();
    File? published;
    try {
      // 只暂停重开成品时的首次类型检查。目标尚不存在时的检查照常执行。
      await IOOverrides.runZoned(() => press(t, _id('export')),
          fseGetTypeSync: (path, follow) => owner
              .run(() => FileSystemEntity.typeSync(path, followLinks: follow)),
          fseGetType: (path, follow) async {
            final type = await owner
                .run(() => FileSystemEntity.type(path, followLinks: follow));
            if (published == null &&
                type == FileSystemEntityType.file &&
                path.endsWith('.rdbundle') &&
                File(path).parent.uri == output.uri) {
              published = File(path);
              await resume.future;
            }
            return type;
          });
      final elapsed = Stopwatch()..start();
      while (published == null) {
        if (elapsed.elapsed.inSeconds > 10) fail('等待导出后重新打开项目包超时');
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await t.pump(const Duration(milliseconds: 20));
      }
      expect(find.textContaining('已导出，正在打开项目包'), findsOneWidget);
      await cancelCopy(t);
    } finally {
      resume.complete();
    }
    await waitForUi(t, () => _id('export').evaluate().isNotEmpty);
    expect(opened, isNull);
    expect(find.textContaining('已导出项目包，已取消打开。已保存的文件未删除。'), findsOneWidget);
    expect(output.listSync().single.path, published!.path);
    await t.runAsync(() async {
      final check = await ReleaseBundle.open(published!);
      try {
        expect(check.files['api']!.lengthSync(), largeSize);
        expect(check.manifest.ordered.map((s) => s.version), ['v2', 'v5']);
      } finally {
        await check.close();
      }
    });
  }, skip: !Platform.isLinux && !Platform.isWindows);

  if (Platform.environment['RELEASEDECK_CAPTURE_BUNDLE'] == '1') {
    TestWidgetsFlutterBinding.ensureInitialized();
    setUpAll(() async {
      await loadFonts();
      final windows = FontLoader('Segoe UI');
      for (final weight in ['Regular', 'Bold']) {
        final font = File('$captureDirectory/NotoSansSC-$weight.otf');
        windows.addFont(font.readAsBytes().then(ByteData.sublistView));
      }
      await windows.load();
    });

    testWidgets('项目包复制进度 · 桌面导出和窄屏导入同一个真实项目包', (t) async {
      const total = 8 * 1024 * 1024;
      const deck = Deck(projects: [_project]);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.save(deck);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      String? digest;
      for (final phone in [false, true]) {
        final size = phone ? const Size(390, 844) : const Size(1280, 720);
        t.view.physicalSize = size;
        await store.savePreferences(Preferences(
            theme: phone ? ThemeMode.dark : ThemeMode.light, autoCheck: false));
        final screen = GlobalKey();
        await t.pumpWidget(RepaintBoundary(
            key: screen, child: ReleaseDeck(store: store, initial: deck)));
        await t.pumpAndSettle();
        await press(t, find.byKey(const ValueKey('project.open')));
        await t.pumpAndSettle();
        // 从项目页直接调用两个实际入口，避免外层的无期限忙碌动画影响截图。
        final context = t.element(find.byType(ProjectPage));
        final result = phone
            ? importProjectRelease(context, _project)
            : createProjectRelease(context, _project, _stage);
        unawaited(result.then<void>((value) {
          opened = value;
        }));
        if (phone) {
          await t.pump();
          await t.pump(const Duration(milliseconds: 220));
        } else {
          await t.pumpAndSettle();
          await fill(t);
          final ui = File('${temp.path}/ui.bin');
          File('${temp.path}/api.bin')
              .writeAsBytesSync(Uint8List(total - ui.lengthSync())..last = 71);
          await review(t);
          await press(t, _id('export'));
        }

        // 分步等待本次真实 I/O 通知。只在复制仍在进行、进度条有确定
        // 比例时调用 capture，不能在读取清单或最终复核的转圈阶段等待稳定。
        final label = phone ? '正在导入项目包' : '正在导出项目包';
        final clock = Stopwatch()..start();
        late final double fraction;
        while (true) {
          if (clock.elapsed.inSeconds > 15 || opened != null) {
            fail('没有捕获到「$label」的中途进度');
          }
          await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)));
          await t.pump(const Duration(milliseconds: 20));
          if (find.text(label).evaluate().isEmpty) continue;
          final value = t.widget<LinearProgressIndicator>(progress).value;
          if (value != null && value >= .25 && value < 1) {
            fraction = value;
            break;
          }
        }
        final copied = (fraction * total).round();
        expect(copied, inExclusiveRange(0, total));
        final bytes = find.byKey(const ValueKey('bundle.bytes'));
        expect(t.widget<Text>(bytes).data,
            '已复制 ${libraryBytes(copied)} / ${libraryBytes(total)}   ${(fraction * 100).floor()}%');
        expect(cancel.hitTestable(), findsOneWidget);
        expect(t.widget<TextButton>(cancel).onPressed, isNotNull);
        for (final item in [progress, bytes, cancel]) {
          final bounds = t.getRect(item);
          expect(bounds.intersect(Offset.zero & size), bounds);
        }
        expect(t.takeException(), isNull);
        await capture(
            t, screen, phone ? 'bundle-import-phone' : 'bundle-export-desktop');
        await waitForUi(t, () => opened != null);
        expect(opened!.manifest.payloadBytes, total);
        if (phone) {
          expect(opened!.manifest.digest, digest);
        } else {
          digest = opened!.manifest.digest;
          picker.files.add(temp
              .listSync()
              .whereType<File>()
              .singleWhere((file) => file.path.endsWith('.rdbundle')));
        }
        await t.runAsync(opened!.close);
        opened = null;
        await t.pumpWidget(const SizedBox.shrink());
        await t.pumpAndSettle();
      }
    },
        variant: TargetPlatformVariant.only(TargetPlatform.windows),
        skip: !Platform.isLinux && !Platform.isWindows,
        timeout: const Timeout(Duration(minutes: 2)));
  }

  for (final phone in [false, true]) {
    testWidgets('静态网站目录打包 · 预览、取消和离线制品复用 phone=$phone', (t) async {
      await mount(t, phone: phone);
      expect(_id('build.api'), findsNothing);
      final site = Directory('${temp.path}/dist')..createSync();
      final index = File('${site.path}/index.html')
        ..writeAsStringSync('release snapshot');
      final css = File('${site.path}/style.css')..writeAsStringSync('body {}');
      picker.folder = site.path;
      await t.enterText(_id('version'), 'v1');
      final jar = File('${temp.path}/api.jar')..writeAsStringSync('api');
      picker.files.add(jar);
      await press(t, _id('pick.api'));
      await t.pumpAndSettle();
      Future<void> preview() async {
        await press(t, _id('build.ui'));
        await waitForUi(t, () => _id('buildConfirm').evaluate().isNotEmpty);
        expect(find.text('index.html'), findsOneWidget);
        expect(find.text('style.css'), findsOneWidget);
      }

      await preview();
      await press(
          t,
          find.descendant(
              of: find.byType(AlertDialog), matching: find.text('取消')));
      await t.pumpAndSettle();
      expect(find.textContaining('已打包'), findsNothing);
      await preview();
      await press(t, _id('buildConfirm'));
      await waitForUi(
          t,
          () =>
              find.textContaining('已打包 2 个文件').evaluate().isNotEmpty ||
              _id('error').evaluate().isNotEmpty);
      expect(_id('error'), findsNothing,
          reason: _id('error')
              .evaluate()
              .map((e) => (e.widget as Text).data)
              .join());
      index.writeAsStringSync('source changed');
      await press(t, _id('check'));
      await waitForUi(t, () => _id('use').evaluate().isNotEmpty);
      await press(t, _id('use'));
      await waitForUi(t, () => opened != null);
      expect(opened!.manifest.items.last.fileName, 'site.zip');
      final siteZip = opened!.files['ui']!;
      expect(siteZip.readAsBytesSync().take(4), [80, 75, 3, 4]);
      expect(index.readAsStringSync(), 'source changed');
      expect(css.readAsStringSync(), 'body {}');
      expect(site.listSync(), hasLength(2));
      expect(t.takeException(), isNull);
    }, skip: !(Platform.isLinux || Platform.isWindows));
  }

  testWidgets('手机上缺少制品、循环依赖可修正；同名实例共用临时制品并独立清理', (t) async {
    await mount(t, phone: true);
    await t.enterText(_id('version'), 'v2');
    await press(t, _id('check'));
    expect(find.textContaining('请为「api」选择制品'), findsOneWidget);
    await fill(t);
    await dependency(t, 'ui', 'api');
    await press(t, _id('check'));
    await waitForUi(t, () => find.textContaining('循环依赖').evaluate().isNotEmpty);
    await dependency(t, 'ui', 'api');
    await review(t);
    await press(t, _id('use'));
    await waitForUi(t, () => opened != null);
    expect(opened!.manifest.ordered.map((s) => s.version), ['v2', 'v5']);
    expect(opened!.manifest.ordered.last.compatibility, 'JDK 17');
    final api = opened!.files['api']!;
    expect(api.readAsStringSync(), 'api');
    expect(api.parent.path, isNot(temp.path));
    await t.runAsync(opened!.close);
    expect(api.existsSync(), isFalse);
    expect(File('${temp.path}/api.bin').readAsStringSync(), 'api');
  }, skip: Platform.isMacOS);

  testWidgets('桌面导出再导入，项目不符时拒绝，清除临时文件保留导出包', (t) async {
    await mount(t);
    await fill(t);
    await review(t);
    await press(t, _id('export'));
    await waitForUi(t, () => opened != null);
    final digest = opened!.manifest.digest;
    final exported = temp
        .listSync()
        .whereType<File>()
        .singleWhere((v) => v.path.endsWith('.rdbundle'));
    await t.runAsync(opened!.close);
    opened = null;
    picker.files.addAll([exported, exported]);
    await press(t, find.text('其他项目'));
    await waitForUi(
        t, () => find.textContaining('项目标识不匹配').evaluate().isNotEmpty);
    expect(opened, isNull);
    await press(t, find.text('关闭'));
    await t.pumpAndSettle();
    await press(t, find.text('导入'));
    await waitForUi(t, () => opened != null);
    expect(opened!.manifest.digest, digest);
    expect(exported.existsSync(), isTrue);
  }, skip: !Platform.isLinux && !Platform.isWindows);
}
