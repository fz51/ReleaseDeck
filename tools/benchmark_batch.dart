// Linux / Windows desktop AOT benchmark. Compile beside ReleaseDeckCore.
// Synthetic files only; no application config, network or deployment target.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:releasedeck/core_engine.dart';

const _count = 32, _size = 256 * 1024;

Future<void> _trial(int round, bool batch, List<({File file, int size})> items,
    List<String> expected) async {
  final clock = Stopwatch()..start();
  var last = 0, gap = 0;
  void tick() {
    final now = clock.elapsedMicroseconds;
    if (now - last > gap) gap = now - last;
    last = now;
  }

  final timer = Timer.periodic(const Duration(milliseconds: 4), (_) => tick());
  try {
    final List<String> result;
    if (batch) {
      result = await ReleaseCore.instance.digests(items);
    } else {
      result = [];
      for (final item in items) {
        result.add(await ReleaseCore.instance.digest(item.file, item.size));
      }
    }
    tick();
    clock.stop();
    if (result.length != expected.length) throw StateError('Invalid count');
    for (var i = 0; i < expected.length; i++) {
      if (result[i] != expected[i]) throw StateError('Digest mismatch');
    }
    stdout.writeln(jsonEncode({
      'benchmark': 'batch-v1',
      'round': round,
      'warmup': round == 0,
      'method': batch ? 'batch' : 'single',
      'items': _count,
      'bytesPerItem': _size,
      'bytes': _count * _size,
      'us': clock.elapsedMicroseconds,
      'longestTimerGapUs': gap,
      'digestChecks': result.length,
      'verified': true,
    }));
  } finally {
    timer.cancel();
  }
}

Future<void> main() async {
  Directory? directory;
  try {
    if (!Platform.isLinux && !Platform.isWindows) {
      throw UnsupportedError('Desktop process adapter required');
    }
    directory = await Directory.systemTemp.createTemp('rd-batch-benchmark-');
    final items = <({File file, int size})>[];
    final expected = <String>[];
    for (var i = 0; i < _count; i++) {
      final bytes = Uint8List.fromList(List.generate(
          _size, (offset) => (offset * 31 + (offset >> 8) + i * 17) & 255));
      final file = File.fromUri(directory.uri.resolve('item-$i.bin'));
      await file.writeAsBytes(bytes, flush: true);
      // Independent Dart stream SHA-256 over every actual fixture, outside timing.
      final digest = (await sha256.bind(file.openRead()).first).toString();
      if (digest != sha256.convert(bytes).toString()) {
        throw StateError('Fixture mismatch');
      }
      items.add((file: file, size: _size));
      expected.add(digest);
    }
    // Each method warms once. Alternate order across six measured rounds.
    for (var round = 0; round <= 6; round++) {
      for (var method = 0; method < 2; method++) {
        await _trial(round, (method + round).isOdd, items, expected);
      }
    }
  } catch (_) {
    stderr.writeln(jsonEncode({'error': 'benchmark_failed'}));
    exitCode = 1;
  } finally {
    try {
      await directory?.delete(recursive: true);
    } catch (_) {
      stderr.writeln(jsonEncode({'error': 'benchmark_cleanup_failed'}));
      exitCode = 1;
    }
  }
}
