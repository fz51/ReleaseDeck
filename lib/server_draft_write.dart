part of 'server_files.dart';

// Reuse the normal SFTP guards, including checks inside every prefix lookup.
// Once stale, do not resume writing or attempt cleanup by path.
final class _DraftGuard extends ServerTransferCancel {
  _DraftGuard(this.current);
  final bool Function() current;
  bool _stale = false;

  @override
  bool get cancelled {
    if (!_stale) {
      try {
        _stale = !current();
      } catch (_) {
        _stale = true;
      }
    }
    return _stale || super.cancelled;
  }
}

extension ServerDraftWrite on SftpServerFiles {
  Future<ServerTransferResult> writeDraft(
      ServerFile source, String name, Uint8List bytes,
      {required bool Function() isCurrent,
      required Future<void> Function() recheckSource}) async {
    _entryAvailable();
    if (source.directory ||
        source.link ||
        !source.regular ||
        source.path.split('/').last != source.name ||
        source.name.isEmpty ||
        name.startsWith('.') ||
        !name.endsWith('.draft') ||
        name.toLowerCase() == source.name.toLowerCase()) {
      throw const ServerEntryFailure('请选择普通源文件，并使用同目录下不同的 .draft 新名称。');
    }
    if (bytes.isEmpty || bytes.length > serverPreviewLimit) {
      throw const ServerEntryFailure('副本内容不能为空或超过 64 KiB。');
    }
    final data = Uint8List.fromList(bytes);
    _busy = true;
    try {
      _remote(source.path);
      final slash = source.path.lastIndexOf('/');
      final parent = slash == 0 ? '/' : source.path.substring(0, slash);
      final destination = _child(parent, name);
      final staging = _child(parent, '.releasedeck-sftp-${_nonce()}');
      final payload = _child(staging, 'payload.part');
      return await _DraftWriter(this, _DraftGuard(isCurrent), parent,
              destination, staging, payload, data)
          .save(recheckSource);
    } on ServerTransferFailure {
      throw const ServerEntryFailure('副本路径无效，请刷新并检查目录和名称。');
    } finally {
      clearBytes(data);
      _busy = false;
    }
  }
}

final class _DraftWriter {
  _DraftWriter(this.files, this.guard, this.parent, this.destination,
      this.staging, this.payload, this.data);

  final SftpServerFiles files;
  final _DraftGuard guard;
  final String parent, destination, staging, payload;
  final Uint8List data;
  SftpClient get sftp => files.sftp;

  late final ServerEntrySnapshot _parent;
  ServerEntrySnapshot? _private;
  SftpFileAttrs? _written;
  bool _mkdirPending = false, _ownsDirectory = false, _ownsFile = false;
  bool _renamePending = false, _renamed = false;

  static const _unsafe = ServerEntryFailure('暂存权限或内容未通过核对，已停止另存。');
  static const _changed = ServerEntryFailure('源文件、目录或授权已变化，请刷新并重新打开文本。');

  Future<T> _io<T>(Future<T> Function() action) => files._io(action, guard);

  Future<void> _checkParent() async {
    await files._uploadParent(parent, guard, _parent);
  }

  Future<void> _checkStaging() async {
    final dir = await files._uploadParent(staging, guard, _private);
    if (dir.mode != 0x41c0 || dir.uid == null || dir.gid == null) {
      throw _unsafe;
    }
    _private ??= dir;
  }

  Future<void> _recheck(Future<void> Function() recheckSource) async {
    files._check(guard);
    try {
      await recheckSource();
    } catch (_) {
      throw _changed;
    }
    await _checkParent();
    await files._absent(destination, guard);
  }

  Future<void> _mkdir() async {
    files._check(guard);
    _mkdirPending = true;
    try {
      await sftp
          .mkdir(staging, SftpFileAttrs(mode: const SftpFileMode.value(0x1c0)))
          .timeout(SftpServerFiles._wait);
      _ownsDirectory = true;
      _mkdirPending = false;
    } on SftpStatusError {
      _mkdirPending = false;
      rethrow;
    }
    await _checkStaging();
  }

  Future<void> _release(SftpFile file) =>
      file.close().timeout(const Duration(seconds: 3));

  // A late open belongs to this one operation only. Close its handle even
  // if a later cleanup check is already reading the same pathname.
  Future<void> _withFile(String path, Future<void> Function(SftpFile) action,
      {bool create = false}) async {
    var finished = false;
    SftpFile? opened;
    try {
      final file = await _io(() async {
        final handle = await sftp.open(path,
            mode: create
                ? SftpFileOpenMode.read |
                    SftpFileOpenMode.write |
                    SftpFileOpenMode.create |
                    SftpFileOpenMode.exclusive
                : SftpFileOpenMode.read);
        if (finished) {
          await _release(handle);
          throw _changed;
        }
        opened = handle;
        if (create) _ownsFile = true;
        return handle;
      });
      await action(file);
      await _io(file.close);
      opened = null;
    } finally {
      finished = true;
      try {
        final handle = opened;
        if (handle != null) await _release(handle);
      } catch (_) {}
    }
  }

