import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'clear_bytes.dart';
import 'core_engine.dart';
import 'direct_codec.dart' show CoreDigestSequence, CoreStreamDigest;
import 'server_files.dart' show ServerTransferFailure;

const _part = 16 * 1024;
const _maxCore = 1 << 31;
const _invalid = ServerTransferFailure('远端返回长度异常，传输不完整。');
const _unverified = ServerTransferFailure('无法核对文件内容，请检查本机核心与文件权限。');

/// dartssh2 combines larger reads in reply order. Limit each read to a single
/// SFTP request. Fill short reads inside their own span, never the next span.
/// Only one window is writable at any time. A failed read drains its siblings.
Future<String> receiveSftpStream({
  required int size,
  required Future<Uint8List> Function(int offset, int length) read,
  required Future<void> Function(Uint8List bytes)? write,
  required void Function() check,
  required void Function(int done) progress,
}) async {
  check();
  if (size < 0) throw _invalid;
  final digest = _SftpDigest(size);
  final buffer = Uint8List(min(CoreStreamDigest.window, size));
  var offset = 0;
  var failed = false;

  Future<void> fill(int start, int end) async {
    try {
      var pos = start;
      while (pos < end && !failed) {
        check();
        final bytes = await read(offset + pos, end - pos);
        check();
        if (bytes.isEmpty || bytes.length > end - pos) throw _invalid;
        buffer.setRange(pos, pos + bytes.length, bytes);
        pos += bytes.length;
      }
    } catch (_) {
      failed = true;
      rethrow;
    }
  }

  try {
    if (size == 0) await digest.add(buffer);
    while (offset < size) {
      check();
      final count = min(size - offset, buffer.length);
      await Future.wait<void>([
        for (var at = 0; at < count; at += _part)
          fill(at, min(at + _part, count)),
      ]);
      check();
      final data = Uint8List.sublistView(buffer, 0, count);
      // Wait for both operations, including on error. Reusing the window
      // before writeFrom completes could change the bytes in the file.
      await Future.wait<void>([
        digest.add(data),
        if (write != null) Future<void>.sync(() => write(data)),
      ]);
      check();
      offset += count;
      progress(offset);
    }
    check();
    final extra = await read(size, 1);
    check();
    if (extra.isNotEmpty) throw _invalid;
    return digest.result;
  } finally {
    digest.close();
    clearBytes(buffer);
  }
}

// Switch by declared size only. A failed Go operation must never select another
// verifier. Single unindexed transfers retain their larger-file support.
final class _SftpDigest {
  _SftpDigest(int size)
      : _core = size <= _maxCore ? CoreStreamDigest(size) : null;
  final CoreStreamDigest? _core;
  final _large = _LargeDigest();

  Future<void> add(Uint8List bytes) async {
    final core = _core;
    if (core == null) {
      _large.append(bytes);
      return;
    }
    try {
      await core.add(bytes.isEmpty ? const [] : [bytes]);
    } on StateError {
      throw _unverified;
    }
  }

  String get result => _core?.result ?? _large.result;
  void close() => _core?.close();
}

class _LargeDigest implements Sink<Digest> {
  late final _hash = sha256.startChunkedConversion(this);
  late final Digest _digest;
  void append(Uint8List bytes) => _hash.add(bytes);

  String get result {
    _hash.close();
    return _digest.toString();
  }

  @override
  void add(Digest data) => _digest = data;
  @override
  void close() {}
}

/// Independently read the closed file, including the final public name.
Future<FileStat> auditSftpDownload(File file, int size, String expected,
    {required Future<void> cancelled, required void Function() check}) async {
  check();
  final before = await downloadFileStamp(file, size);
  final String value;
  try {
    if (size <= _maxCore) {
      value = await ReleaseCore.instance.digest(file, size, cancel: cancelled);
    } else {
      final large = _LargeDigest();
      await for (final bytes in file.openRead(0, size)) {
        check();
        large.append(bytes is Uint8List ? bytes : Uint8List.fromList(bytes));
      }
      value = large.result;
    }
  } on FormatException {
    check();
    throw _unverified;
  }
  check();
  if (value != expected) {
    throw const ServerTransferFailure('本机文件摘要与下载内容不符，未通过核验。');
  }
  return downloadFileStamp(file, size, before);
}

Future<FileStat> downloadFileStamp(File file, int size,
    [FileStat? before]) async {
  const changed = ServerTransferFailure('本机文件或目录已变化，请检查保存位置。');
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) throw changed;
  final stamp = await file.stat();
  if (stamp.type != FileSystemEntityType.file ||
      stamp.size != size ||
      before != null &&
          (stamp.mode != before.mode ||
              stamp.modified != before.modified ||
              stamp.changed != before.changed)) {
    throw changed;
  }
  return stamp;
}

// A reviewed segment must match in full before its first byte leaves the
// device. The second hash covers the stream acknowledged by SFTP, regardless
// of whether a manifest was supplied. Both use the same bytes in memory.
Future<String> sendSftpStream({
  required RandomAccessFile source,
  required int size,
  required CoreSegments? segments,
  required Future<void> Function(Uint8List bytes, int offset) write,
  required void Function() check,
  required void Function(int done) progress,
}) async {
  const window = CoreStreamDigest.window;
  const block = 64 * 1024;
  check();
  if (size < 0) throw _invalid;
  final stream = _SftpDigest(size);
  final verifier = segments == null ? null : CoreDigestSequence();
  final capacity = segments == null ? window : CoreSegments.segmentSize;
  final storage = Uint8List(min(size, capacity));
  var sent = 0;
  try {
    if (size == 0) await stream.add(storage);
    while (sent < size) {
      check();
      final count = min(storage.length, size - sent);
      final start = sent;
      var n = 0;
      while (n < count) {
        final got = await source.readInto(storage, n, count);
        check();
        if (got <= 0) throw const ServerTransferFailure('上传期间源文件被截断。');
        n += got;
      }
      if (segments != null && verifier != null) {
        final approved = segments.digestAt(start ~/ CoreSegments.segmentSize);
        final scan = verifier.start(count);
        for (var i = 0; i < count; i += window) {
          check();
          try {
            await scan.add(
                [Uint8List.sublistView(storage, i, min(i + window, count))]);
          } on StateError {
            throw _unverified;
          }
        }
        if (scan.result != approved) {
          throw const ServerTransferFailure('本机内容与清单不符，未传出变化的分段。');
        }
      }
      for (var i = 0; i < count; i += window) {
        final end = min(i + window, count);
        for (var j = i; j < end; j += block) {
          check();
          final bytes = Uint8List.sublistView(storage, j, min(j + block, end));
          await write(bytes, sent);
          check();
          sent += bytes.length;
          progress(sent);
        }
        check();
        await stream.add(Uint8List.sublistView(storage, i, end));
      }
    }
    check();
    return stream.result;
  } finally {
    clearBytes(storage);
    stream.close();
    verifier?.close();
  }
}
