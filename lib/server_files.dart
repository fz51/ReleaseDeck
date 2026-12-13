import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:dartssh2/dartssh2.dart';

import 'clear_bytes.dart';
import 'core_engine.dart';
import 'file_publish.dart';
import 'private_workspace.dart';
import 'server_transfer_stream.dart';
import 'server_entries.dart';
import 'server_permissions.dart';
import 'server_preview.dart' show serverPreviewLimit;
import 'server_connection.dart' show ServerFile;
import 'transport.dart';

part 'server_draft_write.dart';

class ServerTransferCancel {
  ServerTransferCancel({this.beforeSave, this.beforePublish});
  final Future<bool> Function()? beforePublish;
  final Future<bool> Function()? beforeSave;
  final _stopped = Completer<void>();
  bool get cancelled => _stopped.isCompleted;
  Future<void> get stopped => _stopped.future;
  void cancel() {
    if (!cancelled) _stopped.complete();
  }
}

class ServerTransferFailure extends TransportFailure {
  const ServerTransferFailure(super.message,
      {this.cancelled = false,
      this.cleanupPending = false,
      this.uncertain = false});
  final bool cancelled, cleanupPending, uncertain;
}

class ServerTransferResult {
  const ServerTransferResult(
      {required this.path,
      required this.size,
      required this.sha256,
      this.notice = ''});
  final String path, sha256, notice;
  final int size;
}

typedef ServerTransferProgress = void Function(
    int done, int total, String phase);

/// 单独能力接口，既有只读会话及测试替身无需伪装支持写入。
abstract class ServerFileSession {
  Future<ServerTransferResult> upload(File local, String destination,
      {required ServerTransferCancel cancel,
      ServerTransferProgress? onProgress});
  Future<ServerTransferResult> download(String source, File destination,
      {required ServerTransferCancel cancel,
      ServerEntrySnapshot? expected,
      ServerTransferProgress? onProgress});
}

/// 独立于单件上传，旧会话不能绕过清单核对。
abstract class ServerUploadSession {
  Future<ServerEntrySnapshot> inspectUploadDirectory(
      String directory, List<String> names,
      {required ServerTransferCancel cancel});
  Future<ServerTransferResult> uploadVerified(
      ServerUploadSource source, ServerEntrySnapshot directory,
      {required ServerTransferCancel cancel,
      ServerTransferProgress? onProgress});
}

final class ServerUploadSource {
  const ServerUploadSource(this.file, this.stat, this.sha256, {this.segments});
  final CoreSegments? segments;
  final File file;
  final FileStat stat;
  final String sha256;
  String get name => file.uri.pathSegments.last;
  bool matches(FileStat actual) =>
      actual.type == FileSystemEntityType.file &&
      stat.type == actual.type &&
      stat.size == actual.size &&
      stat.modified == actual.modified &&
      stat.changed == actual.changed &&
      stat.mode == actual.mode;
}

String? serverFileNameError(String name) {
  if (name.isEmpty ||
      name.trim() != name ||
      name == '.' ||
      name == '..' ||
      name.length > 180 ||
      utf8.encode(name).length > 255 ||
      utf8.decode(utf8.encode(name)) != name ||
      name.endsWith('.') ||
      RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069/\\:*?"<>|]')
          .hasMatch(name) ||
      RegExp(r'^(CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³])$',
              caseSensitive: false)
          .hasMatch(name.split('.').first.trimRight())) {
    return '请使用单一文件名，不含路径、控制字符或平台保留名称';
  }
  return null;
}

