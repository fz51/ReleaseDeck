import 'dart:convert';
import 'dart:io';

import 'core_engine.dart';
import 'direct_transfer.dart';
import 'file_publish.dart';
import 'static_site.dart';

bool get directFoldersSupported => Platform.isLinux || Platform.isWindows;

bool _samePath(String a, String b) =>
    Platform.isWindows ? a.toLowerCase() == b.toLowerCase() : a == b;

const _changed = TransferFailure('文件夹已变化，请重新选择并核对。');
const _cleanup = TransferFailure('未能清理本机的临时 ZIP，请检查临时目录权限。');

/// 只删除本次实际创建的文件。目录被替换、变成链接或包含其他文件时不递归删除。
bool _release(Directory directory, Iterable<File> owned) {
  try {
    if (FileSystemEntity.typeSync(directory.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        !_samePath(directory.path, directory.resolveSymbolicLinksSync())) {
      return false;
    }
    for (final file in owned) {
      if (!_samePath(file.parent.path, directory.path)) return false;
      final kind = FileSystemEntity.typeSync(file.path, followLinks: false);
      if (kind == FileSystemEntityType.notFound) continue;
      if (kind != FileSystemEntityType.file) return false;
      file.deleteSync();
    }
    directory.deleteSync();
    return true;
  } on FileSystemException {
    return false;
  }
}

final class DirectFolderSnapshot {
  DirectFolderSnapshot._(
      this._private, this.file, this.size, this.digest, this.fileCount);
  final Directory _private;
  final File file;
  final int size, fileCount;
  final String digest;
  bool _closed = false;

  bool close() => _closed || (_closed = _release(_private, [file]));
}

/// 预览不写入 ZIP。沿用静态目录检查器的条目、路径、凭据、变更和体积检查。
final class DirectFolderPreview {
  DirectFolderPreview._(this._site, this.name, this.paths, this.zipBytes);
  final StaticSite _site;
  final String name;
  final List<String> paths;
  final int zipBytes;
  int get files => _site.paths.length;
  int get bytes => _site.bytes;
  int get directories => paths.length - files;

  static Future<DirectFolderPreview> scan(Directory source) async {
    if (!directFoldersSupported) throw const TransferFailure('此平台不支持发送文件夹。');
    if (!source.isAbsolute ||
        source.parent.path == source.path ||
        (Platform.isWindows &&
            !RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(source.path))) {
      throw const TransferFailure('请选择本机的普通文件夹。');
    }
    final base = source.uri.pathSegments.lastWhere((e) => e.isNotEmpty);
    validateDirectFile(base, 1);
    if (RegExp(r'[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]', unicode: true)
        .hasMatch(base)) {
      throw const TransferFailure('文件夹名含有不可见字符，请先改名。');
    }
    // 根目录名也会作为 ZIP 名传出，静态目录扫描只检查其内部条目。
    if (RegExp(
            r'(?:^|[._ -])(?:secrets?|credentials?|passwords?|tokens?|private[_-]?key|access[_-]?token|api[_-]?key|id_rsa|id_dsa|id_ecdsa|id_ed25519|keystore)(?:[._ -]|$)|\.(?:pem|key|p12|pfx|jks|pub)$',
            caseSensitive: false)
        .hasMatch(base)) {
      throw const TransferFailure('目录名疑似含敏感信息，请另选只含公开文件的目录。');
    }
    final name = Platform.isWindows && base.toLowerCase() == 'site'
        ? 'site.zip'
        : '$base.zip';
    validateDirectFile(name, 1);
    final site = await StaticSite.scan(source);
    // StaticSite.paths 只列普通文件。补齐目录名，让空目录也能在确认前被看见。
    final root = Directory(source.resolveSymbolicLinksSync());
    final original = source.path.replaceFirst(
        Platform.isWindows ? RegExp(r'[/\\]+$') : RegExp(r'/+$'), '');
    if (!_samePath(original, root.path)) throw _changed;
    final prefix = root.path + Platform.pathSeparator;
    final files = site.paths.toSet();
    final paths = <String>[];
    var zipBytes = 22 + site.bytes;
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (paths.length >= 20000 || !entity.path.startsWith(prefix)) {
        throw _changed;
      }
      final relative = entity.path
          .substring(prefix.length)
          .replaceAll(Platform.pathSeparator, '/');
      if (entity is Directory) {
        validateDirectFile(relative.split('/').last, 1);
        paths.add('$relative/');
      } else if (entity is File && files.remove(relative)) {
        paths.add(relative);
      } else {
        throw _changed;
      }
      // STORE ZIP 的本地记录、中央目录及各自的 UTF-8 路径。
      zipBytes += 76 + 2 * utf8.encode(paths.last).length;
    }
    if (files.isNotEmpty) throw _changed;
    validateDirectFile(name, zipBytes);
    return DirectFolderPreview._(
        site, name, List.unmodifiable(paths..sort()), zipBytes);
  }

  /// 确认后复核原目录再写入私有空间，固定 ZIP 本身的摘要。发往另一设备
  /// 时继续核对此快照，绝不根据已变化的目录静默生成其他内容。
  Future<DirectFolderSnapshot> build({bool Function()? cancelled}) async {
    void check() {
      if (cancelled?.call() == true) throw const TransferFailure('已取消打包。');
    }

    check();
    final workspace = await StaticSite.createWorkspace();
    final owned = <File>[];
    try {
      check();
      final staged = await _site.build(workspace);
      owned.add(staged);
      check();
      final file =
          File.fromUri(workspace.uri.resolveUri(Uri(pathSegments: [name])));
      if (!_samePath(staged.path, file.path)) {
        publishReceivedFile(staged, file);
        owned.add(file);
        if (!Platform.isWindows) staged.deleteSync();
      }
      if (file.lengthSync() != zipBytes) throw _changed;
      final digest = await ReleaseCore.instance.digest(file, zipBytes);
      check();
      return DirectFolderSnapshot._(workspace, file, zipBytes, digest, files);
    } catch (_) {
      if (!_release(workspace, owned)) throw _cleanup;
      rethrow;
    }
  }
}
