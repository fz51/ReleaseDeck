import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';

import 'transport_failure.dart';

/// 只提供总体数值，调用方不能指定路径，也不会收到原始文件内容。
abstract interface class ServerOverviewSession {
  Future<ServerOverview> readOverview({required bool Function() isCurrent});
}

const _invalid = TransportFailure('Linux 概况不完整或格式异常，未显示数据。');
const _unavailable = TransportFailure('无法读取 Linux 概况。请核实 SFTP 权限及 /proc 是否可用。');
const _expired = TransportFailure('会话或授权已变化，已停止读取。');
final _decimal = RegExp(r'^[0-9]{1,12}(?:\.[0-9]{1,6})?$');
final _digits = RegExp(r'^[0-9]{1,18}$');
final _space = RegExp(r'[ \t]+');

double _number(String input) {
  if (!_decimal.hasMatch(input)) throw _invalid;
  return double.parse(input);
}

int _count(String input) {
  if (!_digits.hasMatch(input)) throw _invalid;
  return int.parse(input);
}

// SFTP 只支持按字节取前缀。loadavg 的任务计数与 PID 和负载同一行，
// 仅将前三列解码为字符串，剩余字节不会进入解析、显示或错误信息。
int _loadEnd(List<int> bytes) {
  var fields = 0;
  var word = false;
  for (var i = 0; i < bytes.length; i++) {
    final b = bytes[i];
    final separator = b == 32 || b == 9 || b == 10;
    if (separator && word) {
      fields++;
      if (fields == 3) return i;
    }
    word = !separator;
  }
  throw _invalid;
}

class ServerOverview {
  const ServerOverview._(
      this.load1,
      this.load5,
      this.load15,
      this.uptimeSeconds,
      this.memoryTotalKiB,
      this.memoryAvailableKiB,
      this._cpu);
  final double load1, load5, load15, uptimeSeconds;
  final int memoryTotalKiB, memoryAvailableKiB;
  final List<int> _cpu;
  double get memoryPercent => 100 * (1 - memoryAvailableKiB / memoryTotalKiB);

  /// guest 和 guest_nice 已包含在 user 与 nice 中；等待 I/O 计入空闲。
  /// 计数器倒退、重复采样和首次读取均不可解释成 0%。
  double? cpuPercentSince(ServerOverview? previous) {
    if (previous == null ||
        previous._cpu.length != _cpu.length ||
        uptimeSeconds <= previous.uptimeSeconds) return null;
    var total = 0.0, idle = 0.0;
    for (var i = 0; i < _cpu.length; i++) {
      final delta = _cpu[i] - previous._cpu[i];
      if (delta < 0) return null;
      total += delta;
      if (i == 3 || i == 4) idle += delta;
    }
    return total > 0 ? 100 * (total - idle) / total : null;
  }

  factory ServerOverview.parse(
      {required String loadavg,
      required String uptime,
      required String meminfo,
      required String stat}) {
    final loads = loadavg.trim().split(_space);
    final times = uptime.trim().split(_space);
    final cpu = stat.split('\n').first.trim().split(_space);
    if (loads.length < 3 ||
        times.isEmpty ||
        times.length > 2 ||
        cpu.first != 'cpu' ||
        cpu.length < 5 ||
        cpu.length > 11) throw _invalid;
    if (times.length == 2) _number(times[1]);
    final ticks = cpu.skip(1).map(_count).toList(growable: false);
    final values = <String, int>{};
    for (final line in const LineSplitter().convert(meminfo)) {
      final parts = line.trim().split(_space);
      final key = parts.first;
      if (key != 'MemTotal:' && key != 'MemAvailable:') continue;
      if (parts.length != 3 || parts.last != 'kB' || values.containsKey(key)) {
        throw _invalid;
      }
      values[key] = _count(parts[1]);
    }
    final total = values['MemTotal:'], available = values['MemAvailable:'];
    if (total == null || total == 0 || available == null || available > total) {
      throw _invalid;
    }
    return ServerOverview._(
        _number(loads[0]),
        _number(loads[1]),
        _number(loads[2]),
        _number(times.first),
        total,
        available,
        ticks.take(8).toList(growable: false));
  }
}

