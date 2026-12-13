import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'direct_codec.dart';
import 'server_connection.dart';
import 'server_files.dart';
import 'server_preview.dart';
import 'transport_failure.dart';

const serverChecksumLimit = 2 * 1024 * 1024 * 1024;

/// 独立只读能力，只接受当前目录列出的文件对象，不接收另行输入的路径。
abstract interface class ServerChecksumSession {
  Future<String> checksum(ServerFile file,
      {required bool Function() isCurrent,
      required ServerTransferCancel cancel,
      ServerTransferProgress? onProgress});
}

final class ServerChecksumFailure extends TransportFailure {
  const ServerChecksumFailure._(super.message);
  const ServerChecksumFailure.changed() : super('文件、权限或目录已变化，请刷新目录后重新选择。');
  const ServerChecksumFailure.cancelled() : super('已取消校验。');
  const ServerChecksumFailure.unavailable() : super('无法校验，请核实文件、读取权限和连接。');
}

const _changed = ServerChecksumFailure.changed();
const _cancelled = ServerChecksumFailure.cancelled();
const _unavailable = ServerChecksumFailure.unavailable();
const _stale = ServerChecksumFailure._('会话或授权已变化，已停止校验。');
const _timeout = ServerChecksumFailure._('校验超时，请核对连接后重试。');
final _unsafe = RegExp(
    r'[\x00-\x1f\x7f-\x9f\\\u00ad\u061c\u200b-\u200f\u2028-\u202e\u2060\u2066-\u206f\ufeff\ufffd]');
final _sensitive = RegExp(
    r'(?:^|[._-])(?:env|passwords?|passwd|tokens?|secrets?|credentials?|gshadow)(?:[._~-]|$)',
    caseSensitive: false);

bool _attribute(int? value) =>
    value != null && value >= 0 && value <= 0xffffffff;

/// 页面可提前筛掉不可读的条目，SFTP 边界也独立检查完整的目录快照。
void checkServerChecksum(ServerFile file) {
  if (file.link || file.directory || !file.regular) {
    throw const ServerChecksumFailure._('只能校验普通文件，不支持链接、目录或设备。');
  }
  if (file.size < 0 || file.size > serverChecksumLimit) {
    throw const ServerChecksumFailure._('只支持大小明确且不超过 2 GiB 的文件。');
  }
  final path = file.path;
  const invalid = ServerChecksumFailure._('文件路径无效，请刷新目录后重新选择。');
  if (!path.startsWith('/') || path.length > 4096 || _unsafe.hasMatch(path)) {
    throw invalid;
  }
  final parts = path.substring(1).split('/');
  final encoded = utf8.encode(path);
  if (parts.length > 64 ||
      file.name != parts.last ||
      encoded.length > 4096 ||
      utf8.decode(encoded) != path ||
      parts.any((part) =>
          part.isEmpty ||
          part == '.' ||
          part == '..' ||
          part.trim() != part ||
          utf8.encode(part).length > 255)) {
    throw invalid;
  }
  if (serverPreviewSensitivePath(file) ||
      const {'proc', 'sys', 'dev'}.contains(parts.first) ||
      parts.any(_sensitive.hasMatch)) {
    throw const ServerChecksumFailure._('系统或敏感文件不支持校验。');
  }
  final mode = file.mode;
  if (mode == null ||
      mode < 0 ||
      mode > 0xffff ||
      (mode & 0xf000) != 0x8000 ||
      (mode & 0x124) == 0 ||
      !_attribute(file.modified) ||
      !_attribute(file.uid) ||
      !_attribute(file.gid)) {
    throw const ServerChecksumFailure._('文件属性不完整或不可读，请刷新目录后重试。');
  }
}

/// 每次校验只订阅一次取消信号。按块重复订阅 stopped 会持有所有已处理的块。
class _Interrupt {
  void Function()? pending;
  void stop() => pending?.call();
}

class SftpServerChecksum implements ServerChecksumSession {
  SftpServerChecksum(this.sftp, {required this.isActive});
  final SftpClient sftp;
  final bool Function() isActive;
  static const _chunk = 16 * 1024;
  static const _window = CoreStreamDigest.window;
  static const _wait = Duration(seconds: 15);
  static const _limit = Duration(hours: 2);
  final _observed = Expando<String>();
  String? observed(ServerFile file) => isActive() ? _observed[file] : null;
  bool _busy = false;

