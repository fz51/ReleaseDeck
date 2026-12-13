// Independent RDB1 reference bytes; write/open must not validate each other.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/release_manifest.dart';

const _window = 128 * 1024;
const _largeSizes = [
  _window - 1,
  _window,
  _window + 1,
  1024 * 1024 + 33,
  1024 * 1024 + _window + 17
];
final _cancelled = throwsA(isA<FormatException>()
    .having((e) => e.message, '取消原因', '操作已取消')
    .having((e) => e.source, '不附带源内容', isNull));

class _Fixture {
  _Fixture(this.manifest, this.files, this.payloads);
  final ReleaseManifest manifest;
  final Map<String, File> files;
  final List<Uint8List> payloads;
  int get total => payloads.fold(0, (sum, bytes) => sum + bytes.length);

  static Future<_Fixture> create(Directory root, List<int> sizes) async {
    final files = <String, File>{};
    final payloads = <Uint8List>[];
    final items = <ReleaseItem>[];
    for (final (i, size) in sizes.indexed) {
      final bytes = Uint8List(size);
      for (var n = 0; n < bytes.length; n++) {
        bytes[n] = (n * 29 + (n >> 9) + i * 43 + 7) & 255;
      }
      final dir =
          await Directory('${root.path}/sources/$i').create(recursive: true);
      final file = await File('${dir.path}/artifact.bin').writeAsBytes(bytes);
      final name = 'service$i';
      files[name] = file;
      payloads.add(bytes);
      items.add(ReleaseItem(
          name: name,
          fileName: 'artifact.bin',
          version: 'v2',
          size: size,
          sha256: sha256.convert(bytes).toString(),
          compatibility: '需要 JDK 17',
          // Original package order deliberately differs from execution order.
          dependsOn: i == 0 && sizes.length > 1
              ? ['service${sizes.length - 1}']
              : const []));
    }
    return _Fixture(
        ReleaseManifest(
            project: '订单门店发布',
            projectId: 'a' * 32,
            version: 'release-2',
            items: items),
        files,
        payloads);
  }

  Uint8List legacy() {
    final body = Uint8List.fromList(utf8.encode(jsonEncode(manifest.toJson())));
    final prefix = ByteData(40)
      ..setUint32(0, 0x52444231)
      ..setUint32(4, body.length);
    prefix.buffer.asUint8List().setRange(8, 40, sha256.convert(body).bytes);
    final result = BytesBuilder(copy: false)
      ..add(prefix.buffer.asUint8List())
      ..add(body);
    for (final bytes in payloads) {
      result.add(bytes);
    }
    return result.takeBytes();
  }
}

