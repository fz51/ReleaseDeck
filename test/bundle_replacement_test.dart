// A real path replacement with frozen Dart metadata models coarse timestamps
// and Windows creation-time semantics. File reads and Go verification stay real.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/release_manifest.dart';

const _window = 128 * 1024;
const _sizes = [3 * _window + 37, 1024 * 1024 + 19];

class _Fixture {
  _Fixture(this.manifest, this.files, this.payloads);
  final ReleaseManifest manifest;
  final Map<String, File> files;
  final List<Uint8List> payloads;
  int get total => _sizes.fold(0, (a, b) => a + b);

  static Future<_Fixture> create(Directory root) async {
    final files = <String, File>{};
    final payloads = <Uint8List>[];
    final items = <ReleaseItem>[];
    for (final (index, size) in _sizes.indexed) {
      final name = index == 0 ? 'web' : 'api';
      final bytes = Uint8List(size);
      for (var at = 0; at < size; at++) {
        bytes[at] = (at * 31 + (at >> 9) + index * 43) % 251;
      }
      final directory = await Directory('${root.path}/source-$index').create();
      final file = await File('${directory.path}/app.bin').writeAsBytes(bytes);
      await file.setLastModified(DateTime.utc(2024, 2, 3));
      files[name] = file;
      payloads.add(bytes);
      items.add(ReleaseItem(
          name: name,
          fileName: 'app.bin',
          version: 'v2',
          sha256: sha256.convert(bytes).toString(),
          size: size,
          dependsOn: index == 0 ? ['api'] : const []));
    }
    return _Fixture(
        ReleaseManifest(
            project: '离线包原件复核',
            projectId: 'b' * 32,
            version: 'v2',
            items: items),
        files,
        payloads);
  }

  // Encode RDB1 independently; open must not be verified by write itself.
  Uint8List legacy() {
    final body = utf8.encode(jsonEncode(manifest.toJson()));
    final header = ByteData(40)
      ..setUint32(0, 0x52444231)
      ..setUint32(4, body.length);
    header.buffer.asUint8List().setRange(8, 40, sha256.convert(body).bytes);
    final bytes = BytesBuilder(copy: false)
      ..add(header.buffer.asUint8List())
      ..add(body);
    for (final payload in payloads) {
      bytes.add(payload);
    }
    return bytes.takeBytes();
  }
}

bool _sameStat(FileStat a, FileStat b) =>
    a.type == b.type &&
    a.size == b.size &&
    a.mode == b.mode &&
    a.modified == b.modified &&
    a.changed == b.changed;

