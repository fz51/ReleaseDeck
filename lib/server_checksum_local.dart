import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'core_engine.dart';
import 'server_connection.dart' show ServerFile;
import 'server_files.dart' show serverFileNameError;
import 'server_preview.dart' show serverPreviewSensitivePath;

const _invalid = FormatException('请选择本机普通文件（0 B 至 2 GiB），不支持链接、敏感文件或不安全的路径。');
const _changed = FormatException('本机文件已变化或无法核验，请重新选择并检查读取权限。');
const _stopped = FormatException('核对已取消或连接授权已变化。');
final _invisible = RegExp(r'[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]', unicode: true);

/// 仅在本机保留选择时的路径和元数据。用户发起核对时才读取内容。
final class ServerChecksumLocal {
  ServerChecksumLocal._(this._file, this.name, this._selected);
  final File _file;
  final FileStat _selected;
  final String name;
  int get size => _selected.size;

  static Future<ServerChecksumLocal> select(File file) async {
    try {
      final path =
          Platform.isWindows ? file.path.replaceAll('\\', '/') : file.path;
      if (path.length > 4096 ||
          _invisible.hasMatch(path) ||
          utf8.encode(path).length > 4096 ||
          utf8.decode(utf8.encode(path)) != path ||
          (Platform.isWindows
              ? !RegExp(r'^[A-Za-z]:/').hasMatch(path)
              : !path.startsWith('/') || path.contains('\\'))) {
        throw _invalid;
      }
      final parts = path.substring(Platform.isWindows ? 3 : 1).split('/');
      final name = parts.last;
      if (parts.length > 64 ||
          parts.any((p) =>
              p.isEmpty ||
              p == '.' ||
              p == '..' ||
              Platform.isWindows && serverFileNameError(p) != null) ||
          serverFileNameError(name) != null ||
          serverPreviewSensitivePath(ServerFile(path: path, name: name)) ||
          RegExp(r'^\.env(?:\.|$)', caseSensitive: false).hasMatch(name)) {
        throw _invalid;
      }
      final source = File(path.replaceAll('/', Platform.pathSeparator));
      final snapshot = await _stat(source, () {});
      return ServerChecksumLocal._(source, name, snapshot);
    } catch (_) {
      throw _invalid;
    }
  }

  static Future<FileStat> _stat(File file, void Function() check) async {
    final parents = <Directory>[];
    var directory = file.parent;
    while (true) {
      parents.add(directory);
      final next = directory.parent;
      if (next.path == directory.path) break;
      directory = next;
    }
    for (final parent in parents.reversed) {
      check();
      if (await FileSystemEntity.type(parent.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw _invalid;
      }
    }
    check();
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw _invalid;
    }
    check();
    final resolved = await file.resolveSymbolicLinks();
    if (Platform.isWindows
        ? resolved.toLowerCase() != file.path.toLowerCase()
        : resolved != file.path) {
      throw _invalid;
    }
    check();
    final stat = await FileStat.stat(file.path);
    check();
    if (stat.type != FileSystemEntityType.file ||
        stat.size < 0 ||
        stat.size > 2147483648) {
      throw _invalid;
    }
    return stat;
  }

  // changed 在 POSIX 可发现恢复了 mtime 的等长改写。在 Windows 上它只表示
  // 创建时间，选择阶段不读取内容，无法证明元数据完全相同的两份内容相同。
  bool _matches(FileStat stat) =>
      stat.size == size &&
      stat.mode == _selected.mode &&
      stat.modified == _selected.modified &&
      stat.changed == _selected.changed;

  /// 远端读取完成后再确认本机选择仍有效，不重新读取文件内容。
  Future<void> recheck() async {
    try {
      if (!_matches(await _stat(_file, () {}))) throw _changed;
    } catch (_) {
      throw _changed;
    }
  }

  Future<String> digest({
    required Future<void> cancel,
    required bool Function() isCurrent,
  }) async {
    var stopped = false;
    void check() {
      if (stopped || !isCurrent()) {
        stopped = true;
        throw _stopped;
      }
    }

    try {
      unawaited(cancel.then<void>((_) {
        stopped = true;
      }, onError: (Object _) {
        stopped = true;
      }));
      if (!_matches(await _stat(_file, check))) throw _changed;
      check();
      final value =
          await ReleaseCore.instance.digest(_file, size, cancel: cancel);
      check();
      if (!_matches(await _stat(_file, check))) throw _changed;
      check();
      return value;
    } catch (_) {
      if (stopped) throw _stopped;
      throw _changed;
    }
  }
}
