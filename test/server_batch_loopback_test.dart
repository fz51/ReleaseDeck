import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_batch.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_checksum.dart';
import 'package:releasedeck/server_files.dart';

Future<Directory> _temp() async {
  final temp = await Directory.systemTemp.createTemp('rd-sftp-batch-');
  addTearDown(() => temp.delete(recursive: true));
  return Directory(await temp.resolveSymbolicLinks());
}

Future<ServerSession> _connect(String python, Directory home) async {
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
  return session;
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('关闭暂存后撤销授权不提交，最终核对时取消保留成品并报告待核实', () async {
    final home = await _temp(), folder = await _temp();
    File('${home.path}/example.dat').writeAsStringSync('example');
    final session = await _connect(python!, home);
    final files = session as ServerFileSession;
    final local = File('${folder.path}/received.dat');
    final stages = <String>[];
    await expectLater(
        files.download('/example.dat', local,
            cancel: ServerTransferCancel(beforeSave: () async {
              stages.add('before');
              return true;
            }, beforePublish: () async {
              stages.add('gate');
              return false;
            }), onProgress: (_, __, phase) {
          if (phase == '核对暂存文件') stages.add('audit');
        }),
        throwsA(isA<ServerTransferFailure>()
            .having((e) => e.uncertain, '未提交', false)));
    expect(stages, ['before', 'audit', 'gate']);
    expect(folder.listSync(), isEmpty);
    final stop = ServerTransferCancel();
    await expectLater(
        files.download('/example.dat', local, cancel: stop,
            onProgress: (_, __, phase) {
          if (phase == '核对本机文件') stop.cancel();
        }),
        throwsA(isA<ServerTransferFailure>()
            .having((e) => e.cancelled, '已取消', true)
            .having((e) => e.uncertain, '保留并提示核对', true)));
    expect(local.readAsStringSync(), 'example');
    expect(folder.listSync(), hasLength(1));
    expect(await File('${home.path}/events').readAsLines(),
        ['connect', 'password', 'sftp']);
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);

  test('已核对文件在下载前被同长同时间替换，单件和批量均在保存之前拒绝', () async {
    final home = await _temp(), folder = await _temp();
    final sample = File('${home.path}/package.bin')..writeAsStringSync('alpha');
    final stamp = DateTime.utc(2023, 5, 4);
    sample.setLastModifiedSync(stamp);
    final session = await _connect(python!, home);
    final history = session as ServerDownloadHistory;
    final files = session as ServerFileSession;
    final checksum = session as ServerChecksumSession;
    Future<ServerFile> list() async => (await session.list('.'))
        .files
        .singleWhere((f) => f.name == 'package.bin');
    final original = await list();
    expect(history.observedSha256(original), isNull);
    final observed = await checksum.checksum(original,
        isCurrent: () => true, cancel: ServerTransferCancel());
    expect(observed, sha256.convert(utf8.encode('alpha')).toString());
    expect(history.observedSha256(original), observed);
    final destination = File('${folder.path}/package.bin');
    final changed = sha256.convert(utf8.encode('bravo')).toString();
    Future<ServerTransferResult> get(ServerFile file, String? requiredDigest) =>
        files.download(file.path, destination,
            expected: file.downloadSnapshot(requiredDigest),
            cancel: ServerTransferCancel());
    final refused = throwsA(isA<ServerTransferFailure>()
        .having((e) => e.uncertain, '没有已交付文件', isFalse)
        .having((e) => e.message, '内容核对', contains('SHA-256')));
    await expectLater(get(original, 'xyz'), refused);
    await expectLater(get(original, changed), refused);
    sample.writeAsStringSync('bravo', flush: true);
    sample.setLastModifiedSync(stamp);
    expect(sample.lengthSync(), original.size);
    expect(sample.lastModifiedSync().millisecondsSinceEpoch ~/ 1000,
        original.modified);
    await expectLater(get(original, history.observedSha256(original)), refused);
    final batch =
        ServerDownloadBatch(session: files, directory: '/', files: [original]);
    await batch.run(folder,
        cancel: ServerTransferCancel(),
        isCurrent: () => true,
        onChanged: () {});
    expect(batch.items.single.state, ServerDownloadState.failed);
    expect(batch.items.single.message, contains('SHA-256'));
    expect(folder.listSync(), isEmpty);
    // 显式刷新使旧快照过期，不能把它当作新授权的同名条目。
    final fresh = await list();
    expect(() => history.observedSha256(original),
        throwsA(isA<ServerTransferFailure>()));
    expect(history.observedSha256(fresh), isNull);
    await batch.run(folder,
        cancel: ServerTransferCancel(),
        isCurrent: () => true,
        onChanged: () {});
    expect(batch.items.single.message, contains('列表已变化'));
    expect(folder.listSync(), isEmpty);
    final result = await get(fresh, changed);
    expect(result.sha256, changed);
    expect(destination.readAsStringSync(), 'bravo');
    expect(await File('${home.path}/events').readAsLines(),
        ['connect', 'password', 'sftp']);
    stdout.writeln(jsonEncode({
      'downloadApprovalLive': true,
      'sameSize': true,
      'sameMtime': true,
      'previous': observed,
      'afterRefresh': result.sha256,
      'singleRejected': true,
      'batchRejected': true,
      'staleRetryRejected': true
    }));
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);

  test('只读 SFTP 回环批量下载，拒绝覆盖与过期快照，取消清理且重试仅取未成功文件', () async {
    final home = await _temp();
    final local = await _temp();
    final retry = await _temp();
    File source(String name) => File('${home.path}/$name');
    const first = 'a.bin', second = 'b 中文.txt', third = 'c.bin';
    final samples = {
      first: List<int>.generate(256 * 1024 + 19, (i) => i % 251),
      second: utf8.encode('测试目录中的合成文档\n'),
      third: [0, 255, 65, 0],
    };
    for (final entry in samples.entries) {
      await source(entry.key).writeAsBytes(entry.value);
    }
    final stale = await source('before.txt').writeAsString('old');
    if (!Platform.isWindows) {
      await source('before.bin').writeAsBytes(samples[third]!);
    }
    final session = await _connect(python!, home);
    final listing = await session.list('.');
    ServerDownloadBatch select(List<String> names) => ServerDownloadBatch(
            session: session as ServerFileSession,
            directory: listing.path,
            files: [
              for (final name in names)
                listing.files.singleWhere((file) => file.name == name)
            ]);
    Future<void> run(ServerDownloadBatch batch, Directory destination) async {
      await batch.run(destination,
          cancel: ServerTransferCancel(),
          isCurrent: () => true,
          onChanged: () {});
    }

    Future<void> verify(ServerDownloadBatch batch, int i, Directory dir) async {
      final item = batch.items[i];
      final data = samples[item.file.name]!;
      final saved =
          File('${dir.path}${Platform.pathSeparator}${item.file.name}');
      expect(item.state, ServerDownloadState.saved, reason: item.message);
      expect(item.result!.path, saved.path);
      expect(item.result!.size, data.length);
      expect(item.result!.sha256, sha256.convert(data).toString());
      expect(await saved.readAsBytes(), data);
    }

    final batch = select(samples.keys.toList());
    final existing = await File('${local.path}/$second').writeAsString('keep');
    await run(batch, local);
    expect(batch.items.map((item) => item.state), [
      ServerDownloadState.saved,
      ServerDownloadState.failed,
      ServerDownloadState.waiting,
    ]);
    await verify(batch, 0, local);
    expect(await existing.readAsString(), 'keep');
    expect(await local.list().length, 2);
    expect(await File('${local.path}/$third').exists(), isFalse);

    // 更换本机目录后只下载剩余项，首件保留原路径和结果。
    await run(batch, retry);
    await verify(batch, 0, local);
    await verify(batch, 1, retry);
    await verify(batch, 2, retry);
    expect(await retry.list().length, 2);
    expect(await File('${retry.path}/$first').exists(), isFalse);
    expect(await existing.readAsString(), 'keep');

    // 用本机夹具制造旧快照。仅大小发生变化，另一项在选择后被换为链接。
    final empty = await _temp();
    final changed = select(['before.txt', third]);
    final stamp = await stale.lastModified();
    await stale.writeAsString('longer');
    await stale.setLastModified(stamp);
    await run(changed, empty);
    expect(changed.items.first.state, ServerDownloadState.failed);
    expect(changed.items.last.state, ServerDownloadState.waiting);
    expect(await empty.list().isEmpty, isTrue);
    if (!Platform.isWindows) {
      final swapped = select(['before.bin', third]);
      await source('before.bin').delete();
      await Link(source('before.bin').path).create(third);
      await run(swapped, empty);
      expect(swapped.items.first.state, ServerDownloadState.failed);
      expect(swapped.items.last.state, ServerDownloadState.waiting);
      expect(await empty.list().isEmpty, isTrue);
    }

    final interrupt = select([first, third]);
    final cancel = ServerTransferCancel();
    await interrupt.run(empty,
        cancel: cancel,
        isCurrent: () => true,
        onChanged: () {
          final row = interrupt.items.first;
          if (row.state == ServerDownloadState.running && row.done > 0) {
            cancel.cancel();
          }
        });
    expect(cancel.cancelled, isTrue);
    expect(interrupt.items.first.state, ServerDownloadState.cancelled);
    expect(interrupt.items.last.state, ServerDownloadState.waiting);
    expect(await empty.list().isEmpty, isTrue);
    await run(interrupt, empty);
    await verify(interrupt, 0, empty);
    await verify(interrupt, 1, empty);
    expect(await empty.list().length, 2);

    // 相同长度的损坏数据也不能发布。中断时保留之前已确认的文件。
    final damaged = await _temp();
    final corrupt = select([third]);
    var modified = false;
    await corrupt.run(damaged,
        cancel: ServerTransferCancel(),
        isCurrent: () => true,
        onChanged: () {
          if (!modified && corrupt.items.first.message == '核对暂存文件') {
            modified = true;
            final temp = damaged.listSync().whereType<Directory>().single;
            File('${temp.path}/payload.part').writeAsBytesSync([2, 2, 2, 2]);
          }
        });
    expect(modified, isTrue);
    expect(corrupt.items.first.state, ServerDownloadState.failed);
    expect(await damaged.list().isEmpty, isTrue);

    // 刚发布就被本机其他程序改写，不能当成成功或让重试再次提交此项。
    final replaced = await _temp();
    final audit = select([third, second]);
    var touched = false;
    final saved = File('${replaced.path}/$third');
    await audit.run(replaced,
        cancel: ServerTransferCancel(),
        isCurrent: () => true,
        onChanged: () {
          if (!touched && audit.items.first.message == '核对本机文件') {
            touched = true;
            saved.writeAsBytesSync([1, 1, 1, 1]);
          }
        });
    expect(touched, isTrue);
    expect(audit.items.first.state, ServerDownloadState.uncertain);
    expect(audit.items.last.state, ServerDownloadState.waiting);
    expect(await saved.readAsBytes(), [1, 1, 1, 1]);
    await run(audit, replaced);
    expect(audit.items.first.state, ServerDownloadState.uncertain);
    await verify(audit, 1, replaced);
    if (!Platform.isWindows) {
      final alias = Link('${local.path}/alias');
      await alias.create(replaced.path);
      final rejected = select([first]);
      await run(rejected, Directory(alias.path));
      expect(rejected.items.single.state, ServerDownloadState.failed);
      expect(await File('${replaced.path}/$first').exists(), isFalse);
    }

    for (final entry in samples.entries) {
      expect(await source(entry.key).readAsBytes(), entry.value);
    }
    expect(
        await source('events').readAsLines(), ['connect', 'password', 'sftp']);
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);
}
