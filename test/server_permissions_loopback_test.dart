import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_entries.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/server_permissions.dart';
import 'package:releasedeck/transport_failure.dart';

class _Fixture {
  _Fixture(this.home, this.client, this.host, this.password, this.fingerprint);
  final Directory home, client;
  final ServerHost host;
  final String password, fingerprint;
  File file(String path) => File('${home.path}$path');
  Future<List<String>> events() => file('/events').readAsLines();
  Future<int> mode(String path) async => (await file(path).stat()).mode & 0xfff;
  Future<int> writes([String? path]) async => (await events())
      .where((line) => path == null
          ? line.startsWith('fsetstat ')
          : line.startsWith('fsetstat $path '))
      .length;

  static Future<_Fixture> start(String python) async {
    final root =
        await Directory.systemTemp.createTemp('rd-permissions-PRIVATE-');
    addTearDown(() => root.delete(recursive: true));
    final home = await Directory('${root.path}/server').create();
    final client = await Directory('${root.path}/client').create();
    final process = await Process.start(
        python, ['-I', 'test/server_permissions_fixture.py', home.path]);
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
    return _Fixture(
        home,
        client,
        ServerHost(
            id: '1' * 32,
            name: '隔离权限',
            host: '127.0.0.1',
            user: 'test',
            port: config['port']),
        config['password'],
        config['fingerprint']);
  }

  Future<ServerSession> connect() async {
    var checks = 0;
    final session =
        await const ServerTransport().open(host, Auth(password), (pin) async {
      checks++;
      return pin == fingerprint;
    });
    expect(checks, greaterThan(0));
    expect(serverHasSftp(session), isTrue);
    expect(serverHasTerminal(session), isFalse);
    expect(session, isA<ServerPermissionSession>());
    addTearDown(session.close);
    return session;
  }

