import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:pinenacl/x25519.dart' show SecretBox, ByteListExtension;
import 'package:releasedeck/core_host.dart';
import 'package:releasedeck/direct_codec.dart';

Uint8List _bytes(int n, int seed) =>
    Uint8List.fromList(List.generate(n, (i) => (seed + i * 7) & 255));
Uint8List _nonce(int index) => (ByteData(24)
      ..setUint8(0, 2)
      ..setUint64(16, index))
    .buffer
    .asUint8List();

void main() {
  final failure = throwsA(
      isA<StateError>().having((e) => e.message, '固定错误', '直传数据处理失败，请重新配对。'));
  test('同一帧经 Go 进程与内嵌库互通，旧端 SecretBox 可逐字节复验', () async {
    final key = _bytes(32, 54);
    final box = SecretBox(key);
    final a = DirectCodec(key), b = DirectCodec.ffiTest(key);
    addTearDown(a.close);
    addTearDown(b.close);
    final src = _bytes(65536 + 17, 29);
    for (final n in [1, 4095, 4096, 4097, 65535, 65536]) {
      final bytes = Uint8List.sublistView(src, 9, 9 + n);
      final nonce = _nonce(n);
      final sealed = await a.seal(bytes, nonce);
      expect(
          listEquals(
              sealed, box.encrypt(bytes, nonce: nonce).cipherText.asTypedList),
          isTrue);
      expect(listEquals(await b.open(sealed, nonce), bytes), isTrue);
      final reverse = _nonce(n + 100000);
      final other = await b.seal(bytes, reverse);
      expect(
          listEquals(
              other, box.encrypt(bytes, nonce: reverse).cipherText.asTypedList),
          isTrue);
      expect(listEquals(await a.open(other, reverse), bytes), isTrue);
    }
  });
  test('内嵌库严格拒绝不同会话的帧、认证失败与截断，失败后不降级', () async {
    final key = _bytes(32, 23);
    final ref = SecretBox(key);
    final nonce = _nonce(6);
    final raw =
        ref.encrypt(_bytes(65536, 7), nonce: nonce).cipherText.asTypedList;
    for (final mode in ['foreign', 'tag', 'body', 'nonce', 'truncate']) {
      final codec =
          DirectCodec.ffiTest(mode == 'foreign' ? _bytes(32, 42) : key);
      addTearDown(codec.close);
      final damaged = Uint8List.fromList(raw);
      if (mode == 'tag') damaged[0] ^= 1;
      if (mode == 'body') damaged[damaged.length - 1] ^= 1;
      await expectLater(
          codec.open(
              mode == 'truncate'
                  ? Uint8List.sublistView(damaged, 0, damaged.length - 1)
                  : damaged,
              mode == 'nonce' ? _nonce(7) : nonce),
          failure);
      await expectLater(codec.open(raw, nonce), failure);
    }
  });
  test('内嵌库校验 2 MiB 视图快照，启动与处理期间关闭都不交付结果', () async {
    final bytes = Uint8List.sublistView(_bytes(2097200, 47), 9, 2097161);
    final expected = sha256.convert(bytes).toString();
    final codec = DirectCodec.ffiTest(_bytes(32, 2));
    addTearDown(codec.close);
    final pending = codec.matches(bytes, expected);
    bytes[2] ^= 3;
    expect(await pending, isTrue);
    expect(await codec.matches(bytes, expected), isFalse);
    for (final session in [codec, DirectCodec.ffiTest(_bytes(32, 4))]) {
      final result = session.matches(bytes, expected);
      session.close();
      session.close();
      await expectLater(result.timeout(const Duration(seconds: 5)), failure);
    }
    final fresh = DirectCodec.ffiTest(_bytes(32, 22));
    addTearDown(fresh.close);
    expect(
        await fresh.matches(bytes, sha256.convert(bytes).toString()), isTrue);
  });
  test('随包进程拒绝不合法的协议、超长请求和认证失败，无输出无诊断', () async {
    for (final data in <List<int>>[
      [0, 0, 0],
      [0, 0, 0, 0],
      [0xff, 0xff, 0xff, 0xff],
      [0, 0, 0, 4, 0, 0, 0, 0],
      [0, 0, 0, 78, ...'RDC1'.codeUnits, 2, ...Uint8List(73)],
    ]) {
      final p = await CoreHost.start(direct: true);
      final out = p.stdout.expand((x) => x).toList();
      final err = p.stderr.expand((x) => x).toList();
      p.stdin.add(data);
      await p.stdin.close();
      expect(await p.exitCode.timeout(const Duration(seconds: 5)), isNot(0));
      expect(await out, equals('RDC1'.codeUnits));
      expect(await err, isEmpty);
    }
  });
  test('两套后端按真实帧独立续算 SHA-256，整件结果与 Dart 和旧版密文均相符', () async {
    final key = _bytes(32, 42);
    final a = DirectCodec(key), b = DirectCodec.ffiTest(key);
    addTearDown(a.close);
    addTearDown(b.close);
    var index = 2000;
    for (final n in [4096, 65535, 65536, 65537, 131071, 131072, 131073]) {
      final raw = _bytes(n, 23);
      final expected = sha256.convert(raw).toString();
      final send = DirectFileDigest(n), rx = DirectFileDigest(n);
      for (int i = 0; i < n; i += 65536) {
        final last = i + 65536 > n ? n : i + 65536;
        final block = Uint8List.sublistView(raw, i, last);
        expect(() => send.result, throwsStateError);
        final nonce = _nonce(index++);
        final encrypted = await a.seal(block, nonce, file: send);
        expect(
            listEquals(
                encrypted,
                SecretBox(key)
                    .encrypt(block, nonce: nonce)
                    .cipherText
                    .asTypedList),
            isTrue);
        expect(listEquals(await b.open(encrypted, nonce, file: rx), block),
            isTrue);
      }
      expect(send.result, expected);
      expect(rx.result, expected);
    }
  });
  test('整件摘要拒绝短中间帧、重复尾帧和未认证的最后一字节', () async {
    final key = _bytes(32, 31);
    final a = DirectCodec(key),
        b = DirectCodec.ffiTest(key),
        c = DirectCodec(key);
    addTearDown(a.close);
    addTearDown(b.close);
    addTearDown(c.close);
    final send = DirectFileDigest(65537), rx = DirectFileDigest(65537);
    await expectLater(
        c.seal(_bytes(65535, 2), _nonce(1), file: DirectFileDigest(65537)),
        failure);
    final first = await a.seal(_bytes(65536, 2), _nonce(2), file: send);
    await b.open(first, _nonce(2), file: rx);
    final last = await a.seal(_bytes(1, 2), _nonce(3), file: send);
    last[16] ^= 1;
    await expectLater(b.open(last, _nonce(3), file: rx), failure);
    expect(() => rx.result, throwsStateError);
    await expectLater(a.seal(_bytes(1, 2), _nonce(4), file: send), failure);
  });

  test('桌面核心缺失，拒绝向旧通道交付明文，也不退回旧计算路径', () async {
    final owner = Zone.current;
    final worker = DirectCodec(_bytes(32, 12));
    addTearDown(worker.close);
    var blocked = false;
    await IOOverrides.runZoned(() {
      return expectLater(worker.seal(_bytes(4096, 1), _nonce(3)), failure);
    }, fseGetType: (path, follow) async {
      if (path.endsWith(
          Platform.isWindows ? 'ReleaseDeckCore.exe' : 'ReleaseDeckCore')) {
        blocked = true;
        return FileSystemEntityType.notFound;
      }
      return owner.run(() => FileSystemEntity.type(path, followLinks: follow));
    });
    expect(blocked, isTrue);
    await expectLater(worker.seal(_bytes(5, 1), _nonce(4)), failure);
  });
}
