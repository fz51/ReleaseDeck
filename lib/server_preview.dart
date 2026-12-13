import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';

import 'server_preview_redaction.dart';
import 'server_connection.dart';
import 'transport.dart';

const serverPreviewLimit = 64 * 1024;

/// 只从当前目录快照预览。返回值必须是已完整核验并脱敏的显示文本。
abstract interface class ServerPreviewSession {
  Future<String> preview(ServerFile file, {bool Function()? isCurrent});
}

class ServerPreviewFailure extends TransportFailure {
  const ServerPreviewFailure(super.message);
}

const _changed = ServerPreviewFailure('文件或权限已变化，请刷新目录后重新选择。');
const _binary = ServerPreviewFailure('只支持 UTF-8 纯文本，已拒绝二进制或含控制字符的文件。');
const _key = ServerPreviewFailure('疑似密钥或凭据文件，已拒绝预览。');
final _keyName = RegExp(
    r'(?:^|[._-])(?:id_(?:rsa|dsa|ecdsa|ed25519)|ssh_host_\w+_key|authorized_keys|private[_-]?key|credentials?|keystore|shadow|htpasswd|netrc|pgpass|npmrc|pypirc|kubeconfig|secrets?)(?:[._~-]|$)|\.(?:key|pem|ppk|p12|pfx|jks|der|pub|kdbx|gpg|pkcs8)(?:[.~]|$)',
    caseSensitive: false);
final _keyMarker = RegExp(
    r'\b(?:AKIA|ASIA)[A-Z0-9]{16}\b|\b(?:gh[pousr]|github_pat)_[A-Za-z0-9_]{20,}\b|'
    r'\b(?:sk-(?:proj-|live-|test-)?|sk_live_|xox[baprs]-|AIza)[A-Za-z0-9_-]{20,}\b|'
    r'\beyJ[A-Za-z0-9_-]{5,}\.eyJ[A-Za-z0-9_-]{3,}\.[A-Za-z0-9_-]{4,}|'
    r'(?:BEGIN|END)[ \t]+(?:[A-Z0-9-]+[ \t]+){0,4}PRIVATE[ \t]+KEY\b|PuTTY-User-Key-File-|openssh-key-v1|AGE-SECRET-KEY-|(?:ssh-(?:ed25519|rsa|dss)|ecdsa-sha2-\S+)[ \t]+AAAA',
    caseSensitive: false);

bool serverPreviewSensitivePath(ServerFile file) =>
    _keyName.hasMatch(file.name.trim()) ||
    file.path.split('/').any((part) => const {
          '.ssh',
          '.gnupg',
          '.kube',
          '.docker',
          '.aws'
        }.contains(part.toLowerCase()));

// 常规窗口与增量读取都不能作为打开配置、凭据或任意文件的替代入口。
// 保留常见轮转、服务标准输出及无扩展名系统日志。
final _logName = RegExp(
    r'(?:\.log|[_-]log|\.log\.txt|\.(?:out|err|jsonl|ndjson|trace)|'
    r'^(?:log|syslog|messages|secure|boot|kern|cron|mail|maillog|debug|audit|auth|daemon|dmesg|stdout|stderr|access|error)|'
    r'^(?:access|error|debug|trace|stdout|stderr)\.txt)'
    r'(?:[.-][0-9][0-9._-]{0,30})?$',
    caseSensitive: false);
final _configName = RegExp(
    r'(?:^|[._-])(?:env|conf|config|cnf|cfg|ini|ya?ml|properties|toml|tfvars|passwd|passwords?|tokens?|keys?|htaccess|npmrc)(?:[._-]|$)',
    caseSensitive: false);
const serverLogPathHint = '仅支持普通日志路径。配置及其他文本请从文件目录使用只读预览。';
bool serverLogPathAllowed(String path) {
  if (!path.startsWith('/') ||
      path.length > 4096 ||
      RegExp(r'[\x00-\x1f\x7f-\x9f\\\u200b-\u200f\u2028-\u202e\u2066-\u2069]')
          .hasMatch(path)) return false;
  final parts = path.substring(1).split('/');
  if (parts.length > 64 ||
      parts.any((s) => s.isEmpty || s == '.' || s == '..')) {
    return false;
  }
  final name = parts.last;
  return name.length <= 255 &&
      name.trim() == name &&
      !_configName.hasMatch(name) &&
      !serverPreviewSensitivePath(ServerFile(path: path, name: name)) &&
      _logName.hasMatch(name);
}

/// 同时用于按钮前置检查和 SFTP 边界，不能依赖 UI 已筛掉不安全的条目。
void checkServerPreview(ServerFile file) {
  if (file.directory || file.link || !file.regular) {
    throw const ServerPreviewFailure('只能预览普通文件，不支持链接、目录或设备。');
  }
  final parts = file.path.split('/').skip(1);
  if (!file.path.startsWith('/') ||
      file.path.length > 4096 ||
      RegExp(r'[\x00-\x1f\x7f-\x9f\\\u200b-\u200f\u2028-\u2029\u202a-\u202e\u2066-\u2069]')
          .hasMatch(file.path) ||
      parts.length > 64 ||
      parts.any((part) => part.isEmpty || part == '.' || part == '..') ||
      parts.last != file.name) {
    throw const ServerPreviewFailure('预览路径无效，请刷新目录。');
  }
  if (serverPreviewSensitivePath(file)) throw _key;
  if (file.size < 0 || file.size > serverPreviewLimit) {
    throw const ServerPreviewFailure('只支持预览大小明确且不超过 64 KiB 的文本文件。');
  }
}

