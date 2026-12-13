import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_checksum.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/server_preview.dart';
import 'package:releasedeck/transport_failure.dart';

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
      name: '项目回环',
      user: 'test',
      host: '127.0.0.1',
      port: config['port']);
  final session = await const ServerTransport().open(host,
      Auth(config['password']), (fp) async => fp == config['fingerprint']);
  addTearDown(session.close);
  expect(serverHasSftp(session), isTrue);
  expect(serverHasTerminal(session), isFalse);
  expect(session, isA<ServerTargetSession>());
  return session;
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  group('项目入口只读 SFTP 回环', () {
    const root = '/apps/site', other = '/apps/other';
    const note = '部署样本\n', otherNote = '另一目录\n';
    final denied = throwsA(isA<TransportFailure>()
        .having((e) => e.message, '安全提示', isNot(contains('PRIVATE'))));
    late Directory home;
    late ServerSession session;
    late ServerTargetSession targets;
    File sample(String path) => File('${home.path}$path/notes.txt');
    Future<ServerDirectory> open(String path) =>
        targets.listTarget(path, isCurrent: () => true);
    ServerFile entry(ServerDirectory d) =>
        d.files.singleWhere((f) => f.name == 'notes.txt');
    Future<String> preview(ServerFile f) =>
        (session as ServerPreviewSession).preview(f);
    Future<String> checksum(ServerFile f) => (session as ServerChecksumSession)
        .checksum(f, isCurrent: () => true, cancel: ServerTransferCancel());

    setUp(() async {
      home = await Directory.systemTemp.createTemp('rd-target-');
      addTearDown(() => home.delete(recursive: true));
      await Directory('${home.path}$root/releases').create(recursive: true);
      await Directory('${home.path}$other').create();
      await sample(root).writeAsString(note);
      await sample(other).writeAsString(otherNote);
      session = await _open(python!, home);
      targets = session as ServerTargetSession;
      addTearDown(() async {
        expect(await File('${home.path}/events').readAsLines(),
            ['connect', 'password', 'sftp']);
        expect(await sample(root).readAsString(), note);
        expect(await sample(other).readAsString(), otherNote);
      });
    });

    test('按 SFTP 主目录展开 ~/ 和绝对路径，只有当前列表原条目可预览及核对摘要', () async {
      final first = await open('~$root');
      expect(first.path, root);
      expect(first.files.map((f) => f.path),
          ['$root/releases', '$root/notes.txt']);
      expect(first.files.first.directory, isTrue);
      final original = entry(first);
      expect(await preview(original), note);
      expect(await checksum(original),
          sha256.convert(utf8.encode(note)).toString());
      final forged = ServerFile(
          path: original.path,
          name: original.name,
          size: original.size,
          mode: original.mode,
          uid: original.uid,
          gid: original.gid,
          modified: original.modified);
      await expectLater(preview(forged), denied);
      await expectLater(checksum(forged), denied);
      final second = await open(root);
      expect(second.path, root);
      await expectLater(preview(original), denied);
      await expectLater(checksum(original), denied);
      expect(await preview(entry(second)), note);
      final normal = await session.list(other);
      await expectLater(preview(entry(second)), denied);
      expect(await preview(entry(normal)), otherNote);
    });

    test('越界和未授权请求不动当前列表，目录缺失、普通文件及各段链接均拒绝', () async {
      final current = entry(await session.list(other));
      for (final path in [
        '.',
        '/',
        '~/',
        'apps/site',
        '~/../apps/site',
        '/apps/../apps/site',
        '/apps//site',
        '/apps/./site',
        '/apps/site\nPRIVATE',
        '/apps\\site',
      ]) {
        await expectLater(open(path), denied, reason: path);
      }
      await expectLater(
          targets.listTarget(root, isCurrent: () => false), denied);
      expect(await preview(current), otherNote);
      await expectLater(open('/apps/PRIVATE-missing'), denied);
      await expectLater(open('$root/notes.txt'), denied);
      if (!Platform.isWindows) {
        await Link('${home.path}/alias').create('apps');
        await Link('${home.path}/apps/shortcut').create('site');
        await expectLater(open('/alias/site'), denied);
        await expectLater(open('~/apps/shortcut'), denied);
      }
      expect(await preview(entry(await open(root))), note);
    });

    test('请求在途、交付前撤权与断开均拒绝，不发布失效条目', () async {
      var allowed = true;
      final pending = targets.listTarget('~$root', isCurrent: () => allowed);
      allowed = false;
      await expectLater(pending, denied);

      // 记录同目录一次正常读取的授权检查数，在交付前最后一次复核时撤销。
      var checkpoints = 0;
      final previous = await targets.listTarget(root, isCurrent: () {
        checkpoints++;
        return true;
      });
      expect(checkpoints, greaterThan(3));
      var calls = 0;
      await expectLater(
          targets.listTarget(root, isCurrent: () => ++calls < checkpoints),
          denied);
      expect(calls, checkpoints);
      await expectLater(preview(entry(previous)), denied);
      expect(await preview(entry(await open(root))), note);
      calls = 0;
      await expectLater(
          targets.listTarget('~$root', isCurrent: () {
            if (++calls == 3) session.close();
            return true;
          }),
          denied);
      expect(serverHasSftp(session), isFalse);
      await expectLater(open(root), denied);
    });

    test('普通浏览与项目入口互相切换，旧操作不得交付或覆盖新目录授权', () async {
      final pending = open('~$root');
      final next = session.list(other);
      await expectLater(pending, denied);
      final normal = entry(await next);
      expect(await preview(normal), otherNote);

      final stale = session.list(other);
      final fresh = open(root);
      await expectLater(stale, denied);
      final active = entry(await fresh);
      await expectLater(preview(normal), denied);
      expect(await preview(active), note);

      final earlier = open(root);
      final latest = open(other);
      await expectLater(earlier, denied);
      final verified = entry(await latest);
      await expectLater(preview(active), denied);
      expect(await checksum(verified),
          sha256.convert(utf8.encode(otherNote)).toString());
    });
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);
}
