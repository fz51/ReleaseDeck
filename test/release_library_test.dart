import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/release_library.dart';
import 'package:releasedeck/release_manifest.dart';

void main() {
  const project = Project('支付平台');
  late Directory work, root;
  late ReleaseLibrary library;
  late File source;
  late ReleaseBundle bundle;
  Directory location(ReleaseManifest plan) =>
      Directory('${root.path}/${plan.projectId}/${plan.digest}');
  File package(ReleaseManifest plan) =>
      File('${location(plan).path}/release.rdbundle');
  File header(ReleaseManifest plan) =>
      File('${location(plan).path}/manifest.json');
  Future<ReleaseBundle> prepare(String version) async {
    final item = await ReleaseItem.fromFile('api', 'v1', source);
    final plan = ReleaseManifest(
        project: project.name,
        projectId: project.id,
        version: version,
        items: [item]);
    final result = await ReleaseBundle.fromFiles(plan, {'api': source});
    addTearDown(result.close);
    return result;
  }

  setUp(() async {
    work = await Directory.systemTemp.createTemp('release-library-');
    addTearDown(() => work.delete(recursive: true));
    root = Directory('${work.path}/私有目录/库');
    library = ReleaseLibrary(root: root);
    source = await File('${work.path}/应用.zip').writeAsString('abc');
    bundle = await prepare('v1');
  });

  test('导入暂存、版本库和版本副本只允许本人访问，导出文件权限为0600', () async {
    if (Platform.isWindows) return;
    final imported = bundle.files.values.single.parent.parent;
    await library.save(bundle);
    final dir = location(bundle.manifest);
    for (final current in [imported, root, dir.parent, dir]) {
      expect(current.statSync().mode & 0x1ff, 0x1c0);
    }
    expect(package(bundle.manifest).statSync().mode & 0x1ff, 0x180);
    final reopened =
        await library.open((await library.entries(project)).single);
    addTearDown(reopened.close);
    expect(reopened.files.values.single.parent.parent.statSync().mode & 0x1ff,
        0x1c0);
  });

  test('已存在的宽权限库可导出但拒绝覆盖和修权，保留旧数据', () async {
    if (!Platform.isLinux && !Platform.isMacOS) return;
    await library.save(bundle);
    final data = package(bundle.manifest);
    final previous = await data.readAsBytes();
    for (final dir in [
      location(bundle.manifest),
      location(bundle.manifest).parent,
      root
    ]) {
      expect((await Process.run('chmod', ['0755', dir.path])).exitCode, 0);
      await expectLater(library.save(bundle), throwsFormatException);
      expect(dir.statSync().mode & 0x1ff, 0x1ed);
      expect(await data.readAsBytes(), previous);
      expect((await library.entries(project)).single.manifest.digest,
          bundle.manifest.digest);
      expect((await Process.run('chmod', ['0700', dir.path])).exitCode, 0);
    }
  });

  test('只在主动保存时落盘，重开保持项目隔离和独立副本，不持久化本机路径', () async {
    expect(await library.entries(project), isEmpty);
    expect(await root.exists(), isFalse);
    await library.save(bundle);
    await bundle.close();
    await source.delete();
    final restarted = ReleaseLibrary(root: root);
    final entry =
        (await restarted.entries(Project('支付改名', id: project.id))).single;
    expect(entry.manifest.digest, bundle.manifest.digest);
    expect(entry.missing, isFalse);
    expect(
        await restarted.entries(Project(project.name, id: '1' * 32)), isEmpty);
    expect(await header(entry.manifest).readAsString(),
        jsonEncode(entry.manifest));
    expect(
        utf8.decode(await package(entry.manifest).readAsBytes(),
            allowMalformed: true),
        isNot(contains(work.path)));
    final opened = await restarted.open(entry);
    addTearDown(opened.close);
    await restarted.remove(entry);
    expect(await restarted.entries(project), isEmpty);
    expect(await opened.files['api']!.readAsString(), 'abc');
    await expectLater(restarted.open(entry), throwsFormatException);
  });

  test('同一摘要只存一份，缺失可重存，长度错误可删除', () async {
    await library.save(bundle);
    await library.save(bundle);
    final saved = (await library.entries(project)).single;
    await package(saved.manifest).delete();
    final missing = (await library.entries(project)).single;
    expect(missing.missing, isTrue);
    await expectLater(library.open(missing), throwsFormatException);
    await library.save(bundle);
    final repaired = (await library.entries(project)).single;
    expect(repaired.missing, isFalse);
    final reopened = await library.open(repaired);
    addTearDown(reopened.close);
    await package(saved.manifest).writeAsString('cut');
    final truncated = (await library.entries(project)).single;
    expect(truncated.missing, isTrue);
    await expectLater(library.open(truncated), throwsFormatException);
    await library.remove(truncated);
    expect(await library.entries(project), isEmpty);
    expect(await source.readAsString(), 'abc');
  });

  test('保存时重新校验，失败不损坏既有缓存，不留下半成品', () async {
    await library.save(bundle);
    final entry = (await library.entries(project)).single;
    await bundle.files['api']!.writeAsString('xyz');
    await expectLater(library.save(bundle), throwsFormatException);
    final reopened = await library.open(entry);
    addTearDown(reopened.close);
    expect(await reopened.files['api']!.readAsString(), 'abc');
    expect(await location(entry.manifest).parent.list().length, 1);
  });

  test('等长篡改和置换为其他合法包均不能打开，单份清单损坏不影响其他版本', () async {
    final second = await prepare('v2');
    await library.save(bundle);
    await library.save(second);
    await header(bundle.manifest).setLastModified(DateTime(2020));
    final list = await library.entries(project);
    expect(list.map((e) => e.manifest.version), ['v2', 'v1']);
    final file = package(bundle.manifest);
    final edited = await file.readAsBytes();
    edited.last ^= 1;
    await file.writeAsBytes(edited);
    await expectLater(library.open(list.last), throwsFormatException);
    await package(second.manifest).copy(file.path);
    await expectLater(library.open(list.last), throwsFormatException);
    await header(bundle.manifest).writeAsString(jsonEncode(second.manifest));
    expect((await library.entries(project)).single.manifest.digest,
        second.manifest.digest);
    await expectLater(library.remove(list.last), throwsFormatException);
    expect(await file.exists(), isTrue);
  });

  test('同一份清单并行保存仍只显示一个版本', () async {
    await Future.wait(
        [library.save(bundle), ReleaseLibrary(root: root).save(bundle)]);
    final entry = (await library.entries(project)).single;
    final reopened = await library.open(entry);
    addTearDown(reopened.close);
    expect(await reopened.files['api']!.readAsString(), 'abc');
  });

  test('拒绝跨库删除、路径穿越和夹杂额外文件的目录', () async {
    await library.save(bundle);
    final entry = (await library.entries(project)).single;
    final other = ReleaseLibrary(root: Directory('${work.path}/其他库'));
    await other.save(bundle);
    await expectLater(other.remove(entry), throwsFormatException);
    await expectLater(other.open(entry), throwsFormatException);
    await expectLater(library.entries(const Project('非法', id: '../outside')),
        throwsFormatException);
    final unknown =
        await File('${location(entry.manifest).path}/keep').writeAsString('保留');
    await expectLater(
        library.remove(entry), throwsA(isA<FileSystemException>()));
    expect(await unknown.readAsString(), '保留');
    expect(await package(entry.manifest).exists(), isTrue);
    expect(await other.entries(project), hasLength(1));
  });

  test('不跟随根目录、项目目录或制品链接，不删除库外对象', () async {
    await library.save(bundle);
    final entry = (await library.entries(project)).single;
    final file = package(entry.manifest);
    await file.delete();
    final link = await Link(file.path).create(source.path);
    expect((await library.entries(project)).single.missing, isTrue);
    await expectLater(
        library.remove(entry), throwsA(isA<FileSystemException>()));
    await expectLater(
        library.save(bundle), throwsA(isA<FileSystemException>()));
    await expectLater(library.open(entry), throwsFormatException);
    expect(await source.readAsString(), 'abc');
    await link.delete();
    await library.save(bundle);
    final current = (await library.entries(project)).single;
    final projectDir = location(entry.manifest).parent;
    final moved = await projectDir.rename('${work.path}/outside');
    await Link(projectDir.path).create(moved.path);
    await expectLater(
        library.remove(current), throwsA(isA<FileSystemException>()));
    await expectLater(
        library.open(current), throwsA(isA<FileSystemException>()));
    await expectLater(
        library.save(bundle), throwsA(isA<FileSystemException>()));
    expect(await file.exists(), isTrue);
    final alias = await Link('${work.path}/alias').create(root.path);
    final other = ReleaseLibrary(root: Directory('${alias.path}/'));
    await expectLater(
        other.entries(project), throwsA(isA<FileSystemException>()));
  }, skip: Platform.isWindows);

  test('取消保存、重存或提取都不改变库中已有版本', () async {
    Future<void> abort(bool saving) async {
      final signal = Completer<void>();
      final visible = <int>[];
      void copied(int bytes) {
        visible.add(bytes);
        if (!signal.isCompleted) signal.complete();
      }

      final op = saving
          ? library.save(bundle, cancel: signal.future, onCopied: copied)
          : library.open((await library.entries(project)).single,
              cancel: signal.future, onCopied: copied);
      await expectLater(
          op,
          throwsA(isA<FormatException>()
              .having((e) => e.message, '取消提示', '操作已取消')));
      expect(visible, [bundle.manifest.payloadBytes]);
    }

    await abort(true);
    expect(await library.entries(project), isEmpty);
    await library.save(bundle);
    final oldFile = await package(bundle.manifest).readAsBytes();
    final oldHeader = await header(bundle.manifest).readAsBytes();
    await abort(true);
    await abort(false);
    expect(await package(bundle.manifest).readAsBytes(), oldFile);
    expect(await header(bundle.manifest).readAsBytes(), oldHeader);
    expect(location(bundle.manifest).parent.listSync(), hasLength(1));
    final report =
        await library.verify((await library.entries(project)).single);
    expect(report.packageValid, isTrue);
  });
}
