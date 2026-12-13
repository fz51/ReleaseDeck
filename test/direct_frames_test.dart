import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:pinenacl/x25519.dart' show SecretBox, ByteListExtension;
import 'package:releasedeck/core_engine.dart';
import 'package:releasedeck/direct_codec.dart';
import 'package:releasedeck/direct_transfer.dart';

Uint8List _bytes(int n, int salt) {
  final data = Uint8List(n);
  for (var i = 0; i < n; i++) {
    data[i] = (salt + i * 11 + (i >> 8)) & 255;
  }
  return data;
}

void main() {
  for (final native in [false, true]) {
    final path = native ? '原生库' : '进程';
    test('$path · 无文件摘要的加解密只交付有效字节，复用连接不改变既有结果', () async {
      final key = _bytes(32, 91);
      final codec = native ? DirectCodec.ffiTest(key) : DirectCodec(key);
      addTearDown(codec.close);
      final box = SecretBox(key);
      final held = <(Uint8List, Uint8List)>[];
      for (final length in [65536, 1, 4096, 65535]) {
        final plain = _bytes(length, 31);
        final nonce =
            (ByteData(24)..setUint64(16, length)).buffer.asUint8List();
        final sealed = await codec.seal(plain, nonce);
        final opened = await codec.open(sealed, nonce);
        final expected =
            box.encrypt(plain, nonce: nonce).cipherText.asTypedList;
        held.add((sealed, Uint8List.fromList(expected)));
        held.add((opened, plain));
        final next =
            (ByteData(24)..setUint64(16, length + 65536)).buffer.asUint8List();
        final frame = await codec.sealFrame(plain, next);
        expect(ByteData.sublistView(frame).getUint32(0), length + 16);
        expect(
            listEquals(Uint8List.sublistView(frame, 4),
                box.encrypt(plain, nonce: next).cipherText.asTypedList),
            isTrue);
      }
      codec.close();
      for (final (actual, expected) in held) {
        expect(actual.offsetInBytes, 0);
        expect(actual.length, expected.length);
        expect(actual.buffer.lengthInBytes, expected.length);
        expect(listEquals(actual.buffer.asUint8List(), expected), isTrue);
      }
    });
    test('$path · 网络帧不携带本机续算状态，后续调用与关闭不篡改已发送缓冲', () async {
      final key = _bytes(32, native ? 1 : 2);
      final box = SecretBox(key);
      final codec = native ? DirectCodec.ffiTest(key) : DirectCodec(key);
      addTearDown(codec.close);
      final held = <(Uint8List, Uint8List)>[];
      var seq = 0;
      for (final size in [4096, 65535, 65536, 65537, 131072, 131073]) {
        final data = _bytes(size, size);
        final file = DirectFileDigest(size);
        for (var pos = 0; pos < size; pos += 65536) {
          final end = pos + 65536 > size ? size : pos + 65536;
          final plain = Uint8List.sublistView(data, pos, end);
          final nonce = (ByteData(24)
                ..setUint8(0, 1)
                ..setUint64(16, seq++))
              .buffer
              .asUint8List();
          final frame = await codec.sealFrame(plain, nonce, file: file);
          final expected =
              box.encrypt(plain, nonce: nonce).cipherText.asTypedList;
          expect(frame.length, plain.length + 20);
          expect(ByteData.sublistView(frame).getUint32(0), expected.length);
          held.add((frame, Uint8List.fromList(expected)));
        }
        expect(file.result, sha256.convert(data).toString());
      }
      codec.close();
      for (final (frame, expected) in held) {
        expect(listEquals(Uint8List.sublistView(frame, 4), expected), isTrue);
      }
    });
    test('$path · 32 件单段批量索引保序，拒绝零长度、多段及超量', () async {
      final core = native ? ReleaseCore.ffiTest : ReleaseCore.instance;
      final home = await Directory.systemTemp.createTemp('rd-idx-');
      addTearDown(() => home.delete(recursive: true));
      final files = <({File file, int size})>[];
      final hashes = <String>[];
      for (var i = 0; i < 32; i++) {
        final bytes = _bytes(i == 30 ? CoreSegments.segmentSize : 193, i);
        final f =
            await File.fromUri(home.uri.resolve('$i.bin')).writeAsBytes(bytes);
        files.add((file: f, size: bytes.length));
        hashes.add(sha256.convert(bytes).toString());
      }
      final job = core.smallSegments(files);
      files[0] = files[1];
      final index = await job;
      expect(index.map((s) => s.sha256), hashes);
      for (final (i, value) in index.indexed) {
        expect(value.count, 1);
        expect(value.digestAt(0), hashes[i]);
        expect(() => value.digestAt(1), throwsRangeError);
      }
      await expectLater(
          core.smallSegments([...files, files.last]), throwsFormatException);
      for (final size in [0, CoreSegments.segmentSize + 1]) {
        await expectLater(
            core.smallSegments([(file: files.last.file, size: size)]),
            throwsFormatException);
      }
    });
  }

  test('小件预检中取消，后件不会被标记为已核验，也不连接对端', () async {
    final home = await Directory.systemTemp.createTemp('rd-stop-index-');
    addTearDown(() => home.delete(recursive: true));
    final files = [
      for (var i = 0; i < 4; i++)
        await File.fromUri(home.uri.resolve('$i.bin'))
            .writeAsBytes(_bytes(8192, i))
    ];
    final checks = [
      for (var i = 0; i < 4; i++) DirectSourceCheck(name: '$i.bin', size: 8192)
    ];
    final tx = DirectTransfer(), rx = DirectTransfer();
    addTearDown(rx.cancel);
    addTearDown(tx.cancel);
    final code = await rx.listenBatch(InternetAddress.loopbackIPv4,
        accept: (_) async => fail('提前发出清单'));
    tx.sourceChecks = checks;
    final events = <int>[];
    tx.onPrepared = (i, total) {
      events.add(i);
      if (i == 1) tx.cancel();
    };
    await expectLater(
        tx.sendBatch(code, files),
        throwsA(
            isA<BatchTransferFailure>().having((e) => e.completed, '回执', 0)));
    expect(events, [0, 1]);
    expect(checks.map((c) => c.verified), [true, false, false, false]);
  });

  test('多组小件夹杂多段正文，逐件确认并核对真实落盘字节', () async {
    const block = CoreSegments.segmentSize;
    const sizes = [
      1,
      4095,
      4096,
      65535,
      65536,
      65537,
      block - 1,
      block,
      block,
      block,
      block + 1,
      32768,
      32768
    ];
    final home = await Directory.systemTemp.createTemp('rd-mixed-');
    addTearDown(() => home.delete(recursive: true));
    final inbox = await home.createTemp('in-');
    final files = <File>[];
    final hashes = <String>[];
    for (final (i, n) in sizes.indexed) {
      final bytes = _bytes(n, i + 1);
      hashes.add(sha256.convert(bytes).toString());
      files.add(
          await File.fromUri(home.uri.resolve('$i.bin')).writeAsBytes(bytes));
    }
    final tx = DirectTransfer(), rx = DirectTransfer();
    addTearDown(tx.cancel);
    addTearDown(rx.cancel);
    final prepared = <int>[], saved = <int>[], receipts = <int>[];
    tx.onPrepared = (i, total) => prepared.add(i);
    final code = await rx.listenBatch(InternetAddress.loopbackIPv4,
        accept: (offers) async {
      expect(offers.map((o) => o.sha256), hashes);
      expect(prepared, List.generate(files.length + 1, (i) => i));
      return inbox;
    }, onSaved: saved.add);
    await tx.sendBatch(code, files, onSaved: receipts.add);
    final results = await rx.receivedBatch;
    expect(receipts, List.generate(files.length, (i) => i));
    expect(saved, receipts);
    expect(results, hasLength(files.length));
    for (final (i, file) in results.indexed) {
      expect(file.uri.pathSegments.last, '$i.bin');
      expect((await sha256.bind(file.openRead()).single).toString(), hashes[i]);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
