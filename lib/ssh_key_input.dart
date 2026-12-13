import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';

/// 仅处理用户明确选中的一份授权材料。应用不查找密钥目录，不创建凭据副本。
abstract final class SshKeyInput {
  static const limit = 64 * 1024;
  static const _invalid = FormatException('请选择一份完整的 OpenSSH 或 RSA 私钥');
  static const _large = FormatException('私钥不能超过 64 KiB');
  static const _unreadable = FormatException('无法读取私钥，请选择本机普通文件并检查权限');
  static const _access = FormatException('私钥允许其他用户访问，请先收紧文件权限');
  static const _changed = FormatException('读取期间文件发生变化，请重新选择');
  static const _cancelled = FormatException('读取已取消');

  static bool isInputError(Object error) => const [
        _invalid,
        _large,
        _unreadable,
        _access,
        _changed,
        _cancelled
      ].any((known) => identical(error, known));

  // 移动端的通用文件选择器可能先在应用缓存中留下副本。
  static bool get supportsFiles =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  static Future<String?> choose({required bool Function() active}) async {
    if (!supportsFiles || !active()) return null;
    String? path;
    try {
      if (Platform.isMacOS) {
        path = await const MethodChannel('dev.releasedeck.app/files')
            .invokeMethod<String>('pickFile');
      } else {
        final result = await FilePicker.platform.pickFiles(
          dialogTitle: '选择 SSH 私钥',
          allowMultiple: false,
          withData: false,
          withReadStream: false,
          lockParentWindow: true,
        );
        if (!active() || result == null) return null;
        path = result.files.single.path;
        if (path == null) throw _unreadable;
      }
    } catch (_) {
      // 平台异常可能含有路径、选择器输出或系统信息。
      throw _unreadable;
    }
    if (!active() || path == null) return null;
    return readFile(path, active: active);
  }

  /// 此处只核对输入边界。连接前由 SSH 库在独立 isolate 中解析和解密。
  static String envelope(String raw) {
    if (raw.length > limit) throw _large;
    if (RegExp(r'[^\x20-\x7e\r\n]').hasMatch(raw)) throw _invalid;
    final pem = raw.replaceAll('\r\n', '\n').trim();
    final lines = pem.split('\n');
    if (lines.length < 3) throw _invalid;
    final type = switch (lines.first) {
      '-----BEGIN OPENSSH PRIVATE KEY-----' => 'OPENSSH',
      '-----BEGIN RSA PRIVATE KEY-----' => 'RSA',
      _ => throw _invalid,
    };
    if (lines.last != '-----END $type PRIVATE KEY-----') throw _invalid;
    final body = lines.skip(1).take(lines.length - 2);
    if (body.any((line) => line.contains('-----') || line.contains('\r')) ||
        !body.any((line) => line.trim().isNotEmpty)) {
      throw _invalid;
    }
    return pem;
  }

  static bool validPath(String input, {required bool windows}) {
    final path = windows ? input.replaceAll('\\', '/') : input;
    if (path.length > 4096 ||
        RegExp(r'[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]', unicode: true)
            .hasMatch(path) ||
        (windows
            ? !RegExp(r'^[A-Za-z]:/').hasMatch(path)
            : !path.startsWith('/'))) {
      return false;
    }
    final parts = path.substring(windows ? 3 : 1).split('/');
    final device = RegExp(
        r'^(CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³])$',
        caseSensitive: false);
    return parts.length <= 64 &&
        parts.every((p) =>
            p.isNotEmpty &&
            p != '.' &&
            p != '..' &&
            p.trim() == p &&
            (!windows ||
                !p.endsWith('.') &&
                    !RegExp(r'[:*?"<>|]').hasMatch(p) &&
                    !device.hasMatch(p.split('.').first.trimRight())));
  }

  static Future<FileStat> _snapshot(File file, void Function() check) async {
    final parents = <Directory>[];
    for (var d = file.parent;; d = d.parent) {
      parents.add(d);
      if (d.path == d.parent.path) break;
    }
    for (final d in parents.reversed) {
      check();
      if (await FileSystemEntity.type(d.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw _unreadable;
      }
    }
    check();
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw _unreadable;
    }
    check();
    final resolved = await file.resolveSymbolicLinks();
    if (Platform.isWindows
        ? resolved.toLowerCase() != file.path.toLowerCase()
        : resolved != file.path) {
      throw _unreadable;
    }
    check();
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
      throw _unreadable;
    }
    if (stat.size > limit) throw _large;
    if (!Platform.isWindows && stat.mode & 0x3f != 0) throw _access;
    return stat;
  }

  static Future<String> readFile(String path,
      {required bool Function() active}) async {
    void check() {
      if (!active()) throw _cancelled;
    }

    Uint8List? buffer;
    try {
      check();
      if (!validPath(path, windows: Platform.isWindows)) throw _unreadable;
      final file = File(path.replaceAll('/', Platform.pathSeparator));
      final before = await _snapshot(file, check);
      check();
      final bytes = buffer = Uint8List(before.size);
      final handle = await file.open(mode: FileMode.read);
      try {
        var at = 0;
        while (at < bytes.length) {
          check();
          final n = await handle.readInto(bytes, at);
          if (n <= 0) throw _changed;
          at += n;
        }
        check();
        if (await handle.readByte() != -1 ||
            await handle.length() != before.size) {
          throw _changed;
        }
      } finally {
        await handle.close();
      }
      check();
      final after = await _snapshot(file, check);
      if (before.size != after.size ||
          before.mode != after.mode ||
          before.modified != after.modified ||
          before.changed != after.changed) {
        throw _changed;
      }
      check();
      return envelope(ascii.decode(bytes));
    } catch (e) {
      if (isInputError(e)) rethrow;
      throw _unreadable;
    } finally {
      buffer?.fillRange(0, buffer.length, 0);
    }
  }
}
