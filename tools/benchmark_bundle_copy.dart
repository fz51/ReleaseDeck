// Desktop AOT, alongside the matching ReleaseDeckCore. Run the same source
// in both checkouts: benchmark_bundle_copy [rounds=5] [all|large|many].
// Measure real RDB1 write and open calls, including their own verification.
// Warm local caches are expected. A periodic timer estimates event-loop
// responsiveness, including OS scheduling and GC, not frame time or CPU use.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:releasedeck/private_workspace.dart';
import 'package:releasedeck/release_manifest.dart';

const _period = Duration(milliseconds: 4);
const _kib = 1024;

final class _Timing {
  final clock = Stopwatch();
  int ticks = 0, gap = 0;

  Future<T> measure<T>(Future<T> Function() operation) async {
    var last = 0;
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
    try {
      return await operation();
    } finally {
      clock.stop();
      timer.cancel();
      // Include the first and final intervals, even for zero callbacks.
      sample();
    }
  }
}

void _check(bool valid) {
  if (!valid) throw StateError('Verification failed');
}

Future<String> _hash(Stream<List<int>> data) async =>
    (await sha256.bind(data).single).toString();

Future<ReleaseManifest> _prepare(
    Directory root, List<int> sizes, Map<String, File> files) async {
  final items = <ReleaseItem>[];
  for (final (i, size) in sizes.indexed) {
    final name = 'item-$i';
    final file = File.fromUri(root.uri.resolve('$name.bin'));
    final data = Uint8List(size);
    for (var j = 0; j < size; j++) {
      data[j] = (31 * j + (j >> 8) + (j >> 16) * 17 + 43 * i) & 255;
    }
    await file.writeAsBytes(data, flush: true);
    files[name] = file;
    items.add(ReleaseItem(
        name: name,
        fileName: '$name.bin',
        version: 'v1',
        sha256: sha256.convert(data).toString(),
        size: size));
  }
  return ReleaseManifest(
      project: 'Benchmark',
      projectId: '0123456789abcdef0123456789abcdef',
      version: 'v1',
      items: items);
}

// Compute the reference archive checksum independently, before any trial.
// This also catches a writer and reader that agree on the same wrong order.
Stream<List<int>> _reference(List<int> body, Digest digest,
    ReleaseManifest manifest, Map<String, File> files) async* {
  final prefix = ByteData(40)
    ..setUint32(0, 0x52444231)
    ..setUint32(4, body.length);
  final bytes = prefix.buffer.asUint8List()..setRange(8, 40, digest.bytes);
  yield bytes;
  yield body;
  for (final item in manifest.items) {
    yield* files[item.name]!.openRead();
  }
}

Future<void> _run(String workload, int rounds, Directory root) async {
  final sizes = workload == 'large'
      ? [32 * _kib * _kib + 17]
      : [
          17,
          4095,
          4096,
          64 * _kib - 1,
          64 * _kib + 1,
          128 * _kib + 17,
          256 * _kib - 1,
          256 * _kib,
          for (var i = 1; i <= 24; i++) _kib + (i * 104729) % (255 * _kib),
        ];
  final files = <String, File>{};
  final manifest = await _prepare(root, sizes, files);
  final body = utf8.encode(jsonEncode(manifest.toJson()));
  final digest = sha256.convert(body);
  _check(manifest.digest == digest.toString());
  final expected = await _hash(_reference(body, digest, manifest, files));
  final bytes = sizes.fold<int>(0, (total, n) => total + n);
  final package = File.fromUri(root.uri.resolve('payload.rdbundle'));
  for (var round = 0; round <= rounds; round++) {
    final write = _Timing(), open = _Timing();
    await write.measure(() => ReleaseBundle.write(package, manifest, files));
    final bundle = await open.measure(() => ReleaseBundle.open(package));
    final String packageDigest, manifestDigest;
    final int packageBytes;
    try {
      packageBytes = await package.length();
      _check(packageBytes == 40 + body.length + bytes);
      packageDigest = await _hash(package.openRead());
      _check(packageDigest == expected);
      manifestDigest = sha256
          .convert(utf8.encode(jsonEncode(bundle.manifest.toJson())))
          .toString();
      _check(manifestDigest == manifest.digest &&
          bundle.manifest.digest == manifestDigest &&
          bundle.files.length == manifest.items.length);
      for (final item in manifest.items) {
        final file = bundle.files[item.name]!;
        _check(await file.length() == item.size &&
            await _hash(file.openRead()) == item.sha256);
      }
    } finally {
      await bundle.close();
    }
    await package.delete();
    stdout.writeln(jsonEncode({
      'benchmark': 'bundle-copy-v1',
      'workload': workload,
      'round': round,
      'warmup': round == 0,
      'items': sizes.length,
      'bytes': bytes,
      'packageBytes': packageBytes,
      'packageSha256': packageDigest,
      'manifestSha256': manifestDigest,
      'writeUs': write.clock.elapsedMicroseconds,
      'openUs': open.clock.elapsedMicroseconds,
      'timerPeriodUs': _period.inMicroseconds,
      'writeTimerTicks': write.ticks,
      'openTimerTicks': open.ticks,
      'writeLongestTimerGapUs': write.gap,
      'openLongestTimerGapUs': open.gap,
      'digestChecks': manifest.items.length,
      'verified': true,
    }));
  }
}

Future<void> main(List<String> args) async {
  final rounds = args.isEmpty ? 5 : int.tryParse(args.first) ?? 0;
  final mode = args.length > 1 ? args[1] : 'all';
  if (args.length > 2 ||
      rounds < 1 ||
      rounds > 20 ||
      !const ['all', 'large', 'many'].contains(mode)) {
    stderr.writeln(jsonEncode({'error': 'usage: [1..20] [all|large|many]'}));
    exitCode = 64;
    return;
  }
  try {
    if (!Platform.isLinux && !Platform.isWindows) {
      throw UnsupportedError('Desktop process adapter required');
    }
    for (final workload in const ['large', 'many']) {
      if (mode != 'all' && mode != workload) continue;
      final root = privateWorkspace(Directory.systemTemp, 'rd-bundle-copy-');
      try {
        await _run(workload, rounds, root);
      } finally {
        await root.delete(recursive: true);
      }
    }
  } catch (_) {
    stderr.writeln(jsonEncode({'error': 'benchmark_failed'}));
    exitCode = 1;
  }
}
