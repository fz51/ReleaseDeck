import 'transport.dart';

/// 目录列表中的只读快照，不是可复用的远端授权或 inode 身份。
class ServerEntrySnapshot {
  const ServerEntrySnapshot(
      {required this.path,
      required this.directory,
      this.size,
      this.modified,
      this.uid,
      this.gid,
      this.sha256,
      this.mode});
  // 可选下载约束。仅来自该列表的核验或本次明确输入。
  final String? sha256;
  final String path;
  final bool directory;
  final int? size, modified, mode, uid, gid;
}

class ServerEntryResult {
  const ServerEntryResult(
      {required this.path,
      required this.directory,
      this.size,
      this.modified,
      this.mode});
  final String path;
  final bool directory;
  final int? size, modified, mode;
}

class ServerEntryFailure extends TransportFailure {
  const ServerEntryFailure(super.message, {this.uncertain = false});
  final bool uncertain;
}

/// 只允许创建当前目录的一个子目录，或在同一父目录内重命名普通条目。
/// 不包含删除、跨目录移动、递归创建或权限修改。
abstract class ServerEntrySession {
  Future<ServerEntryResult> createDirectory(String parent, String name);
  Future<ServerEntryResult> renameEntry(
      ServerEntrySnapshot source, String name);
}