void _progress(List<int> values, int total) {
  expect(values, isNotEmpty);
  expect(values.last, total);
  expect(values, orderedEquals(values.toSet().toList()..sort()),
      reason: '最终原件复核不重复报告复制字节，且不把重读计入载荷进度。');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root, imports, exports;
  late _Fixture fixture;

  setUp(() async {
    final build = Directory('build').absolute;
    if (!build.existsSync()) build.createSync(recursive: true);
    final created = await build.createTemp('bundle-replacement-test-');
    root = Directory(await created.resolveSymbolicLinks());
    addTearDown(() => root.delete(recursive: true));
    imports = await Directory('${root.path}/imports').create();
    exports = await Directory('${root.path}/exports').create();
    await File('${exports.path}/keep.txt').writeAsString('fixture-owned keep');
    fixture = await _Fixture.create(root);
  });

  Future<T> local<T>(Future<T> Function() run,
      {File? frozenFile, FileStat? frozenStat}) {
    final owner = Zone.current;
    bool selected(String path) =>
        frozenFile != null && path == frozenFile.absolute.path;
    return IOOverrides.runZoned(run,
        getSystemTempDirectory: () => imports,
        // Only FileStat is frozen for one exact owned source. Native Go,
        // bytes, symlink checks, private workspaces and all other IO are real.
        stat: (path) => selected(path)
            ? Future<FileStat>.value(frozenStat!)
            : owner.run(() => FileStat.stat(path)),
        statSync: (path) => selected(path)
            ? frozenStat!
            : owner.run(() => FileStat.statSync(path)),
        fseGetType: (path, follow) =>
            owner.run(() => FileSystemEntity.type(path, followLinks: follow)),
        fseGetTypeSync: (path, follow) => owner
            .run(() => FileSystemEntity.typeSync(path, followLinks: follow)));
  }

  Future<void> perform(String operation, File package,
      {Future<void>? cancel, void Function(int)? onCopied}) async {
    if (operation == 'write') {
      await ReleaseBundle.write(package, fixture.manifest, fixture.files,
          cancel: cancel, onCopied: onCopied);
      return;
    }
    final bundle = operation == 'fromFiles'
        ? await ReleaseBundle.fromFiles(fixture.manifest, fixture.files,
            cancel: cancel, onCopied: onCopied)
        : await ReleaseBundle.open(package, cancel: cancel, onCopied: onCopied);
    try {
      expect(bundle.manifest.digest, fixture.manifest.digest);
      expect(bundle.files.keys, orderedEquals(fixture.files.keys));
      for (final (index, file) in bundle.files.values.indexed) {
        expect(listEquals(await file.readAsBytes(), fixture.payloads[index]),
            isTrue);
      }
    } finally {
      await bundle.close();
    }
  }

  void clean(File package, {required bool packageExists}) {
    expect(imports.listSync(followLinks: false), isEmpty,
        reason: '拒绝或关闭后清理本测试独占的导入目录，不返回部分项目包。');
    expect(
        exports.listSync(followLinks: false).whereType<Directory>().where(
            (entry) => entry.uri.pathSegments
                .where((part) => part.isNotEmpty)
                .last
                .startsWith('.releasedeck-bundle-')),
        isEmpty);
    expect(package.existsSync(), packageExists);
    expect(File('${exports.path}/keep.txt').readAsStringSync(),
        'fixture-owned keep');
  }

  for (final operation in ['write', 'fromFiles', 'open']) {
    for (final when in ['首窗', '最后一窗']) {
      test('$operation $when后原路径被同长同mtime换源，旧句柄不能代替当前原件', () async {
        final package = File('${exports.path}/app.rdbundle');
        final original =
            operation == 'open' ? fixture.legacy() : fixture.payloads.first;
        if (operation == 'open') {
          await package.writeAsBytes(original);
          await package.setLastModified(DateTime.utc(2024, 2, 3));
        }
        final source =
            operation == 'open' ? package : fixture.files.values.first;
        final before = await source.stat();
        final backup = File('${source.path}.original');
        final altered = Uint8List.fromList(original)..last ^= 1;
        var replaced = false;
        var frozenReads = 0;
        final progress = <int>[];
        await local(() async {
          await expectLater(
              perform(operation, package, onCopied: (bytes) {
                progress.add(bytes);
                if (replaced || when == '最后一窗' && bytes != fixture.total) {
                  return;
                }
                source.renameSync(backup.path);
                source.writeAsBytesSync(altered, flush: true);
                source.setLastModifiedSync(before.modified);
                replaced = true;
                // Prove the old FileStat-only postcondition really passes.
                expect(_sameStat(before, source.statSync()), isTrue);
                frozenReads++;
              }),
              throwsA(isA<FormatException>()
                  .having((e) => e.source, '无原始源内容', isNull)
                  .having((e) => e.message, '由原件摘要拒绝',
                      allOf(contains('原件'), contains('SHA-256 不匹配')))));
        }, frozenFile: source, frozenStat: before);
        expect(replaced, isTrue);
        expect(frozenReads, 1);
        _progress(progress, fixture.total);
        expect(source.lengthSync(), before.size);
        expect(source.statSync().modified, before.modified);
        expect(listEquals(await source.readAsBytes(), altered), isTrue);
        expect(listEquals(await backup.readAsBytes(), original), isTrue);
        clean(package, packageExists: operation == 'open');
      }, skip: Platform.isWindows);
    }

    test('$operation 已复制后原地同长改写并恢复mtime，元数据相同仍核对当前内容', () async {
      final package = File('${exports.path}/in-place.rdbundle');
      final original =
          operation == 'open' ? fixture.legacy() : fixture.payloads.first;
      if (operation == 'open') {
        await package.writeAsBytes(original);
        await package.setLastModified(DateTime.utc(2024, 2, 3));
      }
      final source = operation == 'open' ? package : fixture.files.values.first;
      final before = await source.stat();
      final altered = Uint8List.fromList(original)..last ^= 1;
      var changed = false;
      final progress = <int>[];
      await local(() async {
        await expectLater(
            perform(operation, package, onCopied: (bytes) {
              progress.add(bytes);
              if (bytes != fixture.total || changed) return;
              source.writeAsBytesSync(altered, flush: true);
              source.setLastModifiedSync(before.modified);
              changed = true;
              expect(_sameStat(before, source.statSync()), isTrue);
            }),
            throwsA(isA<FormatException>()
                .having((e) => e.source, '不附带原件', isNull)
                .having((e) => e.message, '原件不一致',
                    allOf(contains('原件'), contains('SHA-256 不匹配')))));
      }, frozenFile: source, frozenStat: before);
      expect(changed, isTrue);
      _progress(progress, fixture.total);
      expect(source.statSync().size, before.size);
      expect(source.statSync().modified, before.modified);
      expect(listEquals(await source.readAsBytes(), altered), isTrue);
      clean(package, packageExists: operation == 'open');
    });

    test('$operation 未改动原件保持RDB1字节和有效载荷进度，取消仍清理', () async {
      final package = File('${exports.path}/valid.rdbundle');
      if (operation == 'open') await package.writeAsBytes(fixture.legacy());
      final source = operation == 'open' ? package : fixture.files.values.first;
      final stat = await source.stat();
      final progress = <int>[];
      await local(() => perform(operation, package, onCopied: progress.add),
          frozenFile: source, frozenStat: stat);
      _progress(progress, fixture.total);
      if (operation != 'fromFiles') {
        expect(
            listEquals(await package.readAsBytes(), fixture.legacy()), isTrue);
      }
      for (final (index, file) in fixture.files.values.indexed) {
        expect(listEquals(await file.readAsBytes(), fixture.payloads[index]),
            isTrue);
      }
      clean(package, packageExists: operation != 'fromFiles');

      final cancelled = File('${exports.path}/cancelled.rdbundle');
      if (operation == 'open') {
        await cancelled.writeAsBytes(fixture.legacy());
      }
      final stop = Completer<void>();
      await expectLater(
          local(() =>
              perform(operation, cancelled, cancel: stop.future, onCopied: (n) {
                if (n == fixture.total) stop.complete();
              })),
          throwsA(isA<FormatException>()
              .having((e) => e.message, '取消原因', '操作已取消')));
      clean(cancelled, packageExists: operation == 'open');
      if (operation == 'open') {
        expect(listEquals(await cancelled.readAsBytes(), fixture.legacy()),
            isTrue);
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
