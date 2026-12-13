import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_page.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'manifest_editor_test.dart' show FixturePicker, press;

Finder _id(String key) => find.byKey(ValueKey('direct.$key'));
Finder _text(String value) => find.textContaining(value, findRichText: true);

/// 仅用于停在单件最后一帧和保存回执之间，截图测试不使用这个替身。
class _PendingReceipt extends DirectTransfer {
  late TransferProgress block;
  late PlannedAcceptance confirm;
  final sent = Completer<void>();
  final receivedFiles = Completer<List<File>>();

  @override
  Future<void> send(String code, File file, {TransferProgress? onProgress}) {
    block = onProgress!;
    return sent.future;
  }

  @override
  Future<String> listenPlanned(InternetAddress address,
      {required PlannedAcceptance accept,
      BatchProgress? onProgress,
      BatchSaved? onSaved}) async {
    confirm = accept;
    block = (count, size) => onProgress!(0, count, size);
    return 'local-test';
  }

  @override
  Future<List<File>> get receivedBatch => receivedFiles.future;

  @override
  void cancel() {
    sent.complete();
    receivedFiles.complete([]);
  }
}

void main() {
  for (final receiving in [false, true]) {
    testWidgets('单件 100% 不冒报保存：${receiving ? "等待本机复核" : "等待接收回执"}，超窄窗口仍可取消',
        (t) async {
      SharedPreferences.setMockInitialValues({});
      final temp = Directory.systemTemp.createTempSync('rd-progress-stage-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final previous = FilePicker.platform;
      final picker = FixturePicker()..folder = temp.path;
      FilePicker.platform = picker;
      addTearDown(() => FilePicker.platform = previous);
      final transfer = _PendingReceipt();
      t.view.physicalSize = const Size(320, 640);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(MaterialApp(
          home: DirectPage(
              createTransfer: () => transfer,
              addresses: () async => [InternetAddress.loopbackIPv4],
              discover: () => const Stream.empty())));
      if (receiving) {
        await press(t, find.widgetWithText(ChoiceChip, '接收'));
        await t.pumpAndSettle();
        await press(t, _id('listen'));
        final permit = transfer.confirm([
          TransferOffer(
              name: '公开文件.zip', size: 500, sha256: '0' * 64, peer: '127.0.0.1')
        ]);
        await t.pumpAndSettle();
        expect(_id('speed'), findsNothing);
        await press(t, _id('accept'));
        expect(await permit, isNotNull);
      } else {
        picker.files.add(File.fromUri(temp.uri.resolve('公开文件.zip'))
          ..writeAsBytesSync(List.filled(500, 0)));
        await press(t, _id('pick'));
        await t.enterText(_id('code'), 'test');
        await press(t, _id('send'));
      }
      transfer.block(250, 500);
      await t.pumpAndSettle();
      expect(find.text('50%'), findsOneWidget);
      expect(_id('item'), findsNothing);
      await t.pump(const Duration(seconds: 5));
      expect(find.text('等待新的数据块'), findsOneWidget);
      expect(t.widget<Text>(_id('eta')).data, '—');
      transfer.block(500, 500);
      await t.pumpAndSettle();
      expect(find.text('100%'), findsOneWidget);
      expect(
          find.text(receiving ? '校验 SHA-256 并保存' : '等待保存回执'), findsOneWidget);
      expect(_text(receiving ? '接收完成' : '已发送'), findsNothing);
      expect(t.widget<Text>(_id('eta')).data, '—');
      await press(t, find.text('取消传输'));
      await t.pumpAndSettle();
      expect(_text(receiving ? '已保存 0 / 1' : '对方已确认保存 0 / 1'), findsOneWidget);
      expect(_text('未收到保存回执'), receiving ? findsNothing : findsOneWidget);
      expect(_id('speed'), findsNothing);
      expect(t.takeException(), isNull);
    }, skip: !receiving && Platform.isMacOS);
  }
}