enum _Metric {
  load('/proc/loadavg', 128),
  uptime('/proc/uptime', 128),
  memory('/proc/meminfo', 8192),
  cpu('/proc/stat', 512);

  const _Metric(this.path, this.limit);
  final String path;
  final int limit;
}

/// Linux procfs 的文件长度通常为 0。只发一次有界前缀读取，
/// 不按声明长度分配，不重试、不拼接不同采样时刻的数据。
class SftpServerOverview implements ServerOverviewSession {
  const SftpServerOverview(this._sftp);
  final SftpClient _sftp;

  @override
  Future<ServerOverview> readOverview(
      {required bool Function() isCurrent}) async {
    final clock = Stopwatch()..start();
    const budget = Duration(seconds: 18);
    void check() {
      if (!isCurrent()) throw _expired;
      if (clock.elapsed >= budget) throw TimeoutException('overview');
    }

    Future<T> io<T>(Future<T> Function() operation) async {
      check();
      final result = await operation().timeout(budget - clock.elapsed);
      check();
      return result;
    }

    Future<void> close(SftpFile file) async {
      try {
        await file.close().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }

    Future<String> read(_Metric metric) async {
      final path = metric.path;
      final cpu = metric == _Metric.cpu;
      Future<SftpFileAttrs> verifyPath() async {
        final parent = await io(() => _sftp.stat('/proc', followLink: false));
        if (!parent.isDirectory || parent.isSymbolicLink) throw _unavailable;
        final attrs = await io(() => _sftp.stat(path, followLink: false));
        if (!attrs.isFile ||
            attrs.isSymbolicLink ||
            attrs.size == null ||
            attrs.size! < 0 ||
            (attrs.mode!.value & 0x124) == 0 ||
            (!cpu && attrs.size! > metric.limit) ||
            await io(() => _sftp.absolute(path)) != path) throw _unavailable;
        return attrs;
      }

      final attrs = await verifyPath();
      void verify(SftpFileAttrs current) {
        if (!current.isFile ||
            current.isSymbolicLink ||
            current.mode?.value != attrs.mode?.value ||
            current.size != attrs.size ||
            current.userID != attrs.userID ||
            current.groupID != attrs.groupID) {
          throw _unavailable;
        }
      }

      SftpFile? opened;
      var finished = false;
      try {
        await io(() async {
          final file = await _sftp.open(path, mode: SftpFileOpenMode.read);
          if (finished) {
            await close(file);
          } else {
            opened = file;
          }
        });
        final file = opened!;
        verify(await io(file.stat));
        final bytes =
            await io(() => file.readBytes(length: metric.limit, offset: 0));
        if (bytes.isEmpty || bytes.length > metric.limit) throw _invalid;
        final end = bytes.indexOf(10);
        // stat 可能包含很多逐核及其他计数，仅读取、解析总 CPU 首行。
        // loadavg 只提取三个数，不保留后两列。
        if (end < 0 ||
            (!cpu &&
                (bytes.length == metric.limit ||
                    bytes.last != 10 ||
                    (attrs.size! > 0 && attrs.size != bytes.length) ||
                    metric != _Metric.memory && end != bytes.length - 1))) {
          throw _invalid;
        }
        verify(await io(file.stat));
        verify(await verifyPath());
        final cut = cpu
            ? end
            : metric == _Metric.load
                ? _loadEnd(bytes)
                : bytes.length;
        return ascii.decoder.convert(bytes, 0, cut);
      } finally {
        finished = true;
        if (opened != null) await close(opened!);
      }
    }

    try {
      final result = ServerOverview.parse(
          loadavg: await read(_Metric.load),
          uptime: await read(_Metric.uptime),
          meminfo: await read(_Metric.memory),
          stat: await read(_Metric.cpu));
      check();
      return result;
    } on TransportFailure {
      rethrow;
    } on TimeoutException {
      throw const TransportFailure('概况读取超时，已停止刷新。');
    } catch (_) {
      throw _unavailable;
    }
  }
}
