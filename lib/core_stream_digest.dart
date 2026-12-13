part of 'direct_codec.dart';

/// A single local worker for a strictly ordered series of independent payloads.
/// No digest, trailing bytes or position can flow from one item to the next.
final class CoreDigestSequence {
  CoreDigestSequence() : this._(CoreHost.embedded);
  factory CoreDigestSequence.ffiTest() {
    if (!CoreHost.tester) throw CoreStreamDigest._error();
    return CoreDigestSequence._(true);
  }
  CoreDigestSequence._(bool embedded)
      : _worker = embedded ? _NativeWorker() : _PipeWorker();
  final _CodecWorker _worker;
  CoreStreamDigest? _active;
  bool _closed = false;

  CoreStreamDigest start(int size) {
    if (_closed ||
        size < 0 ||
        size > 1 << 31 ||
        (_active != null && _active!._result == null)) {
      close();
      throw CoreStreamDigest._error();
    }
    _active?.close();
    return _active = CoreStreamDigest._shared(size, _worker);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _active?.close();
    _active = null;
    _worker.close();
  }
}

/// Bounded local SHA-256 for an authorized SFTP read or project payload. The worker
/// receives ordered bytes without a path, credentials, keys or SSH endpoint.
/// Continuation state stays on this device and is never accepted from a peer.
final class CoreStreamDigest {
  static const window = 128 * 1024;
  static const _stateSize = 108;
  static const _header = 17 + _stateSize;
  final int total;
  final _state = Uint8List(_stateSize);
  final _CodecWorker _worker;
  final bool _sharedWorker;
  int _offset = 0;
  bool _busy = false, _closed = false;
  String? _result;

  CoreStreamDigest(int total) : this._(total, CoreHost.embedded);
  factory CoreStreamDigest.ffiTest(int total) {
    if (!CoreHost.tester) throw _error();
    return CoreStreamDigest._(total, true);
  }
  CoreStreamDigest._shared(this.total, this._worker) : _sharedWorker = true;
  CoreStreamDigest._(this.total, bool embedded)
      : _sharedWorker = false,
        _worker = embedded ? _NativeWorker() : _PipeWorker() {
    if (total < 0 || total > 2147483648) throw _error();
  }

  static StateError _error() => StateError('本地核心未能完成流式摘要核验。');
  String get result => _result ?? (throw _error());

  /// Freeze up to eight received chunks in their requested order before any
  /// await. A non-final window always ends on a full compression block.
  Future<void> add(List<Uint8List> blocks) async {
    if (_closed || _busy || _result != null || blocks.length > 8) {
      close();
      throw _error();
    }
    _busy = true;
    Uint8List? packet, response;
    try {
      final remaining = total - _offset;
      final last = remaining <= window;
      final n = last ? remaining : window;
      packet = Uint8List(_header + n);
      final view = ByteData.sublistView(packet)
        ..setUint32(0, packet.length - 4)
        ..setUint32(4, 0x52444331)
        ..setUint8(8, 6)
        ..setUint32(9, _offset)
        ..setUint32(13, total);
      packet.setRange(17, _header, _state);
      var at = _header;
      for (final bytes in blocks) {
        if (bytes.isEmpty || bytes.length > packet.length - at) throw _error();
        packet.setRange(at, at + bytes.length, bytes);
        at += bytes.length;
      }
      if (at != view.lengthInBytes) throw _error();
      final expected = last ? 32 : _stateSize;
      response = await _worker
          .request(packet, expected)
          .timeout(const Duration(seconds: 15));
      if (_closed || response.length != expected) throw _error();
      _offset += n;
      if (last) {
        _result =
            response.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
        _state.fillRange(0, _stateSize, 0);
        if (!_sharedWorker) _worker.close();
      } else {
        final checkpoint = ByteData.sublistView(response);
        if (checkpoint.getUint32(0) != 0x73686103 ||
            checkpoint.getUint32(100) != 0 ||
            checkpoint.getUint32(104) != _offset ||
            Uint8List.sublistView(response, 36, 100).any((byte) => byte != 0)) {
          throw _error();
        }
        _state.setAll(0, response);
      }
    } catch (_) {
      close();
      throw _error();
    } finally {
      if (packet != null) clearBytes(packet);
      if (response != null) clearBytes(response);
      _busy = false;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _result = null;
    _state.fillRange(0, _stateSize, 0);
    if (!_sharedWorker) _worker.close();
  }
}
