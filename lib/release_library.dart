import 'dart:convert';
import 'dart:io';

import 'deck.dart';
import 'core_engine.dart';
import 'private_workspace.dart';
import 'release_manifest.dart';

/// 只在内存中绑定所属版本库。磁盘清单沿用离线包格式，不保存本机路径。
final class LibraryEntry {
  final ReleaseManifest manifest;
  final bool missing;
  final DateTime at;
  final String _library;
  const LibraryEntry._(this.manifest, this.missing, this.at, this._library);
  int get bytes => manifest.items.fold(0, (sum, item) => sum + item.size);
}

enum LibraryItemState {
  unchecked,
  verified,
  missing,
  lengthMismatch,
  digestMismatch,
  unavailable
}

final class LibraryItemVerification {
  const LibraryItemVerification(this.item, this.state,
      {this.actualSha256, this.availableBytes});
  final ReleaseItem item;
  final LibraryItemState state;
  final String? actualSha256;
  final int? availableBytes;
  String get label => switch (state) {
        LibraryItemState.unchecked => '尚未核验',
        LibraryItemState.verified => 'SHA-256 通过',
        LibraryItemState.missing => '包内预计范围缺失',
        LibraryItemState.lengthMismatch => '包内预计长度不足',
        LibraryItemState.digestMismatch => 'SHA-256 不符',
        LibraryItemState.unavailable => '未能核验',
      };
}

/// 仅表示这一次只读核验结果。选用仍须独立 open，不能将此报告当作缓存锁。
final class LibraryVerification {
  LibraryVerification(
      this.packageValid, this.message, List<LibraryItemVerification> items,
      {this.actualBytes})
      : items = List.unmodifiable(items),
        at = DateTime.now();
  final bool packageValid;
  final String message;
  final List<LibraryItemVerification> items;
  final int? actualBytes;
  final DateTime at;
  bool get ok =>
      packageValid &&
      items.every((item) => item.state == LibraryItemState.verified);
}

final class _LibraryCancel {
  _LibraryCancel(Future<void>? cancel) {
    cancel?.then<void>((_) => stopped = true,
        onError: (Object _, StackTrace __) => stopped = true);
  }
  bool stopped = false;
  void check() {
    if (stopped) throw const FormatException('操作已取消');
  }
}

Directory _child(Directory dir, String name) =>
    Directory('${dir.path}${Platform.pathSeparator}$name');

File _manifest(Directory dir) => File.fromUri(dir.uri.resolve('manifest.json'));
File _package(Directory dir) =>
    File.fromUri(dir.uri.resolve('release.rdbundle'));

Directory _defaultRoot() {
  final env = Platform.environment;
  Directory? location(String name) {
    final value = env[name];
    return value != null && value.isNotEmpty && Directory(value).isAbsolute
        ? Directory(value)
        : null;
  }

  Directory? base;
  final home = location('HOME');
  if (Platform.isWindows) {
    base = location('LOCALAPPDATA');
  } else if (Platform.isLinux) {
    base = location('XDG_DATA_HOME') ??
        (home == null ? null : _child(home, '.local/share'));
  } else if ((Platform.isIOS || Platform.isMacOS) && home != null) {
    // iOS 的 HOME 可由 /var 映射到 /private/var，仅解析系统提供的沙箱入口。
    final sandbox = Directory(home.resolveSymbolicLinksSync());
    base = _child(sandbox, 'Library/Application Support');
  } else if (Platform.isAndroid) {
    // Flutter 的 Android 临时目录位于应用私有缓存中，系统释放空间时可能清理。
    base = Directory(Directory.systemTemp.resolveSymbolicLinksSync());
  }
  if (base == null) throw const FileSystemException('无法确定应用存储目录');
  return _child(_child(base, 'ReleaseDeck'), 'releases-v1');
}

FileSystemEntityType _type(FileSystemEntity path) =>
    FileSystemEntity.typeSync(path.path, followLinks: false);

