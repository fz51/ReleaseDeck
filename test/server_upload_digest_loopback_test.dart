// Real writable SFTP-only loopback. Only this test's synthetic files are changed.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/server_upload.dart';

const _segment = 2 * 1024 * 1024;
const _size = _segment + 173;
const _first = 'segmented.bin';
const _later = 'later.bin';

Uint8List _sample(int size) {
  final bytes = Uint8List(size);
  for (var i = 0; i < size; i++) {
    bytes[i] = (i * 31 + (i >> 11) + 47) % 251;
  }
  return bytes;
}

class _UploadFixture {
  _UploadFixture(this.home, this.local, this.remote, this.session);
  final Directory home, local, remote;
  final ServerSession session;
  File source(String name) => File('${local.path}/$name');
  File target(String name) => File('${remote.path}/$name');

  static Future<_UploadFixture> start(String python) async {
    final created = await Directory.systemTemp.createTemp('rd-upload-digest-');
    final root = Directory(await created.resolveSymbolicLinks());
    addTearDown(() => root.delete(recursive: true));
    final home = await Directory('${root.path}/home').create();
    final local = await Directory('${root.path}/local').create();
    final remote = await Directory('${home.path}/drop').create();
    await File('${local.path}/$_first').writeAsBytes(_sample(_size));
    await File('${local.path}/$_later').writeAsBytes(_sample(31));
    // Use a timestamp with no subsecond truncation when restored by Dart 3.2.
    await File('${local.path}/$_first')
        .setLastModified(DateTime.utc(2024, 2, 3));
    await File('${remote.path}/keep.txt').writeAsString('fixture-owned keep');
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
    var verified = 0;
    final session = await const ServerTransport().open(
        ServerHost(
            id: 'd' * 32,
            name: '隔离分段上传',
            host: '127.0.0.1',
            user: 'test',
            port: config['port']),
        Auth(config['password']), (pin) async {
      verified++;
      return pin == config['fingerprint'];
    });
    addTearDown(session.close);
    expect(verified, 1);
    expect(serverHasSftp(session), isTrue);
    expect(serverHasTerminal(session), isFalse);
    expect(session, isA<ServerUploadSession>());
    expect((await session.list('/drop')).path, '/drop');
    return _UploadFixture(home, local, remote, session);
  }

  Future<ServerUploadBatch> prepare(List<String> names) =>
      ServerUploadBatch.prepare(
          session: session as ServerUploadSession,
          directory: '/drop',
          files: names.map(source).toList(),
          cancel: ServerTransferCancel());

  Future<void> run(ServerUploadBatch batch,
          {ServerTransferCancel? cancel, void Function()? changed}) =>
      batch.run(
          cancel: cancel ?? ServerTransferCancel(),
          isCurrent: () => serverHasSftp(session),
          onChanged: changed ?? () {});

  Future<void> clean(List<String> saved) async {
    final entries = await remote
        .list(followLinks: false)
        .map((entry) =>
            entry.uri.pathSegments.where((part) => part.isNotEmpty).last)
        .toList();
    expect(entries, unorderedEquals(['keep.txt', ...saved]),
        reason: '未发布项及本次独占暂存目录均须清理，不能覆盖其他文件。');
    expect(await target('keep.txt').readAsString(), 'fixture-owned keep');
    expect(await File('${home.path}/events').readAsLines(),
        ['connect', 'password', 'sftp'],
        reason: '同一条SFTP连接，无shell、重新认证或额外连接。');
  }

  Future<void> verify(ServerUploadBatch batch, int index, String name) async {
    final item = batch.items[index];
    final expected = await source(name).readAsBytes();
    final sum = sha256.convert(expected).toString();
    expect(item.state, ServerUploadState.saved, reason: item.message);
    expect(item.result?.path, '/drop/$name');
    expect(item.result?.size, expected.length);
    expect(item.result?.sha256, sum);
    expect(item.sha256, sum);
    expect(listEquals(await target(name).readAsBytes(), expected), isTrue);
    if (!Platform.isWindows) {
      expect((await target(name).stat()).mode & 0x1ff, 0x180);
    }
  }
}

