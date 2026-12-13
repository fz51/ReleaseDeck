// Linux / Windows desktop AOT, compiled beside its matching ReleaseDeckCore.
// Times ReleaseBundle.fromFiles only, including its own copy and verification.
// Cache-warm synthetic local files. Fixture generation, independent SHA-256,
// cleanup and the negative control are outside the timing. No RDB1 export,
// network, or deployment is involved. Pass the measured round count (1..20).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:releasedeck/private_workspace.dart';
import 'package:releasedeck/release_manifest.dart';

typedef _Profile = ({String name, int items, int size});

const _profiles = <_Profile>[
  (name: 'large', items: 2, size: 8 * 1024 * 1024 + 17),
  (name: 'many', items: 32, size: 32 * 1024 + 3),
];

void _check(bool valid) {
  if (!valid) throw StateError('Stage verification failed');
}

Future<String> _digest(File file) async =>
    (await sha256.bind(file.openRead()).single).toString();

Future<void> _verify(File file, ReleaseItem item) async {
  _check(await FileSystemEntity.type(file.path, followLinks: false) ==
          FileSystemEntityType.file &&
      await file.length() == item.size &&
      await _digest(file) == item.sha256);
}

Future<int> _trial(ReleaseManifest manifest, Map<String, File> sources) async {
  final clock = Stopwatch()..start();
  final bundle = await ReleaseBundle.fromFiles(manifest, sources);
  clock.stop();
  final copies = <String>[];
  try {
    _check(bundle.manifest.digest == manifest.digest &&
        bundle.files.length == manifest.items.length);
    for (final item in manifest.items) {
      final copy = bundle.files[item.name]!;
      final source = sources[item.name]!;
      copies.add(copy.path);
      _check(copy.uri.pathSegments.last == item.fileName &&
          !await FileSystemEntity.identical(source.path, copy.path));
      await _verify(copy, item);
    }
  } finally {
    await bundle.close();
  }
  for (final path in copies) {
    _check(await FileSystemEntity.type(path, followLinks: false) ==
        FileSystemEntityType.notFound);
  }
  for (final item in manifest.items) {
    await _verify(sources[item.name]!, item);
  }
  return clock.elapsedMicroseconds;
}

// Run only after all timed trials for this fixture. Change the last source so
// the rejection also exercises staging after earlier copies were created.
Future<void> _rejectTamper(
    ReleaseManifest manifest, Map<String, File> sources) async {
  final item = manifest.items.last;
  final file = sources[item.name]!;
  final data = await file.readAsBytes();
  data[0] ^= 1;
  await file.writeAsBytes(data, flush: true);
  _check(
      await file.length() == item.size && await _digest(file) != item.sha256);
  late final ReleaseBundle unexpected;
  try {
    unexpected = await ReleaseBundle.fromFiles(manifest, sources);
  } on FormatException catch (error) {
    if (error.message != '制品 SHA-256 不匹配') rethrow;
    return;
  }
  await unexpected.close();
  throw StateError('Accepted changed artifact');
}

Future<void> _series(_Profile profile, int rounds) async {
  final root = privateWorkspace(Directory.systemTemp, 'rd-stage-benchmark-');
  final times = <int>[];
  late final ReleaseManifest manifest;
  try {
    final sources = <String, File>{};
    final items = <ReleaseItem>[];
    for (var i = 0; i < profile.items; i++) {
      final data = Uint8List(profile.size);
      for (var j = 0; j < data.length; j++) {
        data[j] = (j * 31 + (j >> 8) + i * 17) & 255;
      }
      final name = 'item-$i';
      final file = File.fromUri(root.uri.resolve('$name.bin'));
      final item = ReleaseItem(
          name: name,
          fileName: '$name.bin',
          version: 'v1',
          size: profile.size,
          sha256: sha256.convert(data).toString());
      await file.writeAsBytes(data, flush: true);
      await _verify(file, item);
      sources[name] = file;
      items.add(item);
    }
    _check(items.map((item) => item.sha256).toSet().length == profile.items);
    manifest = ReleaseManifest(
        project: 'Benchmark',
        projectId: '0123456789abcdef0123456789abcdef',
        version: 'v1',
        items: items);
    for (var round = 0; round <= rounds; round++) {
      times.add(await _trial(manifest, sources));
    }
    await _rejectTamper(manifest, sources);
  } finally {
    await root.delete(recursive: true);
  }

  // Publish this profile's rows only after its negative control and cleanup.
  for (final (round, us) in times.indexed) {
    stdout.writeln(jsonEncode({
      'benchmark': 'stage-v1',
      'profile': profile.name,
      'manifestSha256': manifest.digest,
      'round': round,
      'warmup': round == 0,
      'items': profile.items,
      'bytesPerItem': profile.size,
      'bytes': profile.items * profile.size,
      'us': us,
      'digestChecks': profile.items,
      'sourceDigestChecks': profile.items,
      'copiesRemoved': true,
      'tamperRejected': true,
      'verified': true,
    }));
  }
}

Future<void> main(List<String> args) async {
  try {
    final rounds = args.isEmpty ? 5 : int.parse(args.single);
    _check(rounds >= 1 && rounds <= 20);
    _check(Platform.isLinux || Platform.isWindows);
    for (final profile in _profiles) {
      await _series(profile, rounds);
    }
  } catch (_) {
    stderr.writeln(jsonEncode({'error': 'benchmark_failed'}));
    exitCode = 1;
  }
}
