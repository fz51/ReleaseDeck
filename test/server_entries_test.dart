import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_entries.dart';
import 'package:releasedeck/transport.dart';

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('真实SFTP：单层目录、文件和目录改名、属性、无覆盖、链接保护及未确认门禁', () async {
    final root = await Directory.systemTemp.createTemp('server-entry-fixture-');
    addTearDown(() => root.delete(recursive: true));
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
        name: '隔离条目',
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    Future<ServerSession> connect() async {
      final session = await const ServerTransport().open(
          host,
          Auth(config['password']),
          (pin) async => pin == config['fingerprint']);
      addTearDown(session.close);
      final output = session.output.listen((_) {});
      addTearDown(output.cancel);
      return session;
    }

    final session = await connect();
    final entries = session as ServerEntrySession;
    final created = await entries.createDirectory('/', '资料目录');
    expect(created.path, '/资料目录');
    expect(created.directory, isTrue);
    expect(await Directory('${root.path}/资料目录').exists(), isTrue);
    expect(created.mode! & 0x1ff, 0x1c0);
    expect(created.modified, isNotNull);
    await entries.createDirectory('/', r'$(touch must-not-run)');
    expect(await Directory('${root.path}/\$(touch must-not-run)').exists(),
        isTrue);
    expect(await File('${root.path}/must-not-run').exists(), isFalse);
    await File('${root.path}/资料目录/child.txt').writeAsString('child-data');
    final listing = await session.list('/');
    final file =
        listing.files.singleWhere((file) => file.name == 'existing.bin');
    expect(file.regular, isTrue);
    expect(file.modified, isNotNull);
    expect(file.mode, isNotNull);
    expect(file.uid, isNotNull);
    final renamed = await entries.renameEntry(file.snapshot, 'renamed.bin');
    expect(renamed.path, '/renamed.bin');
    expect(await File('${root.path}/renamed.bin').readAsString(),
        'existing-target');
    expect(await File('${root.path}/existing.bin').exists(), isFalse);
    final directory = (await session.list('/'))
        .files
        .singleWhere((file) => file.name == '资料目录');
    await entries.renameEntry(directory.snapshot, 'renamed-dir');
    expect(await File('${root.path}/renamed-dir/child.txt').readAsString(),
        'child-data');
    expect(await Directory('${root.path}/资料目录').exists(), isFalse);

    for (final name in [
      'renamed-dir',
      'renamed.bin',
      'link.log',
      'linked-dir'
    ]) {
      await expectLater(
          entries.createDirectory('/', name), throwsA(isA<TransportFailure>()));
    }
    for (final name in [
      '../escape',
      'one/two',
      '.',
      '..',
      '/absolute',
      'bad\nname'
    ]) {
      await expectLater(
          entries.createDirectory('/', name), throwsA(isA<TransportFailure>()));
    }
    await expectLater(entries.createDirectory('/linked-dir', 'escape'),
        throwsA(isA<TransportFailure>()));
    await expectLater(entries.createDirectory('/sub/../', 'escape'),
        throwsA(isA<TransportFailure>()));
    final currentFile = (await session.list('/'))
        .files
        .singleWhere((file) => file.name == 'renamed.bin');
    await expectLater(entries.renameEntry(currentFile.snapshot, 'app.log'),
        throwsA(isA<TransportFailure>()));
    await expectLater(entries.renameEntry(currentFile.snapshot, 'link.log'),
        throwsA(isA<TransportFailure>()));
    await expectLater(entries.renameEntry(currentFile.snapshot, 'RENAMED.bin'),
        throwsA(isA<TransportFailure>()));
    await expectLater(
        entries.renameEntry(
            const ServerEntrySnapshot(path: '/link.log', directory: false),
            'link-new'),
        throwsA(isA<TransportFailure>()));
    await expectLater(
        entries.renameEntry(
            const ServerEntrySnapshot(
                path: '/linked-dir/child', directory: false),
            'child-new'),
        throwsA(isA<TransportFailure>()));
    expect(await File('${root.path}/renamed.bin').readAsString(),
        'existing-target');
    final stale = currentFile.snapshot;
    await File('${root.path}/renamed.bin').writeAsString('changed-size');
    await expectLater(
        entries.renameEntry(stale, 'stale.bin'),
        throwsA(isA<ServerEntryFailure>()
            .having((error) => error.uncertain, '预检拒绝', isFalse)));
    expect(await File('${root.path}/stale.bin').exists(), isFalse);
    final fresh = (await session.list('/'))
        .files
        .singleWhere((file) => file.name == 'renamed.bin');
    await expectLater(entries.renameEntry(fresh.snapshot, 'raced-entry.bin'),
        throwsA(isA<ServerEntryFailure>()));
    expect(await File('${root.path}/raced-entry.bin').readAsString(),
        'other-writer');
    expect(
        await File('${root.path}/renamed.bin').readAsString(), 'changed-size');
    final freshDir = (await session.list('/'))
        .files
        .singleWhere((file) => file.name == 'renamed-dir');
    await expectLater(entries.renameEntry(freshDir.snapshot, 'raced-entry-dir'),
        throwsA(isA<ServerEntryFailure>()));
    expect(await File('${root.path}/raced-entry-dir/sentinel').readAsString(),
        'keep');
    expect(await File('${root.path}/renamed-dir/child.txt').readAsString(),
        'child-data');
    await expectLater(
        entries.createDirectory('/', 'denied-entry'),
        throwsA(isA<ServerEntryFailure>()
            .having((error) => error.uncertain, '权限拒绝为已知失败', isFalse)));
    expect(await Directory('${root.path}/denied-entry').exists(), isFalse);

    final first = entries.createDirectory('/', 'first-busy');
    await expectLater(entries.createDirectory('/', 'second-busy'),
        throwsA(isA<ServerEntryFailure>()));
    await first;
    expect(await Directory('${root.path}/second-busy').exists(), isFalse);
    await expectLater(
        entries.createDirectory('/', 'entry-stat-denied'),
        throwsA(isA<ServerEntryFailure>()
            .having((error) => error.uncertain, '已执行但核对未知', isTrue)));
    expect(await Directory('${root.path}/entry-stat-denied').exists(), isTrue);
    await expectLater(
        entries.createDirectory('/', 'blocked-until-review'),
        throwsA(isA<ServerEntryFailure>()
            .having((error) => error.message, '禁止盲重试', contains('刷新'))));
    expect(
        await Directory('${root.path}/blocked-until-review').exists(), isFalse);
    await session.list('/');
    await entries.createDirectory('/', 'after-review');
    expect(await Directory('${root.path}/after-review').exists(), isTrue);

    await expectLater(
        entries.createDirectory('/', 'lost-entry-dir'),
        throwsA(isA<ServerEntryFailure>()
            .having((error) => error.uncertain, '创建响应丢失', isTrue)));
    expect(await Directory('${root.path}/lost-entry-dir').exists(), isTrue);
    final reconnected = await connect();
    final recovered = reconnected as ServerEntrySession;
    final reconnectListing = await reconnected.list('/');
    expect(reconnectListing.files.any((file) => file.name == 'lost-entry-dir'),
        isTrue);
    final toRename = reconnectListing.files
        .singleWhere((file) => file.name == 'renamed.bin');
    await expectLater(
        recovered.renameEntry(toRename.snapshot, 'entry-lost.bin'),
        throwsA(isA<ServerEntryFailure>()
            .having((error) => error.uncertain, '改名响应丢失', isTrue)));
    expect(await File('${root.path}/entry-lost.bin').readAsString(),
        'changed-size');
    expect(await File('${root.path}/renamed.bin').exists(), isFalse);
  },
      skip: python == null ? '需要隔离本机SSH Python环境' : false,
      timeout: const Timeout(Duration(minutes: 2)));
}
