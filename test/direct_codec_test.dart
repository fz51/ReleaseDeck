import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:pinenacl/x25519.dart'
    show ByteList, ByteListExtension, SecretBox;
import 'package:releasedeck/direct_codec.dart';

Uint8List _data(int length, [int seed = 0]) {
  final data = Uint8List(length);
  for (var i = 0; i < length; i++) {
    data[i] = i * 17 + seed;
  }
  return data;
}

Uint8List _nonce(int index, {bool sender = true}) => (ByteData(24)
      ..setUint8(0, sender ? 1 : 2)
      ..setUint64(16, index))
    .buffer
    .asUint8List();

void main() {
  const frame = 64 * 1024;
  const segment = 2 * 1024 * 1024;
  final failure = throwsA(isA<StateError>()
      .having((error) => error.message, '固定错误', '直传数据处理失败，请重新配对。'));

  DirectCodec session([int id = 1]) {
    final codec = DirectCodec(_data(32, id));
    addTearDown(codec.close);
    return codec;
  }

  test('复用同一会话，密文逐字节兼容现有 SecretBox，双向不改变帧格式', () async {
    final codec = session();
    final reference = SecretBox(_data(32, 1));
    final backing = _data(segment, 9);
    for (final n in [1, 15, 16, 31, 32, 63, 64, 65, frame - 1, frame]) {
      final plain = Uint8List.sublistView(backing, 11, 11 + n);
      final outgoing = _nonce(n);
      final cipher = await codec.seal(plain, outgoing);
      final expected = reference.encrypt(plain, nonce: outgoing).cipherText;
      expect(cipher.length, n + 16);
      expect(listEquals(cipher, expected.asTypedList), isTrue);
      expect(
          listEquals(
              reference.decrypt(ByteList(cipher), nonce: outgoing), plain),
          isTrue);

      final incoming = _nonce(n, sender: false);
      final alternate = reference.encrypt(plain, nonce: incoming).cipherText;
      final packet = Uint8List(frame + 80)..setAll(13, alternate);
      final opened = await codec.open(
          Uint8List.sublistView(packet, 13, 13 + n + 16), incoming);
      expect(listEquals(opened, plain), isTrue);
    }
  });

  test('非零密钥交替处理满帧和短帧，不带上一次的前缀或尾部', () async {
    final key = Uint8List.fromList(List.generate(32, (i) => i + 1));
    final box = SecretBox(key);
    final codec = DirectCodec(key);
    addTearDown(codec.close);
    for (final (i, n) in [frame, 1, frame - 7, 9, 513, 31, frame].indexed) {
      final plain = _data(n, i * 43);
      final nonce = _nonce(0x102030405060 + i);
      final expected = box.encrypt(plain, nonce: nonce).cipherText.asTypedList;
      final cipher = await codec.seal(plain, nonce);
      expect(cipher.length, n + SecretBox.macBytes);
      expect(listEquals(cipher, expected), isTrue);
      final incoming = _nonce(0x102030405060 + i, sender: false);
      final encrypted = box.encrypt(plain, nonce: incoming).cipherText;
      final opened = await codec.open(encrypted.asTypedList, incoming);
      expect(opened.buffer.lengthInBytes, n);
      expect(
          listEquals(opened, box.decrypt(encrypted, nonce: incoming)), isTrue);
    }
  });

  test('只取视图中的密钥、明文和 nonce，调用后立即复用外部缓冲不影响结果', () async {
    final backing = _data(segment, 2);
    final key = Uint8List.sublistView(backing, 2, 34);
    final nonce = Uint8List.sublistView(backing, 77, 101);
    final plain = Uint8List.sublistView(backing, 256, 256 + frame);
    final reference = SecretBox(Uint8List.fromList(key));
    final expected = reference.encrypt(plain, nonce: nonce).cipherText;
    final codec = DirectCodec(key);
    addTearDown(codec.close);
    key.fillRange(0, key.length, 0);
    final work = codec.seal(plain, nonce);
    backing.fillRange(0, backing.length, 0);
    final cipher = await work;
    expect(listEquals(cipher, expected.asTypedList), isTrue);
    expect(cipher.buffer.lengthInBytes, frame + 16);
  });

  test('分段 SHA-256 只匹配指定范围，支持 1 字节、尾段和 2 MiB 整段', () async {
    final codec = session();
    final backing = _data(segment + 45, 19);
    for (final n in [1, frame + 1, segment]) {
      final data = Uint8List.sublistView(backing, 31, 31 + n);
      final digest = sha256.convert(data).toString();
      final pending = codec.matches(data, digest);
      data[n - 1] ^= 0xff;
      expect(await pending, isTrue);
      expect(await codec.matches(data, digest), isFalse);
      expect(
          await codec.matches(data, sha256.convert(data).toString()), isTrue);
    }
  });

  for (final change in ['MAC', '正文', 'nonce']) {
    test('$change 被改动时拒绝整帧并关闭，错误不包含底层信息', () async {
      final codec = session();
      final nonce = _nonce(5);
      final cipher = await codec.seal(_data(199), nonce);
      if (change == 'nonce') {
        nonce[0] ^= 1;
      } else {
        cipher[change == 'MAC' ? 0 : cipher.length - 1] ^= 1;
      }
      await expectLater(codec.open(cipher, nonce), failure);
      await expectLater(codec.seal(_data(1), _nonce(6)), failure);
    });
  }

  test('帧、密钥、nonce、段长度和摘要边界均严格校验', () async {
    for (final n in [0, 31, 33]) {
      expect(() => DirectCodec(_data(n)), failure);
    }
    for (final n in [0, frame + 1]) {
      final codec = session();
      await expectLater(codec.seal(_data(n), _nonce(1)), failure);
      await expectLater(codec.seal(_data(1), _nonce(2)), failure);
    }
    for (final n in [0, 15, 16, frame + 17]) {
      await expectLater(session().open(_data(n), _nonce(1)), failure);
    }
    for (final n in [0, 23, 25]) {
      await expectLater(session().seal(_data(1), _data(n)), failure);
      await expectLater(session().open(_data(17), _data(n)), failure);
    }
    for (final n in [0, segment + 1]) {
      await expectLater(session().matches(_data(n), 'a' * 64), failure);
    }
    for (final digest in [
      '',
      '0' * 63,
      '0' * 65,
      'A' * 64,
      'x' * 64,
      '${'a' * 64}\n'
    ]) {
      await expectLater(session().matches(_data(1), digest), failure);
    }
  });

  test('关闭可重复执行，启动前、启动中和复用时的在途请求都能退出', () async {
    final idle = session()
      ..close()
      ..close();
    await expectLater(idle.seal(_data(1), _nonce(1)), failure);
    for (final warm in [false, true]) {
      final codec = session();
      if (warm) await codec.seal(_data(1), _nonce(1));
      final pending = codec.matches(_data(segment), '0' * 64);
      codec.close();
      codec.close();
      await expectLater(pending.timeout(const Duration(seconds: 5)), failure);
      await expectLater(codec.open(_data(17), _nonce(2)), failure);
    }
  });

  test('同会话拒绝重叠请求，多会话独立处理，相同 nonce 不混用其他密钥', () async {
    final a = session(2), b = session(3);
    final clear = _data(frame);
    final nonce = _nonce(7);
    final first = a.seal(clear, nonce);
    final second = b.seal(clear, nonce);
    await expectLater(a.seal(clear, _nonce(8)), failure);
    final left = await first, right = await second;
    expect(listEquals(left, right), isFalse);
    await expectLater(a.open(right, nonce), failure);
    expect(listEquals(await b.open(right, nonce), clear), isTrue);
    a.close();
    expect(await b.matches(clear, sha256.convert(clear).toString()), isTrue);
  });
}