String _nonce() {
  final random = Random.secure();
  return List.generate(
      16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

/// SFTP v3 不提供 openat/O_NOFOLLOW。每段 lstat 和 canonical 复核拒绝链接；
/// 私有暂存区缩小竞态窗口。无法消除同账号并发重命名目录的能力边界。
class SftpServerFiles
    implements ServerFileSession, ServerEntrySession, ServerUploadSession {
  SftpServerFiles(this.sftp, {required this.isActive});
  final SftpClient sftp;
  final bool Function() isActive;
  bool _busy = false;
  String? _unconfirmedParent;
  static const _wait = Duration(seconds: 15);

  /// 只在同一会话成功读完整个受影响目录后解除“先核对”限制。
  void reviewedDirectory(String path) {
    if (_unconfirmedParent == path) _unconfirmedParent = null;
  }

  // 与改名、上传和创建目录共用写操作门禁。没有可靠回执时只允许
  // 先读取原目录核实，其他目录的刷新不能解除限制。
  Future<ServerEntryResult> restrictPermissions(ServerFile file, int mode,
      {required bool Function() isCurrent}) async {
    _entryAvailable();
    _busy = true;
    try {
      return await SftpServerPermissions(sftp).restrictPermissions(file, mode,
          isCurrent: () => isActive() && isCurrent());
    } on ServerEntryFailure catch (failure) {
      if (failure.uncertain) {
        final slash = file.path.lastIndexOf('/');
        _unconfirmedParent = slash <= 0 ? '/' : file.path.substring(0, slash);
      }
      rethrow;
    } finally {
      _busy = false;
    }
  }

  void _entryAvailable() {
    if (_busy) throw const ServerEntryFailure('当前会话已有文件操作，请等待完成。');
    if (_unconfirmedParent != null) {
      throw ServerEntryFailure('上次目录操作未确认，请先刷新 $_unconfirmedParent 并核对源和目标。',
          uncertain: true);
    }
    if (!isActive()) throw const ServerEntryFailure('连接已断开，未开始目录操作。');
  }

  String _child(String parent, String name) {
    _remote(parent);
    final error = serverFileNameError(name);
    if (error != null) throw ServerEntryFailure(error);
    return _remote('${parent == '/' ? '' : parent}/$name');
  }

  Future<SftpFileAttrs> _entrySource(
      ServerEntrySnapshot source, ServerTransferCancel cancel) async {
    final attrs =
        await _io(() => sftp.stat(source.path, followLink: false), cancel);
    if (attrs.isSymbolicLink ||
        (source.directory ? !attrs.isDirectory : !attrs.isFile)) {
      throw const ServerEntryFailure('源条目不是预期的普通文件或目录，已停止操作。');
    }
    if ((!source.directory &&
            source.size != null &&
            attrs.size != source.size) ||
        (source.modified != null && attrs.modifyTime != source.modified) ||
        (source.mode != null && attrs.mode?.value != source.mode)) {
      throw const ServerEntryFailure('源条目属性已变化，请刷新目录后重新确认。');
    }
    return attrs;
  }

  @override
  Future<ServerEntryResult> createDirectory(String parent, String name) =>
      _entryOperation(parent, name);

  @override
  Future<ServerEntryResult> renameEntry(
      ServerEntrySnapshot source, String name) {
    _remote(source.path);
    if (source.path == '/') throw const ServerEntryFailure('不能重命名文件系统根目录。');
    final parent = source.path.substring(0, source.path.lastIndexOf('/'));
    return _entryOperation(parent.isEmpty ? '/' : parent, name, source: source);
  }

  Future<ServerEntryResult> _entryOperation(String parent, String name,
      {ServerEntrySnapshot? source}) async {
    _entryAvailable();
    final destination = _child(parent, name);
    if (source != null &&
        source.path.toLowerCase() == destination.toLowerCase()) {
      throw const ServerEntryFailure('新名称须与原名称不同；不支持仅修改大小写。');
    }
    _busy = true;
    final cancel = ServerTransferCancel();
    var dispatched = false, acknowledged = false;
    try {
      if ((await _io(() => sftp.handshake, cancel)).version != 3) {
        throw const ServerEntryFailure('此连接不支持所需的标准 SFTP v3 无覆盖语义。');
      }
      await _directory(parent, cancel);
      if (source != null) await _entrySource(source, cancel);
      await _absent(destination, cancel);
      // 发出前再核对父路径和源快照；无法用 SFTP v3 原子绑定目录 inode。
      await _directory(parent, cancel);
      if (source != null) await _entrySource(source, cancel);
      _check(cancel);
      dispatched = true;
      if (source == null) {
        // mkdir 在服务端拒绝已存在目标；不使用递归创建，不改已有目录权限。
        await sftp
            .mkdir(destination,
                SftpFileAttrs(mode: const SftpFileMode.value(0x1c0)))
            .timeout(_wait);
      } else {
        // 仅标准 rename；不得替换为会覆盖目标的 posix-rename 扩展。
        await sftp.rename(source.path, destination).timeout(_wait);
      }
      acknowledged = true;
      await _directory(parent, cancel);
      final attrs =
          await _io(() => sftp.stat(destination, followLink: false), cancel);
      final directory = source?.directory ?? true;
      if (attrs.isSymbolicLink ||
          (directory ? !attrs.isDirectory : !attrs.isFile)) {
        throw const ServerEntryFailure('目标类型未能确认。');
      }
      if (source != null) {
        await _absent(source.path, cancel);
        if ((!directory && source.size != null && attrs.size != source.size) ||
            (source.modified != null && attrs.modifyTime != source.modified) ||
            (source.mode != null && attrs.mode?.value != source.mode)) {
          throw const ServerEntryFailure('目标属性与已确认的源快照不一致。');
        }
      }
      return ServerEntryResult(
          path: destination,
          directory: directory,
          size: attrs.size,
          modified: attrs.modifyTime,
          mode: attrs.mode?.value);
    } catch (error) {
      final uncertain =
          acknowledged || (dispatched && error is! SftpStatusError);
      if (uncertain) {
        _unconfirmedParent = parent;
        throw ServerEntryFailure(
            '${acknowledged ? '服务器已接受操作，但后续核对未完成' : '操作已发出但结果未确认'}。'
            '请刷新 $parent 核对${source == null ? '' : '源 ${source.path} 和'}目标 $destination，勿重复提交；未自动清理任何条目。',
            uncertain: true);
      }
      if (error is TransportFailure) throw ServerEntryFailure(error.message);
      if (error is SftpStatusError) {
        throw ServerEntryFailure(error.code == 3
            ? '服务器拒绝目录操作：权限不足。未自动清理源或目标。'
            : '服务器拒绝目录操作，请刷新并核对名称、类型和权限。未自动清理源或目标。');
      }
      throw const ServerEntryFailure('目录操作未开始或预检失败，请检查连接、路径和权限。');
    } finally {
      _busy = false;
    }
  }

  void _check(ServerTransferCancel cancel) {
    if (cancel.cancelled) {
      throw const ServerTransferFailure('传输已取消。', cancelled: true);
    }
    if (!isActive()) throw const ServerTransferFailure('连接已断开，传输未确认完成。');
  }

  Future<T> _io<T>(
      Future<T> Function() operation, ServerTransferCancel cancel) async {
    _check(cancel);
    final value = await operation().timeout(_wait);
    _check(cancel);
    return value;
  }

  String _remote(String path) {
    if (!path.startsWith('/') ||
        path.length > 4096 ||
        RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(path)) {
      throw const ServerTransferFailure('请选择绝对路径，不含控制字符。');
    }
    final parts = path.split('/').skip(1).toList();
    if (parts.length > 64 ||
        parts.any((p) => p.isEmpty || p == '.' || p == '..')) {
      if (path == '/') return path;
      throw const ServerTransferFailure('路径不能包含空段、. 或 ..。');
    }
    return path;
  }

  Future<void> _directory(String path, ServerTransferCancel cancel) async {
    _remote(path);
    var prefix = '';
    final parts = path == '/' ? <String>[] : path.substring(1).split('/');
    for (final part in parts) {
      _check(cancel);
      prefix += '/$part';
      final attrs =
          await _io(() => sftp.stat(prefix, followLink: false), cancel);
      if (!attrs.isDirectory || attrs.isSymbolicLink) {
        throw const ServerTransferFailure('目录包含符号链接或不是普通目录，已停止传输。');
      }
    }
    final actual = await _io(() => sftp.absolute(path), cancel);
    if (actual != path) throw const ServerTransferFailure('目录解析结果已变化，已停止传输。');
  }

  Future<void> _absent(String path, ServerTransferCancel cancel) async {
    _check(cancel);
    try {
      await sftp.stat(path, followLink: false).timeout(_wait);
    } on SftpStatusError catch (error) {
      if (error.code == 2) {
        _check(cancel);
        return;
      }
      rethrow;
    }
    throw const ServerTransferFailure('目标已存在，禁止覆盖。请更换文件名。');
  }

  Future<void> _localDirectory(
      Directory directory, ServerTransferCancel? cancel) async {
    final absolute = directory.absolute;
    if (absolute.path.contains('\u0000')) {
      throw const ServerTransferFailure('本机目录无效。');
    }
    var current = absolute;
    while (true) {
      if (cancel != null) _check(cancel);
      final type =
          await FileSystemEntity.type(current.path, followLinks: false);
      if (type != FileSystemEntityType.directory) {
        throw const ServerTransferFailure('本机目录经过链接或无效路径，请选择实际目录。');
      }
      final parent = current.parent;
      if (parent.path == current.path) break;
      current = parent;
    }
  }

  Future<bool> _cleanupRemote(
      String directory, String parent, bool ownsPayload) async {
    if (!isActive()) return false;
    try {
      if (await sftp.absolute(parent).timeout(const Duration(seconds: 3)) !=
          parent) return false;
      final attrs = await sftp
          .stat(directory, followLink: false)
          .timeout(const Duration(seconds: 3));
      if (!attrs.isDirectory || attrs.isSymbolicLink) return false;
      try {
        final file = await sftp
            .stat('$directory/payload.part', followLink: false)
            .timeout(const Duration(seconds: 3));
        if (!ownsPayload || !file.isFile || file.isSymbolicLink) return false;
        await sftp
            .remove('$directory/payload.part')
            .timeout(const Duration(seconds: 3));
      } on SftpStatusError catch (error) {
        if (error.code != 2) rethrow;
      }
      await sftp.rmdir(directory).timeout(const Duration(seconds: 3));
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<ServerEntrySnapshot> _uploadParent(
      String directory, ServerTransferCancel cancel,
      [ServerEntrySnapshot? expected]) async {
    if ((await _io(() => sftp.handshake, cancel)).version != 3) {
      throw const ServerTransferFailure('批量上传需要标准 SFTP v3 无覆盖重命名。');
    }
    await _directory(directory, cancel);
    final attrs =
        await _io(() => sftp.stat(directory, followLink: false), cancel);
    // 本批自身创建与删除暂存目录会更新父目录时间，不能以它作为目录身份。
    if (!attrs.isDirectory ||
        attrs.isSymbolicLink ||
        expected != null &&
            (!expected.directory ||
                expected.path != directory ||
                expected.mode != attrs.mode?.value ||
                expected.uid != attrs.userID ||
                expected.gid != attrs.groupID)) {
      throw const ServerTransferFailure('上传目录或权限已变化，请刷新后重新选择。');
    }
    return ServerEntrySnapshot(
        path: directory,
        directory: true,
        mode: attrs.mode?.value,
        uid: attrs.userID,
        gid: attrs.groupID);
  }

  @override
  Future<ServerEntrySnapshot> inspectUploadDirectory(
      String directory, List<String> names,
      {required ServerTransferCancel cancel}) async {
    if (_busy ||
        _unconfirmedParent != null ||
        names.isEmpty ||
        names.length > 64) {
      throw const ServerTransferFailure('请先完成目录核对，单批可选 1–64 件。');
    }
    _busy = true;
    try {
      final snapshot = await _uploadParent(directory, cancel);
      for (final name in names) {
        try {
          await _absent(_child(directory, name), cancel);
        } on ServerTransferFailure catch (e) {
          if (e.cancelled) rethrow;
          throw ServerTransferFailure('$name：${e.message}');
        }
      }
      return await _uploadParent(directory, cancel, snapshot);
    } on ServerTransferFailure {
      rethrow;
    } catch (_) {
      throw const ServerTransferFailure('无法预检远端目录，请核对权限和连接。');
    } finally {
      _busy = false;
    }
  }

  @override
  Future<ServerTransferResult> uploadVerified(
          ServerUploadSource source, ServerEntrySnapshot directory,
          {required ServerTransferCancel cancel,
          ServerTransferProgress? onProgress}) =>
      _upload(source.file, _child(directory.path, source.name),
          cancel: cancel,
          onProgress: onProgress,
          expected: source,
          directory: directory);

  @override
  Future<ServerTransferResult> upload(File local, String destination,
          {required ServerTransferCancel cancel,
          ServerTransferProgress? onProgress}) =>
      _upload(local, destination, cancel: cancel, onProgress: onProgress);

  Future<ServerTransferResult> _upload(File local, String destination,
      {required ServerTransferCancel cancel,
      ServerUploadSource? expected,
      ServerEntrySnapshot? directory,
      ServerTransferProgress? onProgress}) async {
    if (_unconfirmedParent != null) {
      throw ServerTransferFailure('上次目录操作未确认，请先刷新 $_unconfirmedParent 并核对。');
    }
    if (_busy) throw const ServerTransferFailure('当前会话已有文件传输。');
    _busy = true;
    SftpFile? remote;
    RandomAccessFile? source;
    String? staging;
    var parent = '',
        committed = false,
        renameDispatched = false,
        cleanupPending = false,
        ownsDirectory = false,
        ownsPayload = false,
        finished = false,
        uncertainDirectory = false;
    Future<void> authorized() async {
      _check(cancel);
      if (expected != null &&
          (cancel.beforeSave == null || !await cancel.beforeSave!())) {
        throw const ServerTransferFailure('原会话、目录或授权已变化，已停止上传。');
      }
      _check(cancel);
    }

    Future<void> parentCheck() async {
      if (expected == null) {
        await _directory(parent, cancel);
      } else {
        await _uploadParent(parent, cancel, directory);
      }
    }

    Object? failure;
    ServerTransferResult? result;
    try {
      _check(cancel);
      _remote(destination);
      final name = destination.split('/').last;
      if (serverFileNameError(name) != null) {
        throw ServerTransferFailure(serverFileNameError(name)!);
      }
      parent = destination.substring(0, destination.lastIndexOf('/'));
      if (parent.isEmpty) parent = '/';
      await parentCheck();
      await _absent(destination, cancel);
      await _localDirectory(local.absolute.parent, cancel);
      if (await FileSystemEntity.type(local.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const ServerTransferFailure('只能上传普通文件，不能上传符号链接或目录。');
      }
      final before = await local.stat();
      if (expected != null &&
          (expected.segments?.sha256 != expected.sha256 ||
              !expected.matches(before) ||
              before.size < 1 ||
              before.size > 2147483648 ||
              !RegExp(r'^[a-f0-9]{64}$').hasMatch(expected.sha256))) {
        throw const ServerTransferFailure('本机文件已变化，请重新选择并核对。');
      }
      source = await local.open();
      if (await source.length() != before.size) {
        throw const ServerTransferFailure('源文件已变化。');
      }
      await authorized();
      staging = _remote(
          '${parent == '/' ? '' : parent}/.releasedeck-sftp-${_nonce()}');
      _remote('$staging/payload.part');
      // 暂存目录归本次请求独占，未确认成功的 mkdir 也不会用别人的路径重试。
      _check(cancel);
      uncertainDirectory = true;
      try {
        await sftp
            .mkdir(
                staging, SftpFileAttrs(mode: const SftpFileMode.value(0x1c0)))
            .timeout(_wait);
        ownsDirectory = true;
        uncertainDirectory = false;
      } on SftpStatusError {
        uncertainDirectory = false;
        rethrow;
      }
      _check(cancel);
      await _directory(staging, cancel);
      await authorized();
      await _io(() async {
        final handle = await sftp.open('$staging/payload.part',
            mode: SftpFileOpenMode.read |
                SftpFileOpenMode.write |
                SftpFileOpenMode.create |
                SftpFileOpenMode.exclusive);
        if (finished) {
          await handle.close();
        } else {
          remote = handle;
          ownsPayload = true;
        }
      }, cancel);
      await _io(
          () => remote!
              .setStat(SftpFileAttrs(mode: const SftpFileMode.value(0x180))),
          cancel);
      final sent = before.size;
      onProgress?.call(0, sent, '上传');
      final sentDigest = await sendSftpStream(
          source: source,
          size: sent,
          segments: expected?.segments,
          write: (bytes, offset) async {
            // A local hash is not a grant to send. Check the live owner again
            // before every 64 KiB write, including after segment verification.
            if (expected != null) await authorized();
            await _io(() => remote!.writeBytes(bytes, offset: offset), cancel);
          },
          check: () => _check(cancel),
          progress: (done) => onProgress?.call(done, sent, '上传'));
      final after = await local.stat();
      if ((await source.read(1)).isNotEmpty ||
          after.size != before.size ||
          after.modified != before.modified) {
        throw const ServerTransferFailure('上传期间源文件发生变化，未生成目标文件。');
      }
      if (expected != null &&
          (!expected.matches(after) || sentDigest != expected.sha256)) {
        throw const ServerTransferFailure('上传内容与已确认的 SHA-256 不一致，未发布。');
      }
      if ((await _io(() => remote!.stat(), cancel)).size != sent) {
        throw const ServerTransferFailure('远端长度不一致。');
      }
      // 重新从将被重命名的路径打开并核验，不能只相信原写入句柄。
      Future<SftpFileAttrs> staged() async {
        await _directory(staging!, cancel);
        final attrs = await _io(
            () => sftp.stat('$staging/payload.part', followLink: false),
            cancel);
        if (!attrs.isFile || attrs.isSymbolicLink || attrs.size != sent) {
          throw const ServerTransferFailure('暂存文件路径或类型已改变，未发布。');
        }
        return attrs;
      }

      Future<SftpFileAttrs> verify({required bool report}) async {
        final observed = await receiveSftpStream(
          size: sent,
          read: (offset, length) => _io(
              () => remote!.readBytes(offset: offset, length: length), cancel),
          write: null, // Digest-only readback. Never change the remote payload.
          check: () => _check(cancel),
          progress: (done) {
            if (report) onProgress?.call(done, sent, '校验');
          },
        );
        if (observed != (expected?.sha256 ?? sentDigest)) {
          throw const ServerTransferFailure('远端 SHA-256 校验失败，未生成目标文件。');
        }
        final meta = await _io(() => remote!.stat(), cancel);
        if (!meta.isFile || meta.isSymbolicLink || meta.size != sent) {
          throw const ServerTransferFailure('远端暂存文件在校验期间发生变化，未生成目标文件。');
        }
        await _io(() => remote!.close(), cancel);
        remote = null;
        return meta;
      }

      var finalMeta = await verify(report: true);
      if (expected != null) {
        // 最后一次进度回调之后，重新从待发布路径打开复核，不把原句柄
        // 读到的字节当成重命名时的路径内容，也不再触发进度回调。
        onProgress?.call(sent, sent, '发布前复核');
        await authorized();
        await staged();
        await _io(() async {
          final handle = await sftp.open('$staging/payload.part',
              mode: SftpFileOpenMode.read);
          if (finished) {
            await handle.close();
          } else {
            remote = handle;
          }
        }, cancel);
        finalMeta = await verify(report: false);
      }
      await parentCheck();
      if (expected != null) {
        final entry = await staged();
        if (entry.modifyTime != finalMeta.modifyTime ||
            entry.mode?.value != finalMeta.mode?.value ||
            entry.userID != finalMeta.userID ||
            entry.groupID != finalMeta.groupID) {
          throw const ServerTransferFailure('暂存文件属性已变化，未发布。');
        }
        await _localDirectory(local.absolute.parent, cancel);
        if (await FileSystemEntity.type(local.path, followLinks: false) !=
                FileSystemEntityType.file ||
            !expected.matches(await local.stat())) {
          throw const ServerTransferFailure('本机源文件已变化，已停止发布。');
        }
      }
      await _absent(destination, cancel);
      await authorized();
      // 标准 SFTP rename 不允许覆盖；不得使用 posix-rename 扩展。
      renameDispatched = true;
      await sftp.rename('$staging/payload.part', destination).timeout(_wait);
      committed = true;
      if (expected != null) {
        await parentCheck();
        final saved =
            await _io(() => sftp.stat(destination, followLink: false), cancel);
        if (!saved.isFile ||
            saved.isSymbolicLink ||
            saved.size != sent ||
            saved.modifyTime != finalMeta.modifyTime ||
            saved.mode?.value != finalMeta.mode?.value ||
            saved.userID != finalMeta.userID ||
            saved.groupID != finalMeta.groupID) {
          throw const ServerTransferFailure('最终文件属性未确认。');
        }
      }
      result = ServerTransferResult(
          path: destination, size: sent, sha256: sentDigest);
    } catch (error) {
      failure = error;
    } finally {
      finished = true;
      try {
        await remote?.close().timeout(const Duration(seconds: 3));
      } catch (_) {}
      try {
        await source?.close();
      } catch (_) {}
      if (staging != null && ownsDirectory) {
        cleanupPending = !await _cleanupRemote(
            staging,
            parent,
            ownsPayload &&
                (!renameDispatched ||
                    failure is SftpStatusError && !committed));
      } else if (uncertainDirectory) {
        cleanupPending = true;
      }
      _busy = false;
    }
    if (result != null && committed) {
      return ServerTransferResult(
          path: result.path,
          size: result.size,
          sha256: result.sha256,
          notice: cleanupPending ? '文件已上传，但临时目录未确认清理：$staging' : '');
    }
    final message =
        failure is TransportFailure ? failure.message : '上传失败，请检查连接、目录权限和磁盘空间。';
    throw ServerTransferFailure(
        '$message${renameDispatched ? ' 最终目标已提交但未获得确认，请刷新目录核对，勿重复上传。' : ''}${cleanupPending ? ' 临时目录可能残留，请重新连接后核对：$staging；如响应丢失，还需核对最终目标。' : ''}',
        uncertain: renameDispatched,
        cancelled: failure is ServerTransferFailure && failure.cancelled,
        cleanupPending: cleanupPending);
  }

  @override
  Future<ServerTransferResult> download(String path, File destination,
      {required ServerTransferCancel cancel,
      ServerEntrySnapshot? expected,
      ServerTransferProgress? onProgress}) async {
    if (_busy) throw const ServerTransferFailure('当前会话已有文件传输。');
    _busy = true;
    SftpFile? remote;
    RandomAccessFile? output;
    Directory? staging;
    ServerTransferResult? result;
    Object? failure;
    var cleanupPending = false, published = false, finished = false;
    var ownsPart = false;
    void snapshot(SftpFileAttrs attrs) {
      if (!attrs.isFile ||
          attrs.isSymbolicLink ||
          attrs.size == null ||
          attrs.size! < 0) {
        throw const ServerTransferFailure('只能下载大小明确的普通文件，不能下载符号链接或设备。');
      }
      if (expected != null &&
          (expected.path != path ||
              expected.directory ||
              expected.size != attrs.size ||
              expected.mode != attrs.mode?.value ||
              expected.modified != attrs.modifyTime ||
              expected.uid != attrs.userID ||
              expected.gid != attrs.groupID)) {
        throw const ServerTransferFailure('远端文件或权限已变化，请刷新目录后重新选择。');
      }
    }

    try {
      _check(cancel);
      _remote(path);
      final approved = expected?.sha256;
      if (approved != null &&
          (approved.length != 64 ||
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(approved))) {
        throw const ServerTransferFailure('请核对完整的 SHA-256 后再下载。');
      }
      final nameError = serverFileNameError(destination.uri.pathSegments.last);
      if (nameError != null) throw ServerTransferFailure(nameError);
      final parent = path.substring(0, path.lastIndexOf('/'));
      await _directory(parent.isEmpty ? '/' : parent, cancel);
      final before =
          await _io(() => sftp.stat(path, followLink: false), cancel);
      snapshot(before);
      await _localDirectory(destination.absolute.parent, cancel);
      if (await FileSystemEntity.type(destination.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const ServerTransferFailure('本机目标已存在，禁止覆盖。');
      }
      await _io(() async {
        final handle = await sftp.open(path, mode: SftpFileOpenMode.read);
        if (finished) {
          await handle.close();
        } else {
          remote = handle;
        }
      }, cancel);
      final opened = await _io(() => remote!.stat(), cancel);
      snapshot(opened);
      if (!opened.isFile ||
          opened.size != before.size ||
          opened.modifyTime != before.modifyTime) {
        throw const ServerTransferFailure('远端文件已变化，请刷新后重新选择。');
      }
      staging =
          privateWorkspace(destination.absolute.parent, '.releasedeck-sftp-');
      final part = File('${staging.path}${Platform.pathSeparator}payload.part');
      await part.create(exclusive: true);
      ownsPart = true;
      output = await part.open(mode: FileMode.write);
      final received = before.size!;
      onProgress?.call(0, received, '下载');
      final file = output;
      final observed = await receiveSftpStream(
          size: received,
          read: (offset, length) => _io(
              () => remote!.readBytes(offset: offset, length: length), cancel),
          write: (bytes) async {
            _check(cancel);
            await file.writeFrom(bytes);
          },
          check: () => _check(cancel),
          progress: (done) => onProgress?.call(done, received, '下载'));
      if (expected?.sha256 != null && observed != expected!.sha256) {
        throw const ServerTransferFailure(
            '下载内容与已核对的 SHA-256 不一致，未保存。请刷新后核对来源。');
      }
      final after = await _io(() => remote!.stat(), cancel);
      snapshot(after);
      if (after.size != before.size || after.modifyTime != before.modifyTime) {
        throw const ServerTransferFailure('下载期间远端文件发生变化，已丢弃临时文件。');
      }
      await output.flush();
      await output.close();
      output = null;
      await _io(() => remote!.close(), cancel);
      remote = null;
      await _directory(parent.isEmpty ? '/' : parent, cancel);
      final finalEntry =
          await _io(() => sftp.stat(path, followLink: false), cancel);
      snapshot(finalEntry);
      if (finalEntry.size != before.size ||
          finalEntry.modifyTime != before.modifyTime) {
        throw const ServerTransferFailure('远端路径已变化，请刷新目录后重新选择。');
      }
      if (cancel.beforeSave != null && !await cancel.beforeSave!()) {
        throw const ServerTransferFailure('授权或目录已变化，未保存当前文件。');
      }
      _check(cancel);
      onProgress?.call(received, received, '核对暂存文件');
      await _localDirectory(staging, cancel);
      final stamp = await auditSftpDownload(part, received, observed,
          cancelled: cancel.stopped, check: () => _check(cancel));
      // 复核大文件可能耗时。发布前再次检查原会话、列表快照和授权代次。
      if (cancel.beforePublish != null && !await cancel.beforePublish!()) {
        throw const ServerTransferFailure('授权或目录已变化，未保存当前文件。');
      }
      await _localDirectory(staging, cancel);
      await downloadFileStamp(part, received, stamp);
      _check(cancel);
      publishReceivedFile(part, destination);
      published = true;
      // MoveFileW consumes the private name. POSIX leaves a hard link.
      if (Platform.isWindows) ownsPart = false;
      // 一旦交付最终文件，失败、断线或取消均须保留文件，交给用户核实。
      onProgress?.call(received, received, '核对本机文件');
      await _localDirectory(destination.absolute.parent, cancel);
      await auditSftpDownload(destination, received, observed,
          cancelled: cancel.stopped, check: () => _check(cancel));
      await _localDirectory(destination.absolute.parent, cancel);
      _check(cancel);
      result = ServerTransferResult(
          path: destination.path, size: received, sha256: observed);
    } catch (error) {
      failure = error;
    } finally {
      finished = true;
      try {
        await remote?.close().timeout(const Duration(seconds: 3));
      } catch (_) {}
      try {
        await output?.close();
      } catch (_) {}
      if (staging != null) {
        try {
          // Disconnection must stop delivery but cannot prevent local cleanup.
          // Revalidate every parent without relying on the closed SSH session.
          await _localDirectory(staging, null);
          final temp =
              File('${staging.path}${Platform.pathSeparator}payload.part');
          if (ownsPart &&
              await FileSystemEntity.type(temp.path, followLinks: false) ==
                  FileSystemEntityType.file) {
            await temp.delete();
          }
          await staging.delete();
        } catch (_) {
          cleanupPending = true;
        }
      }
      _busy = false;
    }
    if (result != null) {
      return ServerTransferResult(
          path: result.path,
          size: result.size,
          sha256: result.sha256,
          notice: cleanupPending ? '文件已下载，但临时目录清理失败：${staging?.path}' : '');
    }
    final message =
        failure is TransportFailure ? failure.message : '下载失败，请检查连接、权限和本机磁盘空间。';
    throw ServerTransferFailure(
        '${published ? '已写入本机，最终校验未完成，请核实目标文件。' : message}${cleanupPending ? ' 临时文件清理失败：${staging?.path}' : ''}',
        uncertain: published,
        cancelled: failure is ServerTransferFailure && failure.cancelled,
        cleanupPending: cleanupPending);
  }
}