  // Require a regular 0600 file owned by the creator of our 0700 directory.
  // Compare the pathname and handle even when the size stays unchanged.
  void _checkFile(SftpFileAttrs attrs, int size, [SftpFileAttrs? expected]) {
    if (!attrs.isFile ||
        attrs.isSymbolicLink ||
        attrs.mode?.value != 0x8180 ||
        attrs.userID != _private!.uid ||
        attrs.groupID == null ||
        attrs.modifyTime == null ||
        attrs.size != size ||
        expected != null &&
            (attrs.groupID != expected.groupID ||
                attrs.modifyTime != expected.modifyTime)) {
      throw _unsafe;
    }
  }

  Future<void> _checkPath(String path, int size, SftpFileAttrs attrs) async {
    _checkFile(
        await _io(() => sftp.stat(path, followLink: false)), size, attrs);
    if (await _io(() => sftp.absolute(path)) != path) throw _unsafe;
  }

  Future<void> _write() => _withFile(payload, (file) async {
        await _io(() =>
            file.setStat(SftpFileAttrs(mode: const SftpFileMode.value(0x180))));
        final empty = await _io(file.stat);
        _checkFile(empty, 0);
        await _checkStaging();
        await _checkPath(payload, 0, empty);
        for (var start = 0; start < data.length; start += 16384) {
          final end = min(data.length, start + 16384);
          await _io(() => file.writeBytes(
              Uint8List.sublistView(data, start, end),
              offset: start));
        }
        final attrs = await _io(file.stat);
        _checkFile(attrs, data.length);
        _written = attrs;
      }, create: true);

  // Reopen the actual path before publishing and repeat after rename.
  // Cleanup also requires an exact match, including EOF at the end of a
  // partially written prefix. Never remove a mismatching replacement.
  Future<void> _verify(String path, SftpFileAttrs attrs) async {
    final size = attrs.size;
    if (size == null || size < 0 || size > data.length) throw _unsafe;
    _checkFile(attrs, size);
    await _checkPath(path, size, attrs);
    await _withFile(path, (file) async {
      _checkFile(await _io(file.stat), size, attrs);
      var offset = 0;
      while (offset < size) {
        final count = min(16384, size - offset);
        final block =
            await _io(() => file.readBytes(offset: offset, length: count));
        if (block.length != count) throw _unsafe;
        for (var i = 0; i < count; i++) {
          if (block[i] != data[offset + i]) throw _unsafe;
        }
        offset += count;
      }
      final extra = await _io(() => file.readBytes(offset: offset, length: 1));
      if (extra.isNotEmpty) throw _unsafe;
      _checkFile(await _io(file.stat), size, attrs);
    });
    await _checkPath(path, size, attrs);
  }

  Future<void> _publish() async {
    await _checkStaging();
    await _verify(payload, _written!);
    await _checkParent();
    await _checkStaging();
    await _checkPath(payload, data.length, _written!);
    await files._absent(destination, guard);
    files._check(guard);
    // Standard SFTP v3 rename rejects existing targets. Do not use the
    // overwriting posix-rename extension or retry a lost response.
    _renamePending = true;
    try {
      await sftp.rename(payload, destination).timeout(SftpServerFiles._wait);
      _renamed = true;
      _renamePending = false;
      _ownsFile = false;
    } on SftpStatusError {
      _renamePending = false;
      rethrow;
    }
    await _checkParent();
    await _verify(destination, _written!);
    await _checkParent();
  }

  Future<bool> _cleanup() async {
    if (_mkdirPending || _renamePending) return false;
    if (!_ownsDirectory) return true;
    if (_private == null) return false;
    try {
      await _checkParent();
      await _checkStaging();
      if (_ownsFile) {
        final attrs = _written ??
            await _io<SftpFileAttrs>(
                () => sftp.stat(payload, followLink: false));
        await _verify(payload, attrs);
        await _checkStaging();
        await _checkPath(payload, attrs.size!, attrs);
        await _io(() => sftp.remove(payload));
      }
      await files._absent(payload, guard);
      await _checkStaging();
      await _io(() => sftp.rmdir(staging));
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<ServerTransferResult> save(
      Future<void> Function() recheckSource) async {
    final digest = crypto.sha256.convert(data).toString();
    Object? failure;
    try {
      _parent = await files._uploadParent(parent, guard);
      await files._absent(destination, guard);
      await _recheck(recheckSource);
      await _mkdir();
      await _write();
      await _recheck(recheckSource);
      await _publish();
    } catch (error) {
      failure = error;
    }
    final clean = await _cleanup();
    final notice = clean ? '' : '暂存目录清理未确认，请核对 $staging。';
    if (!clean || _renamePending || _renamed && failure != null) {
      files._unconfirmedParent = parent;
    }
    if (failure == null) {
      return ServerTransferResult(
          path: destination, size: data.length, sha256: digest, notice: notice);
    }
    if (_renamePending || _renamed) {
      throw ServerEntryFailure('副本已提交但未能核实最终结果。请刷新 $parent 核对目标，勿重复另存。$notice',
          uncertain: true);
    }
    final message = switch (failure) {
      ServerEntryFailure() => failure.message,
      ServerTransferFailure(cancelled: true) => _changed.message,
      ServerTransferFailure() => failure.message,
      SftpStatusError(code: 3) => '服务器拒绝另存，请核对目录和文件权限。',
      _ => '另存未完成，请核对连接、权限和目标名称。',
    };
    throw ServerEntryFailure('$message$notice', uncertain: !clean);
  }
}
