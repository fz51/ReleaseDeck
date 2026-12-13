import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';

import 'log_redaction.dart';
import 'transport.dart';

const serverLogChunk = 64 * 1024;
const _anchorBytes = 128;
const _maxGap = 256 * 1024;
String _digest(List<int> bytes) => sha256.convert(bytes).toString();

/// 只存在于当前页面内存中的位置与摘要，不含日志原文、凭据或搜索条件。
/// checkpoint 指向未完成行/敏感块之前；重连从此处重新解析，不能从半个秘密续显。
class ServerLogCursor {
  const ServerLogCursor(
      {required this.path,
      required this.offset,
      required this.headLength,
      required this.headHash,
      required this.anchorLength,
      required this.anchorHash,
      required this.checkpoint,
      required this.checkpointLength,
      required this.checkpointHash,
      this.catchingUp = false,
      this.unfinished = false});
  final String path, headHash, anchorHash, checkpointHash;
  final int offset, headLength, anchorLength, checkpoint, checkpointLength;
  final bool catchingUp, unfinished;
  ServerLogCursor reconnect() => ServerLogCursor(
      path: path,
      offset: checkpoint,
      headLength: headLength,
      headHash: headHash,
      anchorLength: checkpointLength,
      anchorHash: checkpointHash,
      checkpoint: checkpoint,
      checkpointLength: checkpointLength,
      checkpointHash: checkpointHash,
      catchingUp: catchingUp,
      unfinished: unfinished || checkpoint < offset);
}

class ServerLogRead {
  const ServerLogRead(
      {required this.path,
      required this.start,
      required this.size,
      required this.bytes,
      required this.prefix,
      required this.headLength,
      required this.headHash,
      this.reset = false,
      this.catchingUp = false,
      this.notice = '',
      this.seedContext = false});
  final String path, headHash, notice;
  final int start, size, headLength;
  final Uint8List bytes, prefix;
  final bool reset, catchingUp, seedContext;
  int get end => start + bytes.length;
  ServerLogCursor cursor(int checkpoint, ServerLogCursor? previous) {
    final combined = [...prefix, ...bytes];
    final base = start - prefix.length;
    String hashAt(int offset, int length) =>
        _digest(combined.sublist(offset - length - base, offset - base));
    final length = min(_anchorBytes, end);
    final int checkpointLength;
    final String checkpointHash;
    if (checkpoint >= start && checkpoint <= end) {
      checkpointLength = min(_anchorBytes, checkpoint);
      checkpointHash = hashAt(checkpoint, checkpointLength);
    } else if (previous != null && previous.checkpoint == checkpoint) {
      checkpointLength = previous.checkpointLength;
      checkpointHash = previous.checkpointHash;
    } else if ((seedContext || reset) &&
        checkpoint >= base &&
        checkpoint <= end) {
      checkpointLength = min(_anchorBytes, checkpoint - base);
      checkpointHash = hashAt(checkpoint, checkpointLength);
    } else {
      throw const TransportFailure('日志安全边界已丢失，请重新开始增量读取。');
    }
    return ServerLogCursor(
        path: path,
        offset: end,
        headLength: headLength,
        headHash: headHash,
        anchorLength: length,
        anchorHash: hashAt(end, length),
        checkpoint: checkpoint,
        checkpointLength: checkpointLength,
        checkpointHash: checkpointHash,
        catchingUp: catchingUp,
        unfinished: checkpoint < end);
  }
}

/// 与常规末尾窗口读取分开的能力接口；旧会话与测试替身保持兼容。
abstract class ServerLogSession {
  Future<ServerLogRead> readLog(String path, {ServerLogCursor? cursor});
}

class SftpServerLogs implements ServerLogSession {
  SftpServerLogs(this.sftp, {required this.isActive});
  final SftpClient sftp;
  final bool Function() isActive;
  static const _wait = Duration(seconds: 15);
  void _check() {
    if (!isActive()) throw const TransportFailure('日志会话已断开。');
  }

  Future<T> _io<T>(Future<T> Function() operation) async {
    _check();
    final value = await operation().timeout(_wait);
    _check();
    return value;
  }

  Future<void> _path(String path) async {
    if (!path.startsWith('/') ||
        path.length > 4096 ||
        RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(path)) {
      throw const TransportFailure('增量日志需使用普通文件的绝对路径。');
    }
    final parts = path.substring(1).split('/');
    if (parts.length > 64 ||
        parts.any((part) => part.isEmpty || part == '.' || part == '..')) {
      throw const TransportFailure('日志路径不能包含空段、. 或 ..。');
    }
    var prefix = '';
    for (var index = 0; index < parts.length; index++) {
      prefix += '/${parts[index]}';
      final attrs = await _io(() => sftp.stat(prefix, followLink: false));
      if (attrs.isSymbolicLink ||
          (index == parts.length - 1 ? !attrs.isFile : !attrs.isDirectory)) {
        throw const TransportFailure('增量日志只能读取普通文件，路径不能经过符号链接。');
      }
    }
    if (await _io(() => sftp.absolute(path)) != path) {
      throw const TransportFailure('日志路径解析结果已变化。');
    }
  }

