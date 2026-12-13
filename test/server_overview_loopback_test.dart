import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_overview.dart';
import 'package:releasedeck/transport.dart';

Future<ServerSession> _open(String python, Directory home,
    {String mode = 'files'}) async {
  final process = await Process.start(
      python, ['-I', 'test/server_capabilities_fixture.py', home.path, mode]);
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
  expect(session, isA<ServerOverviewSession>());
  return session;
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('仅 SFTP 回环读取合成 Linux 概况，拒绝过期会话、超长内容和链接，不回退到 shell', () async {
    final home = await Directory.systemTemp.createTemp('rd-overview-');
    addTearDown(() => home.delete(recursive: true));
    final proc = await Directory('${home.path}/proc').create();
    File sample(String name) => File('${proc.path}/$name');
    const load = '0.25 1.50 2.75 3/412 9876\n';
    const memory = 'MemTotal:       8192000 kB\n'
        'MemFree:         102400 kB\n'
        'MemAvailable:   3145728 kB\n';
    const uptime = '1000.25 800.00\n';
    // 真机的 stat 还包含许多逐核行，首行之后的内容不参与概况计算。
    final extra = 'cpu0  1 0 1 8 0 0 0 0 0 0\n' * 40;
    final first = 'cpu  120 0 50 830 0 0 0 0 0 0\n$extra';
    final second = 'cpu  150 0 60 890 0 0 0 0 0 0\n$extra';
    final samples = {
      'loadavg': load,
      'meminfo': memory,
      'uptime': uptime,
      'stat': first,
    };
    for (final entry in samples.entries) {
      await sample(entry.key).writeAsString(entry.value);
    }

    final session = await _open(python!, home);
    final overview = session as ServerOverviewSession;
    Future<ServerOverview> read([bool Function()? current]) => Future.sync(
        () => overview.readOverview(isCurrent: current ?? (() => true)));
    final denied = throwsA(isA<TransportFailure>());
    final before = await read();
    expect(before.load1, 0.25);
    expect(before.load5, 1.5);
    expect(before.load15, 2.75);
    expect(before.memoryTotalKiB, 8192000);
    expect(before.memoryAvailableKiB, 3145728);
    expect(before.uptimeSeconds, 1000.25);
    expect(before.cpuPercentSince(null), isNull);
    await sample('stat').writeAsString(second);
    await sample('uptime').writeAsString('1001.25 800.60\n');
    final after = await read();
    expect(after.cpuPercentSince(before), closeTo(40, 0.001));

    var checks = 0;
    await expectLater(read(() => ++checks < 1), denied);
    expect(checks, 1);
    checks = 0;
    await expectLater(read(() => ++checks < 2), denied);
    expect(checks, 2);

    // 只在回环夹具目录里改样本。前缀可解析时也必须拒绝超过上限的首行。
    final tooLong = {
      'loadavg': '0.25 1.50 2.75 ${' ' * 128}3/412 9876\n',
      'uptime': '1001.25 ${' ' * 128}800.60\n',
      'meminfo': memory + 'MemFree: 0 kB\n' * 640,
      'stat': 'cpu ${' ' * 512}120 0 50 830 0 0 0 0 0 0\n',
    };
    for (final entry in tooLong.entries) {
      final file = sample(entry.key);
      await file.writeAsString(entry.value);
      await expectLater(read(), denied, reason: entry.key);
      await file.writeAsString(samples[entry.key]!);
    }

    if (!Platform.isWindows) {
      final file = sample('meminfo');
      expect((await Process.run('chmod', ['000', file.path])).exitCode, 0);
      try {
        await expectLater(read(), denied, reason: '无读取权限');
      } finally {
        expect((await Process.run('chmod', ['600', file.path])).exitCode, 0);
      }
      final original = await file.rename('${file.path}.bak');
      final alias = await Link(file.path).create('meminfo.bak');
      await expectLater(read(), denied, reason: '文件链接到相同内容');
      await alias.delete();
      await original.rename(file.path);

      final real = await proc.rename('${home.path}/proc-real');
      final directoryLink = await Link(proc.path).create('proc-real');
      await expectLater(read(), denied, reason: '父目录链接到相同内容');
      await directoryLink.delete();
      await real.rename(proc.path);
    }

    expect((await read()).memoryAvailableKiB, 3145728);
    for (final entry in samples.entries) {
      expect(await sample(entry.key).readAsString(), entry.value);
    }
    expect(await File('${home.path}/events').readAsLines(),
        ['connect', 'password', 'sftp']);
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);
  test('零声明长度的合成 procfs 仍能读取，严格限定四个只读入口和实际字节', () async {
    final home = await Directory.systemTemp.createTemp('rd-overview-zero-');
    addTearDown(() => home.delete(recursive: true));
    final proc = await Directory('${home.path}/proc').create();
    File sample(String name) => File('${proc.path}/$name');
    await sample('loadavg').writeAsString('0.25 1.50 2.75 2/32 54321\n');
    await sample('uptime').writeAsString('800.00 523.50\n');
    await sample('meminfo')
        .writeAsString('MemTotal: 65536 kB\nMemAvailable: 16384 kB\n');
    await sample('stat')
        .writeAsString('cpu 150 0 20 630 0 0 0 0 0 0\ncpu0 150 0 20 630\n');
    final session = await _open(python!, home, mode: 'overview');
    final overview = session as ServerOverviewSession;
    Future<ServerOverview> read() =>
        overview.readOverview(isCurrent: () => true);
    final value = await read();
    expect(value.load1, 0.25);
    expect(value.memoryPercent, 75);
    expect(value.uptimeSeconds, 800);
    await sample('loadavg')
        .writeAsString('0.25 1.50 2.75 ${' ' * 160}2/32 54321\n');
    await expectLater(read(), throwsA(isA<TransportFailure>()));
    expect(await File('${home.path}/events').readAsLines(), [
      'connect',
      'password',
      'sftp',
      'read /proc/loadavg',
      'read /proc/uptime',
      'read /proc/meminfo',
      'read /proc/stat',
      'read /proc/loadavg'
    ]);
  }, skip: python == null ? '需要隔离回环 Python 环境' : false);
}
