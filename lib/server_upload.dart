import 'dart:io';

import 'core_engine.dart';
import 'server_entries.dart';
import 'server_files.dart';

enum ServerUploadState { waiting, running, saved, failed, cancelled, uncertain }

final class ServerUploadItem {
  ServerUploadItem._(this.source, this.path);
  final ServerUploadSource source;
  final String path;
  String get name => source.name;
  String get sha256 => source.sha256;
  int get size => source.stat.size;
  ServerUploadState _state = ServerUploadState.waiting;
  ServerUploadState get state => _state;
  ServerTransferResult? _result;
  ServerTransferResult? get result => _result;
  String _message = '';
  String get message => _message;
  int _done = 0;
  int get done => _done;
  bool get retryable => switch (state) {
        ServerUploadState.failed ||
        ServerUploadState.cancelled ||
        ServerUploadState.waiting =>
          true,
        _ => false,
      };
}

void _check(ServerTransferCancel cancel) {
  if (cancel.cancelled) {
    throw const ServerTransferFailure('已取消。', cancelled: true);
  }
}

final _invalid = RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]');
Future<FileStat> _stat(File file, ServerTransferCancel cancel) async {
  _check(cancel);
  final path = file.path;
  if (!file.isAbsolute ||
      _invalid.hasMatch(path) ||
      path
          .split(Platform.isWindows ? RegExp(r'[/\\]') : '/')
          .any((p) => p == '.' || p == '..') ||
      Platform.isWindows && !RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path) ||
      serverFileNameError(file.uri.pathSegments.last) != null) {
    throw const ServerTransferFailure('请选择本机绝对路径下文件名安全的普通文件。');
  }
  var parent = file.parent;
  while (true) {
    _check(cancel);
    if (await FileSystemEntity.type(parent.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const ServerTransferFailure('本机路径经过链接或无效目录。');
    }
    if (parent.parent.path == parent.path) break;
    parent = parent.parent;
  }
  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const ServerTransferFailure('只能上传普通文件，不能选择链接或目录。');
  }
  final stat = await file.stat();
  if (stat.type != FileSystemEntityType.file ||
      stat.size < 1 ||
      stat.size > 2147483648) {
    throw const ServerTransferFailure('批量上传仅支持 1 B 至 2 GiB 的普通文件。');
  }
  return stat;
}

/// 只在当前会话中持有一次选择的不可变清单。预检不上传、不创建远端目录。
final class ServerUploadBatch {
  ServerUploadBatch._(
      this._session, this._directory, List<ServerUploadItem> entries)
      : items = List.unmodifiable(entries);
  final ServerUploadSession _session;
  final ServerEntrySnapshot _directory;
  final List<ServerUploadItem> items;
  int get saved =>
      items.where((i) => i.state == ServerUploadState.saved).length;
  int get uncertain =>
      items.where((i) => i.state == ServerUploadState.uncertain).length;
  List<ServerUploadItem> get pending =>
      items.where((i) => i.retryable).toList();
  int _attempt = 0;
  bool _running = false;

  static Future<ServerUploadBatch> prepare(
      {required ServerUploadSession session,
      required String directory,
      required List<File> files,
      required ServerTransferCancel cancel}) async {
    _check(cancel);
    final segments =
        directory == '/' ? <String>[] : directory.split('/').skip(1);
    final prefix = directory == '/' ? '' : directory;
    if (!directory.startsWith('/') ||
        _invalid.hasMatch(directory) ||
        directory.contains('\\') ||
        segments.length > 62 ||
        prefix.length + 64 > 4096 ||
        segments.any((e) => e.isEmpty || e == '.' || e == '..')) {
      throw const ServerTransferFailure('目标目录路径无效或过长，请重新读取目录。');
    }
    if (files.isEmpty || files.length > 64) {
      throw const ServerTransferFailure('每批请选择 1–64 个普通文件。');
    }
    final selected = List<File>.of(files);
    try {
      final names = <String>{};
      final stats = <FileStat>[];
      var total = 0;
      for (final file in selected) {
        final stat = await _stat(file, cancel);
        final name = file.uri.pathSegments.last;
        if (!names.add(name.toLowerCase()) || '$prefix/$name'.length > 4096) {
          throw const ServerTransferFailure('本批含重名文件（不区分大小写）或目标路径过长，请重新选择。');
        }
        total += stat.size;
        if (total > 8589934592) {
          throw const ServerTransferFailure('本批文件总计不能超过 8 GiB。');
        }
        stats.add(stat);
      }
      final sums = await ReleaseCore.instance.digests([
        for (var i = 0; i < selected.length; i++)
          (file: selected[i], size: stats[i].size),
      ], cancel: cancel.stopped);
      final items = <ServerUploadItem>[];
      for (var i = 0; i < selected.length; i++) {
        final source = ServerUploadSource(selected[i], stats[i], sums[i]);
        if (!source.matches(await _stat(source.file, cancel))) {
          throw const ServerTransferFailure('预检期间本机文件已变化，请重新选择。');
        }
        items.add(ServerUploadItem._(source, '$prefix/${source.name}'));
      }
      _check(cancel);
      if (cancel.beforeSave != null && !await cancel.beforeSave!()) {
        throw const ServerTransferFailure('目标或授权已变化，未读取远端。');
      }
      _check(cancel);
      final snapshot = await session.inspectUploadDirectory(
          directory, List.unmodifiable(items.map((i) => i.name)),
          cancel: cancel);
      _check(cancel);
      if (!snapshot.directory || snapshot.path != directory) {
        throw const ServerTransferFailure('目录已变化，请刷新后重新选择。');
      }
      return ServerUploadBatch._(session, snapshot, items);
    } on ServerTransferFailure {
      rethrow;
    } catch (_) {
      _check(cancel);
      throw const ServerTransferFailure('上传预检失败，请检查文件、权限与本机摘要核心。');
    }
  }

