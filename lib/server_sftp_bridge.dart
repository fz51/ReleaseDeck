part of 'server_connection.dart';

// Only request fields cross the isolate boundary. The methods run against the
// worker's own client. A file or stream is represented by a session-local ID.
sealed class _FileRequest<T> {
  const _FileRequest();
  Future<T> run(_LocalSftp worker);
}

final class _SftpHandshake extends _FileRequest<SftpHandsake> {
  const _SftpHandshake();
  @override
  Future<SftpHandsake> run(_LocalSftp worker) => worker._client.handshake;
}

final class _SftpAbsolute extends _FileRequest<String> {
  const _SftpAbsolute(this.path);
  final String path;
  @override
  Future<String> run(_LocalSftp worker) => worker._client.absolute(path);
}

final class _SftpStat extends _FileRequest<SftpFileAttrs> {
  const _SftpStat(this.path, this.followLink);
  final String path;
  final bool followLink;
  @override
  Future<SftpFileAttrs> run(_LocalSftp worker) =>
      worker._client.stat(path, followLink: followLink);
}

final class _SftpMkdir extends _FileRequest<void> {
  const _SftpMkdir(this.path, this.attrs);
  final String path;
  final SftpFileAttrs? attrs;
  @override
  Future<void> run(_LocalSftp worker) => worker._client.mkdir(path, attrs);
}

final class _SftpRmdir extends _FileRequest<void> {
  const _SftpRmdir(this.path);
  final String path;
  @override
  Future<void> run(_LocalSftp worker) => worker._client.rmdir(path);
}

final class _SftpRemove extends _FileRequest<void> {
  const _SftpRemove(this.path);
  final String path;
  @override
  Future<void> run(_LocalSftp worker) => worker._client.remove(path);
}

final class _SftpRename extends _FileRequest<void> {
  const _SftpRename(this.source, this.destination);
  final String source, destination;
  @override
  Future<void> run(_LocalSftp worker) =>
      worker._client.rename(source, destination);
}

final class _SftpStartDirectory extends _FileRequest<int> {
  const _SftpStartDirectory(this.path);
  final String path;
  @override
  Future<int> run(_LocalSftp worker) async {
    final id = worker._reserve();
    worker._directories[id] = StreamIterator(worker._client.readdir(path));
    return id;
  }
}

final class _SftpNextDirectory extends _FileRequest<List<SftpName>?> {
  const _SftpNextDirectory(this.id);
  final int id;
  @override
  Future<List<SftpName>?> run(_LocalSftp worker) async {
    final cursor = worker._directories[id];
    if (cursor == null) throw StateError('Directory closed');
    try {
      if (await cursor.moveNext()) return cursor.current;
      worker._cancelDirectory(id);
      return null;
    } catch (_) {
      worker._cancelDirectory(id);
      rethrow;
    }
  }
}

final class _SftpCancelDirectory extends _FileRequest<void> {
  const _SftpCancelDirectory(this.id);
  final int id;
  @override
  Future<void> run(_LocalSftp worker) async => worker._cancelDirectory(id);
}

final class _SftpOpen extends _FileRequest<int> {
  const _SftpOpen(this.path, this.mode);
  final String path;
  final SftpFileOpenMode mode;
  @override
  Future<int> run(_LocalSftp worker) async {
    final id = worker._reserve();
    worker._pending++;
    try {
      final file = await worker._client.open(path, mode: mode);
      if (worker._closed) {
        _shutdown(() => file.close().ignore());
        throw SftpAbortError('SFTP closed');
      }
      worker._files[id] = file;
      return id;
    } finally {
      worker._pending--;
    }
  }
}

final class _SftpClose extends _FileRequest<void> {
  const _SftpClose(this.id);
  final int id;
  @override
  Future<void> run(_LocalSftp worker) async {
    final file = worker._files.remove(id);
    if (file == null) return;
    worker._pending++;
    try {
      await file.close();
    } finally {
      worker._pending--;
    }
  }
}

