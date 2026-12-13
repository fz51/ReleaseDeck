import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'server_checksum_local.dart';
import 'server_connection.dart' show ServerFile;
import 'server_preview.dart';

const _stopped = ServerPreviewFailure('比对已关闭或授权已变化，请重新选择。');
const _invalid = ServerPreviewFailure('请选择本机普通文件，不支持链接、敏感文件或不安全的路径。');
const _large = ServerPreviewFailure('本机比对文件不能超过 64 KiB。');
const _changed = ServerPreviewFailure('本机文件已变化或无法核对，请检查读取权限后重新选择。');
const _unsafe = ServerPreviewFailure('只支持 UTF-8 纯文本，已拒绝控制字符、二进制或疑似凭据内容。');
const _timeout = ServerPreviewFailure('读取本机文件超时，请重新选择。');
final _virtual = RegExp(r'^/(?:proc|sys|dev)(?:/|$)');
final _invisible = RegExp(r'[\p{Cf}\p{Zl}\p{Zp}]', unicode: true);

/// 每次对比持有一个摘要。两次读取之间，即使只有被遮盖的字段变化，
/// 或者文件保留了原大小和修改时间，也要停止本次对比。
final class LocalComparisonPin {
  Digest? _initial;
  void _verify(Uint8List bytes) {
    final digest = sha256.convert(bytes);
    _initial ??= digest;
    if (_initial != digest) throw _changed;
  }
}

/// 仅返回与远端预览共用规则的脱敏文本，不保存路径或原文。
Future<String> readLocalComparison(File file,
    {required bool Function() isCurrent, LocalComparisonPin? pin}) async {
  var finished = false;
  void check() {
    if (finished || !isCurrent()) throw _stopped;
  }

  Future<String> read() async {
    check();
    final windows = Platform.isWindows;
    final path = windows ? file.path.replaceAll('/', '\\') : file.path;
    if (!windows && _virtual.hasMatch(path)) throw _invalid;
    final local = File(path);
    final ServerChecksumLocal selected;
    try {
      // 此处只复用本机选择与复核，不启动摘要任务。先核对原生绝对路径、
      // 每级目录、末级文件及真实路径，再将已验证的 Windows 盘符剥离。
      selected = await ServerChecksumLocal.select(local);
    } catch (_) {
      throw _invalid;
    }
    check();
    if (selected.size > serverPreviewLimit) throw _large;
    final previewPath =
        windows ? path.substring(2).replaceAll('\\', '/') : path;
    final entry =
        ServerFile(path: previewPath, name: selected.name, size: selected.size);
    try {
      checkServerPreview(entry);
      for (final part in previewPath.substring(1).split('/')) {
        if (serverPreviewSensitivePath(
            ServerFile(name: part, path: '/$part'))) {
          throw _invalid;
        }
      }
    } on ServerPreviewFailure {
      throw _invalid;
    }

    final bytes = Uint8List(selected.size);
    try {
      check();
      final input = await local.open(mode: FileMode.read);
      try {
        check();
        await selected.recheck();
        check();
        if (await input.length() != bytes.length) throw _changed;
        var offset = 0;
        while (offset < bytes.length) {
          check();
          final end = min(offset + 16 * 1024, bytes.length);
          final n = await input.readInto(bytes, offset, end);
          if (n <= 0 || n > end - offset) throw _changed;
          offset += n;
        }
        // 包括空文件和恰好 64 KiB 的文件。额外字节只探测 EOF，不参与显示。
        check();
        if (await input.readByte() != -1) throw _changed;
        check();
        if (await input.length() != bytes.length) throw _changed;
      } finally {
        await input.close();
      }
      check();
      await selected.recheck();
      check();
      pin?._verify(bytes);
      // UTF-8 字符、凭据字段和多行配置可能跨块，必须完整解码后统一脱敏。
      try {
        final text = utf8.decode(bytes);
        if (_invisible.hasMatch(text)) throw _unsafe;
        return serverPreviewDisplay(text);
      } catch (_) {
        throw _unsafe;
      }
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  try {
    final result = await read().timeout(const Duration(seconds: 20));
    check();
    return result;
  } on TimeoutException {
    throw _timeout;
  } catch (error) {
    // 即使文件系统或授权回调抛出同类型异常，也不能转发外部消息和路径。
    if (identical(error, _stopped) ||
        identical(error, _invalid) ||
        identical(error, _large) ||
        identical(error, _unsafe)) {
      rethrow;
    }
    throw _changed;
  } finally {
    // timeout 不会中止原生 I/O。迟到的打开结果只会关闭句柄，不再读取内容。
    finished = true;
  }
}
