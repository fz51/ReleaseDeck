// Real SFTP-only loopback; every download intentionally omits expected.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';

const _window = 128 * 1024;
const _size = _window + 37;
const _sizes = [0, _window - 1, _window, _window + 1, _size];

Uint8List _bytes(int size) {
  final bytes = Uint8List(size);
  for (var i = 0; i < size; i++) {
    bytes[i] = (i * 31 + (i >> 9) + 53) % 251;
  }
  return bytes;
}

class _Fixture {
  _Fixture(this.home, this.local, this.session);
  final Directory home, local;
  final ServerSession session;
  ServerFileSession get files => session as ServerFileSession;
  File target(String name) => File('${local.path}/$name');
  File source(int size) => File('${home.path}/sample-$size.bin');
  String remote(int size) => '/sample-$size.bin';

  static Future<_Fixture> start(String python) async {
    final home = await Directory.systemTemp.createTemp('rd-download-server-');
    final local =
        await Directory.systemTemp.createTemp('rd-download-integrity-');
    addTearDown(() => home.delete(recursive: true));
    addTearDown(() => local.delete(recursive: true));
    for (final size in _sizes) {
      await File('${home.path}/sample-$size.bin').writeAsBytes(_bytes(size));
    }
    File('${local.path}/keep.bin')
        .writeAsStringSync('owned by the local fixture, keep unchanged');
    final process = await Process.start(python,
        ['-I', 'test/server_capabilities_fixture.py', home.path, 'files']);
    final drained = process.stderr.drain<void>();
    addTearDown(() async {
      await process.stdin.close();
      final code = await process.exitCode.timeout(const Duration(seconds: 8),
          onTimeout: () {
        process.kill();
        return -1;
      });
      await drained;
      expect(code == 0, isTrue, reason: '隔离SFTP夹具未正常退出；原始诊断已抑制。');
    });
    final Map<String, dynamic> config;
    try {
      config = jsonDecode(await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 10))) as Map<String, dynamic>;
    } catch (_) {
      fail('隔离SFTP夹具未初始化；未输出临时认证材料。');
    }
    final host = ServerHost(
        id: 'c' * 32,
        name: '隔离下载完整性',
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    int verified = 0;
    final session = await const ServerTransport()
        .open(host, Auth(config['password']), (pin) async {
      verified++;
      return pin == config['fingerprint'];
    });
    addTearDown(session.close);
    expect(verified, 1);
    expect(serverHasTerminal(session), isFalse);
    expect(serverHasSftp(session), isTrue);
    expect(session, isA<ServerFileSession>());
    return _Fixture(home, local, session);
  }

  /// Only the unique staging directory inside this test's destination parent.
  File get ownedPart {
    final dirs = local
        .listSync(followLinks: false)
        .whereType<Directory>()
        .where((dir) => dir.uri.pathSegments
            .where((s) => s.isNotEmpty)
            .last
            .startsWith('.releasedeck-sftp-'))
        .toList();
    expect(dirs, hasLength(1));
    final dir = dirs.single;
    expect(dir.parent.absolute.path, local.absolute.path);
    expect(FileSystemEntity.typeSync(dir.path, followLinks: false),
        FileSystemEntityType.directory);
    final file = File('${dir.path}/payload.part');
    expect(FileSystemEntity.typeSync(file.path, followLinks: false),
        FileSystemEntityType.file);
    return file;
  }

  void clean() {
    expect(local.listSync(followLinks: false).whereType<Directory>(), isEmpty,
        reason: '下载结束必须移除本次独占暂存目录。');
    expect(target('keep.bin').readAsStringSync(),
        'owned by the local fixture, keep unchanged');
  }

  Future<void> unchangedRemote() async {
    for (final size in _sizes) {
      expect(
          listEquals(await source(size).readAsBytes(), _bytes(size)), isTrue);
    }
    expect(File('${home.path}/events').readAsLinesSync(),
        ['connect', 'password', 'sftp'],
        reason: '复用同一条真实SFTP连接，无shell、重新认证或额外连接。');
  }
}

Uint8List _rewriteSameLength(File file) {
  // The Linux Dart 3.2 setter may truncate subsecond timestamps. Use an
  // exactly restorable initial timestamp in this isolated sample.
  file.setLastModifiedSync(DateTime.utc(2024, 2, 3));
  final stat = file.statSync();
  final bytes = file.readAsBytesSync();
  expect(bytes.length, greaterThan(16));
  bytes[7] ^= 1;
  bytes[bytes.length - 1] ^= 1;
  file.writeAsBytesSync(bytes, flush: true);
  file.setLastModifiedSync(stat.modified);
  expect(file.lengthSync(), stat.size);
  expect(file.statSync().modified, stat.modified);
  expect(file.statSync().mode, stat.mode);
  return bytes;
}

