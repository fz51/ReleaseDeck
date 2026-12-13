import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'clear_bytes.dart';
import 'core_host.dart';

part 'direct_codec_worker.dart';
part 'core_stream_digest.dart';

StateError _failure() => StateError('直传数据处理失败，请重新配对。');

/// 本机变换不决定是否接收或发布。每条连接只允许一个在途请求。
/// 密钥来自已经双向认证的会话，帧序号仍由原通道唯一分配。
final class DirectCodec {
  static const _maxFrame = 64 * 1024;
  static const _maxSegment = 2 * 1024 * 1024;
  static final _hex = RegExp(r'^[0-9a-f]{64}$');

  DirectCodec(Uint8List key) : this._(key, CoreHost.embedded);
  factory DirectCodec.ffiTest(Uint8List key) {
    if (!CoreHost.tester) throw _failure();
    return DirectCodec._(key, true);
  }
  DirectCodec._(Uint8List key, bool embedded) {
    if (key.length != 32) throw _failure();
    _key = Uint8List.fromList(key);
    _worker = embedded ? _NativeWorker() : _PipeWorker();
  }

  late final Uint8List _key;
  late final _CodecWorker _worker;
  bool _closed = false, _busy = false;

  // 每条会话只允许一个调用在途。只复用请求缓冲，响应由调用方独占。
  // 返回前清空实际用过的范围，短请求不能带出前一个较长请求的尾部。
  Uint8List? _requestBytes;
  Uint8List _requestView(int length) {
    final buffer = _requestBytes;
    if (buffer == null || buffer.length < length) {
      return _requestBytes = Uint8List(length);
    }
    return buffer.length == length
        ? buffer
        : Uint8List.sublistView(buffer, 0, length);
  }

  Future<Uint8List> seal(Uint8List plain, Uint8List nonce,
          {DirectFileDigest? file}) =>
      _call(1, plain, nonce, file);

  /// 只交付长度头与密文，不暴露本机续算状态。桌面响应的四字节
  /// 长度头已经属于本次调用，改写为实际网络密文长度后可直接交给 socket。
  Future<Uint8List> sealFrame(Uint8List plain, Uint8List nonce,
      {DirectFileDigest? file}) async {
    final encrypted = await seal(plain, nonce, file: file);
    if (_closed) throw _failure();
    final Uint8List frame;
    if (_worker is _PipeWorker && encrypted.offsetInBytes == 4) {
      frame = encrypted.buffer.asUint8List(0, encrypted.length + 4);
    } else {
      frame = Uint8List(4 + encrypted.length);
      frame.setRange(4, frame.length, encrypted);
    }
    ByteData.sublistView(frame).setUint32(0, encrypted.length);
    return frame;
  }

  Future<Uint8List> open(Uint8List cipher, Uint8List nonce,
          {DirectFileDigest? file}) =>
      _call(2, cipher, nonce, file);
  Future<bool> matches(Uint8List data, String digest) async {
    final byte = (await _call(3, data, digest)).single;
    if (byte > 1) {
      close();
      throw _failure();
    }
    return byte == 1;
  }

  Future<Uint8List> _call(int op, Uint8List data, Object param,
      [DirectFileDigest? file]) async {
    if (_closed || _busy) throw _failure();
    _busy = true;
    Uint8List? packet, result;
    try {
      final match = op == 3;
      if (data.isEmpty ||
          (match
              ? (data.length > _maxSegment ||
                  param is! String ||
                  !_hex.hasMatch(param))
              : (param is! Uint8List ||
                  param.length != 24 ||
                  (op == 1
                      ? data.length > _maxFrame
                      : data.length <= 16 || data.length > _maxFrame + 16)))) {
        throw _failure();
      }
      // 首次 await 前复制当前视图，包含本地私有管道的长度头。RDC1 不在网络上传输。
      final start = match
          ? 41
          : file == null
              ? 65
              : 181;
      packet = _requestView(start + data.length);
      ByteData.sublistView(packet).setUint32(0, packet.length - 4);
      packet.setRange(4, 9, [82, 68, 67, 49, file == null ? op : op + 3]);
      if (match) {
        final digest = param as String;
        for (var i = 0; i < 32; i++) {
          packet[9 + i] =
              int.parse(digest.substring(i * 2, i * 2 + 2), radix: 16);
        }
      } else {
        packet.setRange(9, 41, _key);
        packet.setRange(41, 65, param as Uint8List);
      }
      packet.setRange(start, packet.length, data);
      final expected = match ? 1 : data.length + (op == 1 ? 16 : -16);
      final plain = op == 1 ? data.length : data.length - 16;
      final extra = file?._prepare(packet, plain) ?? 0;
      result = await _worker
          .request(packet, expected + extra)
          .timeout(const Duration(seconds: 20));
      if (_closed || result.length != expected + extra) throw _failure();
      if (file != null) return file._accept(result, plain, expected);
      // 独立加解密的调用方可以取整个 ByteBuffer，不能带有私有管道头。
      // 带文件摘要的传输仍使用上面的路径，避免对每一帧重复复制。
      if (result.lengthInBytes == result.buffer.lengthInBytes) return result;
      try {
        return Uint8List.fromList(result);
      } finally {
        clearBytes(result);
      }
    } catch (_) {
      // 已从管道移交但因取消或摘要状态无效而未交付的明文仍由本次调用负责。
      if (result != null) clearBytes(result);
      close();
      throw _failure();
    } finally {
      if (packet != null) clearBytes(packet);
      _busy = false;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _requestBytes = null;
    _key.fillRange(0, _key.length, 0);
    _worker.close();
  }
}

abstract interface class _CodecWorker {
  Future<Uint8List> request(Uint8List packet, int expected);
  void close();
}

// 不为每一帧拉起进程。使用继承的匿名管道，严格要求一问一答，不开端口。
// 握手前不交付会话材料。响应长度不符、提前退出、额外输出都令通道失效。
final class _PipeWorker implements _CodecWorker {
  Process? _process;
  bool _closed = false;
  Completer<Uint8List?>? _pending;
  Uint8List _target = Uint8List(0);
  int _received = 0;
  Future<Uint8List?> _expect(int size) {
    if (_closed || _pending != null) throw _failure();
    _received = 0;
    _target = Uint8List(size);
    final done = _pending = Completer<Uint8List?>();
    return done.future;
  }