void _evidence(String scenario, Map<String, Object> result) {
  // Synthetic byte counts and digests only: no paths, auth or raw exceptions.
  stdout.writeln(jsonEncode({
    'serverUploadDigestLoopback': scenario,
    ...result,
  }));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  group('批量上传原生摘要真实回环', () {
    late _UploadFixture fixture;
    setUp(() async {
      fixture = await _UploadFixture.start(python!);
    });

    test('两MiB完整分段及非空尾段真实上传并读回核对SHA，保持顺序', () async {
      final batch = await fixture.prepare([_first, _later]);
      await fixture.clean([]);
      var maximum = 0;
      var verified = false;
      await fixture.run(batch, changed: () {
        final item = batch.items.first;
        if (item.message == '上传') {
          if (item.done > maximum) maximum = item.done;
        }
        if (item.message == '校验' && item.done == item.size) {
          verified = true;
        }
      });
      expect(maximum, _size);
      expect(verified, isTrue);
      await fixture.verify(batch, 0, _first);
      await fixture.verify(batch, 1, _later);
      await fixture.clean([_first, _later]);
      _evidence('success', {
        'bytes': _size,
        'sha256': batch.items.first.sha256,
        'readbackVerified': verified,
        'saved': batch.saved,
      });
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('首段发送时等长改写未读取的尾段，摘要拒绝且最多发送前一完整分段', () async {
      final batch = await fixture.prepare([_first, _later]);
      final file = fixture.source(_first);
      final original = await file.stat();
      final confirmed = batch.items.first.sha256;
      var mutated = false;
      var maximum = 0;
      var mutationAt = 0;
      var readbackStarted = false;
      // This awaited authorization gate is reached after the first segment
      // was read but before all of it was written. It does not race a timer
      // against network throughput, and does not alter any transmitted byte.
      final cancel = ServerTransferCancel(beforeSave: () async {
        final item = batch.items.first;
        if (!mutated &&
            item.message == '上传' &&
            item.done > 0 &&
            item.done < _segment) {
          mutationAt = item.done;
          final bytes = file.readAsBytesSync();
          bytes[_segment] ^= 1;
          bytes[bytes.length - 1] ^= 1;
          // The awaited gate keeps the sender paused during this rewrite.
          // Every byte in the already-read first segment stays identical.
          file.writeAsBytesSync(bytes, flush: true);
          file.setLastModifiedSync(original.modified);
          expect(file.lengthSync(), original.size);
          expect(file.statSync().modified, original.modified);
          mutated = true;
        }
        return true;
      });
      await fixture.run(batch, cancel: cancel, changed: () {
        final item = batch.items.first;
        if (item.message == '上传' && item.done > maximum) {
          maximum = item.done;
        }
        if (item.message == '校验') readbackStarted = true;
      });
      expect(mutated, isTrue);
      expect(mutationAt, inExclusiveRange(0, _segment));
      expect(maximum, _segment);
      expect(batch.items.first.done, _segment);
      expect(batch.items.first.state, ServerUploadState.failed);
      // An eventual metadata check is insufficient: the changed tail must
      // be rejected by its content digest before any tail byte is sent.
      expect(batch.items.first.message, contains('未传出变化的分段'));
      expect(batch.items.first.result, isNull);
      expect(batch.items.last.state, ServerUploadState.waiting);
      expect(readbackStarted, isFalse);
      expect(sha256.convert(await file.readAsBytes()).toString() == confirmed,
          isFalse);
      await fixture.clean([]);
      // A known local-content failure does not poison the live SFTP channel.
      final retry = await fixture.prepare([_later]);
      await fixture.run(retry);
      await fixture.verify(retry, 0, _later);
      await fixture.clean([_later]);
      _evidence('changed-tail', {
        'sourceBytes': _size,
        'sourceMtimeRestored': file.statSync().modified == original.modified,
        'mutationAfterAcknowledgedBytes': mutationAt,
        'maximumAcknowledgedBytes': maximum,
        'tailSent': false,
        'published': false,
        'stagingCleaned': true,
        'connectionReused': true,
      });
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('首个上传后摘要窗口取消不发布，清理后同连接可重新核对上传', () async {
      final batch = await fixture.prepare([_first, _later]);
      final cancel = ServerTransferCancel();
      var cancelledAt = 0;
      await fixture.run(batch, cancel: cancel, changed: () {
        final item = batch.items.first;
        if (!cancel.cancelled &&
            item.message == '校验' &&
            item.done > 0 &&
            item.done < item.size) {
          cancelledAt = item.done;
          cancel.cancel();
        }
      });
      expect(cancel.cancelled, isTrue);
      expect(cancelledAt, inExclusiveRange(0, _size));
      expect(batch.items.first.state, ServerUploadState.cancelled);
      expect(batch.items.first.result, isNull);
      expect(batch.items.last.state, ServerUploadState.waiting);
      await fixture.clean([]);
      final retry = await fixture.prepare([_first]);
      await fixture.run(retry);
      await fixture.verify(retry, 0, _first);
      await fixture.clean([_first]);
      _evidence('cancel-readback', {
        'cancelAfterVerifiedBytes': cancelledAt,
        'publishedBeforeRetry': false,
        'stagingCleaned': true,
        'connectionReused': true,
        'sha256': retry.items.first.sha256,
      });
    }, timeout: const Timeout(Duration(minutes: 2)));
  }, skip: python == null ? '需要隔离回环Python环境' : false);
}
