import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_preview.dart';
import 'package:releasedeck/server_logs.dart';
import 'package:releasedeck/transport.dart';

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('仅 SFTP 回环预览小文本，拒绝敏感内容、二进制、链接和已变化的文件', () async {
    final home = await Directory.systemTemp.createTemp('rd-preview-');
    addTearDown(() => home.delete(recursive: true));
    File file(String name) => File('${home.path}/$name');
    const ordinary = '版本说明\n只读预览\n';
    const config = 'service=example\npassword=test-example-value\n';
    const fakeKey = '-----BEGIN OPENSSH PRIVATE KEY-----\n'
        'synthetic-fixture-only\n-----END OPENSSH PRIVATE KEY-----\n';
    await file('notes.txt').writeAsString(ordinary);
    final exactLimit = 'x' * serverPreviewLimit;
    await file('exact.txt').writeAsString(exactLimit);
    await file('understated.txt').writeAsString(exactLimit);
    await file('settings.txt').writeAsString(config);
    const protected = 'token=first\nport=8080\n';
    final original = await file('auth.ini').writeAsString(protected);
    await file('service.yaml').writeAsString(
        'password: |-\n  secret-one\n  secret-two\nmode: test\n');
    await file('credentials-backup.conf').writeAsString('synthetic-sensitive');
    await file('invalid.txt').writeAsBytes([0xf0, 0x80, 0x80, 0x80]);
    const regression = '{"credentials":[[],\n"CANARY_A"]}\n'
        '{"password":"a","token":[\n"CANARY_B"]}\n'
        'url=postgres://db:CANARY_C&token=abc@host/db\nport=8080\n';
    await file('url.conf').writeAsString(regression);
    await file('raw.txt').writeAsBytes([65, 0, 66, 10]);
    await file('id_ed25519').writeAsString(fakeKey);
    await file('README.txt').writeAsString(fakeKey);
    await file('large.txt').writeAsString('x' * (serverPreviewLimit + 1));
    final resized = await file('size.txt').writeAsString('old');
    final updated = await file('time.txt').writeAsString('old');
    if (!Platform.isWindows) {
      await Link('${home.path}/alias.txt').create('notes.txt');
      await file('swap.txt').writeAsString(ordinary);
    }

    final process = await Process.start(python!, [
      '-I',
      'test/server_capabilities_fixture.py',
      home.path,
      'preview-limit',
    ]);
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
    final server = jsonDecode(line) as Map<String, dynamic>;
    final host = ServerHost(
        id: '1' * 32,
        name: '回环',
        user: 'test',
        host: '127.0.0.1',
        port: server['port']);
    final session = await const ServerTransport().open(host,
        Auth(server['password']), (fp) async => fp == server['fingerprint']);
    addTearDown(session.close);
    expect(serverHasSftp(session), isTrue);
    expect(serverHasTerminal(session), isFalse);
    final preview = session as ServerPreviewSession;
    final listed = (await session.list('.')).files;
    ServerFile entry(String name) => listed.singleWhere((f) => f.name == name);
    Future<String> read(String name) =>
        Future.sync(() => preview.preview(entry(name)));

    expect(await read('notes.txt'), ordinary);
    expect((await read('exact.txt')).length, serverPreviewLimit);
    await expectLater(read('understated.txt').then((s) => s.length),
        throwsA(isA<ServerPreviewFailure>()));
    expect(await file('events').readAsLines(), contains('extra-byte'));
    final text = await read('settings.txt');
    expect(text, contains('service=example'));
    expect(text, contains('[REDACTED]'));
    expect(text, isNot(contains('test-example-value')));
    expect(await file('settings.txt').readAsString(), config);

    final masked = await read('service.yaml');
    expect(masked, isNot(contains('secret-')));
    expect(masked, contains('mode: test'));
    final originalEntry = entry('auth.ini');
    final initial = await preview.preview(originalEntry);
    expect(initial, contains('token=[REDACTED]'));
    // 伪造与目录条目字段相同的对象也不是此会话当前列表的授权。
    await expectLater(
        preview.preview(ServerFile(
            name: originalEntry.name,
            path: originalEntry.path,
            mode: originalEntry.mode,
            uid: originalEntry.uid,
            gid: originalEntry.gid,
            modified: originalEntry.modified,
            size: originalEntry.size)),
        throwsA(isA<ServerPreviewFailure>()));
    final time = await original.lastModified();
    final replacement = await file('temp.ini')
        .writeAsString(protected.replaceFirst('first', 'other'));
    await replacement.setLastModified(time);
    await replacement.rename(original.path);
    expect(await original.length(), originalEntry.size);
    // 同大小、同 mtime、同权限且脱敏后完全一致，原始内容变化仍拒绝复用快照。
    await expectLater(
        preview.preview(originalEntry),
        throwsA(isA<ServerPreviewFailure>()
            .having((e) => e.message, '提示', contains('文件内容已变化'))));
    final logs = session as ServerLogSession;
    for (final path in [
      '/url.conf',
      '/id_ed25519',
      '/credentials-backup.conf'
    ]) {
      await expectLater(session.read(path), throwsA(isA<TransportFailure>()));
      await expectLater(logs.readLog(path), throwsA(isA<TransportFailure>()));
    }
    expect(await session.read('/test.log'), 'only fixture\n');
    expect(
        utf8.decode((await logs.readLog('/test.log')).bytes), 'only fixture\n');
    final safe = await read('url.conf');
    expect(safe, isNot(contains('CANARY')));
    expect(safe, contains('url=postgres://[REDACTED]@host/db'));
    expect(await read('url.conf'), safe);
    expect(await file('url.conf').readAsString(), regression);
    // 分开验证大小和修改时间，避免只有一个字段生效也能通过。
    final oldTime = await resized.lastModified();
    await resized.writeAsString('longer');
    await resized.setLastModified(oldTime);
    final stamp = await updated.lastModified();
    await updated.writeAsString('new');
    await updated.setLastModified(stamp.subtract(const Duration(seconds: 10)));
    if (!Platform.isWindows) {
      expect(entry('alias.txt').link, isTrue);
      expect(entry('swap.txt').regular, isTrue);
      await file('swap.txt').delete();
      await Link('${home.path}/swap.txt').create('notes.txt');
    }
    for (final name in [
      'raw.txt',
      'invalid.txt',
      'credentials-backup.conf',
      'id_ed25519',
      'README.txt',
      'large.txt',
      'size.txt',
      'time.txt',
      if (!Platform.isWindows) ...['alias.txt', 'swap.txt'],
    ]) {
      await expectLater(read(name), throwsA(isA<TransportFailure>()),
          reason: name);
    }

    // 重新列目录得到有效快照，拒绝过期内容后仍可使用原 SFTP 会话。
    final fresh = (await session.list('.')).files;
    await expectLater(read('notes.txt'), throwsA(isA<ServerPreviewFailure>()));
    expect(
        await preview.preview(fresh.singleWhere((f) => f.name == 'auth.ini')),
        initial);
    expect(await original.readAsString(),
        protected.replaceFirst('first', 'other'));
    for (final item in {'size.txt': 'longer', 'time.txt': 'new'}.entries) {
      final current = fresh.singleWhere((f) => f.name == item.key);
      expect(await preview.preview(current), item.value);
    }
    expect(await file('events').readAsLines(),
        ['connect', 'password', 'sftp', 'extra-byte']);
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);
}