final class _SftpFstat extends _FileRequest<SftpFileAttrs> {
  const _SftpFstat(this.id);
  final int id;
  @override
  Future<SftpFileAttrs> run(_LocalSftp worker) => worker._file(id).stat();
}

final class _SftpFsetstat extends _FileRequest<void> {
  const _SftpFsetstat(this.id, this.attrs);
  final int id;
  final SftpFileAttrs attrs;
  @override
  Future<void> run(_LocalSftp worker) => worker._file(id).setStat(attrs);
}

// The largest read is the 64 KiB log tail plus one byte for line alignment.
// Uploads use 64 KiB views, sometimes backed by a much larger segment.
const _sftpBlock = 64 * 1024;

void _checkSftpRange(int offset, int length, int limit) {
  if (length < 0 ||
      length > limit ||
      offset < 0 ||
      offset > 0x7fffffffffffffff - length) {
    throw RangeError('Invalid SFTP range');
  }
}

Uint8List _sftpBytes(Uint8List data) =>
    data.offsetInBytes == 0 && data.length == data.buffer.lengthInBytes
        ? data
        : Uint8List.fromList(data);

final class _SftpRead extends _FileRequest<Uint8List> {
  const _SftpRead(this.id, this.offset, this.length);
  final int id, offset, length;
  @override
  Future<Uint8List> run(_LocalSftp worker) async {
    _checkSftpRange(offset, length, _sftpBlock + 1);
    final file = worker._file(id);
    if (length == 0) return Uint8List(0);

    // dartssh2 2.8.2 combines larger reads in reply order. Keep each wire
    // request at 16 KiB, then return only the contiguous prefix on short reads.
    const chunk = 16 * 1024;
    Future<Uint8List> read(int at) async {
      final count = length - at < chunk ? length - at : chunk;
      final data = await file.readBytes(offset: offset + at, length: count);
      if (data.length > count) throw StateError('Oversized SFTP reply');
      return data;
    }

    if (length <= chunk) return _sftpBytes(await read(0));
    final parts = await Future.wait([
      for (var at = 0; at < length; at += chunk) read(at),
    ]);
    final result = BytesBuilder(copy: false);
    for (final part in parts) {
      result.add(part);
      if (part.length < chunk) break;
    }
    return _sftpBytes(result.takeBytes());
  }
}

final class _SftpWrite extends _FileRequest<void> {
  const _SftpWrite(this.id, this.offset, this.data);
  final int id, offset;
  final Uint8List data;
  @override
  Future<void> run(_LocalSftp worker) {
    _checkSftpRange(offset, data.length, _sftpBlock);
    return worker._file(id).writeBytes(data, offset: offset);
  }
}

final class _LocalSftp {
  _LocalSftp(this._client);
  final SftpClient _client;
  final _files = <int, SftpFile>{};
  final _directories = <int, StreamIterator<List<SftpName>>>{};
  int _next = 0, _pending = 0;
  bool _closed = false;

  // Include unfinished opens and closes. Never recycle an ID for a late call.
  int _reserve() {
    if (_files.length + _directories.length + _pending >= 32) {
      throw StateError('SFTP handle limit');
    }
    return ++_next;
  }

  SftpFile _file(int id) => _files[id] ?? (throw StateError('File closed'));

  void _cancelDirectory(int id) {
    final cursor = _directories.remove(id);
    if (cursor != null) _shutdown(() => cursor.cancel().ignore());
  }

  Future<Object?> dispatch(_FileRequest request) async {
    if (_closed) throw SftpAbortError('SFTP closed');
    return request.run(this);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final id in _directories.keys.toList()) {
      _cancelDirectory(id);
    }
    for (final file in _files.values) {
      _shutdown(() => file.close().ignore());
    }
    _files.clear();
    _shutdown(_client.close);
  }
}

final class _RemoteSftp implements SftpClient {
  _RemoteSftp(this._call, this._close);
  final Future<Object?> Function(_FileRequest request) _call;
  final void Function() _close;
  bool _closed = false;

