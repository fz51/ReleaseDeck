import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/release_manifest.dart';

void main() {
  late Directory sandbox;
  late Map<String, File> inputs;
  late ReleaseManifest manifest;
  late Directory temp;
  late int size;
  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('rd-staging-');
    addTearDown(() => sandbox.delete(recursive: true));
    temp = await Directory('${sandbox.path}/temp').create();
    inputs = {};
    final items = <ReleaseItem>[];
    size = 0;
    for (final name in ['api', 'web']) {
      final data = Uint8List(513 * 1024 + 1)..last = name.codeUnitAt(0);
      size += data.length;
      inputs[name] = await File('${sandbox.path}/$name.bin').writeAsBytes(data);
      items.add(ReleaseItem(
          name: name,
          fileName: 'app.bin',
          version: 'r7',
          sha256: sha256.convert(data).toString(),
          size: data.length));
    }
    manifest = ReleaseManifest(
        project: '发版', projectId: 'a' * 32, version: '7', items: items);
  });

  Future<ReleaseBundle> stage(
      {Future<void>? cancel, void Function(int)? onCopied}) {
    final owner = Zone.current;
    return IOOverrides.runZoned(
        () => ReleaseBundle.fromFiles(manifest, inputs,
            cancel: cancel, onCopied: onCopied),
        getSystemTempDirectory: () => temp,
        fseGetType: (path, follow) =>
            owner.run(() => FileSystemEntity.type(path, followLinks: follow)),
        fseGetTypeSync: (path, follow) => owner
            .run(() => FileSystemEntity.typeSync(path, followLinks: follow)));
  }

  test('暂存进度只统计实际复制字节，最后一块之后仍要核验独立副本', () async {
    final progress = <int>[];
    final result = await stage(onCopied: progress.add);
    try {
      expect(progress.first, greaterThan(0));
      expect(progress.last, size);
      expect(progress.length, greaterThan(4));
      expect(progress, orderedEquals(progress.toSet().toList()..sort()));
      for (final item in manifest.items) {
        expect(result.files[item.name]!.path, isNot(inputs[item.name]!.path));
        expect(
            sha256
                .convert(await result.files[item.name]!.readAsBytes())
                .toString(),
            item.sha256);
      }
    } finally {
      await result.close();
    }
    expect(temp.listSync(), isEmpty);
  });

  test('最后一块完成时篡改已关闭的第一件同长副本会阻断整批并清理', () async {
    var changed = false;
    await expectLater(stage(onCopied: (n) {
      if (n != size) return;
      final root = temp.listSync().single;
      final first = File('${root.path}/0/app.bin');
      first.writeAsBytesSync(Uint8List(first.lengthSync()));
      changed = true;
    }),
        throwsA(isA<FormatException>()
            .having((e) => e.message, '原因', contains('SHA-256'))));
    expect(changed, isTrue);
    expect(temp.listSync(), isEmpty);
    expect(sha256.convert(await inputs['api']!.readAsBytes()).toString(),
        manifest.items.first.sha256);
  });

  test('并行小文件只写独立序号，出错后等待同组清理且不启动后续组', () async {
    inputs = {};
    final list = <ReleaseItem>[];
    for (var i = 0; i < 9; i++) {
      final name = 'service$i';
      final bytes = Uint8List(32771)..last = i;
      inputs[name] = await File('${sandbox.path}/$name').writeAsBytes(bytes);
      list.add(ReleaseItem(
          name: name,
          fileName: 'app.bin',
          size: bytes.length,
          template: 'custom',
          version: 'v1',
          sha256: sha256.convert(bytes).toString()));
    }
    manifest = ReleaseManifest(
        project: '批量', projectId: '1' * 32, version: 'v1', items: list);
    final saved = await stage();
    expect(saved.files.keys, orderedEquals(inputs.keys));
    for (final (i, entry) in saved.files.entries.indexed) {
      expect(await entry.value.readAsBytes(),
          await inputs[entry.key]!.readAsBytes());
      expect(entry.value.parent.path, endsWith('${Platform.pathSeparator}$i'));
    }
    await saved.close();
    await inputs['service1']!.writeAsString('too short');
    var bytes = 0;
    await expectLater(stage(onCopied: (n) => bytes = n), throwsFormatException);
    expect(bytes, lessThanOrEqualTo(3 * 32771));
    expect(temp.listSync(), isEmpty);
  });

  for (final at in ['开始前', '复制中', '校验前']) {
    test('暂存$at取消时不返回残缺包也不遗留副本', () async {
      final stop = Completer<void>();
      if (at == '开始前') stop.complete();
      var copied = 0;
      await expectLater(
          stage(
              cancel: stop.future,
              onCopied: (n) {
                copied = n;
                if (!stop.isCompleted && (at == '复制中' || n == size)) {
                  stop.complete();
                }
              }),
          throwsA(isA<FormatException>()
              .having((e) => e.message, '原因', contains('取消'))));
      if (at == '开始前') expect(copied, 0);
      if (at == '复制中') expect(copied, inExclusiveRange(0, size));
      if (at == '校验前') expect(copied, size);
      expect(temp.listSync(), isEmpty);
      expect(inputs.values.every((f) => f.existsSync()), isTrue);
    });
  }
}