void _progress(List<int> values, int total) {
  expect(values, isNotEmpty);
  var previous = 0;
  for (final value in values) {
    expect(value, greaterThan(previous), reason: '跨条目累计有效载荷字节，不重置、不重复或倒退。');
    expect(value, lessThanOrEqualTo(total));
    previous = value;
  }
  expect(values.last, total, reason: '不把40字节前缀、UTF-8清单或验证重读计入复制进度。');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root, imports, exports;

  setUp(() async {
    final build = Directory('build').absolute;
    if (!build.existsSync()) build.createSync(recursive: true);
    final created = await build.createTemp('bundle-stream-test-');
    root = Directory(await created.resolveSymbolicLinks());
    imports = await Directory('${root.path}/imports').create();
    exports = await Directory('${root.path}/exports').create();
    addTearDown(() => root.delete(recursive: true));
  });

  Future<T> local<T>(Future<T> Function() run) {
    final owner = Zone.current;
    return IOOverrides.runZoned(run,
        getSystemTempDirectory: () => imports,
        fseGetType: (path, follow) =>
            owner.run(() => FileSystemEntity.type(path, followLinks: follow)),
        fseGetTypeSync: (path, follow) => owner
            .run(() => FileSystemEntity.typeSync(path, followLinks: follow)));
  }

  Future<void> write(File destination, _Fixture f,
          {Map<String, File>? sources,
          Future<void>? cancel,
          void Function(int)? onCopied}) =>
      local(() => ReleaseBundle.write(
          destination, f.manifest, sources ?? f.files,
          cancel: cancel, onCopied: onCopied));
  Future<ReleaseBundle> open(File file,
          {Future<void>? cancel, void Function(int)? onCopied}) =>
      local(() => ReleaseBundle.open(file, cancel: cancel, onCopied: onCopied));

  void clean() {
    expect(imports.listSync(), isEmpty, reason: '失败或关闭后只清理本测试独占的导入目录。');
    expect(
        exports.listSync().where((e) => e.uri.pathSegments
            .where((p) => p.isNotEmpty)
            .last
            .startsWith('.releasedeck-bundle-')),
        isEmpty);
  }

  Future<void> contents(ReleaseBundle bundle, _Fixture f) async {
    expect(bundle.manifest.digest, f.manifest.digest);
    expect(bundle.files.keys, orderedEquals(f.files.keys));
    expect(bundle.files.values.map((f) => f.path).toSet(),
        hasLength(f.files.length));
    for (final (i, item) in f.manifest.items.indexed) {
      final file = bundle.files[item.name]!;
      expect(file.uri.pathSegments.last, 'artifact.bin');
      expect(file.parent.path, endsWith('${Platform.pathSeparator}$i'));
      expect(listEquals(await file.readAsBytes(), f.payloads[i]), isTrue);
      expect(file.path.startsWith(imports.path), isTrue,
          reason: '所有提取副本均在本测试专用imports目录内。');
    }
  }

  for (final size in [_window - 1, _window, _window + 1]) {
    test('RDB1 流式边界 $size 字节 · 写入逐字节兼容，导入进度仅含载荷', () async {
      final f = await _Fixture.create(root, [size]);
      final package = File('${exports.path}/boundary.rdbundle');
      final saved = <int>[], copied = <int>[];
      await write(package, f, onCopied: saved.add);
      expect(listEquals(await package.readAsBytes(), f.legacy()), isTrue);
      _progress(saved, size);
      final bundle = await open(package, onCopied: copied.add);
      try {
        _progress(copied, size);
        await contents(bundle, f);
      } finally {
        await bundle.close();
      }
      expect(listEquals(await package.readAsBytes(), f.legacy()), isTrue);
      clean();
    });
  }

  test('多个同名制品含两件超过1MiB，按原清单原序而非依赖顺序写包和导入', () async {
    final f = await _Fixture.create(root, _largeSizes);
    expect(f.manifest.ordered.first.name, isNot(f.manifest.items.first.name));
    final expected = f.legacy();
    final package = File('${exports.path}/large.rdbundle');
    final mutable = Map<String, File>.of(f.files);
    final saved = <int>[], copied = <int>[];
    await write(package, f, sources: mutable, onCopied: (n) {
      saved.add(n);
      mutable.clear(); // Input selection must have been frozen before awaits.
    });
    _progress(saved, f.total);
    expect(saved.length, greaterThan(8));
    expect(listEquals(await package.readAsBytes(), expected), isTrue,
        reason: '独立旧格式金样校验不能靠新版write/open互相掩盖顺序错误。');
    final bundle = await open(package, onCopied: copied.add);
    try {
      _progress(copied, f.total);
      expect(copied.length, greaterThan(8));
      await package.delete();
      for (final file in f.files.values) {
        await file.delete();
      }
      await contents(bundle, f);
      expect(() => bundle.files.clear(), throwsUnsupportedError);
    } finally {
      await Future.wait([bundle.close(), bundle.close()]);
    }
    clean();
  });

  test('项目或已核对的清单不符时，在读取任何制品之前拒绝', () async {
    final f = await _Fixture.create(root, [_window + 1, 1]);
    final file = await File('${exports.path}/mismatch.rdbundle')
        .writeAsBytes(f.legacy());
    for (final project in [true, false]) {
      final notifications = <int>[];
      await expectLater(
          local(() => ReleaseBundle.open(file,
              expectedProjectId: project ? 'b' * 32 : f.manifest.projectId,
              expectedManifestDigest: project ? null : 'c' * 64,
              onTotal: notifications.add,
              onCopied: notifications.add)),
          throwsA(isA<FormatException>().having((e) => e.message, '应先核对目标',
              contains(project ? '项目标识' : '清单不符'))));
      expect(notifications, isEmpty);
      clean();
    }
    final received = await local(() => ReleaseBundle.open(file,
        expectedProjectId: f.manifest.projectId,
        expectedManifestDigest: f.manifest.digest));
    try {
      await contents(received, f);
    } finally {
      await received.close();
    }
    clean();
  });

  test('独立旧格式包的头摘要和每件载荷等长损坏均拒绝，不交付部分提取结果', () async {
    final f = await _Fixture.create(root, _largeSizes);
    final original = f.legacy();
    final package = File('${exports.path}/legacy.rdbundle');
    final bodyLength = ByteData.sublistView(original).getUint32(4);
    var offset = 40 + bodyLength;
    final offsets = <int>[8, 40];
    for (final bytes in f.payloads) {
      offsets.add(offset + bytes.length - 1);
      offset += bytes.length;
    }
    for (final at in offsets) {
      final broken = Uint8List.fromList(original);
      broken[at] ^= 1;
      await package.writeAsBytes(broken, flush: true);
      expect(await package.length(), original.length);
      await expectLater(open(package), throwsFormatException);
      expect(listEquals(await package.readAsBytes(), broken), isTrue);
      clean();
    }
    for (final broken in [
      Uint8List.sublistView(original, 0, original.length - 1),
      Uint8List.fromList([...original, 0]),
    ]) {
      await package.writeAsBytes(broken, flush: true);
      await expectLater(open(package), throwsFormatException);
      clean();
    }
    // A failed invocation must not poison the next independent stream.
    await package.writeAsBytes(original, flush: true);
    final next = await open(package);
    await contents(next, f);
    await next.close();
    clean();
  });

  for (final operation in ['write', 'open']) {
    for (final phase in ['already-cancelled', 'copying', 'last-chunk']) {
      test('RDB1 $operation · $phase 取消不发布、不返回副本并清理独占目录', () async {
        final f = await _Fixture.create(root, _largeSizes);
        final package = File('${exports.path}/cancel.rdbundle');
        if (operation == 'open') await package.writeAsBytes(f.legacy());
        final keep = File('${exports.path}/old.rdbundle')
          ..writeAsStringSync('old user file remains intact');
        final stop = Completer<void>();
        if (phase == 'already-cancelled') stop.complete();
        final progress = <int>[];
        void copied(int n) {
          progress.add(n);
          if (!stop.isCompleted && (phase == 'copying' || n == f.total)) {
            stop.complete();
          }
        }

        if (operation == 'write') {
          await expectLater(
              write(package, f, cancel: stop.future, onCopied: copied),
              _cancelled);
          expect(package.existsSync(), isFalse);
        } else {
          await expectLater(
              open(package, cancel: stop.future, onCopied: copied), _cancelled);
          expect(listEquals(await package.readAsBytes(), f.legacy()), isTrue);
        }
        if (phase == 'already-cancelled') {
          expect(progress, isEmpty);
        } else if (phase == 'copying') {
          expect(progress.last, inExclusiveRange(0, f.total));
        } else {
          expect(progress.last, f.total);
        }
        expect(keep.readAsStringSync(), 'old user file remains intact');
        for (final (i, file) in f.files.values.indexed) {
          expect(listEquals(await file.readAsBytes(), f.payloads[i]), isTrue);
        }
        clean();
      });
    }
  }

  test('导出目标原本存在时不复制，也不覆盖或删除旧文件', () async {
    final f = await _Fixture.create(root, [_window + 1]);
    final package = File('${exports.path}/existing.rdbundle')
      ..writeAsStringSync('existing user content');
    final progress = <int>[];
    await expectLater(write(package, f, onCopied: progress.add),
        throwsA(isA<FileSystemException>()));
    expect(progress, isEmpty);
    expect(package.readAsStringSync(), 'existing user content');
    clean();
  });

  test('复制开始后目标被其他写者占用，安全发布失败且保留竞争文件', () async {
    final f = await _Fixture.create(root, _largeSizes);
    final package = File('${exports.path}/raced.rdbundle');
    var created = false;
    await expectLater(
        write(package, f, onCopied: (_) {
          if (created) return;
          created = true;
          package.writeAsStringSync('created by another local writer',
              flush: true);
        }),
        throwsA(isA<FileSystemException>()));
    expect(created, isTrue);
    expect(package.readAsStringSync(), 'created by another local writer');
    clean();
  });

  for (final operation in ['write', 'open']) {
    test('RDB1 $operation · 回调异常仍关闭句柄并清理私有副本', () async {
      final f = await _Fixture.create(root, _largeSizes);
      final package = File('${exports.path}/callback.rdbundle');
      if (operation == 'open') await package.writeAsBytes(f.legacy());
      const error = FormatException('synthetic callback failure');
      if (operation == 'write') {
        await expectLater(write(package, f, onCopied: (_) => throw error),
            throwsFormatException);
        expect(package.existsSync(), isFalse);
      } else {
        await expectLater(
            open(package, onCopied: (_) => throw error), throwsFormatException);
        expect(listEquals(await package.readAsBytes(), f.legacy()), isTrue);
      }
      clean();
    });
  }

  for (final operation in ['write', 'open']) {
    test('RDB1 $operation · 复制中原路径被等长换源且恢复mtime也必须拒绝', () async {
      final f = await _Fixture.create(root, _largeSizes);
      final package = File('${exports.path}/replaced.rdbundle');
      final original = operation == 'open' ? f.legacy() : f.payloads.first;
      if (operation == 'open') await package.writeAsBytes(original);
      final source = operation == 'open' ? package : f.files.values.first;
      // Dart 3.2 的 setLastModified 在部分平台只有秒精度。
      // 先设置可精确还原的时间，排除只靠 mtime 也能通过的假阳性。
      source.setLastModifiedSync(DateTime.utc(2023, 6, 1));
      final before = source.statSync();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final moved = File('${source.path}.moved');
      final changed = Uint8List.fromList(original);
      changed[changed.length - 1] ^= 1;
      var replaced = false;
      void replace(int _) {
        if (replaced) return;
        replaced = true;
        source.renameSync(moved.path);
        source.writeAsBytesSync(changed, flush: true);
        source.setLastModifiedSync(before.modified);
      }

      if (operation == 'write') {
        await expectLater(
            write(package, f, onCopied: replace), throwsFormatException);
        expect(package.existsSync(), isFalse);
      } else {
        await expectLater(
            open(package, onCopied: replace), throwsFormatException);
      }
      expect(replaced, isTrue);
      expect(source.statSync().size, before.size);
      expect(source.statSync().modified, before.modified);
      expect(listEquals(source.readAsBytesSync(), changed), isTrue);
      expect(listEquals(moved.readAsBytesSync(), original), isTrue);
      clean();
    }, skip: Platform.isWindows);
  }

  test('导入最后复制回调等长篡改已关闭的第一份副本，不能交付部分可信项目包', () async {
    final f = await _Fixture.create(root, _largeSizes);
    final package = File('${exports.path}/copy-tampered.rdbundle')
      ..writeAsBytesSync(f.legacy(), flush: true);
    var changed = false;
    await expectLater(
        open(package, onCopied: (n) {
          if (n != f.total || changed) return;
          // The override owns this exact empty imports directory, never system
          // temp or another concurrent test's workspace.
          final workspaces = imports.listSync(followLinks: false);
          expect(workspaces, hasLength(1));
          final workspace = workspaces.single;
          expect(FileSystemEntity.typeSync(workspace.path, followLinks: false),
              FileSystemEntityType.directory);
          expect(workspace.path.startsWith(imports.path), isTrue);
          final first = File('${workspace.path}/0/artifact.bin');
          final stat = first.statSync();
          final bytes = first.readAsBytesSync();
          bytes[0] ^= 1;
          first.writeAsBytesSync(bytes, flush: true);
          first.setLastModifiedSync(stat.modified);
          changed = true;
        }),
        throwsFormatException);
    expect(changed, isTrue);
    expect(listEquals(await package.readAsBytes(), f.legacy()), isTrue);
    clean();
  });
}
