part of 'direct_codec.dart';

typedef _TransformNative = Int32 Function(
    Pointer<Uint8>, Int32, Pointer<Uint8>, Int32);
typedef _Transform = int Function(Pointer<Uint8>, int, Pointer<Uint8>, int);
typedef _FrameRequest = (TransferableTypedData, int);

// 手机和 Apple 桌面复用本机会话 isolate，不把大帧放进 JSON。
// 关闭时只发结束消息；正在执行的 FFI 必须先释放其缓冲，再退出。
final class _NativeWorker implements _CodecWorker {
  ReceivePort? _events;
  SendPort? _port;
  bool _closed = false;
  Completer<TransferableTypedData?>? _pending;

  @override
  Future<Uint8List> request(Uint8List packet, int expected) async {
    if (_closed || _pending != null) throw _failure();
    final done = _pending = Completer<TransferableTypedData?>();
    final request = (
      TransferableTypedData.fromList([Uint8List.sublistView(packet, 4)]),
      expected
    );
    final port = _port;
    if (port == null) {
      final events = _events = ReceivePort();
      events.listen(_receive);
      unawaited(_start(events.sendPort, request));
    } else {
      port.send(request);
    }
    final result = await done.future;
    if (_closed || result == null) throw _failure();
    return result.materialize().asUint8List();
  }

  Future<void> _start(SendPort events, _FrameRequest first) async {
    try {
      await Isolate.spawn(_serveFrames, (events, first),
          onError: events, onExit: events, errorsAreFatal: true);
    } catch (_) {
      _events?.close();
      close();
    }
  }

  void _receive(Object? message) {
    if (message is SendPort && _port == null) {
      _port = message;
      if (_closed) {
        message.send(null);
        _events?.close();
      }
      return;
    }
    final done = _pending;
    if (!_closed && done != null && message is TransferableTypedData) {
      _pending = null;
      done.complete(message);
      return;
    }
    _events?.close();
    close();
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _pending?.complete(null);
    _pending = null;
    // 若启动尚未返回，收到端口时再通知退出。
    if (_port != null) {
      _port!.send(null);
      _events?.close();
    }
  }
}

void _serveFrames((SendPort, _FrameRequest) startup) {
  final (events, first) = startup;
  final inbox = ReceivePort();
  events.send(inbox.sendPort);
  try {
    final transform = CoreHost.open()
        .lookupFunction<_TransformNative, _Transform>('RDTransform');
    void apply(Object? message) {
      if (message == null) {
        inbox.close();
        return;
      }
      try {
        final (transfer, expected) = message as _FrameRequest;
        final input = transfer.materialize().asUint8List();
        try {
          final answer = using((arena) {
            final source = arena<Uint8>(input.length);
            final dest = arena<Uint8>(expected);
            final src = source.asTypedList(input.length);
            final out = dest.asTypedList(expected);
            try {
              src.setAll(0, input);
              final n = transform(source, input.length, dest, expected);
              if (n != expected) throw _failure();
              return TransferableTypedData.fromList([out]);
            } finally {
              clearBytes(src);
              clearBytes(out);
            }
          });
          events.send(answer);
        } finally {
          clearBytes(input);
        }
      } catch (_) {
        inbox.close();
        events.send(null);
      }
    }

    inbox.listen(apply);
    apply(first);
  } catch (_) {
    inbox.close();
    events.send(null);
  }
}
