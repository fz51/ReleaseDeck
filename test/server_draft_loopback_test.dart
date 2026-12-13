// Isolated SFTP-only loopback. All files and mutations belong to this fixture.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/private_workspace.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_draft.dart';
import 'package:releasedeck/server_entries.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/transport_failure.dart';

const _original = 'port=8321\r\nworkers=2\r\n';
const _edited = 'port=8322\nworkers=2\n';
const _source = 'app.conf';
const _copy = 'app.conf.draft';
final _uncertain = throwsA(
    isA<ServerEntryFailure>().having((e) => e.uncertain, 'uncertain', true));
const _canary = 'SYNTHETIC-DRAFT-CANARY';
const _sensitive = 'port=8321\npassword=$_canary\n';

final _denied = throwsA(isA<TransportFailure>()
    .having((e) => e.message.contains(_canary), '不在错误中暴露原文', isFalse));

class _Fixture {
  _Fixture(this.home, this.repo, this.session);
  final Directory home, repo;
  final ServerSession session;
  ServerDraftSession get editor => session as ServerDraftSession;
  File get source => File.fromUri(repo.uri.resolve(_source));
  File get destination => File.fromUri(repo.uri.resolve(_copy));
  bool current = true;
  int checks = 0;

  static Future<_Fixture> start(String python) async {
    final temp = privateWorkspace(Directory.systemTemp, 'rd-draft-');
    addTearDown(() => temp.delete(recursive: true));
    final home = Directory(await temp.resolveSymbolicLinks());
    final repo = await Directory.fromUri(home.uri.resolve('repo/')).create();
    final file = File.fromUri(repo.uri.resolve(_source));
    await file.writeAsString(_original, flush: true);
    await file.setLastModified(DateTime.utc(2024, 2, 3));
    final process = await Process.start(python, [
      '-I',
      'test/server_capabilities_fixture.py',
      home.path,
      'draft-faults'
    ]);
    final drained = process.stderr.drain<void>();
    addTearDown(() async {
      await process.stdin.close();
      final code = await process.exitCode.timeout(const Duration(seconds: 8),
          onTimeout: () {
        process.kill();
        return -1;
      });
      await drained;
      expect(code, 0, reason: '隔离 SFTP 夹具退出异常，已抑制原始诊断。');
    });
    final Map<String, dynamic> config;
    try {
      config = jsonDecode(await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 10))) as Map<String, dynamic>;
    } catch (_) {
      fail('隔离 SFTP 夹具未初始化，已抑制启动内容。');
    }
    var verified = 0;
    final session = await const ServerTransport().open(
        ServerHost(
            id: 'd' * 32,
            name: '隔离副本测试',
            host: '127.0.0.1',
            user: 'test',
            port: config['port']),
        Auth(config['password']), (pin) async {
      verified++;
      return pin == config['fingerprint'];
    });
    addTearDown(session.close);
    expect(verified, 1);
    expect(serverHasTerminal(session), isFalse);
    expect(serverHasSftp(session), isTrue);
    expect(session, isA<ServerDraftSession>());
    return _Fixture(home, repo, session);
  }

  bool active() => current && serverHasSftp(session);

  Future<ServerFile> entry() async => (await session.list('/repo'))
      .files
      .singleWhere((file) => file.path == '/repo/$_source');

  Future<ServerDraft> open() async =>
      editor.openDraft(await entry(), isCurrent: active);

  Future<ServerTransferResult> save(ServerDraft draft,
          {String name = _copy,
          String text = _edited,
          Future<void> Function()? checkIdentity}) async =>
      editor.saveDraft(draft, name, text, isCurrent: active,
          checkIdentity: () async {
        checks++;
        await checkIdentity?.call();
      });

  Future<List<String>> entries() => repo
      .list(followLinks: false)
      .map((e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last)
      .toList();

  Future<void> fault(String scenario, {required bool verifiedCopy}) async {
    expect(await File.fromUri(home.uri.resolve('events')).readAsLines(),
        ['connect', 'password', 'sftp', 'rename']);
    stdout.writeln(jsonEncode({
      'serverDraftLoopback': scenario,
      'attemptsForFault': 1,
      'copyBytesMatch': verifiedCopy,
      'verified': true,
      'originalUnchanged': true,
    }));
  }

  Future<void> verify(String scenario,
      {String original = _original,
      String? copy,
      String? pending,
      Map<String, Object> evidence = const {}}) async {
    expect(
        await entries(),
        unorderedEquals([
          _source,
          if (copy != null) _copy,
          if (pending != null) pending,
        ]));
    expect(
        listEquals(await source.readAsBytes(), utf8.encode(original)), isTrue);
    if (copy != null) {
      expect(await FileSystemEntity.type(destination.path, followLinks: false),
          FileSystemEntityType.file);
      expect(listEquals(await destination.readAsBytes(), utf8.encode(copy)),
          isTrue);
    }
    expect(await File.fromUri(home.uri.resolve('events')).readAsLines(),
        ['connect', 'password', 'sftp']);
    stdout.writeln(jsonEncode({
      'serverDraftLoopback': scenario,
      'identityChecks': checks,
      'stagingCleaned': pending == null,
      'verified': true,
      ...evidence,
    }));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  group('配置编辑另存副本 · 真实 SFTP 回环', () {
    late _Fixture f;
    setUp(() async {
      f = await _Fixture.start(python!);
    });

    test('编辑时只显示 LF，另存完整 CRLF 和 0600，原件不变且无残留', () async {
      final before = await f.source.stat();
      final entry = await f.entry();
      final draft = await f.editor.openDraft(entry, isCurrent: f.active);
      expect(draft.file, same(entry));
      expect(draft.text, 'port=8321\nworkers=2\n');
      expect(draft.sha256, sha256.convert(utf8.encode(_original)).toString());
      expect(await f.entries(), [_source]);
      final result = await f.save(draft);
      const copy = 'port=8322\r\nworkers=2\r\n';
      final bytes = utf8.encode(copy);
      expect(f.checks, greaterThanOrEqualTo(3));
      expect(result.path, '/repo/$_copy');
      expect(result.size, bytes.length);
      expect(result.sha256, sha256.convert(bytes).toString());
      expect(result.notice, isEmpty);
      final after = await f.source.stat();
      expect(after.mode, before.mode);
      expect(after.modified, before.modified);
      if (!Platform.isWindows) {
        expect((await f.destination.stat()).mode & 0xfff, 0x180);
      }
      await f.verify('saved', copy: copy, evidence: {
        'bytes': bytes.length,
        'sha256': result.sha256,
        'crlf': true,
        'mode0600Checked': !Platform.isWindows,
      });
    });

    test('暂存后仅改写源文件一字节并还原时间，提交前重新核对原始摘要', () async {
      final draft = await f.open();
      final before = await f.source.stat();
      const changed = 'port=8321\r\nworkers=3\r\n';
      var staged = false;
      await expectLater(
          f.save(draft, checkIdentity: () async {
            if (f.checks != 3) return;
            final names = await f.entries();
            staged = names.length == 2 && !names.contains(_copy);
            await f.source.writeAsString(changed, flush: true);
            await f.source.setLastModified(before.modified);
          }),
          _denied);
      expect(staged, isTrue);
      final after = await f.source.stat();
      expect(after.size, before.size);
      expect(after.modified, before.modified);
      expect(after.mode, before.mode);
      await f.verify('source-changed', original: changed, evidence: {
        'stagedBeforeMutation': true,
        'sameSizeAndMtime': true,
        'published': false,
      });
    });

    test('重新列出相同目录后旧对象和已打开的草稿均失效', () async {
      final draft = await f.open();
      final fresh = await f.entry();
      expect(fresh.path, draft.file.path);
      expect(fresh, isNot(same(draft.file)));
      await expectLater(f.save(draft), _denied);
      await expectLater(
          Future.sync(
              () => f.editor.openDraft(draft.file, isCurrent: f.active)),
          _denied);
      final reopened = await f.editor.openDraft(fresh, isCurrent: f.active);
      expect(reopened.sha256, draft.sha256);
      await f.verify('stale-listing');
    });

    test('打开后同名目标出现，保留已有内容且不写入其他名字', () async {
      final draft = await f.open();
      const occupied = 'existing\r\n';
      await f.destination.writeAsString(occupied, flush: true);
      await expectLater(f.save(draft), _denied);
      await f.verify('occupied', copy: occupied);
    });

    test('仅允许同目录非隐藏 .draft 副本', () async {
      for (final name in ['app.conf.bak', '.hidden.draft', '../escape.draft']) {
        final draft = await f.open();
        await expectLater(f.save(draft, name: name), _denied);
      }
      expect(await File.fromUri(f.home.uri.resolve('escape.draft')).exists(),
          isFalse);
      await f.verify('invalid-name');
    });

    test('核对身份失败和回调返回前授权撤销均阻断写入', () async {
      final draft = await f.open();
      await expectLater(
          f.save(draft, checkIdentity: () async {
            throw const TransportFailure('身份核对失败');
          }),
          _denied);
      expect(f.checks, 1);
      final next = await f.open();
      await expectLater(
          f.save(next, checkIdentity: () async {
            f.current = false;
          }),
          _denied);
      expect(f.current, isFalse);
      await f.verify('identity-revoked');
    });

    test('原件或编辑内容含密码均拒绝，错误不显示原文', () async {
      final draft = await f.open();
      await expectLater(f.save(draft, text: _sensitive), _denied);
      expect(await f.entries(), [_source]);
      await f.source.writeAsString(_sensitive, flush: true);
      await expectLater(f.open(), _denied);
      await f.verify('sensitive', original: _sensitive);
    });

    test('暂存完成后撤权，不再清理或发布，回执指明未核实的暂存目录', () async {
      final draft = await f.open();
      final ServerEntryFailure failure;
      try {
        await f.save(draft, checkIdentity: () async {
          if (f.checks == 3) f.current = false;
        });
        fail('撤权后不能确认保存成功。');
      } on ServerEntryFailure catch (e) {
        failure = e;
      }
      expect(f.current, isFalse);
      expect(failure.uncertain, isTrue);
      final pending =
          (await f.entries()).where((name) => name != _source).single;
      expect(pending == _copy || pending.isEmpty, isFalse);
      expect(
          await FileSystemEntity.type(
              '${f.repo.path}${Platform.pathSeparator}$pending',
              followLinks: false),
          FileSystemEntityType.directory);
      expect(failure.message.contains(pending), isTrue);
      expect(failure.message.contains('port='), isFalse);
      // The fixture owns the temporary root. Only its teardown removes the
      // staged directory after we have verified the session left it untouched.
      await f.verify('revoked-after-staging', pending: pending, evidence: {
        'uncertain': true,
        'stagingIdentified': true,
        'published': false,
      });
    });
    test('最终改名时目标刚被占用，保留对方的文件且不改原件', () async {
      final draft = await f.open();
      await expectLater(f.save(draft, name: 'raced.draft'), _denied);
      expect(await f.entries(), unorderedEquals([_source, 'raced.draft']));
      expect(
          await File.fromUri(f.repo.uri.resolve('raced.draft')).readAsString(),
          'another operator');
      expect(await f.source.readAsString(), _original);
      await f.fault('raced', verifiedCopy: false);
    });

    test('SFTP 已完成改名但应答断开，标明未确认且不自动重试', () async {
      final draft = await f.open();
      await expectLater(f.save(draft, name: 'lost.draft'), _uncertain);
      await f.session.done.timeout(const Duration(seconds: 8));
      expect(
          await File.fromUri(f.repo.uri.resolve('lost.draft')).readAsString(),
          _edited.replaceAll('\n', '\r\n'));
      expect(await f.source.readAsString(), _original);
      expect(await f.entries(), containsAll([_source, 'lost.draft']));
      await f.fault('lost-reply', verifiedCopy: true);
    });

    test('改名后内容被等长改写，结果未确认；只有重读原目录才能再次操作', () async {
      final draft = await f.open();
      await expectLater(f.save(draft, name: 'changed.draft'), _uncertain);
      final onDisk = File.fromUri(f.repo.uri.resolve('changed.draft'));
      final expected = _edited.replaceAll('\n', '\r\n');
      expect(await onDisk.readAsString(), 'X${expected.substring(1)}');
      expect(await f.source.readAsString(), _original);
      final entries = f.session as ServerEntrySession;
      await expectLater(
          entries.createDirectory('/repo', 'blocked'), _uncertain);
      await f.session.list('/');
      await expectLater(
          entries.createDirectory('/repo', 'blocked'), _uncertain);
      expect(await f.entries(), unorderedEquals([_source, 'changed.draft']));
      final next = await f.open();
      await f.save(next);
      expect(await f.destination.readAsString(), expected);
      expect(await onDisk.readAsString(), 'X${expected.substring(1)}');
      await f.fault('changed-after-rename', verifiedCopy: false);
    });
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);
}
