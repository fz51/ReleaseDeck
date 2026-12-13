import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_page.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'manifest_editor_test.dart' show FixturePicker, press, waitForUi;

Finder _id(String key) => find.byKey(ValueKey('direct.$key'));
Finder _message(String text) => find.textContaining(text, findRichText: true);

// 仅用于在最后一个数据块已到、回执尚未到达的精确时刻点击取消。
class _PausedSender extends DirectTransfer {
  final done = Completer<void>();
  late BatchSaved saved;
  @override
  Future<void> sendBatch(String code, List<File> files,
      {BatchProgress? onProgress, BatchSaved? onSaved}) {
    saved = onSaved!;
    saved(0);
    onProgress!(1, 2, 2);
    return done.future;
  }
}

void main() {
  final loopback = InternetAddress.loopbackIPv4;
  late Directory root, inbox;
  late List<File> sources;
  late FixturePicker picker;
  late StreamController<List<NearbyPeer>> devices;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    root = Directory.systemTemp.createTempSync('rd-queue-');
    addTearDown(() => root.deleteSync(recursive: true));
    inbox = Directory('${root.path}/received')..createSync();
    sources = [
      for (var i = 0; i < 5; i++)
        File('${root.path}/file-$i.bin')
          ..writeAsBytesSync(List.filled(1 << i, i + 1))
    ];
    final previous = FilePicker.platform;
    FilePicker.platform = picker = FixturePicker();
    addTearDown(() => FilePicker.platform = previous);
    devices = StreamController.broadcast();
    addTearDown(devices.close);
  });

  Future<void> mount(WidgetTester t,
      {DirectTransfer Function() create = DirectTransfer.new,
      double width = 320}) async {
    t.view.physicalSize = Size(width, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
        home: DirectPage(
            createTransfer: create,
            addresses: () async => [loopback],
            discover: () => devices.stream)));
  }

  Future<void> tap(WidgetTester t, String key) async {
    await press(t, _id(key));
    await t.pumpAndSettle();
  }

  Future<void> pick(WidgetTester t, List<int> indices) async {
    for (final i in indices) {
      picker.files.add(sources[i]);
      await tap(t, 'pick');
    }
  }

  // 发送方从实际页面点击配对发送。接收方每轮重新生成密钥，走真实加密回环。
  // 可在第二项已原子保存、回执尚未发出时断开，模拟接收端退出。
  Future<void> exchange(WidgetTester t, List<int> indices,
      {bool decline = false, bool loseReceipt = false}) async {
    final rx = DirectTransfer();
    addTearDown(rx.cancel);
    final offered = <String>[];
    final code =
        await t.runAsync(() => rx.listenBatch(loopback, accept: (offers) async {
              offered.addAll(offers.map((item) => item.name));
              return decline ? null : inbox;
            }, onSaved: (index) {
              if (loseReceipt && index == 1) rx.cancel();
            }));
    await t.enterText(_id('code'), code!);
    await press(t, _id('send'));
    await waitForUi(t, () => _id('send').evaluate().isNotEmpty);
    final count = await t.runAsync(() async {
      try {
        return (await rx.receivedBatch.timeout(const Duration(seconds: 5)))
            .length;
      } on BatchTransferFailure catch (e) {
        return e.completed;
      }
    });
    expect(offered, [for (final i in indices) 'file-$i.bin']);
    expect(
        count,
        decline
            ? 0
            : loseReceipt
                ? 2
                : indices.length);
    expect(t.widget<TextField>(_id('code')).controller!.text, isEmpty);
    expect(_message('RD1-'), findsNothing);
    expect(_message(root.path), findsNothing);
    expect(t.takeException(), isNull);
  }

  testWidgets('窄屏真实回环：部分保存后编辑队列、拒收再配对，只重发待发项', (t) async {
    await mount(t);
    await pick(t, [0, 1, 2, 3]);
    expect(_message('已选 4 个文件  ·  15 B'), findsOneWidget);
    await exchange(t, [0, 1, 2, 3], loseReceipt: true);
    expect(inbox.listSync(), hasLength(2));
    expect(_message('对方已确认保存 1 / 4'), findsOneWidget);
    expect(_message('第 2 个文件「file-1.bin」未收到保存回执'), findsOneWidget);
    expect(_id('reuse'), findsNothing);
    expect(_id('replace.0'), findsNothing);
    expect(_id('replace.1'), findsNothing);
    expect(_id('replace.2'), findsOneWidget);
    expect(_message('本次待发 2 个文件  ·  12 B'), findsOneWidget);

    await tap(t, 'remove.2');
    expect(_message('本次待发 1 个文件  ·  8 B'), findsOneWidget);
    await pick(t, [4]);
    expect(_message('本次待发 2 个文件  ·  24 B'), findsOneWidget);
    await tap(t, 'prioritize.3');
    expect(_id('review.2'), findsOneWidget);
    expect(_id('removeConfirmed'), findsOneWidget);
    // 已确认和待核实项夹在两件待发送文件中间，仍须按各自的状态跳过。
    await exchange(t, [4, 3], decline: true);
    expect(_message('接收方未同意保存'), findsOneWidget);
    expect(_message('本次待发 2 个文件  ·  24 B'), findsOneWidget);
    expect(inbox.listSync(), hasLength(2));
    await tap(t, 'removeConfirmed');
    expect(_id('review.1'), findsOneWidget);
    expect(_message('已选 3 个文件  ·  26 B'), findsOneWidget);
    await exchange(t, [4, 3]);
    expect(_message('对方已确认保存 2 / 2'), findsOneWidget);
    expect(_message('本次待发 0 个文件  ·  0 B'), findsOneWidget);
    expect(_id('review.0'), findsOneWidget);
    expect(t.widget<FilledButton>(_id('send')).onPressed, isNull);
    expect(inbox.listSync(), hasLength(4));
    for (final i in [0, 1, 4, 3]) {
      expect(File('${inbox.path}/file-$i.bin').readAsBytesSync(),
          sources[i].readAsBytesSync());
    }

    await tap(t, 'discover');
    devices.add([NearbyPeer(address: loopback, port: 12345, id: 'a' * 32)]);
    await t.pumpAndSettle();
    expect(t.widget<ListTile>(find.byType(ListTile)).onTap, isNull);
    await tap(t, 'review.0');
    expect(_message('文件可能已保存'), findsOneWidget);
    expect(_message(root.path), findsNothing);
    await tap(t, 'review.remove');
    expect(_id('remove.0'), findsNothing);
    expect(inbox.listSync(), hasLength(4));
    expect(sources.every((file) => file.existsSync()), isTrue);
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);

  testWidgets('主动取消后不接受迟到回执，切页和编辑保留未明状态，核实未保存才允许重发', (t) async {
    final paused = _PausedSender();
    var attempts = 0;
    await mount(t,
        width: 720, create: () => attempts++ == 0 ? paused : DirectTransfer());
    await pick(t, [0, 1]);
    await t.enterText(_id('code'), 'test-only');
    await press(t, _id('send'));
    await press(t, find.text('取消传输'));
    paused.saved(1);
    paused.done.complete();
    await t.pumpAndSettle();
    expect(_id('review.1'), findsOneWidget);
    expect(_message('本次待发 0 个文件'), findsOneWidget);
    for (final label in ['接收', '发送']) {
      await press(t, find.widgetWithText(ChoiceChip, label));
      await t.pumpAndSettle();
    }
    await tap(t, 'remove.0');
    await tap(t, 'review.0');
    await press(t, find.text('暂不处理'));
    await t.pumpAndSettle();
    expect(t.widget<FilledButton>(_id('send')).onPressed, isNull);
    await tap(t, 'review.0');
    await tap(t, 'review.retry');
    expect(attempts, 1);
    expect(_id('review.0'), findsNothing);
    expect(inbox.listSync(), isEmpty);
    await exchange(t, [1]);
    expect(attempts, 2);
    expect(_message('已发送  file-1.bin'), findsOneWidget);
    expect(_id('remove.0'), findsNothing);
    expect(File('${inbox.path}/file-1.bin').readAsBytesSync(), [2, 2]);
  }, skip: Platform.isMacOS);

  testWidgets('窄屏上一批仅恢复到待发，重新配对后可换顺序发往另一接收端并清除', (t) async {
    await mount(t);
    await pick(t, [0, 1]);
    await exchange(t, [0, 1]);
    final previous = inbox;
    inbox = root.createTempSync('second-');
    expect(_id('reuse'), findsOneWidget);
    expect(_id('remove.0'), findsNothing);
    await t.enterText(_id('code'), 'unused-pairing');
    await tap(t, 'reuse');
    expect(t.widget<TextField>(_id('code')).controller!.text, isEmpty);
    expect(_message('已选 2 个文件  ·  3 B'), findsOneWidget);
    expect(_id('reuse'), findsNothing);
    expect(inbox.listSync(), isEmpty);
    expect(picker.files, isEmpty);
    await tap(t, 'prioritize.1');
    await exchange(t, [1, 0]);
    for (final i in [0, 1]) {
      final name = 'file-$i.bin';
      expect(File('${inbox.path}/$name').readAsBytesSync(),
          File('${previous.path}/$name').readAsBytesSync());
    }
    await tap(t, 'forget');
    expect(_id('reuse'), findsNothing);
    expect(_message('file-0.bin'), findsNothing);
    expect(_message('file-1.bin'), findsNothing);
    expect(inbox.listSync(), hasLength(2));
    expect(sources.every((f) => f.existsSync()), isTrue);
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
  }, skip: Platform.isMacOS);

  for (final decline in [true, false]) {
    testWidgets('${decline ? "拒收" : "发送成功"}后同长度内容被替换，连接前阻断且仅需重选变化项', (t) async {
      await mount(t, width: decline ? 320 : 720);
      await pick(t, [0, 1]);
      await exchange(t, [0, 1], decline: decline);
      if (decline) {
        expect(_id('reuse'), findsNothing);
        expect(_message('已保留待发文件'), findsOneWidget);
      } else {
        await tap(t, 'reuse');
      }
      final originalTime = sources[1].lastModifiedSync();
      sources[1].writeAsBytesSync([7, 9]);
      sources[1].setLastModifiedSync(originalTime);
      inbox = root.createTempSync('changed-');
      final rx = DirectTransfer();
      addTearDown(rx.cancel);
      final offered = <String>[];
      final code = await t
          .runAsync(() => rx.listenBatch(loopback, accept: (offers) async {
                offered.addAll(offers.map((item) => item.name));
                return inbox;
              }));
      await t.enterText(_id('code'), code!);
      await press(t, _id('send'));
      await waitForUi(t, () => _id('send').evaluate().isNotEmpty);
      expect(offered, isEmpty);
      expect(inbox.listSync(), isEmpty);
      expect(_message('第 2 个文件已变化'), findsOneWidget);
      expect(_message(root.path), findsNothing);
      expect(_id('replace.1'), findsOneWidget);
      expect(t.widget<TextField>(_id('code')).controller!.text, isEmpty);
      expect(t.widget<FilledButton>(_id('send')).onPressed, isNull);
      // 取消重选或选到队列内的同名文件都不应解除阻断。
      await tap(t, 'replace.1');
      expect(t.widget<FilledButton>(_id('send')).onPressed, isNull);
      picker.files.add(sources[0]);
      await tap(t, 'replace.1');
      expect(_message('同名文件'), findsOneWidget);
      expect(t.widget<FilledButton>(_id('send')).onPressed, isNull);

      picker.files.add(sources[1]);
      await tap(t, 'replace.1');
      expect(_id('replace.0'), findsOneWidget);
      expect(_id('replace.1'), findsNothing);
      expect(_message('已选 2 个文件  ·  3 B'), findsOneWidget);
      expect(offered, isEmpty);
      // 重新输入本次未消耗的接收码并主动发送，证明首轮阻断没有发起连接。
      await t.enterText(_id('code'), code);
      await press(t, _id('send'));
      await waitForUi(t, () => _id('reuse').evaluate().isNotEmpty);
      final saved = await t
          .runAsync(() => rx.receivedBatch.timeout(const Duration(seconds: 5)));
      expect(offered, ['file-0.bin', 'file-1.bin']);
      expect(saved!.first.readAsBytesSync(), [1]);
      expect(saved.last.readAsBytesSync(), [7, 9]);
      expect(_message(root.path), findsNothing);
      expect(t.takeException(), isNull);
    }, skip: Platform.isMacOS);
  }

  testWidgets('单文件记录不持久化，换选新文件或关闭页面即清除', (t) async {
    await mount(t, width: 720);
    await pick(t, [0]);
    await exchange(t, [0]);
    expect(_id('reuse'), findsOneWidget);
    await tap(t, 'pick'); // 取消选择不会丢失记录
    expect(_id('reuse'), findsOneWidget);
    await pick(t, [1]);
    expect(_id('reuse'), findsNothing);
    await exchange(t, [1]);
    expect(_id('reuse'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    await mount(t, width: 720);
    expect(_id('reuse'), findsNothing);
    expect(_id('remove.0'), findsNothing);
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
  }, skip: Platform.isMacOS);
}