  Future<T> _send<T>(_FileRequest<T> request) async {
    if (_closed) throw SftpAbortError('SFTP closed');
    final result = await _call(request);
    if (_closed) throw SftpAbortError('SFTP closed');
    return result as T;
  }

  @override
  Future<SftpHandsake> get handshake => _send(const _SftpHandshake());
  @override
  Future<String> absolute(String path) => _send(_SftpAbsolute(path));
  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) =>
      _send(_SftpStat(path, followLink));
  @override
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) =>
      _send(_SftpMkdir(path, attrs));
  @override
  Future<void> rmdir(String dirname) => _send(_SftpRmdir(dirname));
  @override
  Future<void> remove(String filename) => _send(_SftpRemove(filename));
  @override
  Future<void> rename(String oldPath, String newPath) =>
      _send(_SftpRename(oldPath, newPath));
  @override
  Future<SftpFile> open(String path,
          {SftpFileOpenMode mode = SftpFileOpenMode.read}) async =>
      _RemoteSftpFile(this, await _send(_SftpOpen(path, mode)));

  @override
  Stream<List<SftpName>> readdir(String path) {
    late final StreamController<List<SftpName>> output;
    int? id;
    var busy = false;
    var cancelled = false;

    // Cancel independently of an outstanding moveNext. An async* generator
    // with a pending await would otherwise defer cancellation until it replied.
    void cancel() {
      cancelled = true;
      final cursor = id;
      id = null;
      if (cursor != null) _send(_SftpCancelDirectory(cursor)).ignore();
    }

    Future<void> pull() async {
      if (busy || cancelled) return;
      busy = true;
      try {
        id ??= await _send(_SftpStartDirectory(path));
        if (cancelled) {
          cancel();
          return;
        }
        while (!cancelled && !output.isPaused) {
          final page = await _send(_SftpNextDirectory(id!));
          if (cancelled) return;
          if (page == null) {
            id = null;
            unawaited(output.close());
            return;
          }
          output.add(page);
        }
      } catch (error, stack) {
        if (!cancelled) {
          cancel();
          output.addError(error, stack);
          unawaited(output.close());
        }
      } finally {
        busy = false;
      }
    }

    // Synchronous delivery observes a pause in the consumer before requesting
    // another chunk. No event is emitted before the first asynchronous reply.
    output = StreamController<List<SftpName>>(
        sync: true, onListen: pull, onResume: pull, onCancel: cancel);
    return output.stream;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unsupported SFTP operation');
}

final class _RemoteSftpFile implements SftpFile {
  _RemoteSftpFile(this._owner, this._id);
  final _RemoteSftp _owner;
  final int _id;
  bool _closed = false;

  @override
  bool get isClosed => _closed || _owner._closed;

  void _check() {
    if (isClosed) throw StateError('File closed');
  }

  @override
  Future<SftpFileAttrs> stat() async {
    _check();
    return _owner._send(_SftpFstat(_id));
  }

  @override
  Future<void> setStat(SftpFileAttrs attrs) async {
    _check();
    await _owner._send(_SftpFsetstat(_id, attrs));
  }

  @override
  Future<Uint8List> readBytes({int? length, int offset = 0}) async {
    _check();
    if (length == null) throw UnsupportedError('Unbounded SFTP read');
    _checkSftpRange(offset, length, _sftpBlock + 1);
    return _owner._send(_SftpRead(_id, offset, length));
  }

  @override
  Future<void> writeBytes(Uint8List data, {int offset = 0}) async {
    _check();
    _checkSftpRange(offset, data.length, _sftpBlock);
    await _owner._send(_SftpWrite(_id, offset, _sftpBytes(data)));
  }

  @override
  Future<void> close() async {
    if (isClosed) return;
    _closed = true;
    await _owner._send(_SftpClose(_id));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unsupported SFTP file operation');
}
