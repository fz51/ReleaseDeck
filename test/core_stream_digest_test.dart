import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_codec.dart';

const _window = CoreStreamDigest.window;
const _limit = 2 * 1024 * 1024 * 1024;

// 不同窗口内容不同，每片都是带非零起始偏移的视图。
Uint8List _data(int size, [int seed = 37]) {
  final raw = Uint8List(size + 19);
  for (var i = 0; i < raw.length; i++) {
    raw[i] = (seed + i * 17 + (i >> 9)) % 251;
  }
  return Uint8List.sublistView(raw, 7, size + 7);
}

List<Uint8List> _blocks(Uint8List data) => [
      for (var start = 0; start < data.length; start += 16384)
        Uint8List.sublistView(data, start, min(start + 16384, data.length))
    ];

void main() {
  for (final ffi in [false, true]) {
    final label = ffi ? 'FFI' : '进程';
    CoreStreamDigest create(int size) {
      final hash =
          ffi ? CoreStreamDigest.ffiTest(size) : CoreStreamDigest(size);
      addTearDown(hash.close);
      return hash;
    }

    CoreDigestSequence series() =>
        ffi ? CoreDigestSequence.ffiTest() : CoreDigestSequence();

    test('$label · 顺序复用一个本地工作进程，每件从零计数，关闭后不能复用', () async {
      final batch = series();
      addTearDown(batch.close);
      CoreStreamDigest? last;
      for (final (i, n) in [
        0,
        1,
        _window - 1,
        _window,
        _window + 1,
        56,
        _window * 3,
        _window + 1
      ].indexed) {
        final data = _data(n, i * 19);
        final hash = batch.start(n);
        if (last != null) expect(() => last!.result, throwsStateError);
        var offset = 0;
        do {
          final end = min(offset + _window, n);
          await hash.add(_blocks(Uint8List.sublistView(data, offset, end)));
          offset = end;
        } while (offset < n);
        expect(hash.result, sha256.convert(data).toString());
        last = hash;
      }
      batch.close();
      expect(() => last!.result, throwsStateError);
      expect(() => batch.start(1), throwsStateError);
    });

    test('$label · 上件未结束或给错窗口时整批失效，不能带着旧状态重试', () async {
      final first = series(), second = series();
      addTearDown(first.close);
      addTearDown(second.close);
      final a = first.start(_window + 1);
      await a.add([_data(_window)]);
      expect(() => first.start(1), throwsStateError);
      await expectLater(a.add([_data(1)]), throwsStateError);
      await expectLater(second.start(3).add([_data(2)]), throwsStateError);
      expect(() => second.start(1), throwsStateError);
      expect(() => second.start(1), throwsStateError);
    });

    test('$label · 空文件、SHA-256 填充边界、整窗和跨窗尾块与独立摘要一致', () async {
      expect(_window, 128 * 1024);
      for (final size in [
        0,
        1,
        55,
        56,
        63,
        64,
        65,
        _window - 1,
        _window,
        _window + 1,
        2 * _window,
        3 * _window + 19,
      ]) {
        final hash = create(size);
        final data = _data(size);
        final expected = sha256.convert(data).toString();
        expect(() => hash.result, throwsStateError);
        var offset = 0;
        // 空文件也必须显式提交一次空列表。
        do {
          final end = min(offset + _window, size);
          final view = Uint8List.sublistView(data, offset, end);
          await hash.add(_blocks(view));
          offset = end;
          if (offset < size) expect(() => hash.result, throwsStateError);
        } while (offset < size);
        expect(hash.result, expected, reason: '长度 $size');
        expect(hash.result, expected);
        expect(sha256.convert(data).toString(), expected);
        hash.close();
        hash.close();
        expect(() => hash.result, throwsStateError);
        await expectLater(() => hash.add([]), throwsStateError);
      }
    });

    test('$label · 首次等待前冻结片序、长度和内容，支持不等长及重复视图', () async {
      final data = _data(_window);
      final repeated = Uint8List.sublistView(data, 8, 41);
      final blocks = [
        Uint8List.sublistView(data, 66),
        repeated,
        repeated,
      ];
      final tail = _data(71, 155);
      final expected = sha256.convert([...blocks.expand((b) => b), ...tail]);
      final hash = create(_window + tail.length);
      final first = hash.add(blocks);
      data.fillRange(0, data.length, 0);
      blocks.clear();
      expect(() => hash.result, throwsStateError);
      await first;
      expect(() => hash.result, throwsStateError);
      final last = hash.add([tail]);
      tail.fillRange(0, tail.length, 0xff);
      await last;
      expect(hash.result, expected.toString());
    });

    test('$label · 长度上限不按整件分配，越界、空片、超片数或窗口长度错误均失效', () async {
      expect(() => create(-1), throwsStateError);
      expect(() => create(_limit + 1), throwsStateError);
      final large = create(_limit);
      await large.add([_data(_window)]);
      expect(() => large.result, throwsStateError);
      large.close();
      for (final (size, blocks) in <(int, List<Uint8List>)>[
        (0, [Uint8List(0)]),
        (0, [Uint8List(1)]),
        (1, []),
        (1, [Uint8List(0), Uint8List(1)]),
        (1, [Uint8List(2)]),
        (9, List.filled(9, Uint8List(1))),
        (_window + 1, [Uint8List(_window - 1)]),
        (_window + 1, [Uint8List(_window + 1)]),
        (_window + 1, [Uint8List(_window), Uint8List(1)]),
      ]) {
        final hash = create(size);
        await expectLater(() => hash.add(blocks), throwsStateError);
        expect(() => hash.result, throwsStateError);
        // 失败的实例即使再收到合法首窗，也不能恢复。
        await expectLater(
            () => hash.add([if (size > 0) _data(min(size, _window))]),
            throwsStateError);
      }
    });

    test('$label · 损坏尾窗或完成后重复提交，不能提取摘要或补交', () async {
      for (final length in [6, 7, 8]) {
        final hash = create(_window + 7);
        await hash.add([_data(_window)]);
        if (length == 7) {
          await hash.add([_data(7)]);
          expect(hash.result, matches(RegExp(r'^[0-9a-f]{64}$')));
        }
        await expectLater(() => hash.add([_data(length)]), throwsStateError);
        expect(() => hash.result, throwsStateError);
        await expectLater(() => hash.add([_data(7)]), throwsStateError);
      }
      final empty = create(0);
      await empty.add([]);
      await expectLater(() => empty.add([]), throwsStateError);
      expect(() => empty.result, throwsStateError);
    });

    test('$label · 提前取消、启动或续算期间关闭均不交付结果，并发调用同时作废', () async {
      final early = create(1)..close();
      await expectLater(() => early.add([_data(1)]), throwsStateError);
      expect(() => early.result, throwsStateError);
      for (final warm in [false, true]) {
        for (final concurrent in [false, true]) {
          final hash = create(warm ? 2 * _window : _window);
          if (warm) await hash.add([_data(_window)]);
          final blocks = _blocks(_data(_window, 91));
          final pending = expectLater(
              hash.add(blocks).timeout(const Duration(seconds: 5)),
              throwsStateError);
          if (concurrent) {
            await expectLater(() => hash.add(blocks), throwsStateError);
          } else {
            hash.close();
            hash.close();
          }
          await pending;
          expect(() => hash.result, throwsStateError);
          await expectLater(() => hash.add(blocks), throwsStateError);
        }
      }
      final next = create(1);
      await next.add([_data(1)]);
      expect(next.result, sha256.convert(_data(1)).toString());
    });
  }

  test('进程与 FFI · 不同摘要实例可同时续算，同一尾块不串用状态', () async {
    final left = _data(_window, 11), right = _data(_window, 22);
    final tail = _data(29);
    final a = CoreStreamDigest(_window + tail.length);
    final b = CoreStreamDigest.ffiTest(_window + tail.length);
    addTearDown(a.close);
    addTearDown(b.close);
    await Future.wait([
      a.add([left]),
      b.add(_blocks(right))
    ]);
    await Future.wait([
      b.add([tail]),
      a.add([tail])
    ]);
    expect(a.result, sha256.convert([...left, ...tail]).toString());
    expect(b.result, sha256.convert([...right, ...tail]).toString());
    a.close();
    expect(b.result, sha256.convert([...right, ...tail]).toString());
  });

  test('进程 · 本机核心缺失时拒绝核对，不退回客户端计算或复用错误实例', () async {
    final owner = Zone.current;
    final hash = CoreStreamDigest(1);
    addTearDown(hash.close);
    var blocked = false;
    await IOOverrides.runZoned(() {
      return expectLater(() => hash.add([_data(1)]), throwsStateError);
    }, fseGetType: (path, follow) async {
      if (path.endsWith(
          Platform.isWindows ? 'ReleaseDeckCore.exe' : 'ReleaseDeckCore')) {
        blocked = true;
        return FileSystemEntityType.notFound;
      }
      return owner.run(() => FileSystemEntity.type(path, followLinks: follow));
    });
    expect(blocked, isTrue);
    expect(() => hash.result, throwsStateError);
    await expectLater(() => hash.add([_data(1)]), throwsStateError);
  });
}
