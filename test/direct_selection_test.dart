import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_page.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'manifest_editor_test.dart' show press;

Finder _id(String key) => find.byKey(ValueKey('direct.$key'));

PlatformFile _file(String name, {String folder = 'local-only', int size = 1}) =>
    PlatformFile(name: name, path: '$folder/$name', size: size);

class _Picker extends FilePicker {
  late List<PlatformFile> selection;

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
  }) async =>
      FilePickerResult(allowMultiple ? selection : [selection.first]);
}

// 只观察页面交给传输层的实际来源与顺序，不读取磁盘或建立连接。
class _Sender extends DirectTransfer {
  final attempts = <List<String>>[];
  bool loseReceipt = false;

  @override
  Future<void> send(String code, File file, {TransferProgress? onProgress}) =>
      sendBatch(code, [file]);

  @override
  Future<void> sendBatch(String code, List<File> files,
      {BatchProgress? onProgress, BatchSaved? onSaved}) async {
    attempts.add(files.map((f) => f.path).toList());
    if (loseReceipt) {
      loseReceipt = false;
      throw const BatchTransferFailure('回执中断', completed: 1, uncertain: true);
    }
  }
}

void main() {
  late _Picker picker;
  late _Sender sender;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final original = FilePicker.platform;
    FilePicker.platform = picker = _Picker();
    addTearDown(() => FilePicker.platform = original);
    sender = _Sender();
  });

  Future<void> mount(WidgetTester t, {double width = 1280}) async {
    t.view.physicalSize = Size(width, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
        home: DirectPage(
            createTransfer: () => sender,
            addresses: () async => [],
            discover: () => const Stream.empty())));
  }

  Future<void> tap(WidgetTester t, String key) async {
    await press(t, _id(key));
    await t.pumpAndSettle();
  }

  Future<void> pick(WidgetTester t, List<PlatformFile> files) async {
    picker.selection = files;
    await tap(t, 'pick');
  }

  Future<void> send(WidgetTester t) async {
    await t.enterText(_id('code'), 'test-only');
    await tap(t, 'send');
  }

  testWidgets('窄屏混合重名可取消，确认后保留原件并按选择顺序追加无冲突项', (t) async {
    await mount(t, width: 320);
    await pick(t, [_file('readme.txt')]);
    final remove = t.widget<IconButton>(_id('remove.0')).onPressed!;
    final selection = [
      _file('readme.txt', folder: 'other-location', size: 9),
      _file('z.bin', size: 2),
      _file('site.zip'),
      _file('a.bin', size: 3),
      _file('SITE.ZIP', folder: 'other-location'),
    ];
    await pick(t, selection);
    expect(find.text('有 3 个文件重名'), findsOneWidget);
    expect(find.textContaining('列表已有同名项'), findsOneWidget);
    expect(find.textContaining('本次选择内重名'), findsNWidgets(2));
    expect(find.textContaining('other-location'), findsNothing);
    expect(find.text('仅添加 2 项'), findsOneWidget);
    expect(t.takeException(), isNull);
    await tap(t, 'conflicts.cancel');
    expect(find.textContaining('已选 1 个文件'), findsOneWidget);
    expect(find.text('z.bin'), findsNothing);

    await pick(t, selection);
    remove(); // 选择前拿到的回调在确认期间也必须被锁住。
    await tap(t, 'conflicts.add');
    expect(find.text('已选 3 个文件  ·  6 B'), findsOneWidget);
    expect(find.text('site.zip'), findsNothing);
    expect(find.text('SITE.ZIP'), findsNothing);
    expect(sender.attempts, isEmpty);
    await send(t);
    expect(sender.attempts.single,
        ['local-only/readme.txt', 'local-only/z.bin', 'local-only/a.bin']);
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);

  testWidgets('与已确认和待核实项重名时保留回执，下一次只发待发文件', (t) async {
    await mount(t);
    await pick(t, [_file('A.bin'), _file('B.bin'), _file('C.bin')]);
    sender.loseReceipt = true;
    await send(t);
    expect(_id('review.1'), findsOneWidget);
    await pick(t, [_file('a.bin'), _file('D.bin'), _file('b.bin')]);
    expect(find.textContaining('列表已有同名项'), findsNWidgets(2));
    await tap(t, 'conflicts.add');
    expect(find.text('已收到保存回执'), findsOneWidget);
    expect(_id('review.1'), findsOneWidget);
    expect(find.textContaining('本次待发 2 个文件'), findsOneWidget);
    expect(sender.attempts, hasLength(1));
    await send(t);
    expect(sender.attempts.last, ['local-only/C.bin', 'local-only/D.bin']);
    expect(_id('review.0'), findsOneWidget);
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);

  testWidgets('整批重名、部分无效或追加后超限时均不接受部分选择', (t) async {
    await mount(t);
    await pick(t, [_file('old.bin'), _file('saved.bin')]);
    for (final files in [
      [_file('OLD.bin'), _file('saved.bin')],
      [_file('old.bin', size: 0), _file('new.bin')],
      [_file('old.bin'), _file('.secret'), _file('new.bin')],
      [
        _file('old.bin'),
        for (var i = 0; i < 4; i++) _file('$i.bin', size: directMaxFileBytes),
      ],
      [
        _file('old.bin'),
        for (var i = 0; i < directMaxFiles - 1; i++) _file('$i.bin'),
      ],
    ]) {
      await pick(t, files);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(SelectableText), findsOneWidget);
      expect(find.textContaining('已选 2 个文件'), findsOneWidget);
      expect(_id('remove.2'), findsNothing);
    }
    expect(sender.attempts, isEmpty);
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);

  testWidgets('重新框选整个批次时以追加后的实际件数核对 32 项上限', (t) async {
    await mount(t);
    final batch = [for (var i = 0; i < directMaxFiles; i++) _file('$i.bin')];
    await pick(t, batch.take(2).toList());
    await pick(t, batch);
    expect(find.text('仅添加 30 项'), findsOneWidget);
    await tap(t, 'conflicts.add');
    expect(find.text('已选 32 个文件  ·  32 B'), findsOneWidget);
    await send(t);
    expect(sender.attempts.single, batch.map((item) => item.path).toList());
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);
}