// 每次操作重新核对目录链，不能通过已被替换的项目目录删除库外文件。
bool _directory(Directory dir) {
  final parent = dir.parent;
  if (parent.path != dir.path && !_directory(parent)) return false;
  final type = _type(dir);
  if (type == FileSystemEntityType.notFound) return false;
  if (type != FileSystemEntityType.directory) {
    throw const FileSystemException('版本库目录不可用或经过链接');
  }
  return true;
}

void _requirePrivate(Directory dir) {
  if (!_directory(dir) ||
      (!Platform.isWindows && dir.statSync().mode & 0x1ff != 0x1c0)) {
    throw const FormatException('版本库目录权限不安全。请先备份并迁移到仅自己可访问的目录（0700）。');
  }
}

void _privateDirectory(Directory dir) {
  if (_directory(dir)) return _requirePrivate(dir);
  dir.parent.createSync(recursive: true);
  final temporary = privateWorkspace(dir.parent, '.releasedeck-');
  try {
    if (!_directory(dir)) temporary.renameSync(dir.path);
    _requirePrivate(dir);
  } finally {
    if (_type(temporary) == FileSystemEntityType.directory) {
      temporary.deleteSync();
    }
  }
}

class ReleaseLibrary {
  final Directory? _configured;
  ReleaseLibrary({Directory? root})
      : _configured = root == null ? null : _absolute(root);