  @override
  Future<String> checksum(ServerFile file,
      {required bool Function() isCurrent,
      required ServerTransferCancel cancel,
      ServerTransferProgress? onProgress}) async {
    if (cancel.cancelled) throw _cancelled;
    checkServerChecksum(file);
    if (_busy) {
      throw const ServerChecksumFailure._('当前会话正在校验文件，请等待完成。');
    }

    final clock = Stopwatch()..start();
    final interrupt = _Interrupt();
    unawaited(cancel.stopped.then((_) => interrupt.stop()));
    SftpFile? opened;
    var finished = false;

    void check() {
      if (cancel.cancelled) throw _cancelled;
      if (finished || !isActive() || !isCurrent()) throw _stale;
      if (clock.elapsed >= _limit) throw _timeout;
    }

    Future<T> io<T>(Future<T> Function() request) async {
      check();
      final remaining = _limit - clock.elapsed;
      final aborted = Completer<T>();
      interrupt.pending = () => aborted.completeError(_cancelled);
      try {
        final result = await Future.any<T>([request(), aborted.future])
            .timeout(remaining < _wait ? remaining : _wait);
        check();
        return result;
      } finally {
        interrupt.pending = null;
      }
    }

    void verify(SftpFileAttrs attrs) {
      if (!attrs.isFile ||
          attrs.isSymbolicLink ||
          attrs.size != file.size ||
          attrs.mode?.value != file.mode ||
          attrs.modifyTime != file.modified ||
          attrs.userID != file.uid ||
          attrs.groupID != file.gid) {
        throw _changed;
      }
    }

    Future<void> verifyPath() async {
      var prefix = '';
      for (final part in file.path.substring(1).split('/')) {
        prefix += '/$part';
        final attrs = await io(() => sftp.stat(prefix, followLink: false));
        if (prefix == file.path) {
          verify(attrs);
        } else if (attrs.isSymbolicLink || !attrs.isDirectory) {
          throw _changed;
        }
      }
      if (await io(() => sftp.absolute(file.path)) != file.path) throw _changed;
    }

    Future<void> release(SftpFile handle) async {
      try {
        await handle.close().timeout(const Duration(seconds: 3));
      } catch (_) {
        // 取消、超时或断线后仅尝试释放本次句柄，不能关闭共享 SFTP 通道。
      }
    }

    final hash = CoreStreamDigest(file.size);
    _busy = true;
    try {
      await verifyPath();
      await io(() async {
        final handle = await sftp.open(file.path, mode: SftpFileOpenMode.read);
        if (finished) {
          await release(handle);
        } else {
          opened = handle;
        }
      });
      final handle = opened!;
      verify(await io(handle.stat));

      Future<Uint8List> readBlock(int offset) async {
        check();
        final length = min(_chunk, file.size - offset);
        final bytes = await handle.readBytes(offset: offset, length: length);
        if (bytes.length != length) throw _changed;
        return bytes;
      }

      var done = 0;
      onProgress?.call(0, file.size, '校验');
      if (file.size == 0) await io(() => hash.add(const []));
      while (done < file.size) {
        // dartssh2 的大请求会拆成多个可乱序到达的块。每个请求只读一块，
        // Future.wait 按发起顺序返回，并接管取消或首个错误之后的迟到异常。
        final end = min(done + _window, file.size);
        final blocks = await io(() => Future.wait<Uint8List>([
              for (var offset = done; offset < end; offset += _chunk)
                readBlock(offset),
            ], eagerError: true));
        await io(() => hash.add(blocks));
        for (final block in blocks) {
          check();
          done += block.length;
          onProgress?.call(done, file.size, '校验');
        }
      }
      // 包括空文件。dartssh2 将 SFTP EOF 转为无数据，非空说明声明长度失实。
      final extra = await io(() => handle.readBytes(offset: done, length: 1));
      if (extra.isNotEmpty) throw _changed;
      final digest = hash.result;
      verify(await io(handle.stat));
      opened = null;
      await handle.close().timeout(const Duration(seconds: 3));
      // 关闭句柄也有网络往返，最后一次路径复核留到其后。
      await verifyPath();
      check();

      // SFTP v3 不提供 inode 身份。仅对同一次列目录的同一对象绑定首个成功
      // 摘要，避免同大小、同时间戳的不同内容被当作同一份文件重复确认。
      final previous = _observed[file];
      if (previous != null && previous != digest) throw _changed;
      _observed[file] = digest;
      return digest;
    } on ServerChecksumFailure {
      rethrow;
    } on TimeoutException {
      throw cancel.cancelled ? _cancelled : _timeout;
    } catch (_) {
      throw cancel.cancelled ? _cancelled : _unavailable;
    } finally {
      hash.close();
      finished = true;
      if (opened != null) await release(opened!);
      _busy = false;
    }
  }
}