  Future<void> waitFor(String event) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      if ((await events()).contains(event)) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('隔离权限夹具未到达预期检查点');
  }

  Future<void> checkOperations() async {
    final log = await events();
    expect(log, containsAll(['connect', 'password', 'sftp']));
    expect(log.where((line) => line.startsWith('unexpected-')), isEmpty,
        reason: '不得按路径修改、写数据、上传、改名或读取文件内容');
    expect(
        log.where(
            (line) => line.startsWith('shell') || line.startsWith('exec')),
        isEmpty);
  }
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final known = throwsA(isA<ServerEntryFailure>()
      .having((e) => e.uncertain, '未发出', isFalse)
      .having((e) => e.message, '固定提示', isNot(contains('PRIVATE'))));
  final uncertain = throwsA(isA<ServerEntryFailure>()
      .having((e) => e.uncertain, '结果未知', isTrue)
      .having((e) => e.message, '固定提示', isNot(contains('PRIVATE'))));
  final blocked = throwsA(isA<TransportFailure>()
      .having((e) => e.message, '必须刷新核对', contains('刷新')));
  group('真实 SFTP v3 仅句柄权限收紧', () {
    late _Fixture fixture;
    late ServerSession session;
    late ServerPermissionSession permissions;
    Future<ServerFile> entry(String name, [String parent = '/']) async =>
        (await session.list(parent))
            .files
            .singleWhere((file) => file.name == name);
    Future<ServerEntryResult> restrict(ServerFile file, int mode,
            {bool Function()? current}) =>
        permissions.restrictPermissions(file, mode,
            isCurrent: current ?? (() => true));

    setUp(() async {
      fixture = await _Fixture.start(python!);
      session = await fixture.connect();
      permissions = session as ServerPermissionSession;
      addTearDown(fixture.checkOperations);
    });

    test('实际收紧普通文件，保留内容和属主权限，返回完整类型；成功后旧对象失效', () async {
      for (final sample in [
        ('report.txt', 0x1a0),
        ('group-rwx.txt', 0x1ad),
        ('public-exec.txt', 0x1c0),
        ('empty.txt', 0x180),
      ]) {
        final file = await entry(sample.$1);
        final content = await fixture.file(file.path).readAsBytes();
        final result = await restrict(file, sample.$2);
        expect(result.path, file.path);
        expect(result.directory, isFalse);
        expect(result.size, file.size);
        expect(result.modified, file.modified);
        expect(result.mode, 0x8000 | sample.$2);
        expect(await fixture.mode(file.path), sample.$2);
        expect((sample.$2 & 0x1c0), file.mode! & 0x1c0);
        expect(await fixture.file(file.path).readAsBytes(), content);
        final count = await fixture.writes();
        // Against the old snapshot this is a valid tightening, so rejection
        // must occur before another FSETSTAT can be sent.
        await expectLater(restrict(file, sample.$2), known);
        expect(await fixture.writes(), count);
      }
      final fresh = await entry('report.txt');
      await restrict(fresh, 0x180);
      expect(await fixture.mode('/report.txt'), 0x180);
      expect(
          (await fixture.events())
              .where((line) => line.startsWith('open-read ')),
          isNotEmpty);
    });

    test('不可增加、改变属主、保持不变或提交特殊位；拒绝特殊文件及缺少属性', () async {
      for (final mode in [0x1a4, 0x1b4, 0x1e4, 0x100, 0x9a0, -1, 0x200]) {
        final file = await entry('report.txt');
        await expectLater(restrict(file, mode), known);
        expect(await fixture.mode('/report.txt'), 0x1a4);
      }
      for (final name in [
        'directory',
        'alias.txt',
        'linked-dir',
        'id_rsa',
        '.hidden.txt',
        '.env',
        'setuid.txt',
        'owner-unreadable.txt',
        'missing-attrs.txt',
      ]) {
        final file = await entry(name);
        await expectLater(restrict(file, 0x180), known, reason: name);
      }
      await expectLater(
          restrict(await entry('report.txt', '/etc'), 0x180), known);
      expect(await fixture.writes(), 0);
      expect(await fixture.mode('/etc/report.txt'), 0x1a4);
    });

    test('伪造、旧目录对象和异常路径不具备权限，未授权调用不会发出变更', () async {
      final original = await entry('report.txt');
      ServerFile forged(String path) => ServerFile(
          name: path.substring(path.lastIndexOf('/') + 1),
          path: path,
          size: original.size,
          modified: original.modified,
          mode: original.mode,
          uid: original.uid,
          gid: original.gid);
      await expectLater(restrict(forged(original.path), 0x180), known);
      for (final path in [
        'report.txt',
        '/../report.txt',
        '/other/../report.txt',
        '//report.txt',
        '/report.txt\nPRIVATE',
        '/report.txt/child',
      ]) {
        await expectLater(restrict(forged(path), 0x180), known);
      }
      await session.list('/');
      await expectLater(restrict(original, 0x180), known);
      final current = await entry('report.txt');
      await expectLater(restrict(current, 0x180, current: () => false), known);
      expect(await fixture.writes(), 0);
      expect(await fixture.mode('/report.txt'), 0x1a4);
    });

    test('大小、mtime、句柄权限及UID/GID改变在发出前拒绝', () async {
      final resized = await entry('size-race.txt');
      await fixture.file(resized.path).writeAsString('changed-size');
      await expectLater(restrict(resized, 0x180), known);
      final modified = await entry('mtime-race.txt');
      await fixture.file(modified.path).setLastModified(
          DateTime.fromMillisecondsSinceEpoch((modified.modified! + 2) * 1000));
      await expectLater(restrict(modified, 0x180), known);
      for (final name in ['mode-race.txt', 'uid-race.txt', 'gid-race.txt']) {
        await expectLater(restrict(await entry(name), 0x180), known);
      }
      expect(await fixture.writes(), 0);
      expect(await fixture.mode('/uid-race.txt'), 0x1a4);
      expect(await fixture.mode('/gid-race.txt'), 0x1a4);
    });

    test('选中后末级或父目录被换成链接，不修改链接目标', () async {
      final original = await entry('report.txt');
      await fixture
          .file('/report.txt')
          .rename(fixture.file('/report-original.txt').path);
      await Link(fixture.file('/report.txt').path).create('victim.txt');
      await expectLater(restrict(original, 0x180), known);
      expect(await fixture.mode('/victim.txt'), 0x1a4);
      final child = await entry('child.txt', '/swap');
      await Directory('${fixture.home.path}/swap')
          .rename('${fixture.home.path}/swap-original');
      await Link('${fixture.home.path}/swap').create('other');
      await expectLater(restrict(child, 0x180), known);
      expect(await fixture.mode('/other/child.txt'), 0x1a4);
      expect(await fixture.writes(), 0);
    });

    test('元数据复查中撤权，不发送 FSETSTAT；并发修改请求也不排队', () async {
      final file = await entry('revoke.txt');
      var current = true;
      final change = restrict(file, 0x1a0, current: () => current);
      final rejected = expectLater(change, known);
      await fixture.waitFor('pause-before-write /revoke.txt');
      current = false;
      await fixture.file('/.release-fstat').create();
      await rejected;
      expect(await fixture.writes('/revoke.txt'), 0);
      expect(await fixture.mode('/revoke.txt'), 0x1a4);

      final listing = await session.list('/');
      final slow =
          listing.files.singleWhere((f) => f.name == 'during-write.txt');
      final other = listing.files.singleWhere((f) => f.name == 'report.txt');
      final first = restrict(slow, 0x1a0);
      await expectLater(restrict(other, 0x1a0), known);
      await fixture.file('/.release-fsetstat').create();
      await first;
      expect(await fixture.writes('/during-write.txt'), 1);
      expect(await fixture.writes('/report.txt'), 0);
    });

    test('FSETSTAT 已发出后撤权即为未确认，不伪报成功或自动恢复旧权限', () async {
      final file = await entry('during-write.txt');
      var current = true;
      final changed =
          expectLater(restrict(file, 0x1a0, current: () => current), uncertain);
      await fixture.waitFor('fsetstat /during-write.txt 0640');
      current = false;
      await fixture.file('/.release-fsetstat').create();
      await changed;
      expect(await fixture.mode(file.path), 0x1a0);
      expect(await fixture.writes(file.path), 1);
      final other = await entry('child.txt', '/other');
      await expectLater(restrict(other, 0x180), blocked);
      expect(await fixture.writes('/other/child.txt'), 0);
      await session.list('/');
      current = true;
      await expectLater(restrict(file, 0x180, current: () => current), known);
      await restrict(await entry('during-write.txt'), 0x180);
      expect(await fixture.mode(file.path), 0x180);
    });

    for (final name in ['deny.txt', 'ignore.txt', 'postcheck.txt']) {
      test('$name 发出后失败或核对不符会锁住全会话，只有成功刷新原目录才能重试', () async {
        final file = await entry(name);
        await expectLater(restrict(file, 0x1a0), uncertain);
        expect(await fixture.writes(file.path), 1);
        expect(await fixture.mode(file.path),
            name == 'postcheck.txt' ? 0x1a0 : 0x1a4);
        await expectLater(session.list('/'), throwsA(isA<TransportFailure>()));
        // Neither a failed refresh nor a complete read of another directory
        // may clear the original parent's unknown-result gate.
        final other = await entry('child.txt', '/other');
        await expectLater(restrict(other, 0x180), blocked);
        await expectLater(
            (session as ServerEntrySession)
                .renameEntry(other.snapshot, 'renamed.txt'),
            blocked);
        final local = await File('${fixture.client.path}/payload.bin')
            .writeAsString('local public file');
        await expectLater(
            (session as ServerFileSession).upload(local, '/other/upload.bin',
                cancel: ServerTransferCancel()),
            blocked);
        expect(await fixture.writes(), 1);
        expect(await fixture.mode('/other/child.txt'), 0x1a4);
        expect(await fixture.file('/other/renamed.txt').exists(), isFalse);
        expect(await fixture.file('/other/upload.bin').exists(), isFalse);

        final fresh = await entry(name);
        await expectLater(restrict(file, 0x180), known);
        await restrict(fresh, name == 'postcheck.txt' ? 0x180 : 0x1a0);
        expect(await fixture.mode(file.path),
            name == 'postcheck.txt' ? 0x180 : 0x1a0);
        expect(await fixture.writes(file.path), 2);
      });
    }

    test('服务端已经改权限但响应丢失，重连必须列出实际状态后再明确收紧', () async {
      final original = await entry('lost.txt');
      expect(original.mode! & 0x1ff, 0x1b6);
      await expectLater(restrict(original, 0x1a4), uncertain);
      expect(await fixture.mode('/lost.txt'), 0x1a4);
      expect(await fixture.writes('/lost.txt'), 1);
      final freshSession = await fixture.connect();
      final fresh = (await freshSession.list('/'))
          .files
          .singleWhere((file) => file.name == 'lost.txt');
      expect(fresh.mode! & 0x1ff, 0x1a4);
      final freshPermissions = freshSession as ServerPermissionSession;
      await expectLater(
          freshPermissions.restrictPermissions(original, 0x180,
              isCurrent: () => true),
          known);
      await freshPermissions.restrictPermissions(fresh, 0x180,
          isCurrent: () => true);
      expect(await fixture.mode('/lost.txt'), 0x180);
      expect(await fixture.writes('/lost.txt'), 2);
    });
  },
      skip: python == null
          ? '需要隔离本机 SSH Python 环境'
          : Platform.isWindows
              ? '需要 POSIX 权限语义的本机 SFTP 夹具'
              : false);

  test('权限夹具拒绝非空目录，不覆盖现有内容或建立监听器', () async {
    final root =
        await Directory.systemTemp.createTemp('rd-permission-fixture-guard-');
    addTearDown(() => root.delete(recursive: true));
    final sentinel = await File('${root.path}/keep').writeAsString('unchanged');
    final result = await Process.run(
        python!, ['-I', 'test/server_permissions_fixture.py', root.path]);
    expect(result.exitCode, isNot(0));
    expect(await sentinel.readAsString(), 'unchanged');
    expect(await File('${root.path}/events').exists(), isFalse);
    expect(result.stdout, isEmpty);
  }, skip: python == null ? '需要隔离本机 SSH Python 环境' : false);
}