  static Directory _absolute(Directory root) {
    var path = root.absolute.path;
    // lstat 对末尾带分隔符的链接会跟随目标，因此先去掉目录分隔符。
    while (path.endsWith('/') || (Platform.isWindows && path.endsWith(r'\'))) {
      path = path.substring(0, path.length - 1);
    }
    if (!Directory(path).isAbsolute) {
      throw const FileSystemException('版本库不能使用磁盘根目录');
    }
    return Directory(path);
  }

  late final Directory _root = _configured ?? _defaultRoot();

  Directory _project(String id) {
    if (!RegExp(r'^[0-9a-f]{32,64}$').hasMatch(id)) {
      throw const FormatException('项目标识无效');
    }
    return _child(_root, id);
  }

  /// 只读取小清单。打开时再核对整个离线包及每个制品，以免每次列表刷新读取数 GiB。
  Future<LibraryEntry> _read(
      Directory dir, String projectId, String digest) async {
    final file = _manifest(dir);
    if (_type(file) != FileSystemEntityType.file) {
      throw const FormatException('版本清单缺失或不是普通文件');
    }
    final stat = await file.stat();
    const limit = 256 * 1024;
    if (stat.size <= 0 || stat.size > limit) {
      throw const FormatException('版本清单大小异常');
    }
    final text =
        await file.openRead(0, stat.size + 1).transform(utf8.decoder).join();
    final raw = jsonDecode(text);
    if (raw is! Map<String, dynamic>) throw const FormatException('版本清单格式无效');
    final plan = ReleaseManifest.fromJson(raw);
    if (plan.projectId != projectId ||
        plan.digest != digest ||
        jsonEncode(plan.toJson()) != text) {
      throw const FormatException('版本清单与所属项目或摘要不符');
    }
    final package = _package(dir);
    // RDB1 包头固定 40 字节，其后为相同的 UTF-8 清单及原序制品。
    final size =
        plan.items.fold<int>(40 + stat.size, (sum, item) => sum + item.size);
    final missing = _type(package) != FileSystemEntityType.file ||
        (await package.stat()).size != size;
    return LibraryEntry._(plan, missing, stat.modified, _root.path);
  }

  Future<List<LibraryEntry>> entries(Project project) async {
    final dir = _project(project.id);
    if (!_directory(dir)) return [];
    final result = <LibraryEntry>[];
    await for (final child in dir.list(followLinks: false)) {
      if (child is! Directory) continue;
      final digest = child.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) continue;
      try {
        if (_directory(child)) {
          result.add(await _read(child, project.id, digest));
        }
      } on FormatException {
        // 不展示损坏或归属不明的清单，也不自动删除，避免影响其他版本。
      } on FileSystemException {
        // 并发删除或系统清理了这一份缓存。
      }
    }
    result.sort((a, b) {
      final order = b.at.compareTo(a.at);
      return order != 0
          ? order
          : a.manifest.digest.compareTo(b.manifest.digest);
    });
    return result;
  }

  /// 写入独立副本，再把已核验的清单和制品一起公开给列表。
  Future<void> save(ReleaseBundle bundle,
      {Future<void>? cancel, void Function(int bytes)? onCopied}) async {
    final guard = _LibraryCancel(cancel);
    if (cancel != null) {
      await Future<void>.value();
      guard.check();
    }
    final plan = bundle.manifest;
    final project = _project(plan.projectId);
    _privateDirectory(_root);
    _privateDirectory(project);
    final dir = _child(project, plan.digest);
    if (_directory(dir)) _requirePrivate(dir);
    final work = privateWorkspace(project, '.saving-');
    try {
      await ReleaseBundle.write(_package(work), plan, bundle.files,
          cancel: cancel, onCopied: onCopied);
      guard.check();
      if (!_directory(work)) throw const FileSystemException('暂存目录已消失');
      final header = _manifest(work)..createSync(exclusive: true);
      await header.writeAsString(jsonEncode(plan.toJson()), flush: true);
      guard.check();
      if (!_directory(work)) throw const FileSystemException('暂存目录已消失');
      if (!_directory(dir)) {
        work.renameSync(dir.path);
      } else {
        // 同一摘要只保留一份，允许显式重存来修复已丢失或损坏的制品。
        _requirePrivate(dir);
        _checkFiles(dir);
        _package(work).renameSync(_package(dir).path);
        _manifest(work).renameSync(_manifest(dir).path);
      }
    } finally {
      if (_directory(work)) _deleteFiles(work);
    }
  }

  Future<Directory> _resolve(LibraryEntry entry) async {
    if (entry._library != _root.path) throw const FormatException('版本不属于当前版本库');
    final plan = entry.manifest;
    final dir = _child(_project(plan.projectId), plan.digest);
    if (!_directory(dir)) throw const FormatException('本地版本已不存在');
    final current = await _read(dir, plan.projectId, plan.digest);
    if (current.at != entry.at || !_directory(dir)) {
      throw const FormatException('本地版本已变化，请刷新后重试');
    }
    return dir;
  }

  Future<ReleaseBundle> open(LibraryEntry entry,
      {Future<void>? cancel, void Function(int bytes)? onCopied}) async {
    final guard = _LibraryCancel(cancel);
    final dir = await _resolve(entry);
    guard.check();
    final file = _package(dir);
    if (_type(file) != FileSystemEntityType.file) {
      throw const FormatException('本地版本包缺失或不是普通文件，请重新保存');
    }
    final opened = await ReleaseBundle.open(file,
        cancel: cancel,
        onCopied: onCopied,
        expectedManifestDigest: entry.manifest.digest);
    if (guard.stopped || opened.manifest.digest != entry.manifest.digest) {
      await opened.close();
      guard.check();
      throw const FormatException('本地版本包与所选清单不符');
    }
    return opened;
  }

  /// 按需审计整个 RDB1 的结构与每件原始字节；不展开或复制大包。
  /// 逐件大小与摘要只来自重新验证过的 canonical sidecar。
  Future<LibraryVerification> verify(LibraryEntry entry,
      {Future<void>? cancel}) async {
    final stopped = _LibraryCancel(cancel);
    stopped.check();
    final dir = await _resolve(entry);
    stopped.check();
    final plan = entry.manifest;
    final file = _package(dir);
    final type = _type(file);
    if (type != FileSystemEntityType.file) {
      return LibraryVerification(
          false,
          type == FileSystemEntityType.notFound
              ? '本地版本包缺失，请重新导入或保存。'
              : '版本包不是普通文件，已停止核验。',
          [
            for (final item in plan.items)
              LibraryItemVerification(
                  item,
                  type == FileSystemEntityType.notFound
                      ? LibraryItemState.missing
                      : LibraryItemState.unavailable)
          ]);
    }
    final stat = await file.stat();
    stopped.check();
    final body = utf8.encode(jsonEncode(plan.toJson()));
    final expectedBytes = 40 + body.length + entry.bytes;
    if (stat.size != expectedBytes) {
      var offset = 40 + body.length;
      final checks = <LibraryItemVerification>[];
      for (final item in plan.items) {
        final available = (stat.size - offset).clamp(0, item.size);
        checks.add(LibraryItemVerification(
            item,
            available == 0
                ? LibraryItemState.missing
                : available < item.size
                    ? LibraryItemState.lengthMismatch
                    : LibraryItemState.unchecked,
            availableBytes: available));
        offset += item.size;
      }
      return LibraryVerification(
          false,
          '版本包长度异常：预计 $expectedBytes B，实际 ${stat.size} B。完整范围也尚未通过摘要核验。',
          checks,
          actualBytes: stat.size);
    }
    try {
      final sums = await ReleaseCore.instance.bundleDigests(file,
          manifestSha256: plan.digest,
          sizes: [for (final item in plan.items) item.size],
          cancel: cancel);
      stopped.check();
      await _resolve(entry);
      stopped.check();
      if (!_directory(dir) || _type(file) != FileSystemEntityType.file) {
        throw const FormatException('本地版本已变化，请刷新后重试');
      }
      final after = await file.stat();
      stopped.check();
      if (after.size != stat.size ||
          after.modified != stat.modified ||
          after.changed != stat.changed ||
          after.mode != stat.mode ||
          sums.length != plan.items.length) {
        throw const FormatException('核验期间版本包已变化，请刷新后重试。');
      }
      final checks = [
        for (var i = 0; i < plan.items.length; i++)
          LibraryItemVerification(
              plan.items[i],
              sums[i] == plan.items[i].sha256
                  ? LibraryItemState.verified
                  : LibraryItemState.digestMismatch,
              actualSha256: sums[i],
              availableBytes: plan.items[i].size)
      ];
      final ok =
          checks.every((check) => check.state == LibraryItemState.verified);
      return LibraryVerification(
          true,
          ok
              ? '整包结构、长度与全部制品 SHA-256 通过。选用时仍将重新核验缓存。'
              : '包结构与长度通过，但有制品摘要不符。请重新导入可信项目包。',
          checks,
          actualBytes: stat.size);
    } catch (error) {
      stopped.check();
      final reason = error is FormatException && error.source == null
          ? error.message
          : '包头、清单、长度、内容或读取状态异常';
      return LibraryVerification(
          false,
          '整包核验未通过：$reason。请核实缓存和本地核心后重试。',
          [
            for (final item in plan.items)
              LibraryItemVerification(item, LibraryItemState.unavailable)
          ],
          actualBytes: stat.size);
    }
  }

  // 永远不递归清理库目录。仅允许删除两个固定名字的普通文件。
  void _checkFiles(Directory dir) {
    if (!_directory(dir)) throw const FileSystemException('版本目录已消失');
    final allowed = {_manifest(dir).path, _package(dir).path};
    for (final child in dir.listSync(followLinks: false)) {
      if (child is! File ||
          !allowed.contains(child.path) ||
          _type(child) != FileSystemEntityType.file) {
        throw const FileSystemException('版本目录包含未知文件或链接，已停止操作');
      }
    }
  }

  void _deleteFiles(Directory dir) {
    _checkFiles(dir);
    for (final file in [_package(dir), _manifest(dir)]) {
      if (_type(file) == FileSystemEntityType.file) file.deleteSync();
    }
    dir.deleteSync();
  }

  Future<void> remove(LibraryEntry entry) async {
    final dir = await _resolve(entry);
    _deleteFiles(dir);
  }
}