  void _read(List<int> chunk) {
    final done = _pending;
    if (_closed) return;
    if (done == null || chunk.length > _target.length - _received) {
      close();
      return;
    }
    _target.setRange(_received, _received + chunk.length, chunk);
    _received += chunk.length;
    if (_received == _target.length) {
      _pending = null;
      done.complete(_target);
    }
  }

  Future<Process> _start() async {
    final child = await CoreHost.start(
        direct: true,
        beforeStart: () {
          if (_closed) throw _failure();
        });
    if (_closed) {
      child.stdout.drain<void>().ignore();
      child.stderr.drain<void>().ignore();
      child.stdin.done.ignore();
      child.exitCode.ignore();
      _stop(child);
      throw _failure();
    }
    _process = child;
    final ready = _expect(4);
    child.stdout.listen(_read, onError: (Object _) => close(), onDone: close);
    child.stderr.listen((_) => close(), onError: (Object _) => close());
    child.stdin.done.ignore();
    child.exitCode.then<void>((_) => close(), onError: (Object _) => close());
    final hello = await ready;
    if (_closed ||
        hello == null ||
        ByteData.sublistView(hello).getUint32(0) != 0x52444331) {
      throw _failure();
    }
    return child;
  }

  @override
  Future<Uint8List> request(Uint8List packet, int expected) async {
    final child = _process ?? await _start();
    final ready = _expect(4 + expected);
    child.stdin.add(packet);
    await child.stdin.flush();
    final all = await ready;
    if (_closed ||
        all == null ||
        ByteData.sublistView(all).getUint32(0) != expected) throw _failure();
    // 响应缓冲只分配一次。成功后交给调用者，关闭或下一帧都不能修改它。
    if (!identical(_target, all)) throw _failure();
    _target = Uint8List(0);
    all.fillRange(0, 4, 0);
    return Uint8List.sublistView(all, 4);
  }

  static void _stop(Process p) {
    try {
      p.kill(ProcessSignal.sigkill);
    } on ProcessException {/* 已退出 */}
    try {
      p.stdin.close().ignore();
    } on StateError {/* flush 中的管道由进程退出关闭 */}
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _pending?.complete(null);
    _pending = null;
    clearBytes(_target);
    final child = _process;
    _process = null;
    if (child != null) _stop(child);
  }
}

/// 只在本次文件传输内保留 Go SHA-256 的续算状态，不持久化，不发给对端。
/// 先前文件的最终值不能用作下一件的初始状态。
final class DirectFileDigest {
  DirectFileDigest(this.size) {
    if (size < 1 || size > 1 << 31) throw _failure();
  }
  final int size;
  int _offset = 0;
  final _state = Uint8List(108);
  String? _digest;
  String get result => _digest ?? (throw _failure());

  int _prepare(Uint8List packet, int plain) {
    final left = size - _offset;
    if (left <= 0 || plain != (left > 65536 ? 65536 : left)) throw _failure();
    ByteData.sublistView(packet)
      ..setUint32(65, _offset)
      ..setUint32(69, size);
    packet.setRange(73, 181, _state);
    return plain == left ? 32 : _state.length;
  }

  Uint8List _accept(Uint8List bytes, int plain, int end) {
    if (_offset + plain > size) throw _failure();
    final hash = Uint8List.sublistView(bytes, end);
    if (_offset + plain == size) {
      if (hash.length != 32) throw _failure();
      _digest = hash.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      _state.fillRange(0, _state.length, 0);
    } else {
      if (hash.length != 108 ||
          ByteData.sublistView(hash).getUint64(100) != _offset + plain) {
        throw _failure();
      }
      _state.setAll(0, hash);
    }
    hash.fillRange(0, hash.length, 0);
    _offset += plain;
    return Uint8List.sublistView(bytes, 0, end);
  }
}