Future<(ServerTransferResult?, ServerTransferFailure?)> _attempt(
    Future<ServerTransferResult> task) async {
  try {
    return (await task, null);
  } on ServerTransferFailure catch (error) {
    return (null, error);
  }
}

void _evidence(String phase, bool mutated, ServerTransferResult? result,
    ServerTransferFailure? failure, File destination) {
  stdout.writeln(jsonEncode({
    'serverDownloadIntegrity': phase,
    'snapshotParameterSupplied': false,
    'equalLengthMutation': mutated,
    'returnedSuccess': result != null,
    'destinationExists': destination.existsSync(),
    'uncertain': failure?.uncertain,
    'cleanupPending': failure?.cleanupPending,
  }));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  group('单文件下载无expected · 真实隔离SFTP落盘核验', () {
    late _Fixture f;
    setUp(() async {
      f = await _Fixture.start(python!);
    });

    test('暂存核验前等长改写payload.part，拒绝发布并完整清理', () async {
      final destination = f.target('stage-changed.bin');
      var mutated = false;
      final (result, failure) = await _attempt(f.files.download(
          f.remote(_size), destination, cancel: ServerTransferCancel(),
          onProgress: (done, total, phase) {
        if (phase != '核对暂存文件' || mutated) return;
        expect(done, _size);
        expect(total, _size);
        _rewriteSameLength(f.ownedPart);
        mutated = true;
      }));
      _evidence('staging', mutated, result, failure, destination);
      expect(mutated, isTrue, reason: '无expected下载也必须进入实际暂存文件核验阶段。');
      expect(result, isNull);
      expect(
          failure,
          isA<ServerTransferFailure>()
              .having((e) => e.uncertain, '未发布', isFalse)
              .having((e) => e.cleanupPending, '已清理', isFalse)
              .having((e) => e.cancelled, '不是主动取消', isFalse));
      expect(destination.existsSync(), isFalse);
      f.clean();
      await f.unchangedRemote();
    });

    test('成品核验前等长改写目标，报告uncertain并保留当前成品供核对', () async {
      final destination = f.target('published-changed.bin');
      Uint8List? altered;
      final (result, failure) = await _attempt(f.files.download(
          f.remote(_size), destination, cancel: ServerTransferCancel(),
          onProgress: (done, total, phase) {
        if (phase != '核对本机文件' || altered != null) return;
        expect(done, _size);
        expect(total, _size);
        expect(destination.existsSync(), isTrue);
        altered = _rewriteSameLength(destination);
      }));
      _evidence('published', altered != null, result, failure, destination);
      expect(altered != null, isTrue, reason: '无expected下载也必须复核实际发布后的文件。');
      expect(result, isNull);
      expect(
          failure,
          isA<ServerTransferFailure>()
              .having((e) => e.uncertain, '已发布但不能确认', isTrue)
              .having((e) => e.cleanupPending, '暂存已清理', isFalse));
      expect(destination.existsSync(), isTrue);
      expect(listEquals(destination.readAsBytesSync(), altered!), isTrue,
          reason: '无法确认的成品不得自动删除、覆盖或悄悄重试。');
      expect(
          sha256.convert(destination.readAsBytesSync()).toString() ==
              sha256.convert(_bytes(_size)).toString(),
          isFalse);
      f.clean();
      await f.unchangedRemote();
    });

    test('beforeSave返true却等长篡改暂存，必须在发布前拒绝（旧版明确负对照）', () async {
      final destination = f.target('before-save-changed.bin');
      var calls = 0;
      var changed = false;
      final cancel = ServerTransferCancel(beforeSave: () async {
        calls++;
        _rewriteSameLength(f.ownedPart);
        changed = true;
        return true;
      });
      final (result, failure) = await _attempt(
          f.files.download(f.remote(_size), destination, cancel: cancel));
      _evidence('beforeSave', changed, result, failure, destination);
      expect(changed, isTrue);
      expect(calls, 1);
      // Old code executes the callback but returns success with altered bytes.
      // This assertion is deliberately independent of new progress phases.
      expect(result, isNull, reason: '授权回调不能使已核验后被改写的暂存文件绕过发布前核验。');
      expect(
          failure,
          isA<ServerTransferFailure>()
              .having((e) => e.uncertain, '发布前阻断', isFalse)
              .having((e) => e.cleanupPending, '暂存已清理', isFalse));
      expect(destination.existsSync(), isFalse);
      f.clean();
      await f.unchangedRemote();
    });

    test('交付后连接关闭保留成品，清理自有暂存并标为待核实', () async {
      final destination = f.target('keep-on-close.bin');
      var triggered = false;
      final (result, failure) = await _attempt(f.files.download(
          f.remote(_size), destination, cancel: ServerTransferCancel(),
          onProgress: (done, total, phase) {
        if (phase != '核对本机文件') return;
        triggered = true;
        f.session.close();
      }));
      expect(triggered, isTrue);
      expect(result, isNull);
      expect(failure?.uncertain, isTrue);
      expect(failure?.cleanupPending, isFalse);
      expect(listEquals(destination.readAsBytesSync(), _bytes(_size)), isTrue);
      f.clean();
      await f.unchangedRemote();
    });

    test('断开后不经过已被换成链接的暂存目录，明确提示有待清理文件', () async {
      final other = Directory.fromUri(f.local.uri.resolve('other/'))
        ..createSync();
      final foreign = File.fromUri(other.uri.resolve('payload.part'))
        ..writeAsStringSync('owned by another operation');
      final destination = f.target('never.bin');
      var substituted = false;
      final (result, failure) = await _attempt(f.files
          .download(f.remote(_size), destination,
              cancel: ServerTransferCancel(beforeSave: () async {
        final original = f.ownedPart.parent;
        final path = original.path;
        original.renameSync(f.target('moved').path);
        Link(path).createSync(other.path);
        substituted = true;
        f.session.close();
        return false;
      })));
      expect(substituted, isTrue);
      expect(result, isNull);
      expect(failure?.cleanupPending, isTrue);
      expect(failure?.uncertain, isFalse);
      expect(foreign.readAsStringSync(), 'owned by another operation');
      expect(destination.existsSync(), isFalse);
      await f.unchangedRemote();
    }, skip: Platform.isWindows ? '当前用例需要 POSIX 符号链接' : false);

    test('空文件与128KiB前后边界均正确下载，源不变且每次清理暂存', () async {
      for (final size in _sizes) {
        final destination = f.target('success-$size.bin');
        final progress = <(int, int, String)>[];
        var saves = 0;
        final result = await f.files.download(f.remote(size), destination,
            cancel: ServerTransferCancel(beforeSave: () async {
              saves++;
              return true;
            }),
            onProgress: (done, total, phase) =>
                progress.add((done, total, phase)));
        expect(saves, 1);
        expect(result.path, destination.path);
        expect(result.size, size);
        expect(result.sha256, sha256.convert(_bytes(size)).toString());
        expect(result.notice, isEmpty);
        expect(listEquals(destination.readAsBytesSync(), _bytes(size)), isTrue);
        final downloading = progress.where((p) => p.$3 == '下载').toList();
        expect(downloading, isNotEmpty);
        expect(downloading.first, (0, size, '下载'));
        expect(downloading.last, (size, size, '下载'));
        var previous = 0;
        for (final (done, total, _) in downloading) {
          expect(total, size);
          expect(done, inInclusiveRange(previous, size));
          previous = done;
        }
        f.clean();
      }
      expect(serverHasSftp(f.session), isTrue);
      await f.unchangedRemote();
    });

    for (final phase in ['before', 'downloading', 'verify-staging']) {
      test('$phase取消清理后复用同一SFTP连接成功下载', () async {
        final destination = f.target('cancel-$phase.bin');
        final cancel = ServerTransferCancel();
        if (phase == 'before') cancel.cancel();
        var triggered = phase == 'before';
        final (result, failure) = await _attempt(f.files
            .download(f.remote(_size), destination, cancel: cancel,
                onProgress: (done, total, stage) {
          if (triggered) return;
          if ((phase == 'downloading' && stage == '下载' && done > 0) ||
              (phase == 'verify-staging' && stage == '核对暂存文件')) {
            triggered = true;
            cancel.cancel();
          }
        }));
        expect(triggered, isTrue);
        expect(result, isNull);
        expect(
            failure,
            isA<ServerTransferFailure>()
                .having((e) => e.cancelled, '主动取消', isTrue)
                .having((e) => e.uncertain, '未发布', isFalse)
                .having((e) => e.cleanupPending, '已清理', isFalse));
        expect(destination.existsSync(), isFalse);
        f.clean();
        expect(serverHasSftp(f.session), isTrue);
        final listing = await f.session.list('/');
        expect(listing.files.any((e) => e.path == f.remote(_size)), isTrue);
        final next = f.target('after-$phase.bin');
        final saved = await f.files
            .download(f.remote(_size), next, cancel: ServerTransferCancel());
        expect(saved.sha256, sha256.convert(_bytes(_size)).toString());
        expect(listEquals(next.readAsBytesSync(), _bytes(_size)), isTrue);
        f.clean();
        await f.unchangedRemote();
      });
    }
  }, skip: python == null ? '需显式配置隔离SSH测试Python' : false);
}
