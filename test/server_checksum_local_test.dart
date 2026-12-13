import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_checksum_local.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory home;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('rd-checksum-private-');
    home = Directory(await dir.resolveSymbolicLinks());
    addTearDown(() => home.delete(recursive: true));
  });

  File local(String name) => File(
      '${home.path}${Platform.pathSeparator}${name.replaceAll('/', Platform.pathSeparator)}');

  Matcher rejected() => throwsA(isA<FormatException>()
      .having((e) => e.source, 'source', isNull)
      .having((e) => e.message, 'message',
          allOf(isNot(contains(home.path)), isNot(contains('CANARY')))));

  Future<String> digest(ServerChecksumLocal selected) =>
      selected.digest(cancel: Completer<void>().future, isCurrent: () => true);

  test('本机普通文件和空文件使用 Go 复核，仅暴露名称和大小，不改写源文件', () async {
    for (final length in [0, 1, 65537]) {
      final data =
          Uint8List.fromList(List.generate(length, (i) => (i * 31 + 17) & 255));
      final file = await local('甲 100% #1.bin').writeAsBytes(data, flush: true);
      final selected = await ServerChecksumLocal.select(file);
      expect(selected.name, '甲 100% #1.bin');
      expect(selected.size, length);
      expect(await digest(selected), sha256.convert(data).toString());
      await selected.recheck();
      expect(await file.readAsBytes(), data);
      expect(await home.list().length, 1);
    }
  });

  test('选择和再次核对仅检查元数据，2 GiB 边界允许，超限拒绝', () async {
    final file = local('large.bin');
    final handle = await file.open(mode: FileMode.write);
    try {
      // Linux 的稀疏文件，不填充或读取 2 GiB 内容。
      await handle.truncate(2147483648);
      final selected = await ServerChecksumLocal.select(file);
      expect(selected.size, 2147483648);
      await selected.recheck();
      await handle.truncate(2147483649);
      await expectLater(selected.recheck(), rejected());
      await expectLater(ServerChecksumLocal.select(file), rejected());
    } finally {
      await handle.close();
    }
  }, skip: !Platform.isLinux);

  test('长度变化、移动及删除后不再返回本机摘要或沿用旧结果', () async {
    final file = await local('CANARY.bin').writeAsString('before');
    final first = await ServerChecksumLocal.select(file);
    await file.writeAsString('after');
    await expectLater(digest(first), rejected());
    await expectLater(first.recheck(), rejected());
    final next = await ServerChecksumLocal.select(file);
    await digest(next);
    final moved = await file.rename(local('renamed.bin').path);
    await expectLater(next.recheck(), rejected());
    await expectLater(digest(next), rejected());
    final removed = await ServerChecksumLocal.select(moved);
    await moved.delete();
    await expectLater(removed.recheck(), rejected());
    await expectLater(digest(removed), rejected());
  });

  test('等长改写并恢复修改时间仍须核对文件状态变更时间', () async {
    final file = await local('CANARY.bin').writeAsString('abc');
    await file.setLastModified(DateTime.utc(2020));
    final before = await file.stat();
    final selected = await ServerChecksumLocal.select(file);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await file.writeAsString('xyz', flush: true);
    await file.setLastModified(before.modified);
    final after = await file.stat();
    expect(after.modified, before.modified);
    expect(after.size, before.size);
    if (after.changed == before.changed) {
      markTestSkipped('当前文件系统未提供可区分本次等长改写的 changed 时间。');
      return;
    }
    await expectLater(selected.recheck(), rejected());
    await expectLater(digest(selected), rejected());
  });

  test('不存在、目录、相对路径和敏感名称均给出固定无路径错误', () async {
    await expectLater(ServerChecksumLocal.select(File(home.path)), rejected());
    await expectLater(ServerChecksumLocal.select(local('CANARY')), rejected());
    await expectLater(
        ServerChecksumLocal.select(File('relative.bin')), rejected());
    for (final name in [
      'id_rsa',
      'credentials.json',
      'keys.pem',
      '.env.production',
      '.aws/app.bin',
      '.docker/config.json',
      '.ssh/config',
      'a\u202Etxt.bin',
      'a\u200B.txt',
      'a\u061C.txt',
      'a\u2069.txt',
    ]) {
      final file = local(name);
      await file.parent.create(recursive: true);
      await file.writeAsString('CANARY');
      await expectLater(ServerChecksumLocal.select(file), rejected());
    }
    final file = await local('ok').writeAsString('CANARY');
    await expectLater(
        ServerChecksumLocal.select(local('.ssh/../ok')), rejected());
    expect(await file.readAsString(), 'CANARY');
  });

  test('拒绝末级链接、父目录链接以及选择后指向相同文件的父级别名', () async {
    final dir = await Directory('${home.path}/docs').create();
    final file = await local('docs/ok').writeAsString('abc');
    final selected = await ServerChecksumLocal.select(file);
    final leaf = await Link('${home.path}/CANARY').create(file.path);
    await expectLater(ServerChecksumLocal.select(File(leaf.path)), rejected());
    final original = await local('chosen').writeAsString('abc');
    final prior = await ServerChecksumLocal.select(original);
    await original.delete();
    await Link(original.path).create(file.path);
    await expectLater(prior.recheck(), rejected());
    await expectLater(digest(prior), rejected());
    final real = await dir.rename('${home.path}/actual');
    await Link(dir.path).create(real.path);
    await expectLater(ServerChecksumLocal.select(file), rejected());
    await expectLater(digest(selected), rejected());
    await expectLater(selected.recheck(), rejected());
    expect(await file.readAsString(), 'abc');
  }, skip: Platform.isWindows);

  test('失权、检查抛错、预先取消与执行中取消均不返回摘要', () async {
    final file = await local('CANARY.bin').writeAsString('abc');
    final selected = await ServerChecksumLocal.select(file);
    final stop = Completer<void>();
    await expectLater(
        selected.digest(cancel: stop.future, isCurrent: () => false),
        rejected());
    await expectLater(
        selected.digest(
            cancel: stop.future,
            isCurrent: () => throw FormatException('CANARY', home.path)),
        rejected());
    stop.complete();
    await expectLater(
        selected.digest(cancel: stop.future, isCurrent: () => true),
        rejected());
    final lateStop = Completer<void>();
    final job = selected.digest(cancel: lateStop.future, isCurrent: () => true);
    lateStop.complete();
    await expectLater(job, rejected());
    expect(await digest(selected), sha256.convert([97, 98, 99]).toString());
  });

  test('Go 读取后的复核发现撤权或本机变化，不向调用者交付旧摘要', () async {
    final owner = Zone.current;
    for (final action in ['revoke', 'cancel', 'change']) {
      final file = await local('ok.bin').writeAsString('abc');
      final selected = await ServerChecksumLocal.select(file);
      var active = true;
      var checks = 0;
      final stop = Completer<void>();
      final work = IOOverrides.runZoned(
        () => selected.digest(cancel: stop.future, isCurrent: () => active),
        fseGetType: (path, follow) =>
            owner.run(() => FileSystemEntity.type(path, followLinks: follow)),
        stat: (path) async {
          if (path == file.path && ++checks == 2) {
            if (action == 'revoke') {
              active = false;
            } else if (action == 'cancel') {
              stop.complete();
            } else {
              await file.writeAsString('changed');
            }
          }
          return owner.run(() => FileStat.stat(path));
        },
      );
      await expectLater(work, rejected());
      expect(checks, 2);
    }
  });
}
