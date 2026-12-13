import 'dart:io';

import 'server_connection.dart';
import 'server_files.dart';

enum ServerDownloadState {
  waiting,
  running,
  saved,
  failed,
  cancelled,
  uncertain
}

/// 不接受相对路径、跨目录条目、链接、设备或本机核心不能复核的大小。
bool batchDownloadable(String directory, ServerFile file) {
  if (!directory.startsWith('/') ||
      directory.length > 4096 ||
      RegExp(r'[\x00-\x1f\x7f-\x9f\\\u202a-\u202e\u2066-\u2069]')
          .hasMatch(directory) ||
      file.directory ||
      file.link ||
      !file.regular ||
      file.size < 0 ||
      file.size > 2147483648 ||
      serverFileNameError(file.name) != null) return false;
  final parts =
      directory == '/' ? <String>[] : directory.substring(1).split('/');
  return parts.length < 64 &&
      !parts.any((s) => s.isEmpty || s == '.' || s == '..') &&
      file.path.length <= 4096 &&
      file.path == '${directory == '/' ? '' : directory}/${file.name}';
}

final class ServerDownloadItem {
  ServerDownloadItem._(this.file);
  final ServerFile file;
  ServerDownloadState _state = ServerDownloadState.waiting;
  ServerDownloadState get state => _state;
  ServerTransferResult? _result;
  ServerTransferResult? get result => _result;
  int _done = 0;
  int get done => _done;
  String _message = '', _path = '';
  String get message => _message;
  String get path => _path;
  bool get retryable => switch (state) {
        ServerDownloadState.waiting ||
        ServerDownloadState.failed ||
        ServerDownloadState.cancelled =>
          true,
        _ => false,
      };
}

/// 一次明确确认只操作当前会话同一份目录快照。重试保持原顺序，
/// 已校验或无法确认是否落盘的文件绝不再次提交。
final class ServerDownloadBatch {
  ServerDownloadBatch(
      {required ServerFileSession session,
      required this.directory,
      required List<ServerFile> files})
      : _session = session,
        items = List.unmodifiable(files.map(ServerDownloadItem._)) {
    final names = <String>{};
    if (files.isEmpty ||
        files.length > 2000 ||
        files.any((file) =>
            !batchDownloadable(directory, file) ||
            !names.add(file.name.toLowerCase()))) {
      throw const ServerTransferFailure('请只选择当前目录下可下载且文件名不重复的普通文件（不区分大小写）。');
    }
  }

  final ServerFileSession _session;
  final String directory;
  final List<ServerDownloadItem> items;
  bool _running = false;
  int _attempt = 0;
  int get saved =>
      items.where((i) => i.state == ServerDownloadState.saved).length;
  int get uncertain =>
      items.where((i) => i.state == ServerDownloadState.uncertain).length;
  List<ServerDownloadItem> get pending =>
      items.where((i) => i.retryable).toList();

  Future<void> run(Directory folder,
      {required ServerTransferCancel cancel,
      required bool Function() isCurrent,
      required void Function() onChanged}) async {
    if (_running) throw const ServerTransferFailure('本批下载尚未结束。');
    if (!folder.isAbsolute ||
        RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]')
            .hasMatch(folder.path) ||
        folder.path
            .split(Platform.pathSeparator)
            .any((s) => s == '..' || s == '.') ||
        (Platform.isWindows &&
            !RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(folder.path))) {
      throw const ServerTransferFailure('请选择本机实际目录，不能使用相对路径或网络地址。');
    }
    _running = true;
    final attempt = ++_attempt;
    try {
      for (final item in pending) {
        if (cancel.cancelled || !isCurrent()) break;
        final file = item.file;
        final target =
            File.fromUri(folder.uri.resolveUri(Uri(pathSegments: [file.name])));
        item._state = ServerDownloadState.running;
        item._path = target.path;
        item._done = 0;
        item._message = '核对文件';
        onChanged();
        var submitted = false;
        try {
          if (cancel.beforeSave != null && !await cancel.beforeSave!()) {
            throw const ServerTransferFailure('授权或目录已变化，请重新核对连接。');
          }
          if (cancel.cancelled || !isCurrent()) {
            throw const ServerTransferFailure('已取消。', cancelled: true);
          }
          final session = _session;
          final approved = session is ServerDownloadHistory
              ? (session as ServerDownloadHistory).observedSha256(file)
              : null;
          submitted = true;
          final result = await _session.download(file.path, target,
              expected: file.downloadSnapshot(approved),
              cancel: cancel, onProgress: (done, total, phase) {
            if (attempt != _attempt ||
                item.state != ServerDownloadState.running ||
                cancel.cancelled) {
              return;
            }
            if (!isCurrent()) {
              cancel.cancel();
              return;
            }
            if (total != file.size || done < item.done || done > total) {
              cancel.cancel();
              return;
            }
            item._message = phase;
            item._done = done;
            onChanged();
          });
          if (result.path != target.path ||
              result.size != file.size ||
              (approved != null && result.sha256 != approved) ||
              !RegExp(r'^[a-f0-9]{64}$').hasMatch(result.sha256)) {
            throw const ServerTransferFailure('保存结果与所选文件不一致，请核实本机目录。',
                uncertain: true);
          }
          item._state = ServerDownloadState.saved;
          item._result = result;
          item._done = result.size;
          item._message = result.notice;
          onChanged();
        } catch (error) {
          final known = error is ServerTransferFailure ? error : null;
          final uncertain = submitted &&
              (known == null || known.uncertain || known.cleanupPending);
          item._state = uncertain
              ? ServerDownloadState.uncertain
              : known?.cancelled == true
                  ? ServerDownloadState.cancelled
                  : ServerDownloadState.failed;
          item._message = known?.message ??
              (uncertain ? '保存结果未确认，请核实目标文件。' : '无法核对当前连接，请重新选择。');
          onChanged();
          break;
        }
      }
    } finally {
      _running = false;
    }
  }
}
