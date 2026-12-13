// AOT desktop comparison of ordered SFTP-sized windows. No SSH, network,
// disk reads or UI rendering inside the timer. Includes Go process startup.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:releasedeck/direct_codec.dart';

final class _Output implements Sink<Digest> {
  late Digest digest;
  @override
  void add(Digest data) => digest = data;
  @override
  void close() {}
}

Future<void> main() async {
  if (!Platform.isLinux && !Platform.isWindows) {
    throw UnsupportedError('desktop');
  }
  const size = 16 * 1024 * 1024 + 17;
  const win = CoreStreamDigest.window, chunk = 16 * 1024;
  final data = Uint8List(size);
  for (var i = 0; i < size; i++) {
    data[i] = (31 * i + (i >> 8) + (i >> 16) * 17) & 255;
  }
  final expected = sha256.convert(data).toString();
  final windows = <List<Uint8List>>[
    for (var i = 0; i < size; i += win)
      [
        for (var j = i; j < i + win && j < size; j += chunk)
          Uint8List.sublistView(data, j, j + chunk < size ? j + chunk : size)
      ]
  ];
  for (var i = 0; i < 7; i++) {
    for (final go in i.isEven ? [true, false] : [false, true]) {
      final timer = Stopwatch()..start();
      final String digest;
      if (go) {
        final core = CoreStreamDigest(size);
        try {
          for (final window in windows) {
            await core.add(window);
          }
          digest = core.result;
        } finally {
          core.close();
        }
      } else {
        final sink = _Output();
        final stream = sha256.startChunkedConversion(sink);
        for (final window in windows) {
          for (final bytes in window) {
            stream.add(bytes);
          }
        }
        stream.close();
        digest = sink.digest.toString();
      }
      timer.stop();
      if (digest != expected) throw StateError('Checksum mismatch');
      stdout.writeln(jsonEncode({
        'round': i,
        'warmup': i == 0,
        'engine': go ? 'go' : 'dart',
        'size': size,
        'windows': windows.length,
        'sha256': digest,
        'us': timer.elapsedMicroseconds
      }));
    }
  }
}
