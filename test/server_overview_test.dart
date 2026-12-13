import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_overview.dart';
import 'package:releasedeck/transport_failure.dart';

class _Proc implements SftpClient {
  final paths = <String>[];
  final file = _File();
  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (followLink) throw StateError('follow');
    if (path == '/proc') {
      return SftpFileAttrs(mode: const SftpFileMode.value(0x416d));
    }
    if (path != '/proc/loadavg') fail('unexpected stat');
    return file.stat();
  }

  @override
  Future<String> absolute(String path) async => path;
  @override
  Future<SftpFile> open(String path,
      {SftpFileOpenMode mode = SftpFileOpenMode.read}) async {
    if (mode != SftpFileOpenMode.read) throw StateError('mode');
    paths.add(path);
    return file;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      fail('unexpected SFTP request');
}

class _File implements SftpFile {
  final pending = Completer<Uint8List>();
  int closes = 0;
  @override
  Future<SftpFileAttrs> stat() async =>
      SftpFileAttrs(mode: const SftpFileMode.value(0x8124), size: 0);
  @override
  Future<Uint8List> readBytes({int? length, int offset = 0}) {
    if (length != 128 || offset != 0) throw StateError('bounds');
    return pending.future;
  }

  @override
  Future<void> close() async {
    closes++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      fail('unexpected handle request');
}

void main() {
  const memory = 'MemTotal: 2048 kB\nMemAvailable: 512 kB\n';
  ServerOverview parse(
          {String load = '1.00 2.50 3.00 2/50 99999',
          String up = '101.25 22.00',
          String mem = memory,
          String cpu = 'cpu 30 0 10 60 5 0 0 0 10 0'}) =>
      ServerOverview.parse(loadavg: load, uptime: up, meminfo: mem, stat: cpu);
  test('聚合使用率不重复计算 guest，I/O 等待按空闲处理，重启和计数倒退不估算', () {
    final first = parse();
    expect(first.memoryPercent, 75);
    expect(first.cpuPercentSince(null), isNull);
    expect(first.cpuPercentSince(first), isNull);
    expect(parse(up: '102.25').cpuPercentSince(first), isNull);
    expect(
        parse(up: '102.25', cpu: 'cpu 29 0 12 100 5 0 0 0 10 0')
            .cpuPercentSince(first),
        isNull);
    expect(
        parse(up: '1.25', cpu: 'cpu 50 0 20 120 15 0 0 0 20 0')
            .cpuPercentSince(first),
        isNull);
    expect(
        parse(up: '102.25', cpu: 'cpu 50 0 20 120 15 0 0 0 20 0\ncpu0 other')
            .cpuPercentSince(first),
        closeTo(30, 0.001));
  });
  test('拒绝缺项、非数字、矛盾和单位不符的样本', () {
    for (final invalid in [
      () => parse(load: '0.2 1'),
      () => parse(load: 'NaN 0 0'),
      () => parse(up: '-1'),
      () => parse(up: 'Inf 1'),
      () => parse(cpu: 'cpu0 1 2 3 4'),
      () => parse(cpu: 'cpu 1 2 -3 4'),
      () => parse(mem: 'MemTotal: 0 kB\nMemAvailable: 0 kB'),
      () => parse(mem: 'MemTotal: 20 kB\nMemAvailable: 21 kB'),
      () => parse(mem: 'MemTotal: 2 MB\nMemAvailable: 1 MB'),
      () => parse(mem: 'MemTotal: 2 kB\nMemFree: 1 kB'),
      () => parse(mem: '${memory}MemTotal: 512 kB'),
    ]) {
      expect(invalid, throwsA(isA<TransportFailure>()));
    }
  });
  for (final timeout in [true, false]) {
    testWidgets('读取中${timeout ? "超时" : "授权撤销"}释放句柄，迟到回包不能继续发请求', (t) async {
      final client = _Proc();
      var active = true;
      final future =
          SftpServerOverview(client).readOverview(isCurrent: () => active);
      final failure = expectLater(future, throwsA(isA<TransportFailure>()));
      await t.pump();
      expect(client.paths, ['/proc/loadavg']);
      if (timeout) {
        await t.pump(const Duration(seconds: 20));
        expect(client.file.closes, 1);
      } else {
        active = false;
      }
      client.file.pending
          .complete(Uint8List.fromList('1.25 0.80 0.30 1/42 9999\n'.codeUnits));
      await t.pump();
      await failure;
      expect(client.paths, ['/proc/loadavg']);
      expect(client.file.closes, 1);
    });
  }
}
