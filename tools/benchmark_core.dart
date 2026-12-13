// Linux / Windows desktop AOT microbenchmark. Build beside the matching
// ReleaseDeckCore executable. Does not modify any project or deployment target.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:releasedeck/core_engine.dart';

const _size = 128 * 1024 * 1024;
// SHA-256 independently computed over 128 MiB of repeated bytes 00..ff.
const _expected =
    'a626d17da2e502f5b4b8e3ebd23f0bf9daef6255688d8e0bb482b3ae3794a682';

Future<String> _baseline(String path) async =>
    (await sha256.bind(File(path).openRead()).first).toString();

Future<String> _isolated(String path) => Isolate.run(() => _baseline(path));

Future<void> _trial(int round, int method, File sample) async {
  final clock = Stopwatch()..start();
  int last = 0, gap = 0;
  void tick() {
    final now = clock.elapsedMicroseconds;
    if (now - last > gap) gap = now - last;
    last = now;
  }

  final timer = Timer.periodic(const Duration(milliseconds: 4), (_) => tick());
  try {
    final result = await switch (method) {
      0 => _baseline(sample.path),
      1 => _isolated(sample.path),
      _ => ReleaseCore.instance.digest(sample, _size)
    };
    tick();
    clock.stop();
    if (result != _expected) throw StateError('Digest mismatch');
    stdout.writeln(jsonEncode({
      'round': round,
      'method': ['dart', 'isolate', 'core'][method],
      'bytes': _size,
      'us': clock.elapsedMicroseconds,
      'longestTimerGapUs': gap,
      'verified': true,
    }));
  } finally {
    timer.cancel();
  }
}

Future<void> main() async {
  if (!Platform.isLinux && !Platform.isWindows) {
    throw UnsupportedError('Use a desktop host with the process adapter.');
  }
  final directory = await Directory.systemTemp.createTemp('rd-core-benchmark-');
  try {
    final sample = File.fromUri(directory.uri.resolve('test.bin'));
    final f = await sample.open(mode: FileMode.writeOnly);
    try {
      final block = Uint8List.fromList(List.generate(1 << 20, (i) => i & 255));
      for (int i = 0; i < 128; i++) {
        await f.writeFrom(block);
      }
      await f.flush();
    } finally {
      await f.close();
    }
    // Round 0 warms the file cache. Rotate the methods across six timed rounds.
    for (int round = 0; round <= 6; round++) {
      for (int i = 0; i < 3; i++) {
        await _trial(round, (i + round) % 3, sample);
      }
    }
  } finally {
    await directory.delete(recursive: true);
  }
}