String _display(Uint8List bytes) {
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    throw _binary;
  }
  return serverPreviewDisplay(text);
}

/// 同一套规则也应用于会话适配器返回值，查找与剪贴板不接触原文。
String serverPreviewDisplay(String text) {
  if (RegExp(
          r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u2029\u202a-\u202e\u2066-\u2069]')
      .hasMatch(text)) {
    throw _binary;
  }
  if (_keyMarker.hasMatch(text) ||
      previewContainsCredentialDocument(text) ||
      (text.contains('"kty"') && RegExp(r'"(?:k|d)"\s*:').hasMatch(text))) {
    throw _key;
  }
  // 不能分块脱敏再拼接，字段名、值及 UTF-8 字符可能跨读取边界。
  return redactPreviewConfig(serverDisplayText(text));
}

/// SFTP v3 没有 openat/O_NOFOLLOW。前后核对逐段 lstat、解析路径与句柄，
/// 不承诺识别保持所有元数据不变的恶意并发替换。
class SftpServerPreview implements ServerPreviewSession {
  SftpServerPreview(this.sftp, {required this.isActive});
  final SftpClient sftp;
  final bool Function() isActive;

  // 按目录条目的对象身份绑定首次成功读取的原始摘要。仅本会话弱引用，
  // 不保存原始字节，刷新列表后即使同名也需要重新审阅。
  final _observed = Expando<Digest>();
  String? observedSha256(ServerFile file) => _observed[file]?.toString();

  @override
  Future<String> preview(ServerFile file, {bool Function()? isCurrent}) async {
    checkServerPreview(file);
    final clock = Stopwatch()..start();
    const limit = Duration(seconds: 20);
    SftpFile? opened;
    bool finished = false;
    void check() {
      if (!isActive() || !(isCurrent?.call() ?? true)) {
        throw const ServerPreviewFailure('预览已关闭或会话已断开。');
      }
      if (clock.elapsed >= limit) throw TimeoutException('preview');
    }

    Future<T> io<T>(Future<T> Function() operation) async {
      check();
      final value = await operation().timeout(limit - clock.elapsed);
      check();
      return value;
    }

    void verify(SftpFileAttrs attr) {
      if (!attr.isFile ||
          attr.isSymbolicLink ||
          attr.size != file.size ||
          attr.modifyTime != file.modified ||
          attr.mode?.value != file.mode ||
          attr.userID != file.uid ||
          attr.groupID != file.gid) {
        throw _changed;
      }
    }

    Future<void> verifyPath() async {
      var prefix = '';
      for (final part in file.path.substring(1).split('/')) {
        prefix += '/$part';
        final attr = await io(() => sftp.stat(prefix, followLink: false));
        if (prefix == file.path) {
          verify(attr);
        } else if (!attr.isDirectory || attr.isSymbolicLink) {
          throw const ServerPreviewFailure('路径包含链接或目录已变化，请重新选择。');
        }
      }
      if (await io(() => sftp.absolute(file.path)) != file.path) throw _changed;
    }

    Future<void> close(SftpFile handle) async {
      try {
        await handle.close().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }

    final bytes = Uint8List(file.size);
    try {
      await verifyPath();
      await io(() async {
        final handle = await sftp.open(file.path, mode: SftpFileOpenMode.read);
        if (finished) {
          await close(handle);
        } else {
          opened = handle;
        }
      });
      final handle = opened!;
      verify(await io(handle.stat));
      // dartssh2 每次请求 16 KiB。逐个读取并核对实际响应，避免并发乱序、
      // 短读拼错偏移，以及按伪造的远端长度无限分配内存。
      var offset = 0;
      while (offset < bytes.length) {
        final length = min(16 * 1024, bytes.length - offset);
        final chunk =
            await io(() => handle.readBytes(length: length, offset: offset));
        if (chunk.length != length) throw _changed;
        bytes.setRange(offset, offset + length, chunk);
        offset += chunk.length;
      }
      // 额外一字节只探测 EOF，绝不显示。空文件和恰好 64 KiB 都必须核对，
      // 否则不实的长度会把两份同前缀文件误报成相同文本。
      if ((await io(() => handle.readBytes(length: 1, offset: offset)))
          .isNotEmpty) {
        throw _changed;
      }
      verify(await io(handle.stat));
      await verifyPath();
      await close(handle);
      opened = null;
      check();
      final digest = sha256.convert(bytes);
      final previous = _observed[file];
      if (previous != null && digest != previous) {
        throw const ServerPreviewFailure('文件内容已变化，请刷新目录后重新选择。');
      }
      final display = _display(bytes);
      check();
      _observed[file] = digest;
      return display;
    } on ServerPreviewFailure {
      rethrow;
    } on TimeoutException {
      throw const ServerPreviewFailure('读取超时，请核对连接后重试。');
    } catch (_) {
      throw const ServerPreviewFailure('无法预览，请核实文件、读取权限和连接。');
    } finally {
      finished = true;
      bytes.fillRange(0, bytes.length, 0);
      if (opened != null) await close(opened!);
    }
  }
}
