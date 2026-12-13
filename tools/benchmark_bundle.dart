// Desktop Dart AOT benchmark. Compile next to the matching ReleaseDeckCore.
// Times only the post-write RDB1 audit on one synthetic, cache-warm local file.
// Includes the Go process adapter. Excludes generation, write, extraction,
// network I/O and deployment. These are not cold-disk or end-to-end timings.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:releasedeck/core_engine.dart';
import 'package:releasedeck/private_workspace.dart';
import 'package:releasedeck/release_manifest.dart';

const _count = 16, _size = 1024 * 1024;

// c62273a lib/release_manifest.dart: ReleaseBundle._inspect(part, null).
// Only the extraction branch is omitted. Recompute the private _total from
// the parsed entries and retain the original 256 KiB async SHA-256 stream.
const _magic = 0x52444231, _prefix = 40;
const _maxHeaderBytes = 256 * 1024, _maxTotalBytes = 8 * 1024 * 1024 * 1024;

void _require(bool valid, String reason) {
  if (!valid) throw FormatException(reason);
}

Future<FileStat> _regular(File file, int maximum) async {
  final type = await FileSystemEntity.type(file.path, followLinks: false);
  _require(type == FileSystemEntityType.file, '请选择普通文件，不接受链接或目录');
  final stat = await file.stat();
  _require(
      stat.type == FileSystemEntityType.file &&
          stat.size > 0 &&
          stat.size <= maximum,
      '文件为空或超过大小限制');
  return stat;
}

Future<Uint8List> _read(RandomAccessFile input, int size) async {
  final bytes = Uint8List(size);
  var offset = 0;
  while (offset < size) {
    final n = await input.readInto(bytes, offset);
    _require(n > 0, '离线包头部不完整');
    offset += n;
  }
  return bytes;
}

Future<String> _transfer(RandomAccessFile input, int size) async {
  Stream<List<int>> chunks() async* {
    var left = size;
    while (left > 0) {
      final chunk = await input.read(left.clamp(1, 256 * 1024));
      _require(chunk.isNotEmpty, '制品内容被截断');
      left -= chunk.length;
      yield chunk;
    }
  }

  return (await crypto.sha256.bind(chunks()).single).toString();
}

Future<int> _dartAudit(File package, ReleaseManifest expected) async {
  final stat =
      await _regular(package, _prefix + _maxHeaderBytes + _maxTotalBytes);
  final input = await package.open();
  try {
    final prefix = await _read(input, _prefix);
    final header = ByteData.sublistView(prefix);
    final length = header.getUint32(4);
    _require(
        header.getUint32(0) == _magic &&
            length > 0 &&
            length <= _maxHeaderBytes &&
            _prefix + length <= stat.size,
        '未知离线包版本或清单长度无效');
    final bytes = await _read(input, length);
    final hash = crypto.sha256.convert(bytes);
    for (var i = 0; i < hash.bytes.length; i++) {
      _require(prefix[8 + i] == hash.bytes[i], '清单 SHA-256 不匹配');
    }
    late final String text;
    final Object? data;
    try {
      text = utf8.decode(bytes);
      data = jsonDecode(text);
    } on FormatException {
      throw const FormatException('离线包清单编码无效');
    }
    if (data is! Map<String, dynamic>) {
      throw const FormatException('离线包清单格式无效');
    }
    final manifest = ReleaseManifest.fromJson(data);
    // 只接受本版本确定的序列化形式，拒绝重复 JSON 键及歧义编码。
    _require(
        jsonEncode(manifest.toJson()) == text &&
            manifest.digest == hash.toString(),
        '清单编码不规范');
    final total = manifest.items.fold<int>(0, (sum, item) => sum + item.size);
    _require(stat.size == _prefix + length + total, '离线包长度与清单不一致');
    for (final item in manifest.items) {
      final digest = await _transfer(input, item.size);
      _require(digest == item.sha256, '包内制品 SHA-256 不匹配');
    }
    _require(
        await input.length() == stat.size &&
            await input.position() == stat.size,
        '离线包内容已改变');
    _require(manifest.digest == expected.digest, '离线包落盘核验失败');
    return manifest.items.length;
  } finally {
    await input.close();
  }
}

Future<int> _goAudit(File package, ReleaseManifest expected) async {
  // The header is bound to the independently generated canonical bytes by
  // SHA-256. The core checks magic, length, header hash and item boundaries.
  final sums = await ReleaseCore.instance.bundleDigests(package,
      manifestSha256: expected.digest,
      sizes: [for (final item in expected.items) item.size]);
  _require(sums.length == expected.items.length, '制品数量不匹配');
  for (final (i, item) in expected.items.indexed) {
    _require(sums[i] == item.sha256, '包内制品 SHA-256 不匹配');
  }
  return sums.length;
}

Future<ReleaseManifest> _fixture(Directory root, File package) async {
  final items = <ReleaseItem>[];
  final files = <String, File>{};
  for (var i = 0; i < _count; i++) {
    final name = 'item-$i';
    final file = File.fromUri(root.uri.resolve('$name.bin'));
    final data = Uint8List(_size);
    for (var j = 0; j < data.length; j++) {
      data[j] = (j * 31 + (j >> 8) + i * 17) & 255;
    }
    await file.writeAsBytes(data, flush: true);
    final digest = crypto.sha256.convert(data).toString();
    items.add(ReleaseItem(
        name: name,
        fileName: '$name.bin',
        version: 'v1',
        sha256: digest,
        size: _size));
    files[name] = file;
  }
  _require(
      items.map((item) => item.sha256).toSet().length == _count, '制品内容必须互不相同');
  final manifest = ReleaseManifest(
      project: 'Benchmark',
      projectId: '0123456789abcdef0123456789abcdef',
      version: 'v1',
      items: items);
  await ReleaseBundle.write(package, manifest, files);
  return manifest;
}

Future<void> main() async {
  Directory? root;
  try {
    if (!Platform.isLinux && !Platform.isWindows) {
      throw UnsupportedError('Desktop process adapter required');
    }
    root = privateWorkspace(Directory.systemTemp, 'rd-bundle-benchmark-');
    final package = File.fromUri(root.uri.resolve('fixture.rdbundle'));
    final expected = await _fixture(root, package);
    final bytes = await package.length();
    // One warmup for each method followed by six counterbalanced pairs.
    for (var round = 0; round <= 6; round++) {
      for (var slot = 0; slot < 2; slot++) {
        final go = (round + slot).isOdd;
        final clock = Stopwatch()..start();
        final checks = go
            ? await _goAudit(package, expected)
            : await _dartAudit(package, expected);
        clock.stop();
        _require(checks == _count, '制品数量不匹配');
        stdout.writeln(jsonEncode({
          'benchmark': 'bundle-v1',
          'round': round,
          'warmup': round == 0,
          'method': go ? 'go' : 'dart',
          'items': _count,
          'bytesPerItem': _size,
          'bytes': _count * _size,
          'packageBytes': bytes,
          'us': clock.elapsedMicroseconds,
          'digestChecks': checks,
          'headerVerified': true,
          'verified': true,
        }));
      }
    }
  } catch (_) {
    stderr.writeln(jsonEncode({'error': 'benchmark_failed'}));
    exitCode = 1;
  } finally {
    try {
      await root?.delete(recursive: true);
    } catch (_) {
      stderr.writeln(jsonEncode({'error': 'benchmark_cleanup_failed'}));
      exitCode = 1;
    }
  }
}
