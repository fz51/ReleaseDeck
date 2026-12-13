import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_folder.dart';
import 'package:releasedeck/direct_page.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show FixturePicker, press, waitForUi;

Finder _id(String key) => find.byKey(ValueKey('direct.$key'));
Finder _message(String text) => find.textContaining(text, findRichText: true);

/// 只记录实际传给传输层的暂存文件，用于验证重发和资源清理。
class _Sender extends DirectTransfer {
  File? archive;
  @override
  Future<void> send(String code, File file, {TransferProgress? onProgress}) {
    archive = file;
    return super.send(code, file, onProgress: onProgress);
  }

  @override
  Future<void> sendBatch(String code, List<File> files,
      {BatchProgress? onProgress, BatchSaved? onSaved}) {
    archive = files.first;
    return super
        .sendBatch(code, files, onProgress: onProgress, onSaved: onSaved);
  }
}

void main() {
  if (!Platform.isWindows && !Platform.isLinux) return;

  final screenshots = Platform.environment['RELEASEDECK_CAPTURE_FOLDER'] == '1';
  if (screenshots) setUpAll(loadFonts);

  final loopback = InternetAddress.loopbackIPv4;
  late Directory root, folder, inbox;
  late File page;
  late FixturePicker picker;
  late _Sender sender;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    root = Directory.systemTemp.createTempSync('rd-folder-');
    addTearDown(() => root.deleteSync(recursive: true));
    folder = Directory.fromUri(root.uri.resolve('材料'))..createSync();
    inbox = Directory.fromUri(root.uri.resolve('inbox'))..createSync();
    Directory.fromUri(folder.uri.resolve('子目录')).createSync();
    Directory.fromUri(folder.uri.resolve('空目录')).createSync();
    page = File.fromUri(folder.uri.resolve('子目录/页.txt'))
      ..writeAsStringSync('初稿');
    File.fromUri(folder.uri.resolve('a.bin')).writeAsBytesSync([0, 255]);
    final previous = FilePicker.platform;
    FilePicker.platform = picker = FixturePicker()..folder = folder.path;
    addTearDown(() => FilePicker.platform = previous);
  });

  test('无首页的普通文件夹：预览包含空目录，大小准确，取消和关闭只清理本次 ZIP', () async {
    final preview = await DirectFolderPreview.scan(folder);
    expect(preview.name, '材料.zip');
    expect(preview.paths, ['a.bin', '子目录/', '子目录/页.txt', '空目录/']);
    expect(preview.files, 2);
    expect(preview.directories, 2);
    expect(preview.bytes, 8);
    expect(() => preview.paths.clear(), throwsUnsupportedError);
    var checks = 0;
    await expectLater(preview.build(cancelled: () => ++checks == 3),
        throwsA(isA<TransferFailure>()));
    final snapshot = await preview.build();
    addTearDown(() => snapshot.close());
    expect(snapshot.file.uri.pathSegments.last, preview.name);
    expect(snapshot.file.lengthSync(), preview.zipBytes);
    expect(snapshot.size, preview.zipBytes);
    expect(snapshot.digest, matches(RegExp(r'^[a-f0-9]{64}$')));
    expect(snapshot.file.parent.listSync(), hasLength(1));
    if (Platform.isLinux) {
      expect(snapshot.file.parent.statSync().mode & 0x1ff, 0x1c0);
      expect(snapshot.file.statSync().mode & 0x1ff, 0x180);
    }
    final other = File.fromUri(snapshot.file.parent.uri.resolve('other'))
      ..writeAsStringSync('keep');
    expect(snapshot.close(), isFalse);
    expect(other.readAsStringSync(), 'keep');
    other.deleteSync();
    expect(snapshot.close(), isTrue);
    expect(snapshot.close(), isTrue);
    expect(snapshot.file.parent.existsSync(), isFalse);
    expect(page.readAsStringSync(), '初稿');
  });

  test('拒绝隐藏项、疑似凭据、空目录、非本地根、链接和重名', () async {
    for (final name in ['.env', 'credentials.json', 'server.key', 'note.txt']) {
      final file = File.fromUri(folder.uri.resolve('子目录/$name'))
        ..writeAsStringSync(
            name == 'note.txt' ? 'password=synthetic-test' : 'sample');
      await expectLater(
          DirectFolderPreview.scan(folder), throwsFormatException);
      file.deleteSync();
    }
    await expectLater(DirectFolderPreview.scan(inbox), throwsFormatException);
    for (final item in [
      Directory('relative'),
      Directory.fromUri(root.uri.resolve('.private')),
      Directory.fromUri(root.uri.resolve('id_dsa')),
      Directory.fromUri(root.uri.resolve('credentials'))
    ]) {
      await expectLater(
          DirectFolderPreview.scan(item), throwsA(isA<TransferFailure>()));
    }
    if (Platform.isLinux) {
      final link = Link.fromUri(folder.uri.resolve('alias'))
        ..createSync(page.path);
      await expectLater(
          DirectFolderPreview.scan(folder), throwsFormatException);
      link.deleteSync();
      File.fromUri(folder.uri.resolve('A.bin')).writeAsStringSync('new');
      await expectLater(
          DirectFolderPreview.scan(folder), throwsFormatException);
    }
    expect(page.readAsStringSync(), '初稿');
  });

  test('预览后同大小变更、添加目录均使已确认快照失效', () async {
    final before = await DirectFolderPreview.scan(folder);
    page.writeAsStringSync('新稿');
    await expectLater(before.build(), throwsFormatException);
    final changed = await DirectFolderPreview.scan(folder);
    Directory.fromUri(folder.uri.resolve('新增')).createSync();
    await expectLater(changed.build(), throwsFormatException);
    expect(page.readAsStringSync(), '新稿');
  });

  test('首发前同长度修改 ZIP，固定的摘要在接收端收到元数据前拦截', () async {
    final snapshot = await (await DirectFolderPreview.scan(folder)).build();
    addTearDown(() => snapshot.close());
    final bytes = snapshot.file.readAsBytesSync();
    bytes[0] ^= 1;
    snapshot.file.writeAsBytesSync(bytes);
    final rx = DirectTransfer();
    final check = DirectSourceCheck(
        name: '材料.zip', size: snapshot.size, expectedSha256: snapshot.digest);
    final tx = DirectTransfer()..sourceChecks = [check];
    addTearDown(rx.cancel);
    addTearDown(tx.cancel);
    var called = false;
    final code = await rx.listen(loopback, accept: (offer) async {
      called = true;
      return inbox;
    });
    await expectLater(
        tx.send(code, snapshot.file), throwsA(isA<TransferFailure>()));
    expect(called, isFalse);
    expect(check.needsSelection, isTrue);
    expect(inbox.listSync(), isEmpty);
  });

  Future<void> mount(WidgetTester t, {double width = 780}) async {
    t.view.physicalSize = Size(width, 690);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
        home: DirectPage(
      createTransfer: () => sender = _Sender(),
      discover: () => const Stream.empty(),
      addresses: () async => [loopback],
    )));
  }

  Future<void> tap(WidgetTester t, String key) async {
    await press(t, _id(key));
    await t.pumpAndSettle();
  }

  Future<void> review(WidgetTester t) async {
    await press(t, _id('folder'));
    await waitForUi(t, () => _id('confirmFolder').evaluate().isNotEmpty);
    expect(_message(root.path), findsNothing);
    expect(_message('2 个文件 · 2 个目录'), findsOneWidget);
    expect(_message('文件内容 8 字节 · ZIP'), findsOneWidget);
    expect(_message('不会自动解压'), findsOneWidget);
    expect(find.text('子目录/页.txt'), findsOneWidget);
    expect(find.text('空目录/'), findsOneWidget);
    expect(inbox.listSync(), isEmpty);
  }

  Future<void> addFolder(WidgetTester t) async {
    await review(t);
    await press(t, _id('confirmFolder'));
    await waitForUi(t, () => _message('文件夹 ZIP 快照').evaluate().isNotEmpty);
    expect(_message(root.path), findsNothing);
  }

  Future<void> exchange(WidgetTester t, Directory destination,
      {bool refuse = false}) async {
    final rx = DirectTransfer();
    addTearDown(rx.cancel);
    final offered = <String>[];
    final code =
        await t.runAsync(() => rx.listenBatch(loopback, accept: (offers) async {
              offered.addAll(offers.map((offer) => offer.name));
              return refuse ? null : destination;
            }));
    await t.enterText(_id('code'), code!);
    await press(t, _id('send'));
    await waitForUi(t, () => _id('send').evaluate().isNotEmpty);
    final saved = await t.runAsync(() async {
      try {
        return (await rx.receivedBatch.timeout(const Duration(seconds: 5)))
            .length;
      } on BatchTransferFailure catch (e) {
        return e.completed;
      }
    });
    expect(offered, ['材料.zip']);
    expect(saved, refuse ? 0 : 1);
    expect(_message(root.path), findsNothing);
    expect(_message('RD1-'), findsNothing);
    expect(t.takeException(), isNull);
  }

  testWidgets('窄屏取消不发送，源变化阻止入队，重名不覆盖原队列', (t) async {
    await mount(t, width: 320);
    await review(t);
    await tap(t, 'cancelFolder');
    expect(_id('remove.0'), findsNothing);
    await review(t);
    page.writeAsStringSync('新稿');
    await press(t, _id('confirmFolder'));
    await waitForUi(t, () => _message('重新扫描').evaluate().isNotEmpty);
    expect(_id('remove.0'), findsNothing);
    final file = File.fromUri(root.uri.resolve('材料.ZIP'))
      ..writeAsStringSync('keep');
    picker.files.add(file);
    await tap(t, 'pick');
    await press(t, _id('folder'));
    await waitForUi(t, () => _message('同名文件').evaluate().isNotEmpty);
    expect(find.text('材料.ZIP'), findsOneWidget);
    expect(_id('confirmFolder'), findsNothing);
    expect(_id('remove.1'), findsNothing);
    expect(file.readAsStringSync(), 'keep');
    expect(t.takeException(), isNull);
  });

  testWidgets('真实加密回环只交付 ZIP，重发复用原件，手工解压验证层级和二进制', (t) async {
    await mount(t);
    await addFolder(t);
    expect(_id('replace.0'), findsNothing);
    await exchange(t, inbox);
    expect(_message('复用原 ZIP 快照'), findsOneWidget);
    final staged = sender.archive!;
    final saved = inbox.listSync().single as File;
    expect(saved.readAsBytesSync(), staged.readAsBytesSync());
    expect(latin1.decode(saved.readAsBytesSync()), isNot(contains(root.path)));
    page.writeAsStringSync('新稿');
    await tap(t, 'reuse');
    final second = Directory.fromUri(root.uri.resolve('second'))..createSync();
    await exchange(t, second);
    expect(sender.archive!.path, staged.path);
    expect((second.listSync().single as File).readAsBytesSync(),
        saved.readAsBytesSync());
    await tap(t, 'forget');
    expect(staged.parent.existsSync(), isFalse);
    expect(page.readAsStringSync(), '新稿');
    final unpacked = Directory.fromUri(root.uri.resolve('unpacked'))
      ..createSync();
    final process = await t.runAsync(() => Process.run(
            Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'] ??
                (Platform.isWindows ? 'python' : 'python3'),
            [
              '-B',
              '-c',
              r'''
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    assert z.testzip() is None
    assert sorted(z.namelist()) == ['a.bin', '子目录/', '子目录/页.txt', '空目录/']
    z.extractall(sys.argv[2])
''',
              saved.path,
              unpacked.path
            ]));
    expect(process!.exitCode, 0, reason: process.stderr.toString());
    expect(File.fromUri(unpacked.uri.resolve('a.bin')).readAsBytesSync(),
        [0, 255]);
    expect(File.fromUri(unpacked.uri.resolve('子目录/页.txt')).readAsStringSync(),
        '初稿');
    expect(Directory.fromUri(unpacked.uri.resolve('空目录')).existsSync(), isTrue);
  });

  testWidgets('真实拒收会清理暂存文件，源目录仍保持原样', (t) async {
    await mount(t);
    await addFolder(t);
    await exchange(t, inbox, refuse: true);
    expect(_message('文件夹快照已从待发列表移除'), findsOneWidget);
    expect(_id('reuse'), findsNothing);
    expect(_id('remove.0'), findsNothing);
    expect(sender.archive!.parent.existsSync(), isFalse);
    expect(page.readAsStringSync(), '初稿');
  });

  testWidgets('混发时 ZIP 已保存但回执丢失，清理快照并保留核实入口及普通待发项', (t) async {
    await mount(t);
    await addFolder(t);
    final note = File.fromUri(root.uri.resolve('notes.txt'))
      ..writeAsStringSync('note');
    picker.files.add(note);
    await tap(t, 'pick');
    final rx = DirectTransfer();
    addTearDown(rx.cancel);
    final offered = <String>[];
    final code =
        await t.runAsync(() => rx.listenBatch(loopback, accept: (offers) async {
              offered.addAll(offers.map((offer) => offer.name));
              return inbox;
            }, onSaved: (index) {
              if (index == 0) rx.cancel();
            }));
    await t.enterText(_id('code'), code!);
    await press(t, _id('send'));
    await waitForUi(t, () => _id('send').evaluate().isNotEmpty);
    expect(offered, ['材料.zip', 'notes.txt']);
    expect(inbox.listSync().single.uri.pathSegments.last, '材料.zip');
    expect(sender.archive!.parent.existsSync(), isFalse);
    expect(_message('未收到保存回执'), findsOneWidget);
    expect(_message('本次待发 1 个文件  ·  4 B'), findsOneWidget);
    await tap(t, 'review.0');
    expect(_id('review.retry'), findsNothing);
    await tap(t, 'review.remove');
    expect(find.text('notes.txt'), findsOneWidget);
    expect(_id('review.0'), findsNothing);
    expect(note.readAsStringSync(), 'note');
    expect(page.readAsStringSync(), '初稿');
    expect(t.takeException(), isNull);
  });

  for (final action in ['remove.0', 'clear', 'dispose']) {
    testWidgets('成功重用后清理临时文件 $action', (t) async {
      await mount(t);
      await addFolder(t);
      await exchange(t, inbox);
      final staged = sender.archive!;
      await tap(t, 'reuse');
      expect(staged.existsSync(), isTrue);
      if (action == 'dispose') {
        await t.pumpWidget(const SizedBox.shrink());
      } else {
        await tap(t, action);
      }
      expect(staged.parent.existsSync(), isFalse);
      expect(page.readAsStringSync(), '初稿');
      expect(inbox.listSync(), hasLength(1));
    });
  }

  // phone 是 Linux / Windows 桌面的窄窗布局，不能用于声明移动端目录权限。
  for (final compact in [false, true]) {
    final layout = compact ? 'phone' : 'desktop';
    testWidgets('ZIP 快照界面 $layout', (t) async {
      final key = GlobalKey();
      final sample = Directory.fromUri(root.uri.resolve('周会材料'))..createSync();
      final charts = Directory.fromUri(sample.uri.resolve('图表'))..createSync();
      Directory.fromUri(sample.uri.resolve('附件')).createSync();
      File.fromUri(sample.uri.resolve('会议纪要.md')).writeAsStringSync(
          List.filled(30, '示例内容：汇总本周已完成工作，核对下周交付计划。\n').join());
      File.fromUri(charts.uri.resolve('每周进度.csv'))
          .writeAsStringSync(List.generate(95, (i) => '进度,$i').join('\n'));
      picker.folder = sample.path;
      t.view.physicalSize =
          compact ? const Size(390, 844) : const Size(1280, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final colors = ColorScheme.fromSeed(
        seedColor: const Color(0xff235fd6),
        brightness: compact ? Brightness.dark : Brightness.light,
      ).copyWith(
          surface: compact ? const Color(0xff1a212c) : Colors.white,
          primary: compact ? const Color(0xff94bbff) : const Color(0xff205dcc),
          onSurface:
              compact ? const Color(0xffedf1f7) : const Color(0xff192334),
          onSurfaceVariant:
              compact ? const Color(0xffabb8ca) : const Color(0xff56657a),
          outlineVariant:
              compact ? const Color(0xff303c4e) : const Color(0xffdfe5ed));
      await t.pumpWidget(RepaintBoundary(
          key: key,
          child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: ThemeData(
                  useMaterial3: true,
                  colorScheme: colors,
                  scaffoldBackgroundColor: compact
                      ? const Color(0xff111720)
                      : const Color(0xfff6f8fb),
                  inputDecorationTheme:
                      const InputDecorationTheme(border: OutlineInputBorder()),
                  appBarTheme: AppBarTheme(
                      backgroundColor: colors.surface, elevation: 0)),
              home: DirectPage(
                  discover: () => const Stream.empty(),
                  addresses: () async => [loopback]))));
      Future<void> snapshot(String phase) async {
        expect(t.takeException(), isNull);
        expect(t.widget<TextField>(_id('code')).controller!.text, isEmpty);
        for (final private in [
          'RD1-',
          'rd-folder-',
          root.path,
          Directory.current.path,
          Directory.systemTemp.path
        ]) {
          expect(_message(private), findsNothing);
        }
        if (screenshots) await capture(t, key, 'folder-$phase-$layout');
      }

      await press(t, _id('folder'));
      await waitForUi(t, () => _id('confirmFolder').evaluate().isNotEmpty);
      expect(find.text('图表/每周进度.csv'), findsOneWidget);
      expect(find.text('周会材料.zip'), findsOneWidget);
      await snapshot('review');
      await press(t, _id('confirmFolder'));
      await waitForUi(t, () => _message('文件夹 ZIP 快照').evaluate().isNotEmpty);
      expect(find.text('周会材料.zip'), findsOneWidget);
      await snapshot('queued');
      await tap(t, 'clear');
      expect(_id('remove.0'), findsNothing);
    });
  }
}
