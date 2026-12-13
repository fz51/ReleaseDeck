import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/release_library.dart';
import 'package:releasedeck/release_manifest.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const project = Project('本地核验项目');
  late Directory root, cache;
  late ReleaseLibrary library;
  late ReleaseBundle bundle;
  late LibraryEntry entry;
  File getPackage() => File(
      '${cache.path}/${project.id}/${entry.manifest.digest}/release.rdbundle');
  File getManifest() => File(
      '${cache.path}/${project.id}/${entry.manifest.digest}/manifest.json');
  setUp(() async {
    root = await Directory.systemTemp.createTemp('rd-library-check-');
    addTearDown(() => root.delete(recursive: true));
    cache = Directory('${root.path}/cache');
    library = ReleaseLibrary(root: cache);
    final a = await File('${root.path}/api.zip').writeAsString('abc');
    final b = await File('${root.path}/web.zip').writeAsString('wxyz');
    final manifest = ReleaseManifest(
        project: project.name,
        projectId: project.id,
        version: 'v2',
        items: [
          await ReleaseItem.fromFile('api', 'v2', a),
          await ReleaseItem.fromFile('web', 'v2', b, dependsOn: ['api'])
        ]);
    bundle = await ReleaseBundle.fromFiles(manifest, {'api': a, 'web': b});
    addTearDown(bundle.close);
    await library.save(bundle);
    entry = (await library.entries(project)).single;
  });

  test('整包与逐件摘要通过，不解包、不增加缓存文件，报告只读且不替代再次open', () async {
    final before = await getPackage().readAsBytes();
    final header = await getManifest().readAsString();
    final result = await library.verify(entry);
    expect(result.ok, isTrue);
    expect(result.packageValid, isTrue);
    expect(result.actualBytes, before.length);
    expect(result.items.map((row) => row.state),
        everyElement(LibraryItemState.verified));
    expect(result.items.map((row) => row.actualSha256),
        entry.manifest.items.map((item) => item.sha256));
    expect(() => result.items.clear(), throwsUnsupportedError);
    expect(entry.bytes, 7);
    expect(await getPackage().readAsBytes(), before);
    expect(await getManifest().readAsString(), header);
    expect(await getManifest().parent.list().length, 2);
    before.last ^= 1;
    await getPackage().writeAsBytes(before, flush: true);
    await expectLater(library.open(entry), throwsFormatException,
        reason: '旧报告不能授权使用随后被改写的缓存');
  });

  test('等长篡改只标记实际错误制品，不能把同版本同长度当作可用', () async {
    final bytes = await getPackage().readAsBytes();
    bytes.last ^= 1;
    await getPackage().writeAsBytes(bytes, flush: true);
    expect((await library.entries(project)).single.missing, isFalse);
    final result = await library.verify(entry);
    expect(result.packageValid, isTrue);
    expect(result.ok, isFalse);
    expect(result.items.first.state, LibraryItemState.verified);
    expect(result.items.last.state, LibraryItemState.digestMismatch);
    expect(result.items.last.actualSha256,
        isNot(entry.manifest.items.last.sha256));
  });

  test('缺包、逐件预计范围缺失或长度不足，以及尾随字节均阻断', () async {
    final bytes = await getPackage().readAsBytes();
    final offset = 40 + utf8.encode(jsonEncode(entry.manifest.toJson())).length;
    await getPackage()
        .writeAsBytes(bytes.sublist(0, offset + 3 + 2), flush: true);
    var result = await library.verify(entry);
    expect(result.ok, isFalse);
    expect(result.items.first.state, LibraryItemState.unchecked);
    expect(result.items.last.state, LibraryItemState.lengthMismatch);
    expect(result.items.last.availableBytes, 2);
    await getPackage().writeAsBytes(bytes.sublist(0, offset + 3), flush: true);
    result = await library.verify(entry);
    expect(result.items.last.state, LibraryItemState.missing);
    await getPackage().writeAsBytes([...bytes, 0], flush: true);
    result = await library.verify(entry);
    expect(result.ok, isFalse);
    expect(result.items.every((row) => row.state != LibraryItemState.verified),
        isTrue);
    await getPackage().delete();
    result = await library.verify(entry);
    expect(result.items.map((row) => row.state),
        everyElement(LibraryItemState.missing));
    expect(result.message, contains('缺失'));
  });

  test('包头、清单摘要、清单内容错误不能提供任何已通过制品', () async {
    final original = await getPackage().readAsBytes();
    for (final index in [0, 8, 40]) {
      final bytes = List<int>.of(original)..[index] ^= 1;
      await getPackage().writeAsBytes(bytes, flush: true);
      final result = await library.verify(entry);
      expect(result.packageValid, isFalse);
      expect(result.items.map((row) => row.state),
          everyElement(LibraryItemState.unavailable));
      expect(result.message, isNot(contains(root.path)));
    }
  });

  test('sidecar变化、跨库操作和包链接不取得核验权限，不触碰库外文件', () async {
    final other = ReleaseLibrary(root: Directory('${root.path}/other'));
    await expectLater(other.verify(entry), throwsFormatException);
    if (!Platform.isWindows) {
      final outside =
          await File('${root.path}/outside').writeAsString('PRIVATE fixture');
      await getPackage().delete();
      await Link(getPackage().path).create(outside.path);
      final report = await library.verify(entry);
      expect(report.ok, isFalse);
      expect(report.items.map((row) => row.state),
          everyElement(LibraryItemState.unavailable));
      expect(await outside.readAsString(), 'PRIVATE fixture');
      await expectLater(
          library.remove(entry), throwsA(isA<FileSystemException>()));
    }
    await getManifest().writeAsString('{}');
    await expectLater(library.verify(entry), throwsFormatException);
  });

  test('取消与错误完成的取消信号不交付成功报告，也不污染下一次检查', () async {
    await expectLater(
        library.verify(entry, cancel: Future<void>.value()),
        throwsA(
            isA<FormatException>().having((e) => e.message, '取消', '操作已取消')));
    final stop = Completer<void>();
    final checked = expectLater(
        library.verify(entry, cancel: stop.future), throwsFormatException);
    stop.completeError(StateError('PRIVATE cancellation'));
    await checked;
    expect((await library.verify(entry)).ok, isTrue);
  });
}
