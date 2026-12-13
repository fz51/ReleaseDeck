import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:pinenacl/x25519.dart'
    show ByteList, ByteListExtension, SecretBox;
import 'package:releasedeck/direct_codec.dart';

const _frame = 65536;
const _deadline = Duration(seconds: 5);
final _failure = throwsA(isA<StateError>()
    .having((error) => error.message, '固定错误', '直传数据处理失败，请重新配对。'));

// 固定合成输入仅用于兼容性回归；每条测试通道、每一帧使用独立 nonce。
Uint8List _data(int size, int seed) => Uint8List.fromList(
    List.generate(size, (i) => (seed + i * 17 + (i >> 8) * 29) & 255));
Uint8List _nonce(int lane, int index) => (ByteData(24)
      ..setUint8(0, 0x71)
      ..setUint64(8, lane)
      ..setUint64(16, index))
    .buffer
    .asUint8List();

DirectCodec _codec(bool ffi, Uint8List key) {
  final codec = ffi ? DirectCodec.ffiTest(key) : DirectCodec(key);
  addTearDown(codec.close);
  return codec;
}

Future<void> _fileRoundTrip({
  required DirectCodec sender,
  required DirectCodec receiver,
  required Uint8List key,
  required Uint8List bytes,
  required int lane,
}) async {
  final tx = DirectFileDigest(bytes.length);
  final rx = DirectFileDigest(bytes.length);
  final legacy = SecretBox(key);
  final expected = sha256.convert(bytes).toString();
  final retained = <(Uint8List, Uint8List)>[];
  for (var offset = 0; offset < bytes.length; offset += _frame) {
    final end = offset + _frame < bytes.length ? offset + _frame : bytes.length;
    final chunk = Uint8List.sublistView(bytes, offset, end);
    final nonce = _nonce(lane, offset ~/ _frame);
    expect(() => tx.result, throwsStateError);
    expect(() => rx.result, throwsStateError);
    // file 参数分别驱动 op4 与 op5，密文仍必须是旧版 NaCl 帧。
    final cipher = await sender.seal(chunk, nonce, file: tx);
    final oldCipher = legacy.encrypt(chunk, nonce: nonce).cipherText;
    expect(cipher, orderedEquals(oldCipher.asTypedList));
    expect(
        legacy.decrypt(ByteList(cipher), nonce: nonce), orderedEquals(chunk));
    final opened = await receiver.open(cipher, nonce, file: rx);
    expect(opened, orderedEquals(chunk));
    retained.add((opened, Uint8List.fromList(chunk)));
  }
  expect(tx.result, expected);
  expect(rx.result, expected);
  // 下一帧的处理和其他通道的关闭不能抹掉已经交付的明文视图。
  for (final (opened, original) in retained) {
    expect(opened, orderedEquals(original));
  }
}

