// Opt in with RELEASEDECK_BENCH_SFTP=1 and RELEASEDECK_SSH_TEST_PYTHON.
// One real, pinned loopback SSH connection, SFTP only. Warm local caches,
// no injected latency. Time the production single-file download through
// publication and cleanup. Preparation and independent verification are outside
// the timer. Timer gaps include OS scheduling and GC, not just Dart work.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/private_workspace.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';

const _size = 2 * 1024 * 1024 + 17;
const _period = Duration(milliseconds: 4);

Future<ServerFileSession> _connect(String python, Directory home) async {
  final process = await Process.start(python,
      ['-I', '-B', 'test/server_capabilities_fixture.py', home.path, 'files']);
  final drained = process.stderr.drain<void>();
  addTearDown(() async {
    await process.stdin.close();
    final code = await process.exitCode.timeout(const Duration(seconds: 5),
        onTimeout: () {
      process.kill();
      return -1;
    });
    await drained;
    expect(code, 0, reason: '隔离 SFTP 夹具退出异常，已抑制原始诊断。');
  });

  final ServerSession session;
  try {
    final line = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 10));
    final config = jsonDecode(line) as Map<String, dynamic>;
    final host = ServerHost(
        id: '1' * 32,
        name: 'SFTP 回环',
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    session = await const ServerTransport().open(host, Auth(config['password']),
        (fp) async => fp == config['fingerprint']);
  } catch (_) {
    fail('隔离 SFTP 夹具未启动或认证失败，已抑制握手内容。');
  }
  addTearDown(session.close);
  expect(serverHasSftp(session), isTrue);
  expect(serverHasTerminal(session), isFalse);
  return session as ServerFileSession;
}

Future<void> _trial(ServerFileSession session, Directory local, Uint8List data,
    String expected, int round) async {
  final target = File.fromUri(local.uri.resolve('download.bin'));
  final cancel = ServerTransferCancel();
  final clock = Stopwatch();
  var last = 0, gap = 0, ticks = 0;
  var over16 = 0, over50 = 0;
  var done = 0, updates = 0, lastDataUs = 0;
  var ordered = true;
  void sample() {
    final now = clock.elapsedMicroseconds;
    final interval = now - last;
    if (interval > gap) gap = interval;
    if (interval > 16000) over16++;
    if (interval > 50000) over50++;
    last = now;
  }

  final ServerTransferResult result;
  clock.start();
  final timer = Timer.periodic(_period, (_) {
    ticks++;
    sample();
  });
  try {
    result = await session.download('/payload.bin', target, cancel: cancel,
        onProgress: (n, total, _) {
      if (total != _size || n < done || n > total) ordered = false;
      if (n == _size && done < n) lastDataUs = clock.elapsedMicroseconds;
      done = n;
      updates++;
    });
  } finally {
    clock.stop();
    timer.cancel();
    sample();
  }

  expect(ordered, isTrue);
  expect(done, _size);
  expect(result.size, _size);
  expect(result.path == target.path && result.notice.isEmpty, isTrue);
  expect(result.sha256, expected);
  expect(await FileSystemEntity.type(target.path, followLinks: false),
      FileSystemEntityType.file);
  final saved = await target.readAsBytes();
  expect(listEquals(saved, data), isTrue);
  expect(sha256.convert(saved).toString(), expected);
  await target.delete();
  expect(await local.list().isEmpty, isTrue);
  stdout.writeln(jsonEncode({
    'benchmark': 'sftp-download-v1',
    'round': round,
    'warmup': round == 0,
    'bytes': result.size,
    'sha256': result.sha256,
    'us': clock.elapsedMicroseconds,
    'lastDataUs': lastDataUs,
    'progressUpdates': updates,
    'timerPeriodUs': _period.inMicroseconds,
    'timerTicks': ticks,
    'longestTimerGapUs': gap,
    'intervalsOver16Ms': over16,
    'intervalsOver50Ms': over50,
    'verified': true,
  }));
}

void main() {
  if (Platform.environment['RELEASEDECK_BENCH_SFTP'] != '1') return;
  test('SFTP 单件下载基准 · 真实回环单连接，逐轮复核落盘字节和摘要', () async {
    final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
    if (python == null || python.isEmpty) {
      fail('请配置 RELEASEDECK_SSH_TEST_PYTHON 以运行隔离 SFTP 夹具。');
    }
    final temp = privateWorkspace(Directory.systemTemp, 'rd-sftp-benchmark-');
    addTearDown(() => temp.delete(recursive: true));
    final root = Directory(await temp.resolveSymbolicLinks());
    final home = await Directory.fromUri(root.uri.resolve('remote/')).create();
    final local = await Directory.fromUri(root.uri.resolve('local/')).create();
    final data = Uint8List(_size);
    for (var i = 0; i < data.length; i++) {
      data[i] = (31 * i + (i >> 8) + 17 * (i >> 16)) & 255;
    }
    final expected = sha256.convert(data).toString();
    final source = File.fromUri(home.uri.resolve('payload.bin'));
    await source.writeAsBytes(data, flush: true);
    final session = await _connect(python, home);
    for (var round = 0; round <= 5; round++) {
      await _trial(session, local, data, expected, round);
    }
    expect(listEquals(await source.readAsBytes(), data), isTrue);
    expect(await File.fromUri(home.uri.resolve('events')).readAsLines(),
        ['connect', 'password', 'sftp']);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
