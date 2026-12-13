import 'dart:async';

import 'package:dartssh2/dartssh2.dart';

import 'server_checksum.dart'
    show ServerChecksumFailure, checkServerChecksum, serverChecksumLimit;
import 'server_connection.dart' show ServerFile;
import 'server_entries.dart';
import 'server_files.dart' show serverFileNameError;
import 'server_target.dart' show serverTargetRootAllowed;

const _regular = 0x8000;
const _special = 0xe00;
const _owner = 0x1c0;
const _ownerRead = 0x100;
const _shared = 0x3f;
const _permissions = _owner | _shared;
final _systemTree =
    RegExp(r'^/(?:usr/local/(?:bin|sbin|etc|lib|lib64)|var/lib)/');

/// [file.mode] 来自 SFTP，含文件类型。[mode] 仅为拟提交的低九位。
/// 无目标值时也要判断是否还有组或其他用户的权限可撤销。
String? serverPermissionError(ServerFile file, {int? mode}) {
  final original = file.mode;
  if (file.link || file.directory || !file.regular) {
    return '只能收紧普通文件的权限，不支持目录、链接或设备。';
  }
  if (original == null ||
      (original & 0xf000) != _regular ||
      file.uid == null ||
      file.gid == null ||
      file.modified == null) {
    return '无法确认文件类型、属主、属组或修改时间，请刷新目录。';
  }
  if ((original & _special) != 0) {
    return '文件含 setuid、setgid 或粘滞位，不支持调整。';
  }
  if ((original & _ownerRead) == 0) return '文件属主必须已有读取权限。';
  if (file.size < 0 || file.size > serverChecksumLimit) {
    return '只支持大小明确且不超过 2 GiB 的文件。';
  }

  // 与只读核对共用属性、敏感文件及路径约束。此处只检查列表快照，不读取内容。
  try {
    checkServerChecksum(file);
  } on ServerChecksumFailure {
    return '文件属性异常、路径无效或文件敏感，请核对当前目录。';
  }
  if (!serverTargetRootAllowed(file.path) ||
      _systemTree.hasMatch(file.path) ||
      file.path
          .substring(1)
          .split('/')
          .any((s) => serverFileNameError(s) != null)) {
    return '系统目录、隐藏项、敏感路径或名称异常的文件不支持调整。';
  }
  if ((original & _shared) == 0) {
    return '组和其他用户已无权限可撤销。';
  }
  if (mode == null) return null;
  final current = original & _permissions;
  if (mode < 0 || mode > _permissions) return '目标权限只能包含普通读、写和执行位。';
  if ((mode & _owner) != (current & _owner)) return '必须保留属主的所有原权限。';
  if ((mode & ~current) != 0) return '不能增加权限或将权限转给其他用户。';
  if (mode == current) return '请至少撤销一项组或其他用户的权限。';
  return null;
}

abstract interface class ServerPermissionSession {
  Future<ServerEntryResult> restrictPermissions(ServerFile file, int mode,
      {required bool Function() isCurrent});
}

const _changed = ServerEntryFailure('文件、属性或路径已变化，请刷新目录后重新核对。');
const _stale = ServerEntryFailure('会话、授权或当前目录已变化，未提交权限调整。');
const _unsupported = ServerEntryFailure('当前服务器不支持所需的 SFTP v3 权限操作。');
const _uncertain =
    ServerEntryFailure('已发出权限调整，但结果未确认。请刷新目录并核对实际权限，勿重复提交。', uncertain: true);

/// 仅使用只读句柄的 FSTAT 与 FSETSTAT，不读取文件内容或回退到路径写入。
/// SFTP v3 无法核对 inode、硬链接数，亦无法原子地比较并修改权限。
class SftpServerPermissions implements ServerPermissionSession {
  SftpServerPermissions(this.sftp);
  final SftpClient sftp;
  static const _wait = Duration(seconds: 15);
  static const _limit = Duration(seconds: 60);
  static const _closeWait = Duration(seconds: 3);

  @override
  Future<ServerEntryResult> restrictPermissions(ServerFile file, int mode,
      {required bool Function() isCurrent}) async {
    final reason = serverPermissionError(file, mode: mode);
    if (reason != null) throw ServerEntryFailure(reason);
    final original = file.mode!;
    final expected = _regular | mode;
    final clock = Stopwatch()..start();
    SftpFile? opened;
    var dispatched = false, finished = false;

    void check() {
      if (finished || !isCurrent()) throw _stale;
      if (clock.elapsed >= _limit) throw TimeoutException('permission');
    }

    Future<T> io<T>(Future<T> Function() operation) async {
      check();
      final remaining = _limit - clock.elapsed;
      final value =
          await operation().timeout(remaining < _wait ? remaining : _wait);
      check();
      return value;
    }

    void verify(SftpFileAttrs attrs, int wanted) {
      if (!attrs.isFile ||
          attrs.isSymbolicLink ||
          attrs.mode?.value != wanted ||
          attrs.size != file.size ||
          attrs.modifyTime != file.modified ||
          attrs.userID != file.uid ||
          attrs.groupID != file.gid) {
        throw _changed;
      }
    }

    Future<void> verifyPath(int wanted) async {
      var prefix = '';
      for (final part in file.path.substring(1).split('/')) {
        prefix += '/$part';
        final attrs = await io(() => sftp.stat(prefix, followLink: false));
        if (prefix == file.path) {
          verify(attrs, wanted);
        } else if (!attrs.isDirectory || attrs.isSymbolicLink) {
          throw _changed;
        }
      }
      if (await io(() => sftp.absolute(file.path)) != file.path) throw _changed;
    }

    Future<void> release(SftpFile handle) async {
      try {
        await handle.close().timeout(_closeWait);
      } catch (_) {
        // 仅限失败或迟到的打开结果，保留原失败状态，不关闭共享通道。
      }
    }

    try {
      if ((await io(() => sftp.handshake)).version != 3) throw _unsupported;
      await verifyPath(original);
      await io(() async {
        final handle = await sftp.open(file.path, mode: SftpFileOpenMode.read);
        if (finished) {
          await release(handle);
        } else {
          opened = handle;
        }
      });
      final handle = opened!;
      verify(await io(handle.stat), original);
      await verifyPath(original);
      verify(await io(handle.stat), original);

      // 不携带文件类型、长度、时间戳、UID 或 GID，且只提交一次。
      final change = SftpFileAttrs(mode: SftpFileMode.value(mode));
      await io(() {
        dispatched = true;
        return handle.setStat(change);
      });
      verify(await io(handle.stat), expected);
      await io(() {
        opened = null;
        return handle.close().timeout(_closeWait);
      });
      await verifyPath(expected);
      check();
      return ServerEntryResult(
          path: file.path,
          directory: false,
          size: file.size,
          modified: file.modified,
          mode: expected);
    } catch (error) {
      // 即使收到服务器错误，也不假定远端未修改。禁止重发或尝试恢复旧权限。
      if (dispatched) throw _uncertain;
      if (identical(error, _changed) ||
          identical(error, _stale) ||
          identical(error, _unsupported)) {
        rethrow;
      }
      if (error is TimeoutException) {
        throw const ServerEntryFailure('权限核对超时，未提交权限调整。');
      }
      if (error is SftpStatusError && error.code == 3) {
        throw const ServerEntryFailure('服务器拒绝访问，未提交权限调整。');
      }
      throw const ServerEntryFailure('无法核对文件，请检查连接、路径和访问权限。未提交权限调整。');
    } finally {
      finished = true;
      if (opened != null) await release(opened!);
    }
  }
}
