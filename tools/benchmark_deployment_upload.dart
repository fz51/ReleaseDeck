// Desktop AOT benchmark. Place the executable beside ReleaseDeckCore.
// Includes local file reads and Go process startup, with warm filesystem
// caches. No network, SSH setup, remote permissions or SFTP latency.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:releasedeck/deployment_upload.dart';

const _chunkSize = 512 * 1024;
const _period = Duration(milliseconds: 4);

int _byteAt(int i) =>
    (31 * i + (i >> 8) + (i >> 16) * 17 + (i >> 24) * 19) & 255;

Future<String> _fixture(File file, int size) async {
  final data = Uint8List(size);
  for (var i = 0; i < size; i++) {
    data[i] = _byteAt(i);
  }
  await file.writeAsBytes(data, flush: true);
  return sha256.convert(data).toString();
}

// Reproduce the original SshTransport._upload read/yield/hash loop. Both
// methods await the same in-memory acknowledgement for each ordered write.
Future<String> _baseline(File file, int size,
    Future<void> Function(Uint8List chunk, int offset) write) async {
  final before = await file.stat();
  if (before.type != FileSystemEntityType.file ||
      before.size == 0 ||
      before.size != size) {
    throw StateError('Invalid fixture');
  }

  Stream<List<int>> chunks() async* {
    final source = await file.open();
    try {
      var sent = 0;
      while (sent < before.size) {
        final chunk = await source.read(_chunkSize);
        if (chunk.isEmpty || sent + chunk.length > before.size) {
          throw StateError('Invalid read');
        }
        await write(chunk, sent);
        sent += chunk.length;
        yield chunk;
      }
    } finally {
      await source.close();
    }
  }

  final digest = await sha256.bind(chunks()).single;
  final after = await file.stat();
  if (after.size != before.size || after.modified != before.modified) {
    throw StateError('Fixture changed');
  }
  return digest.toString();
}

Future<void> _trial(
    File file, int size, String expected, int round, bool go) async {
  var sent = 0, writes = 0;
  Future<void> write(Uint8List chunk, int offset) async {
    // Check ordering, exact batch boundaries and two sample bytes. Do not
    // hash/copy the payload a second time inside the measured interval.
    final left = size - sent;
    if (offset != sent ||
        left <= 0 ||
        chunk.length != (left > _chunkSize ? _chunkSize : left) ||
        chunk.first != _byteAt(offset) ||
        chunk.last != _byteAt(offset + chunk.length - 1)) {
      throw StateError('Unexpected upload batch');
    }
    sent += chunk.length;
    writes++;
  }

  // A timer gap also includes OS scheduling. Include the leading and trailing
  // intervals so a fully synchronous operation cannot report a zero gap.
  final clock = Stopwatch();
  var last = 0, gap = 0, ticks = 0;
  void sample() {
    final now = clock.elapsedMicroseconds;
    if (now - last > gap) gap = now - last;
    last = now;
  }

  clock.start();
  final timer = Timer.periodic(_period, (_) {
    ticks++;
    sample();
  });
  final String digest;
  try {
    digest = go
        ? await uploadVerifiedBytes(
            file: file, expectedSize: size, write: write)
        : await _baseline(file, size, write);
  } finally {
    clock.stop();
    timer.cancel();
    sample();
  }
  if (sent != size || digest != expected) {
    throw StateError('Incomplete upload or checksum mismatch');
  }
  stdout.writeln(jsonEncode({
    'benchmark': 'deployment-upload-v1',
    'round': round,
    'warmup': round == 0,
    'engine': go ? 'go' : 'dart',
    'bytes': sent,
    'writes': writes,
    'sha256': digest,
    'us': clock.elapsedMicroseconds,
    'timerPeriodUs': _period.inMicroseconds,
    'timerTicks': ticks,
    'longestTimerGapUs': gap,
    'verified': true,
  }));
}

Future<void> main() async {
  if (!Platform.isLinux && !Platform.isWindows) {
    throw UnsupportedError('Desktop process adapter required');
  }
  final root = await Directory.systemTemp.createTemp('rd-upload-benchmark-');
  try {
    final file = File.fromUri(root.uri.resolve('payload.bin'));
    const sizes = [
      256 * 1024 + 17,
      4 * 1024 * 1024 + 17,
      32 * 1024 * 1024 + 17
    ];
    for (final size in sizes) {
      final expected = await _fixture(file, size);
      // One warmup per engine, then six measured pairs, three in each order.
      for (var round = 0; round <= 6; round++) {
        await _trial(file, size, expected, round, round.isEven);
        await _trial(file, size, expected, round, round.isOdd);
      }
    }
  } finally {
    await root.delete(recursive: true);
  }
}
