import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/server_upload.dart';

Future<Directory> _temp() async {
  final dir = await Directory.systemTemp.createTemp('rd-upload-');
  addTearDown(() => dir.delete(recursive: true));
  return Directory(await dir.resolveSymbolicLinks());
}

// files 模式只允许口令认证和根目录隔离的 SFTP，无终端或远端命令。
Future<Future<ServerSession> Function()> _fixture(
    String python, Directory home) async {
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
  return () async {
    final session = await const ServerTransport().open(host,
        Auth(config['password']), (fp) async => fp == config['fingerprint']);
    addTearDown(session.close);
    expect(serverHasSftp(session), isTrue);
    expect(serverHasTerminal(session), isFalse);
    return session;
  };
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  group('仅 SFTP 批量上传回环', () {
    late Directory home, local, remote;
    late Future<ServerSession> Function() connect;
    late ServerSession session;
    late String directory;
    const a = 'a 中文.txt', b = 'b.bin', c = 'c.bin';
    final samples = {
      a: utf8.encode('独立回环测试\n'),
      b: List<int>.generate(256 * 1024 + 19, (i) => i % 251),
      c: [0, 255, 1, 2]
    };
    File source(String name) => File('${local.path}/$name');
    File target(String name) => File('${remote.path}/$name');
    Future<List<String>> names() => remote
        .list(followLinks: false)
        .map((entry) => entry.path.split(Platform.pathSeparator).last)
        .toList();

    setUp(() async {
      local = await _temp();
      home = await _temp();
      remote = await Directory('${home.path}/drop').create();
      for (final entry in samples.entries) {
        await source(entry.key).writeAsBytes(entry.value);
      }
      connect = await _fixture(python!, home);
      session = await connect();
      directory = (await session.list('/drop')).path;
      expect(directory, '/drop');
    });

    Future<ServerUploadBatch> prepare(List<String> files) =>
        ServerUploadBatch.prepare(
            session: session as ServerUploadSession,
            directory: directory,
            files: files.map(source).toList(),
            cancel: ServerTransferCancel());
    Future<void> run(ServerUploadBatch batch,
        {ServerTransferCancel? cancel, void Function()? changed}) async {
      await batch.run(
          cancel: cancel ?? ServerTransferCancel(),
          isCurrent: () => serverHasSftp(session),
          onChanged: changed ?? () {});
    }

    Future<void> verify(ServerUploadBatch batch, int i, String name) async {
      final row = batch.items[i];
      final bytes = samples[name]!;
      final hash = sha256.convert(bytes).toString();
      expect(row.state, ServerUploadState.saved, reason: row.message);
      expect(row.name, name);
      expect(row.size, bytes.length);
      expect(row.sha256, hash);
      expect(row.result!.path, '/drop/$name');
      expect(row.result!.sha256, hash);
      expect(await source(name).readAsBytes(), bytes);
      expect(await target(name).readAsBytes(), bytes);
      if (!Platform.isWindows) {
        expect((await target(name).stat()).mode & 0x1ff, 0x180);
      }
    }

    Future<void> verifyConnections([int count = 1]) async {
      expect(await File('${home.path}/events').readAsLines(), [
        for (var i = 0; i < count; i++) ...['connect', 'password', 'sftp']
      ]);
    }

    test('预检拒绝同名、链接和空文件，确认后出现冲突也不覆盖，复核后只重试未成功项', () async {
      final denied = throwsA(isA<ServerTransferFailure>());
      await target(b).writeAsString('keep');
      await expectLater(prepare([a, b, c]), denied);
      expect(await target(b).readAsString(), 'keep');
      expect(await names(), [b]);
      await target(b).rename(target('kept').path);
      await source('empty').create();
      await expectLater(prepare(['empty']), denied);
      await expectLater(prepare([a, a]), denied);
      if (!Platform.isWindows) {
        await Link(source('alias').path).create(a);
        await expectLater(prepare(['alias']), denied);
        await Link(target(c).path).create('kept');
        await expectLater(prepare([c]), denied);
        expect(await Link(target(c).path).target(), 'kept');
        await Link(target(c).path).delete();
      }
      final batch = await prepare([a, b, c]);
      expect(await names(), ['kept']);
      // 模拟另一个写入者在确认后、首件上传时占用下一件的目标名。
      var raced = false;
      await run(batch, changed: () {
        final row = batch.items.first;
        if (!raced && row.message == '上传' && row.done > 0) {
          raced = true;
          target(b).writeAsStringSync('other');
        }
      });
      expect(raced, isTrue);
      expect(batch.items.map((i) => i.state), [
        ServerUploadState.saved,
        ServerUploadState.failed,
        ServerUploadState.waiting,
      ]);
      await verify(batch, 0, a);
      expect(await target(b).readAsString(), 'other');
      expect(await names(), unorderedEquals(['kept', a, b]));

      // 只在测试夹具本机将冲突文件另存。原件已存在，重复提交通不过 SFTP 检查。
      await target(b).rename(target('other').path);
      await run(batch);
      await verify(batch, 0, a);
      await verify(batch, 1, b);
      await verify(batch, 2, c);
      expect(await target('kept').readAsString(), 'keep');
      expect(await target('other').readAsString(), 'other');
      expect(await names(), unorderedEquals(['kept', 'other', a, b, c]));
      await verifyConnections();
    });

    test('同大小同修改时间的本地替换与上传后的同长度暂存篡改均不发布', () async {
      final file = source(c);
      final stamp = DateTime.utc(2024);
      await file.setLastModified(stamp);
      final changed = await prepare([c, a]);
      await file.writeAsBytes([9, 8, 7, 6]);
      await file.setLastModified(stamp);
      expect(await file.length(), changed.items.first.size);
      await run(changed);
      expect(changed.items.first.state, ServerUploadState.failed);
      expect(changed.items.last.state, ServerUploadState.waiting);
      expect(await names(), isEmpty);
      expect(await file.readAsBytes(), [9, 8, 7, 6]);

      final damaged = await prepare([b, a]);
      var modified = false;
      await run(damaged, changed: () {
        final row = damaged.items.first;
        if (!modified && row.message == '上传' && row.done == row.size) {
          final staging = remote.listSync().whereType<Directory>().single;
          final part = File('${staging.path}/payload.part');
          final bytes = List<int>.of(samples[b]!)..[0] ^= 1;
          part.writeAsBytesSync(bytes, flush: true);
          modified = true;
        }
      });
      expect(modified, isTrue);
      expect(damaged.items.first.state, ServerUploadState.failed);
      expect(damaged.items.last.state, ServerUploadState.waiting);
      expect(await source(b).readAsBytes(), samples[b]);
      expect(await names(), isEmpty);
      await verifyConnections();
    });

    test('校验读完最后一块后暂存内容被等长改写，仍须在提交前拒绝', () async {
      final batch = await prepare([b, a]);
      var modified = false;
      await run(batch, changed: () {
        final row = batch.items.first;
        if (!modified && row.message == '校验' && row.done == row.size) {
          final staging = remote.listSync().whereType<Directory>().single;
          final part = File('${staging.path}/payload.part');
          final stamp = part.lastModifiedSync();
          final bytes = part.readAsBytesSync();
          bytes[0] ^= 1;
          part.writeAsBytesSync(bytes, flush: true);
          part.setLastModifiedSync(stamp);
          modified = bytes.length == row.size;
        }
      });
      expect(modified, isTrue);
      expect(batch.items.first.state, ServerUploadState.failed);
      expect(batch.items.last.state, ServerUploadState.waiting);
      expect(await names(), isEmpty);
      expect(await source(b).readAsBytes(), samples[b]);
      await verifyConnections();
    });

    test('源文件已打开后才被改写时，拒绝发送变化的分段', () async {
      final batch = await prepare([b, c]);
      var changed = false;
      var sent = 0;
      await run(batch, changed: () {
        final row = batch.items.first;
        if (row.message != '上传') return;
        sent = row.done;
        if (changed || sent != 0) return;
        final file = source(b);
        final stamp = file.lastModifiedSync();
        final data = file.readAsBytesSync()..[0] ^= 1;
        file.writeAsBytesSync(data, flush: true);
        file.setLastModifiedSync(stamp);
        changed = true;
      });
      expect(changed, isTrue);
      expect(sent, 0);
      expect(batch.items.first.state, ServerUploadState.failed);
      expect(batch.items.first.message, contains('未传出变化的分段'));
      expect(batch.items.last.state, ServerUploadState.waiting);
      expect(await names(), isEmpty);
      await verifyConnections();
    }, skip: Platform.isWindows);

    test('首块后撤销授权不再发送，预检后将目标目录改成链接也不能上传', () async {
      final batch = await prepare([b, a]);
      var trusted = true;
      var blocks = 0;
      await run(batch,
          cancel: ServerTransferCancel(beforeSave: () async => trusted),
          changed: () {
        final row = batch.items.first;
        if (row.message == '上传' && row.done > 0) {
          blocks++;
          trusted = false;
        }
      });
      expect(blocks, 1);
      expect(batch.items.first.state, ServerUploadState.failed);
      expect(batch.items.last.state, ServerUploadState.waiting);
      expect(await names(), isEmpty);
      if (!Platform.isWindows) {
        final swapped = await prepare([c, a]);
        final destination = await remote.rename('${home.path}/moved');
        final alias = await Link(remote.path).create('moved');
        await run(swapped);
        expect(swapped.items.first.state, ServerUploadState.failed);
        expect(swapped.items.last.state, ServerUploadState.waiting);
        expect(await alias.target(), 'moved');
        expect(await destination.list().isEmpty, isTrue);
      }
      await verifyConnections();
    });

    test('分块上传中取消后清理临时文件，保留已上传文件并可安全重试', () async {
      final batch = await prepare([a, b, c]);
      final cancel = ServerTransferCancel();
      await run(batch, cancel: cancel, changed: () {
        final row = batch.items[1];
        if (row.message == '上传' && row.done > 0 && row.done < row.size) {
          cancel.cancel();
        }
      });
      expect(cancel.cancelled, isTrue);
      expect(batch.items[1].state, ServerUploadState.cancelled);
      expect(batch.items[2].state, ServerUploadState.waiting);
      await verify(batch, 0, a);
      expect(await names(), [a]);
      await run(batch);
      await verify(batch, 0, a);
      await verify(batch, 1, b);
      await verify(batch, 2, c);
      expect(await names(), unorderedEquals([a, b, c]));
      await verifyConnections();
    });

    test('传输中真实断开 SFTP，未核实项不自动再发，重连后仅提交新确认的剩余项', () async {
      final batch = await prepare([a, b, c]);
      var closed = false;
      await run(batch, changed: () {
        final row = batch.items[1];
        if (!closed &&
            row.message == '上传' &&
            row.done > 0 &&
            row.done < row.size) {
          closed = true;
          session.close();
        }
      });
      expect(closed, isTrue);
      await session.done.timeout(const Duration(seconds: 5));
      expect(batch.items[1].state, ServerUploadState.uncertain);
      expect(batch.items[2].state, ServerUploadState.waiting);
      await verify(batch, 0, a);
      expect(await target(b).exists(), isFalse);
      expect(await target(c).exists(), isFalse);
      final before = await names();
      expect(before, contains(a));
      expect(before.where((s) => s.startsWith('.releasedeck-sftp-')),
          hasLength(1));
      await run(batch);
      expect(batch.items[1].state, ServerUploadState.uncertain);
      expect(await names(), unorderedEquals(before));

      session = await connect();
      final observed = (await session.list('/drop')).files;
      expect(observed.map((file) => file.name), unorderedEquals(before));
      final remaining = await prepare([c]);
      await run(remaining);
      await verify(remaining, 0, c);
      expect(await names(), unorderedEquals([...before, c]));
      expect(await source(b).readAsBytes(), samples[b]);
      await verifyConnections(2);
    });
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);
}
