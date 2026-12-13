import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_checksum.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';

Future<ServerSession> _open(String python, Directory home) async {
  final process = await Process.start(python,
      ['-I', 'test/server_capabilities_fixture.py', home.path, 'files']);
  final errors = process.stderr.transform(utf8.decoder).join();
  addTearDown(() async {
    await process.stdin.close();
    final code = await process.exitCode.timeout(const Duration(seconds: 5),
        onTimeout: () {
      process.kill();
      return -1;
    });
    if (code != 0) fail(await errors);
  });
  final line = await process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .first
      .timeout(const Duration(seconds: 10));
  final config = jsonDecode(line) as Map<String, dynamic>;
  final host = ServerHost(
      id: '1' * 32,
      name: '回环',
      user: 'test',
      host: '127.0.0.1',
      port: config['port']);
  final session = await const ServerTransport().open(host,
      Auth(config['password']), (fp) async => fp == config['fingerprint']);
  addTearDown(session.close);
  expect(serverHasSftp(session), isTrue);
  expect(serverHasTerminal(session), isFalse);
  expect(session, isA<ServerChecksumSession>());
  return session;
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  group('只读 SFTP 回环 SHA-256', () {
    const name = 'PRIVATE 中文包.bin';
    final bytes = Uint8List(1024 * 1024 + 19);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = (i * 37 + (i >> 9)) % 251;
    }
    final digest = sha256.convert(bytes).toString();
    final failure = isA<ServerChecksumFailure>()
        .having((e) => e.message, '固定提示', isNot(contains('PRIVATE')));
    final denied = throwsA(failure);
    final stale = throwsA(failure.having((e) => e.message, '快照失效',
        const ServerChecksumFailure.changed().message));
    final cancelled = throwsA(failure.having((e) => e.message, '主动取消',
        const ServerChecksumFailure.cancelled().message));
    late Directory home, local;
    late ServerSession session;
    late List<ServerFile> listing;
    final localFiles = <String>[];
    File sample(String path) => File('${home.path}/$path');
    ServerFile entry(String path) => listing.singleWhere((f) => f.name == path);

    Future<String> read(ServerFile file,
        {bool Function()? current,
        ServerTransferCancel? cancel,
        ServerTransferProgress? progress}) {
      // IOOverrides.createFile 也会截获打开已有文件或只构造路径的操作。
      // 除测试运行器及已构建的本机核心外，不允许核对逻辑访问其他本机路径。
      final worker = File(
          '.dart_tool/rd-test-core/ReleaseDeckCore${Platform.isWindows ? ".exe" : ""}');
      final allowed = {
        worker.path,
        worker.absolute.path,
        Platform.resolvedExecutable
      };
      final owner = Zone.current;
      return IOOverrides.runZoned(
          () => Future.sync(() => (session as ServerChecksumSession).checksum(
              file,
              isCurrent: current ?? (() => true),
              cancel: cancel ?? ServerTransferCancel(),
              onProgress: progress)),
          getSystemTempDirectory: () => local,
          // 在宿主区执行真实的 lstat，参数和返回类型不变。
          fseGetType: (path, follow) {
            if (!allowed.contains(path)) localFiles.add(path);
            return owner
                .run(() => FileSystemEntity.type(path, followLinks: follow));
          },
          createFile: (path) {
            if (!allowed.contains(path)) localFiles.add(path);
            return owner.run(() => File(path));
          });
    }

    setUp(() async {
      final root = await Directory.systemTemp.createTemp('rd-sftp-checksum-');
      addTearDown(() => root.delete(recursive: true));
      home = await Directory('${root.path}/server').create();
      local = await Directory('${root.path}/client').create();
      localFiles.clear();
      await sample(name).writeAsBytes(bytes);
      await sample('empty.bin').create();
      await sample('stamp.bin').writeAsString('old');
      await sample('length.bin').writeAsString('old');
      await sample('id_ed25519').writeAsString('synthetic');
      await sample('.env').writeAsString('synthetic');
      await Directory('${home.path}/.ssh').create();
      await sample('.ssh/notes.bin').writeAsString('synthetic');
      await Directory('${home.path}/other').create();
      await sample('other/item.bin').writeAsString('other');
      if (!Platform.isWindows) {
        await Link('${home.path}/alias.bin').create(name);
        await sample('swap.bin').writeAsBytes(bytes);
      }
      session = await _open(python!, home);
      listing = (await session.list('.')).files;
      addTearDown(() async {
        expect(localFiles, isEmpty);
        expect(await local.list().isEmpty, isTrue);
        expect(await sample('events').readAsLines(),
            ['connect', 'password', 'sftp']);
      });
    });

    test('空文件与跨多块二进制逐字节核对，进度单调，原文件和目录不变', () async {
      final empty = entry('empty.bin'), binary = entry(name);
      checkServerChecksum(empty);
      checkServerChecksum(binary);
      final updates = <(int, int, String)>[];
      void progress(int done, int total, String phase) =>
          updates.add((done, total, phase));
      expect(await read(empty, progress: progress),
          sha256.convert(const <int>[]).toString());
      expect(updates, isNotEmpty);
      expect(updates.every((p) => p == (0, 0, '校验')), isTrue);
      updates.clear();
      expect(await read(binary, progress: progress), digest);
      expect(updates.first, (0, bytes.length, '校验'));
      expect(updates.last, (bytes.length, bytes.length, '校验'));
      expect(updates.any((p) => p.$1 > 0 && p.$1 < bytes.length), isTrue);
      var previous = 0;
      for (final (done, total, phase) in updates) {
        expect(done, inInclusiveRange(previous, bytes.length));
        expect(total, bytes.length);
        expect(phase, '校验');
        previous = done;
      }
      expect(await sample(name).readAsBytes(), bytes);
      expect(await sample('empty.bin').length(), 0);
      expect((await session.list('.')).files.map((f) => f.path),
          listing.map((f) => f.path));
    });

    test('仅接受当前列表的真实对象，同长度同时间替换也要重新列目录', () async {
      final original = entry('stamp.bin');
      final forged = ServerFile(
          name: original.name,
          path: original.path,
          mode: original.mode,
          modified: original.modified,
          size: original.size,
          uid: original.uid,
          gid: original.gid);
      checkServerChecksum(forged);
      await expectLater(read(forged), stale);
      expect(
          await read(original), sha256.convert(utf8.encode('old')).toString());
      final f = sample(original.name);
      final stamp = await f.lastModified();
      final next = await sample('next.bin').writeAsString('new');
      await next.setLastModified(stamp);
      await next.rename(f.path);
      expect(await f.length(), original.size);
      expect((await f.lastModified()).millisecondsSinceEpoch ~/ 1000,
          original.modified);
      await expectLater(read(original), stale);
      final unchanged = entry(name);
      listing = (await session.list('.')).files;
      await expectLater(read(unchanged), stale);
      expect(await read(entry(name)), digest);
      expect(await read(entry('stamp.bin')),
          sha256.convert(utf8.encode('new')).toString());
    });

    test('拒绝敏感文件、目录、链接及选中后变化的尺寸、时间和父路径', () async {
      for (final path in [
        'id_ed25519',
        '.env',
        'other',
        if (!Platform.isWindows) 'alias.bin',
      ]) {
        expect(() => checkServerChecksum(entry(path)), denied);
        await expectLater(read(entry(path)), denied);
      }
      final resized = sample('length.bin');
      final stamp = await resized.lastModified();
      await resized.writeAsString('longer');
      await resized.setLastModified(stamp);
      await expectLater(read(entry('length.bin')), stale);
      final updated = sample('stamp.bin');
      await updated.setLastModified(
          (await updated.lastModified()).subtract(const Duration(seconds: 10)));
      await expectLater(read(entry('stamp.bin')), stale);
      if (!Platform.isWindows) {
        await sample('swap.bin').delete();
        await Link('${home.path}/swap.bin').create(name);
        await expectLater(read(entry('swap.bin')), stale);
        final child = (await session.list('/other')).files.single;
        await Directory('${home.path}/other').rename('${home.path}/original');
        await Link('${home.path}/other').create('original');
        await expectLater(read(child), stale);
      }
      final nested = (await session.list('/.ssh')).files.single;
      expect(() => checkServerChecksum(nested), denied);
      await expectLater(read(nested), denied);
    });

    test('已经开始读取后远端修改时间变化，完整字节仍不能作为有效核对结果', () async {
      final binary = sample(name);
      final stamp =
          (await binary.lastModified()).subtract(const Duration(seconds: 10));
      var changed = false;
      await expectLater(
          read(entry(name), progress: (done, total, _) {
            if (!changed && done > 0 && done < total) {
              // 仅改动夹具内文件的时间，不改长度、内容或客户端目录快照。
              binary.setLastModifiedSync(stamp);
              changed = true;
            }
          }),
          stale);
      expect(changed, isTrue);
      listing = (await session.list('.')).files;
      expect(await read(entry(name)), digest);
    });

    test('取消、撤销授权或切换目录均不交付在途摘要，原连接可继续核对', () async {
      final file = entry(name);
      final stopped = ServerTransferCancel()..cancel();
      await expectLater(read(file, cancel: stopped), cancelled);
      await expectLater(read(file, current: () => false), denied);
      final cancel = ServerTransferCancel();
      await expectLater(
          read(file, cancel: cancel, progress: (done, total, _) {
            if (done > 0 && done < total) cancel.cancel();
          }),
          cancelled);
      expect(cancel.cancelled, isTrue);
      var current = true;
      await expectLater(
          read(file,
              current: () => current,
              progress: (done, total, _) {
                // 所有正文块已到，但收尾核对未完成时撤权。
                if (done == total) current = false;
              }),
          denied);
      expect(current, isFalse);
      Future<ServerDirectory>? changed;
      await expectLater(
          read(file, progress: (done, total, _) {
            if (done > 0 && done < total) changed ??= session.list('/other');
          }),
          denied);
      expect((await changed!).path, '/other');
      await expectLater(read(file), stale);
      listing = (await session.list('.')).files;
      expect(await read(entry(name)), digest);
    });
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);
}
