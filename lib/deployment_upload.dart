import 'dart:io';
import 'dart:typed_data';

import 'direct_codec.dart' show CoreStreamDigest;
import 'transport_failure.dart';

const _batch = 512 * 1024;
const _changed = TransportFailure('上传期间制品内容发生变化，请重新选择');
const _unavailable = TransportFailure('本地发布核心无法核验上传内容，已停止发布。请在设置中检测发布核心。');

/// 只接受直接选取的普通文件。认证、传输和确认期间的每次复核都使用同一快照。
Future<FileStat> deploymentUploadSource(File file) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const TransportFailure('找不到发布文件，请重新选择');
  }
  final stat = await file.stat();
  if (stat.type != FileSystemEntityType.file) {
    throw const TransportFailure('找不到发布文件，请重新选择');
  }
  if (stat.size <= 0 || stat.size > 2 * 1024 * 1024 * 1024) {
    throw const TransportFailure('上传文件为空或超过 2 GiB');
  }
  return stat;
}

Future<void> checkDeploymentSource(File file, FileStat snapshot) async {
  final now = await file.stat();
  if (now.type != FileSystemEntityType.file ||
      now.size != snapshot.size ||
      now.modified != snapshot.modified ||
      now.changed != snapshot.changed ||
      now.mode != snapshot.mode ||
      await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
    throw _changed;
  }
}

/// 只有 SFTP 写确认和本机核心核对均成功，才报告这一批的进度。
/// 每批最多 512 KiB，Go 按顺序处理同一缓冲区的 128 KiB 视图。
/// 不再次打开源文件计算摘要，不把 SSH 信息或本机路径交给子进程。
Future<String> uploadVerifiedBytes({
  required File file,
  required int expectedSize,
  required Future<void> Function(Uint8List chunk, int offset) write,
  void Function(double)? progress,
  void Function()? ensureActive,
  FileStat? selected,
}) async {
  ensureActive?.call();
  final before = selected ?? await deploymentUploadSource(file);
  if (before.size != expectedSize ||
      expectedSize <= 0 ||
      expectedSize > 2147483648) {
    throw const TransportFailure('上传前制品大小已变化，请重新选择');
  }
  if (selected != null) await checkDeploymentSource(file, before);
  ensureActive?.call();
  final source = await file.open();
  final core = CoreStreamDigest(expectedSize);
  try {
    Future<void> hash(Uint8List bytes, int start, int end) async {
      for (int offset = start;
          offset < end;
          offset += CoreStreamDigest.window) {
        ensureActive?.call();
        final next = offset + CoreStreamDigest.window;
        try {
          await core.add(
              [Uint8List.sublistView(bytes, offset, next < end ? next : end)]);
        } catch (_) {
          throw _unavailable;
        }
      }
    }

    var sent = 0;
    while (sent < expectedSize) {
      ensureActive?.call();
      final remaining = expectedSize - sent;
      final count = remaining > _batch ? _batch : remaining;
      final chunk = Uint8List(count);
      // 短读可以重试，提前到达 EOF 或超出既定长度必须停止。
      var filled = 0;
      while (filled < count) {
        final n = await source.readInto(chunk, filled, count);
        ensureActive?.call();
        if (n <= 0 || n > count - filled) throw _changed;
        filled += n;
      }

      // 首次核对成功后才可向临时文件写入。后续核对与该批 SFTP
      // 回执并行，任一失败仍等另一项收尾，不再发送下一批。
      var hashed = 0;
      if (sent == 0) {
        hashed =
            count < CoreStreamDigest.window ? count : CoreStreamDigest.window;
        await hash(chunk, 0, hashed);
      }
      ensureActive?.call();
      await Future.wait<void>([
        Future.sync(() => write(chunk, sent)),
        if (hashed < count) hash(chunk, hashed, count),
      ]);
      ensureActive?.call();
      sent += count;
      progress?.call(sent / expectedSize);
    }
    ensureActive?.call();
    if (await source.readByte() != -1 ||
        await source.length() != expectedSize) {
      throw _changed;
    }
    await checkDeploymentSource(file, before);
    ensureActive?.call();
    try {
      return core.result;
    } catch (_) {
      throw _unavailable;
    }
  } finally {
    core.close();
    await source.close();
  }
}
