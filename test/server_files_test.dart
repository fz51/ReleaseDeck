import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/file_publish.dart';

void main() {
  test('文件名阻止路径、平台保留名和不可见控制，原子完成不覆盖已有目标', () async {
    for (final name in [
      '',
      '../escape',
      'dir/file',
      r'dir\file',
      'NUL.txt',
      'COM1',
      'trailing.',
      '\u202efile',
      'bad\nname'
    ]) {
      expect(serverFileNameError(name), isNotNull, reason: name);
    }
    expect(serverFileNameError('资料 v1.0.zip'), isNull);
    final directory = await Directory.systemTemp.createTemp('server-publish-');
    addTearDown(() => directory.delete(recursive: true));
    final part = File('${directory.path}/part')..writeAsStringSync('complete');
    final target = File('${directory.path}/target')..writeAsStringSync('keep');
    expect(() => publishReceivedFile(part, target), throwsA(isA<Exception>()));
    expect(target.readAsStringSync(), 'keep');
    target.deleteSync();
    publishReceivedFile(part, target);
    expect(target.readAsStringSync(), 'complete');
  });

  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('真实回环SFTP：流式校验、无覆盖、取消清理、链接与路径保护、连接中断', () async {
    final root = await Directory.systemTemp.createTemp('server-files-fixture-');
    final local = await Directory.systemTemp.createTemp('server-files-local-');
    addTearDown(() => root.delete(recursive: true));
    addTearDown(() => local.delete(recursive: true));
    final process = await Process.start(
        python!, ['test/server_fixture.py', root.path, 'files']);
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
    final config = jsonDecode(await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first) as Json;
    final host = ServerHost(
        id: 'a' * 32,
        name: '回环',
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    final session = await const ServerTransport().open(
        host,
        Auth(config['password']),
        (value) async => value == config['fingerprint']);
    addTearDown(session.close);
    // 消费终端输出，避免独立shell的缓冲影响传输测试。
    final output = session.output.listen((_) {});
    addTearDown(output.cancel);
    final files = session as ServerFileSession;
    final source = File('${local.path}/source.bin');
    final bytes = List<int>.generate(2 * 1024 * 1024 + 17, (i) => i % 251);
    await source.writeAsBytes(bytes);
    final progress = <(int, int, String)>[];
    final sent = await files.upload(source, '/uploaded.bin',
        cancel: ServerTransferCancel(),
        onProgress: (done, total, phase) => progress.add((done, total, phase)));
    expect(sent.size, bytes.length);
    expect(sent.sha256, sha256.convert(bytes).toString());
    expect(sent.notice, isEmpty);
    expect((await File('${root.path}/uploaded.bin').readAsBytes()), bytes);
    expect(progress.where((row) => row.$3 == '上传').length, greaterThan(2));
    expect(progress.any((row) => row.$3 == '校验'), isTrue);
    expect(
        await root
            .list()
            .where((entry) => entry.path.contains('.releasedeck-sftp-'))
            .isEmpty,
        isTrue);

    if (!Platform.isWindows) {
      expect(
          (await File('${root.path}/uploaded.bin').stat()).mode & 0x1ff, 0x180);
    }
    final target = File('${local.path}/download.bin');
    final downloaded = await files.download('/uploaded.bin', target,
        cancel: ServerTransferCancel());
    expect(downloaded.sha256, sent.sha256);
    expect(await target.readAsBytes(), bytes);
    await expectLater(
        files.download('/uploaded.bin', target, cancel: ServerTransferCancel()),
        throwsA(isA<ServerTransferFailure>()
            .having((error) => error.message, '提示', contains('存在'))));
    await expectLater(
        files.upload(source, '/existing.bin', cancel: ServerTransferCancel()),
        throwsA(isA<ServerTransferFailure>()));
    expect(await File('${root.path}/existing.bin').readAsString(),
        'existing-target');

    final uploadCancel = ServerTransferCancel();
    await expectLater(
        files.upload(source, '/cancelled.bin', cancel: uploadCancel,
            onProgress: (done, total, phase) {
          if (done > 0) uploadCancel.cancel();
        }),
        throwsA(isA<ServerTransferFailure>()
            .having((error) => error.cancelled, '取消', isTrue)
            .having((error) => error.cleanupPending, '已清理', isFalse)));
    expect(await File('${root.path}/cancelled.bin').exists(), isFalse);
    expect(
        await root
            .list()
            .where((entry) => entry.path.contains('.releasedeck-sftp-'))
            .isEmpty,
        isTrue);
    final downloadCancel = ServerTransferCancel();
    await expectLater(
        files.download('/uploaded.bin', File('${local.path}/cancelled.bin'),
            cancel: downloadCancel, onProgress: (done, total, phase) {
          if (done > 0) downloadCancel.cancel();
        }),
        throwsA(isA<ServerTransferFailure>()
            .having((error) => error.cancelled, '取消', isTrue)));
    expect(await File('${local.path}/cancelled.bin').exists(), isFalse);
    expect(
        await local
            .list()
            .where((entry) => entry.path.contains('.releasedeck-sftp-'))
            .isEmpty,
        isTrue);

    var mutated = false;
    await expectLater(
        files.upload(source, '/changed-source.bin',
            cancel: ServerTransferCancel(), onProgress: (done, total, phase) {
          if (done > 0 && !mutated) {
            mutated = true;
            source.writeAsBytesSync([]);
          }
        }),
        throwsA(isA<ServerTransferFailure>()));
    expect(await File('${root.path}/changed-source.bin').exists(), isFalse);
    expect(
        await root
            .list()
            .where((entry) => entry.path.contains('.releasedeck-sftp-'))
            .isEmpty,
        isTrue);
    await source.writeAsBytes(bytes);
    mutated = false;
    await expectLater(
        files.upload(source, '/changed-remote.bin',
            cancel: ServerTransferCancel(), onProgress: (done, total, phase) {
          if (phase == '校验' && !mutated) {
            mutated = true;
            final staging = root.listSync().whereType<Directory>().singleWhere(
                (entry) => entry.path.contains('.releasedeck-sftp-'));
            File('${staging.path}/payload.part')
                .writeAsStringSync('extra', mode: FileMode.append);
          }
        }),
        throwsA(isA<ServerTransferFailure>()));
    expect(await File('${root.path}/changed-remote.bin').exists(), isFalse);
    expect(
        await root
            .list()
            .where((entry) => entry.path.contains('.releasedeck-sftp-'))
            .isEmpty,
        isTrue);

    for (final path in [
      '/linked-dir/escape.bin',
      '/sub/../escape.bin',
      '/sub//escape.bin',
      '/link.log'
    ]) {
      await expectLater(
          files.upload(source, path, cancel: ServerTransferCancel()),
          throwsA(isA<ServerTransferFailure>()));
    }
    await expectLater(
        files.download('/link.log', File('${local.path}/linked.bin'),
            cancel: ServerTransferCancel()),
        throwsA(isA<ServerTransferFailure>()));
    final link = Link('${local.path}/source-link')..createSync(source.path);
    await expectLater(
        files.upload(File(link.path), '/local-link.bin',
            cancel: ServerTransferCancel()),
        throwsA(isA<ServerTransferFailure>()));
    final linkedDirectory = Link('${local.path}/linked-directory')
      ..createSync(local.path);
    await expectLater(
        files.download(
            '/uploaded.bin', File('${linkedDirectory.path}/escape.bin'),
            cancel: ServerTransferCancel()),
        throwsA(isA<ServerTransferFailure>()));
    expect(await File('${root.path}/sub/escape.bin').exists(), isFalse);

    var created = false;
    await expectLater(
        files.upload(source, '/raced.bin', cancel: ServerTransferCancel(),
            onProgress: (done, total, phase) {
          if (done > 0 && !created) {
            created = true;
            File('${root.path}/raced.bin').writeAsStringSync('other-writer');
          }
        }),
        throwsA(isA<ServerTransferFailure>()));
    expect(await File('${root.path}/raced.bin').readAsString(), 'other-writer');
    created = false;
    final racedLocal = File('${local.path}/raced.bin');
    await expectLater(
        files.download('/uploaded.bin', racedLocal,
            cancel: ServerTransferCancel(), onProgress: (done, total, phase) {
          if (done > 0 && !created) {
            created = true;
            racedLocal.writeAsStringSync('local-writer');
          }
        }),
        throwsA(isA<ServerTransferFailure>()));
    expect(await racedLocal.readAsString(), 'local-writer');
    expect(
        await local
            .list()
            .where((entry) => entry.path.contains('.releasedeck-sftp-'))
            .isEmpty,
        isTrue);

    await expectLater(
        files.upload(source, '/interrupted.bin', cancel: ServerTransferCancel(),
            onProgress: (done, total, phase) {
          if (done > 0) session.close();
        }),
        throwsA(isA<ServerTransferFailure>()
            .having((error) => error.cleanupPending, '断线后结果未确认', isTrue)));
    expect(await File('${root.path}/interrupted.bin').exists(), isFalse);
    final recovery = await const ServerTransport().open(
        host,
        Auth(config['password']),
        (value) async => value == config['fingerprint']);
    addTearDown(recovery.close);
    final recoveryOutput = recovery.output.listen((_) {});
    addTearDown(recoveryOutput.cancel);
    await expectLater(
        (recovery as ServerFileSession).upload(source, '/lost-response.bin',
            cancel: ServerTransferCancel()),
        throwsA(isA<ServerTransferFailure>()
            .having((error) => error.message, '响应丢失须核对', contains('未获得确认'))));
    expect(await File('${root.path}/lost-response.bin').readAsBytes(), bytes);
  },
      skip: python == null ? '需要本机隔离 SSH Python 环境' : false,
      timeout: const Timeout(Duration(minutes: 2)));
}
