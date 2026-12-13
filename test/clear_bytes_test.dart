import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/clear_bytes.dart';

void main() {
  for (final native in [false, true]) {
    test('${native ? '原生内存' : 'Dart'} · 覆写仅限指定视图，保留两端标记且不跨页', () {
      using((arena) {
        const largest = 2 * 1024 * 1024 + 181;
        final storage = native
            ? arena<Uint8>(largest + 17).asTypedList(largest + 17)
            : Uint8List(largest + 17);
        for (final size in [
          0,
          1,
          255,
          256,
          257,
          65535,
          65536,
          65537,
          131072,
          largest
        ]) {
          final end = 13 + size;
          storage.fillRange(0, end + 4, 0xa5);
          final bytes = Uint8List.sublistView(storage, 13, end);
          clearBytes(bytes);
          expect(bytes.every((v) => v == 0), isTrue, reason: 'length $size');
          expect(storage.take(13).every((v) => v == 0xa5), isTrue);
          expect(
              storage.getRange(end, end + 4).every((v) => v == 0xa5), isTrue);
          // 旧视图随后被调用方复用，不得污染下一次清理。
          if (bytes.isNotEmpty) bytes[0] = 5;
        }
      });
    });
  }
}