  /// 仅在用户确认清单后调用。重试沿用原摘要，绝不悄悄替换新内容。
  Future<void> run(
      {required ServerTransferCancel cancel,
      required bool Function() isCurrent,
      required void Function() onChanged}) async {
    if (_running) throw const ServerTransferFailure('请先等待上次上传结束。');
    _running = true;
    final attempt = ++_attempt;
    try {
      for (final item in pending) {
        if (cancel.cancelled || !isCurrent()) break;
        item._state = ServerUploadState.running;
        item._message = '复核本机文件';
        item._done = 0;
        onChanged();
        var submitted = false;
        Future<bool> authorized() async =>
            !cancel.cancelled &&
            isCurrent() &&
            (cancel.beforeSave == null || await cancel.beforeSave!()) &&
            !cancel.cancelled &&
            isCurrent();
        final token = ServerTransferCancel(beforeSave: authorized);
        cancel.stopped.then((_) => token.cancel());
        try {
          final file = item.source.file;
          const changed = ServerTransferFailure('本机文件与已确认清单不符，请重新选择。');
          if (!item.source.matches(await _stat(file, cancel))) throw changed;
          // 整件摘要仍必须等于预检清单。分段摘要只供当前件发送前核对，
          // 避免在本机文件被改写时先传出新内容、再发现整件摘要不符。
          final segments = await ReleaseCore.instance
              .segments(file, item.size, cancel: cancel.stopped);
          if (segments.sha256 != item.sha256 ||
              !item.source.matches(await _stat(file, cancel))) {
            throw changed;
          }
          final request = ServerUploadSource(
              file, item.source.stat, item.sha256,
              segments: segments);
          if (!await authorized()) {
            _check(cancel);
            throw const ServerTransferFailure('原会话、目录或授权已变化，未开始上传。');
          }
          submitted = true;
          final result = await _session.uploadVerified(request, _directory,
              cancel: token, onProgress: (done, total, phase) {
            if (attempt != _attempt ||
                item.state != ServerUploadState.running ||
                cancel.cancelled) return;
            if (!isCurrent() ||
                total != item.size ||
                done < 0 ||
                done > total) {
              cancel.cancel();
              token.cancel();
              return;
            }
            item._message = phase;
            item._done = done;
            onChanged();
            if (cancel.cancelled) token.cancel();
          });
          if (result.path != item.path ||
              result.size != item.size ||
              result.sha256 != item.sha256) {
            throw const ServerTransferFailure('上传结果与清单不符，请核对目标。',
                uncertain: true);
          }
          item._state = ServerUploadState.saved;
          item._message = result.notice;
          item._done = item.size;
          item._result = result;
          onChanged();
          if (result.notice.isNotEmpty) break;
        } catch (error) {
          final known = error is ServerTransferFailure ? error : null;
          final uncertain = submitted &&
              (known == null || known.uncertain || known.cleanupPending);
          item._state = uncertain
              ? ServerUploadState.uncertain
              : known?.cancelled == true || cancel.cancelled
                  ? ServerUploadState.cancelled
                  : ServerUploadState.failed;
          item._message = known?.message ??
              (uncertain
                  ? '上传结果未确认，请核对远端目录。'
                  : cancel.cancelled
                      ? '已取消。'
                      : '本机复核失败，请重新选择并核对。');
          onChanged();
          break;
        }
      }
    } finally {
      _running = false;
    }
  }
}