  @override
  Future<ServerLogRead> readLog(String path, {ServerLogCursor? cursor}) async {
    SftpFile? file;
    try {
      await _path(path);
      file = await _io(() => sftp.open(path, mode: SftpFileOpenMode.read));
      final handle = file!;
      final metadata = await _io(handle.stat);
      if (!metadata.isFile || metadata.size == null || metadata.size! < 0) {
        throw const TransportFailure('无法确认日志文件大小。');
      }
      final size = metadata.size!;
      Future<Uint8List> read(int offset, int length) async {
        if (length == 0) return Uint8List(0);
        final bytes =
            await _io(() => handle.readBytes(offset: offset, length: length));
        if (bytes.length != length) {
          throw const TransportFailure('读取期间日志发生变化，请重试以重新定位。');
        }
        return bytes;
      }

      var start = 0, reset = false, catchingUp = false;
      var notice = '';
      if (cursor != null) {
        if (cursor.path != path ||
            cursor.offset < 0 ||
            cursor.checkpoint < 0 ||
            cursor.checkpoint > cursor.offset ||
            cursor.headLength < 0 ||
            cursor.headLength > 256 ||
            cursor.anchorLength < 0 ||
            cursor.anchorLength > _anchorBytes ||
            cursor.anchorLength > cursor.offset) {
          throw const TransportFailure('日志游标与当前文件不一致。');
        }
        start = cursor.offset;
        catchingUp = cursor.catchingUp;
        if (size < cursor.offset || size < cursor.headLength) {
          reset = true;
          notice = '日志已截断，已安全重新定位到末尾有限窗口。';
        } else {
          final head = await read(0, cursor.headLength);
          final anchor = await read(
              cursor.offset - cursor.anchorLength, cursor.anchorLength);
          if (_digest(head) != cursor.headHash ||
              _digest(anchor) != cursor.anchorHash) {
            reset = true;
            notice = '日志已轮转或重写，已安全重新定位到末尾有限窗口。';
          } else if (size - start > _maxGap) {
            if (cursor.unfinished) {
              throw const TransportFailure(
                  '未完成的日志行或敏感块超过有限续读窗口，已暂停显示。请核实日志后使用常规窗口读取。');
            }
            reset = true;
            notice = '未读取缺口 ${size - start} 字节超过 256 KiB，已跳过旧缺口并重新定位到末尾 64 KiB。';
          }
        }
        if (reset) {
          start = max(0, size - serverLogChunk);
          catchingUp = false;
        }
      } else {
        start = max(0, size - serverLogChunk);
        catchingUp = false;
        notice = start > 0
            ? '已定位到末尾 64 KiB，之前 $start 字节不在显示窗口；额外前读最多 64 KiB 作为有限脱敏上下文。'
            : '从当前有限窗口开始增量读取。';
      }
      final length = min(serverLogChunk, size - start);
      final prefixLength =
          min(cursor == null || reset ? serverLogChunk : _anchorBytes, start);
      final prefix = await read(start - prefixLength, prefixLength);
      final bytes = await read(start, length);
      final headLength = min(256, size);
      final head = await read(0, headLength);
      final after = await _io(handle.stat);
      if (!after.isFile || after.size == null || after.size! < size) {
        throw const TransportFailure('读取期间日志被截断，未采用本批内容，请重试定位。');
      }
      await _path(path);
      return ServerLogRead(
          path: path,
          start: start,
          size: size,
          bytes: bytes,
          prefix: prefix,
          headLength: headLength,
          headHash: _digest(head),
          reset: reset,
          catchingUp: catchingUp && start + length < size,
          notice: notice,
          seedContext: cursor == null || reset);
    } on TransportFailure {
      rethrow;
    } catch (_) {
      throw const TransportFailure('无法按偏移读取日志，请检查连接、普通文件路径和权限。');
    } finally {
      try {
        await file?.close().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
  }
}

String serverLogScope(
        String host, int port, String user, String verifiedFingerprint) =>
    _digest(utf8.encode(
        jsonEncode([host.toLowerCase(), port, user, verifiedFingerprint])));

/// 只向 UI 交付完整且脱敏后的行。尚未完成的 UTF-8/字段/敏感块不显示。
class ServerLogFollower {
  ServerLogCursor? _cursor;
  String? _scope;
  bool _connected = false, _suspended = false, _busy = false;
  int _epoch = 0;
  int? _busyEpoch;
  _LogRedactor _redactor = _LogRedactor();
  String text = '', notice = '';
  int backlog = 0;
  ServerLogCursor? get cursor => _cursor;
  bool get canResume => _connected && _suspended && _cursor != null;
  bool get active => _connected && !_suspended && _cursor != null;
  bool get blocked => _redactor.blocked;
  bool get pending => _redactor.pending;
  void bind(String scope) {
    if (_scope != scope) {
      clear();
      _scope = scope;
    }
    _connected = true;
  }

  void clear() {
    _epoch++;
    _cursor = null;
    _redactor = _LogRedactor();
    text = notice = '';
    backlog = 0;
    _suspended = false;
  }

  void invalidate() {
    clear();
    _scope = null;
    _connected = false;
  }

  void cancelPending() => _epoch++;
  void suspend() {
    _epoch++;
    _cursor = _cursor?.reconnect();
    _redactor = _LogRedactor();
    text = notice = '';
    backlog = 0;
    _connected = false;
    _suspended = _cursor != null;
  }

  Future<bool> poll(ServerLogSession session, String path,
      {bool restart = false}) async {
    if (!_connected || (_busy && _busyEpoch == _epoch)) return false;
    if (restart || _cursor?.path != path) clear();
    if (blocked) {
      throw const TransportFailure('超长日志行的上下文不完整，已暂停增量显示。请核实文件或改用常规窗口读取。');
    }
    final epoch = _epoch;
    _busy = true;
    _busyEpoch = epoch;
    try {
      final previous = _cursor;
      final batch = await session.readLog(path, cursor: previous);
      if (epoch != _epoch || !_connected) return false;
      if (batch.reset || batch.seedContext) {
        _redactor = _LogRedactor();
        text = '';
        var context = batch.prefix.toList();
        var contextStart = batch.start - context.length;
        if (contextStart > 0) {
          final newline = context.indexOf(10);
          if (newline < 0) {
            context = [];
            contextStart = batch.start;
            _redactor.discardInitialLine = true;
          } else {
            contextStart += newline + 1;
            context = context.sublist(newline + 1);
          }
        }
        if (context.isNotEmpty) _redactor.add(context, contextStart);
      }
      final appended = _redactor.add(batch.bytes, batch.start);
      _cursor =
          batch.cursor(_redactor.checkpoint, batch.reset ? null : previous);
      _suspended = false;
      text += appended;
      if (text.length > 128 * 1024) {
        final newline = text.indexOf('\n', text.length - 128 * 1024);
        text = newline < 0 ? '' : text.substring(newline + 1);
      }
      backlog = max(0, batch.size - batch.end);
      notice = [
        if (batch.notice.isNotEmpty) batch.notice,
        if ((batch.seedContext || batch.reset) &&
            batch.start - batch.prefix.length > 0)
          '窗口之前的上下文未知，脱敏不能覆盖自定义或缺少起始标记的秘密；复制前请复核。',
        if (backlog > 0) '还有 $backlog 字节待分批读取。',
        if (_redactor.blocked) '单行超过 64 KiB，已隐藏未完成行并停止增量显示。',
        if (_redactor.pending && !_redactor.blocked) '等待完整行或敏感块结束，未完成内容不显示。',
      ].join(' ');
      return true;
    } finally {
      if (_busyEpoch == epoch) _busy = false;
    }
  }
}

String _clean(String value) => value
    .replaceAll(RegExp(r'\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)'), '')
    .replaceAll(RegExp(r'\x1b\[[0-?]*[ -/]*[@-~]'), '')
    .replaceAll('\r\n', '\n')
    .replaceAll('\r', '\n')
    .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'), '');
final _private = RegExp(
    r'-----(BEGIN|END) ((?:[A-Z0-9]+ )?PRIVATE KEY(?: BLOCK)?)-----',
    caseSensitive: false);
final _field = RegExp(r'[A-Za-z_%][A-Za-z0-9_%-]*');

class _Carry {
  _Carry(
      {this.quote,
      this.closing = const [],
      this.nextLine = false,
      this.private = const []});
  int? quote;
  List<int> closing;
  bool escaped = false, nextLine;
  bool poisoned = false;
  List<String> private;
  bool consume(String line) {
    if (poisoned) return false;
    if (nextLine) {
      nextLine = false;
      return true;
    }
    if (private.isNotEmpty) {
      for (final marker in _private.allMatches(line)) {
        final label = marker[2]!.toUpperCase();
        if (marker[1]!.toUpperCase() == 'BEGIN') {
          if (private.length >= 64) {
            poisoned = true;
            return false;
          }
          private.add(label);
        } else if (private.isNotEmpty && private.last == label) {
          private.removeLast();
        }
      }
      return private.isEmpty;
    }
    for (final unit in line.codeUnits) {
      if (quote != null) {
        if (escaped) {
          escaped = false;
          continue;
        }
        if (unit == 92) {
          escaped = true;
          continue;
        }
        if (unit == quote) {
          quote = null;
          if (closing.isEmpty) return true;
        }
      } else if (unit == 34 || unit == 39) {
        quote = unit;
      } else if (unit == 123 || unit == 91) {
        if (closing.length >= 64) {
          poisoned = true;
          return false;
        }
        closing.add(unit == 123 ? 125 : 93);
      } else if (unit == 125 || unit == 93) {
        if (closing.isEmpty || closing.removeLast() != unit) return false;
        if (closing.isEmpty) return true;
      }
    }
    return false;
  }
}

_Carry? _carry(String line) {
  final private = <String>[];
  for (final marker in _private.allMatches(line)) {
    final label = marker[2]!.toUpperCase();
    if (marker[1]!.toUpperCase() == 'BEGIN') {
      private.add(label);
    } else if (private.isNotEmpty && private.last == label) {
      private.removeLast();
    }
  }
  if (private.isNotEmpty) {
    final carry = _Carry(private: private.take(64).toList());
    carry.poisoned = private.length > 64;
    return carry;
  }
  for (final match in _field.allMatches(line)) {
    final flag = match.start >= 2 &&
        line.substring(match.start - 2, match.start) == '--' &&
        (match.start == 2 ||
            const {32, 9, 10, 13, 34, 39}
                .contains(line.codeUnitAt(match.start - 3)));
    if (match.start > 0 &&
        !flag &&
        RegExp(r'[A-Za-z0-9_%-]').hasMatch(line[match.start - 1])) continue;
    var index = match.end;
    if (index < line.length && (line[index] == '"' || line[index] == "'")) {
      index++;
    }
    while (index < line.length && (line[index] == ' ' || line[index] == '\t')) {
      index++;
    }
    if (index >= line.length) continue;
    final delimiter = line[index] == ':' || line[index] == '=';
    if (!delimiter && (!flag || index == match.end)) continue;
    if (!redactLog('${match[0]}=__LOG_SECRET_PROBE__').contains('[REDACTED]')) {
      continue;
    }
    if (delimiter) index++;
    while (index < line.length && (line[index] == ' ' || line[index] == '\t')) {
      index++;
    }
    if (index >= line.length || line[index] == '\n') {
      return _Carry(nextLine: true);
    }
    final unit = line.codeUnitAt(index);
    if (unit != 34 && unit != 39 && unit != 123 && unit != 91) continue;
    final carry = unit == 34 || unit == 39
        ? _Carry(quote: unit, closing: <int>[])
        : _Carry(closing: [unit == 123 ? 125 : 93]);
    if (!carry.consume(line.substring(index + 1))) return carry;
  }
  return null;
}

class _LogRedactor {
  List<int> _pending = [];
  int _lineStart = 0, checkpoint = 0;
  int? _carryStart;
  _Carry? _carryValue;
  bool blocked = false, discardInitialLine = false, _started = false;
  bool get pending => _pending.isNotEmpty || _carryValue != null;
  String add(List<int> bytes, int start) {
    if (blocked) return '';
    if (!_started) {
      _started = true;
      checkpoint = start;
    }
    if (_pending.isEmpty) _lineStart = start;
    final output = StringBuffer();
    for (var index = 0; index < bytes.length; index++) {
      if (discardInitialLine) {
        if (bytes[index] == 10) {
          discardInitialLine = false;
          _lineStart = start + index + 1;
          checkpoint = _lineStart;
        }
        continue;
      }
      _pending.add(bytes[index]);
      if (_pending.length > serverLogChunk) {
        blocked = true;
        _pending.clear();
        break;
      }
      if (bytes[index] != 10) continue;
      final line = _clean(utf8.decode(_pending, allowMalformed: true));
      _pending = [];
      if (_carryValue != null) {
        if (_carryValue!.consume(line)) {
          _carryValue = null;
          _carryStart = null;
        }
      } else {
        _carryValue = _carry(line);
        if (_carryValue == null) {
          if (RegExp(r'^[A-Za-z0-9+/=_-]{24,}\n?$').hasMatch(line.trim()) ||
              RegExp(r'^[A-Za-z0-9+/]{4,}={1,2}$').hasMatch(line.trim())) {
            output.writeln('[已隐藏疑似编码凭据]');
          } else {
            output.write(redactLog(line));
          }
        } else {
          _carryStart = _lineStart;
          output.writeln('[已隐藏多行敏感内容]');
        }
      }
      _lineStart = start + index + 1;
      checkpoint = _carryStart ?? _lineStart;
      if (_carryValue?.poisoned == true) {
        blocked = true;
        break;
      }
    }
    if (_pending.isNotEmpty || blocked) checkpoint = _carryStart ?? _lineStart;
    return output.toString();
  }
}