void main() {
  test('op4/5 桌面与 FFI 同时独立续算，多文件复用仍与 SHA256 和旧 NaCl 互通', () async {
    final keyA = _data(32, 13), keyB = _data(32, 79);
    final txA = _codec(false, keyA), rxA = _codec(true, keyA);
    final txB = _codec(true, keyB), rxB = _codec(false, keyB);
    for (var round = 0; round < 2; round++) {
      await Future.wait<void>([
        _fileRoundTrip(
            sender: txA,
            receiver: rxA,
            key: keyA,
            bytes: _data(_frame * 2 + 17 + round, 31 + round),
            lane: 100 + round),
        _fileRoundTrip(
            sender: txB,
            receiver: rxB,
            key: keyB,
            bytes: _data(_frame + 3 + round, 91 + round),
            lane: 200 + round),
      ]);
    }
    txA.close();
    rxA.close();
    await _fileRoundTrip(
        sender: txB, receiver: rxB, key: keyB, bytes: _data(19, 73), lane: 299);
  });

  for (final ffi in [false, true]) {
    final backend = ffi ? 'FFI' : '桌面';
    test('$backend · 复用长请求缓冲后短帧不带旧尾部，独立响应仍可用', () async {
      final key = _data(32, 87);
      final codec = _codec(ffi, key);
      final source = _data(_frame * 2 + 79, 34);
      final large = Uint8List.sublistView(source, 9, source.length - 5);
      final original = sha256.convert(large).toString();
      final checked = codec.matches(large, original);
      large[0] ^= 1;
      expect(await checked, isTrue);
      expect(await codec.matches(large, original), isFalse);
      final tiny = _data(7, 103);
      final nonce = _nonce(991, 0);
      final file = DirectFileDigest(tiny.length);
      final cipher = await codec.seal(tiny, nonce, file: file);
      expect(file.result, sha256.convert(tiny).toString());
      final decoded =
          await codec.open(cipher, nonce, file: DirectFileDigest(tiny.length));
      large[0] ^= 1;
      expect(await codec.matches(large, original), isTrue);
      expect(await codec.matches(tiny, file.result), isTrue);
      codec.close();
      expect(decoded, orderedEquals(tiny));
      expect(cipher,
          orderedEquals(SecretBox(key).encrypt(tiny, nonce: nonce).cipherText));
    });

    for (final encrypt in [true, false]) {
      test('$backend op${encrypt ? 4 : 5} 续算在途关闭，只终止自身且不交付摘要', () async {
        final key = _data(32, ffi ? 11 : 22);
        final victim = _codec(ffi, key);
        final source = _data(_frame * 2 + 1, 39);
        final hash = DirectFileDigest(source.length);
        final legacy = SecretBox(key);
        Future<Uint8List> call(int index) {
          final chunk = Uint8List.sublistView(
              source, index * _frame, (index + 1) * _frame);
          final nonce = _nonce(ffi ? 301 : 302, index);
          return encrypt
              ? victim.seal(chunk, nonce, file: hash)
              : victim.open(
                  legacy.encrypt(chunk, nonce: nonce).cipherText.asTypedList,
                  nonce,
                  file: hash);
        }

        await call(0); // 已启动的真实子进程 / isolate，且存在未完成的 SHA 状态。
        expect(() => hash.result, throwsStateError);
        final pending = call(1);
        final stopped = expectLater(pending.timeout(_deadline), _failure);
        final otherKey = _data(32, ffi ? 57 : 68);
        final survivor = _codec(!ffi, otherKey);
        final peer = _codec(ffi, otherKey);
        final continued = _fileRoundTrip(
            sender: survivor,
            receiver: peer,
            key: otherKey,
            bytes: _data(_frame + 7, 83),
            lane: 400);
        victim.close();
        victim.close();
        await Future.wait<void>([stopped, continued]);
        expect(() => hash.result, throwsStateError);
        await expectLater(
            victim.seal(_data(1, 9), _nonce(450, 0), file: DirectFileDigest(1)),
            _failure);
        // 关闭不能误杀另一个进程，也不能结束其他内嵌会话。
        await _fileRoundTrip(
            sender: survivor,
            receiver: peer,
            key: otherKey,
            bytes: _data(1, 19),
            lane: 401);
      });
    }

    test('$backend op5 尾帧错误认证无明文和摘要，另一混合通道仍可完成', () async {
      final key = _data(32, 47);
      final goodKey = _data(32, 109);
      final survivor = _codec(!ffi, goodKey), peer = _codec(ffi, goodKey);
      for (final (index, mode) in ['tag', 'nonce', 'key'].indexed) {
        final bad = _codec(ffi, key);
        final bytes = _data(_frame + 3, 53 + index);
        final rx = DirectFileDigest(bytes.length);
        final legacy = SecretBox(key);
        final firstNonce = _nonce(500 + index, 0);
        final first = Uint8List.sublistView(bytes, 0, _frame);
        expect(
            await bad.open(
                legacy.encrypt(first, nonce: firstNonce).cipherText.asTypedList,
                firstNonce,
                file: rx),
            orderedEquals(first));
        expect(() => rx.result, throwsStateError);
        final tail = Uint8List.sublistView(bytes, _frame);
        final nonce = _nonce(500 + index, 1);
        final signer = mode == 'key' ? SecretBox(_data(32, 149)) : legacy;
        final cipher = Uint8List.fromList(
            signer.encrypt(tail, nonce: nonce).cipherText.asTypedList);
        if (mode == 'tag') cipher[0] ^= 1;
        final untouched = Uint8List.fromList(cipher);
        final pending = bad.open(
            cipher, mode == 'nonce' ? _nonce(500 + index, 2) : nonce,
            file: rx);
        await Future.wait<void>([
          expectLater(pending.timeout(_deadline), _failure),
          _fileRoundTrip(
              sender: survivor,
              receiver: peer,
              key: goodKey,
              bytes: _data(_frame + 5, 127 + index),
              lane: 600 + index),
        ]);
        expect(cipher, orderedEquals(untouched));
        expect(() => rx.result, throwsStateError);
        final authentic = legacy.encrypt(tail, nonce: nonce).cipherText;
        await expectLater(
            bad.open(authentic.asTypedList, nonce, file: rx), _failure);
        expect(() => rx.result, throwsStateError);
      }
    });

    test('$backend op4 重叠调用被拒绝，不推进另一文件摘要或破坏首个请求', () async {
      final key = _data(32, 181);
      final codec = _codec(ffi, key);
      final first = _data(_frame, 197);
      final firstHash = DirectFileDigest(first.length);
      final next = _data(3, 211);
      final nextHash = DirectFileDigest(next.length);
      final nonce = _nonce(700, 0);
      final pending = codec.seal(first, nonce, file: firstHash);
      final refused = expectLater(
          codec.seal(next, _nonce(700, 1), file: nextHash), _failure);
      final cipher = await pending;
      await refused;
      expect(firstHash.result, sha256.convert(first).toString());
      expect(() => nextHash.result, throwsStateError);
      expect(
          cipher,
          orderedEquals(
              SecretBox(key).encrypt(first, nonce: nonce).cipherText));
      final recovered = await codec.seal(next, _nonce(700, 2), file: nextHash);
      expect(nextHash.result, sha256.convert(next).toString());
      expect(
          recovered,
          orderedEquals(
              SecretBox(key).encrypt(next, nonce: _nonce(700, 2)).cipherText));
    });
  }
}
