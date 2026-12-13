part of 'server_connection.dart';

// A transport belongs to exactly one connection. The UI keeps ownership of
// authorization, listing identities and local files. Only ordinary values cross
// the port. No controller, callback, native socket or Go session is shared.
enum _Signal {
  start,
  verify,
  ready,
  text,
  consumed,
  terminalDone,
  write,
  resize,
  stop
}

typedef _Login = (SendPort, String, int, String, String, String?);
const _disconnected = TransportFailure('SSH 连接失败或已断开，请检查主机和网络。');
const _cancelled = TransportFailure('连接已取消。');

final class _SshPeer {
  _SshPeer(this._verify, this._cancel);
  final Future<bool> Function(String) _verify;
  final ServerCancellation? _cancel;
  final _ready = Completer<ServerSession>();
  final _receive = ReceivePort();
  final _pending = <int, Completer<Object?>>{};
  int _number = 0;
  SendPort? _port;
  Isolate? _worker;
  Timer? _shutdownLimit;
  _SshServerSession? _session;
  bool _closed = false;
  bool get isClosed => _closed;

  Future<ServerSession> open(ServerHost host, Auth auth) {
    _cancel?._close = _abort;
    _receive.listen(_handle);
    final address = _receive.sendPort;
    final login = (
      address,
      host.host,
      host.port,
      host.user,
      auth.password,
      auth.privateKey
    );
    unawaited(Isolate.spawn<_Login>(_serveSsh, login,
            paused: true,
            debugName: 'ReleaseDeck SSH',
            onExit: address,
            onError: address)
        .then<void>((isolate) {
      if (_closed) {
        isolate.kill(priority: Isolate.immediate);
        return;
      }
      _worker = isolate;
      isolate.resume(isolate.pauseCapability!);
    }, onError: (_, __) {
      _receive.close();
      close();
    }));
    return _ready.future;
  }

  // Host verification may suspend for UI interaction. Its reply is valid only
  // on this port, for this challenge, and while the owner is still active.
  Future<void> _challenge(int id, String fingerprint) async {
    var accepted = false;
    try {
      accepted = await _verify(fingerprint);
    } on TransportFailure catch (failure) {
      return close(failure);
    } catch (_) {
      // Reject and discard exceptions from the UI or storage provider.
    }
    if (!_closed && _cancel?.cancelled != true) {
      _port!.send((_Signal.verify, id, accepted));
    }
  }

  void _handle(Object? event) {
    // onExit is the only null message. It may also be the first notification
    // when the worker is stopped while parsing an encrypted private key.
    if (event == null) {
      _shutdownLimit?.cancel();
      _worker = null;
      _receive.close();
      return close();
    }
    if (_closed) return;
    switch (event) {
      case SendPort port when _port == null:
        _port = port;
        port.send(_Signal.start);
      case (_Signal.verify, int id, String key) when _port != null:
        unawaited(_challenge(id, key));
      case (_Signal.ready, bool files, bool shell)
          when _port != null && _session == null && (files || shell):
        if (files) {
          final sftp = _RemoteSftp(_call, close);
          _session =
              shell ? _FilesAndTerminal(this, sftp) : _FilesOnly(this, sftp);
        } else {
          _session = _TerminalOnly(this);
        }
        _ready.complete(_session!);
      case (_Signal.text, int stream, String data):
        _session?._append(stream, data);
      case _Signal.terminalDone:
        _session?._endTerminal();
      case (int id, Object? value):
        final waiting = _pending.remove(id);
        if (waiting == null) return close();
        if (value is SftpError) {
          waiting.completeError(value);
        } else {
          waiting.complete(value);
        }
      case TransportFailure failure:
        close(failure);
      default:
        // Unexpected exit, protocol violation or uncaught worker failure.
        // Never copy the diagnostic or its stack into a log or user message.
        close();
    }
  }

  Future<Object?> _call(_FileRequest request) {
    if (_closed || _pending.length >= 64) {
      return Future.error(SftpAbortError('SFTP 通道已关闭或繁忙。'));
    }
    final id = ++_number;
    final result = _pending[id] = Completer<Object?>();
    try {
      _port!.send((id, request));
    } catch (_) {
      close();
    }
    return result.future;
  }

  void _send(Object message) {
    if (_closed) throw _disconnected;
    _port!.send(message);
  }

  void _abort() => close(_cancelled);

  void close([TransportFailure reason = _disconnected]) {
    if (_closed) return;
    _closed = true;
    if (_cancel?._close == _abort) _cancel?._close = null;
    final worker = _worker;
    if (worker != null) {
      if (_port == null) {
        // A queued message cannot interrupt synchronous key derivation.
        worker.kill(priority: Isolate.immediate);
      } else {
        // Give SSH a chance to close the socket. This real-time deadline
        // belongs to the worker, not the (possibly disposed) UI event zone.
        // The root callback captures only this isolate and never calls UI code.
        _port!.send(_Signal.stop);
        _shutdownLimit = Zone.root.createTimer(const Duration(seconds: 2),
            () => worker.kill(priority: Isolate.immediate));
      }
    }
    _session?.close();
    for (final pending in _pending.values) {
      pending.completeError(SftpAbortError('SFTP 通道已断开。'));
    }
    _pending.clear();
    if (!_ready.isCompleted) _ready.completeError(reason);
  }
}

// All SSH protocol work, including key parsing, crypto, framing and the
// library's SFTP reply waiters, lives on this connection's event loop.
void _serveSsh(_Login login) {
  final worker = _SshWorker(login.$1);
  runZonedGuarded(() async {
    try {
      await worker.connect(login);
    } on TransportFailure catch (e) {
      worker.finish(e);
    } on SSHAuthError {
      worker.finish(const TransportFailure('身份验证失败，请核实账号和认证信息。'));
    } catch (_) {
      worker.finish();
    }
  }, (_, __) => worker.finish());
}

final class _SshWorker {
  _SshWorker(this._owner);
  final SendPort _owner;
  final _inbox = ReceivePort();
  final _start = Completer<void>();
  SSHClient? _client;
  SSHSession? _terminal;
  _LocalSftp? _files;
  String? _password;
  int _id = 0;
  bool _verified = false, _closed = false;
  Completer<bool>? _challenge;
  final _receipts = <int, Completer<void>>{};

  Future<bool> _verify(String type, Uint8List bytes) async {
    if (_closed || _challenge != null) return false;
    _verified = false;
    final digest =
        bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(':');
    final prompt = _challenge = Completer<bool>();
    _owner.send((_Signal.verify, ++_id, '$type MD5:$digest'));
    final approved = await prompt.future
        .timeout(const Duration(minutes: 2), onTimeout: () => false);
    _challenge = null;
    return _verified = approved && !_closed;
  }

  String? _requestPassword() => _verified && !_closed ? _password : null;

  Future<void> connect(_Login login) async {
    _inbox.listen(_handle);
    final (_, host, port, user, password, pem) = login;
    List<SSHKeyPair>? keys;
    if (pem != null) {
      try {
        keys = SSHKeyPair.fromPem(
            pem.replaceAll('\r\n', '\n'), password.isEmpty ? null : password);
        if (keys.isEmpty) throw const FormatException();
      } catch (_) {
        throw const TransportFailure('无法读取 SSH 私钥，请检查格式和口令。');
      }
    } else {
      _password = password;
    }
    // Before handing out this port there is no socket to orphan. Wait for
    // the owner after synchronous key parsing, even on a successful parse.
    _owner.send(_inbox.sendPort);
    await _start.future;
    if (_closed) return;
    final socket = await SSHSocket.connect(host, port,
        timeout: const Duration(seconds: 12));
    if (_closed) {
      socket.close();
      return;
    }
    final client = _client = SSHClient(socket,
        username: user,
        identities: keys,
        algorithms: const SSHAlgorithms(kex: [
          SSHKexType.x25519,
          SSHKexType.nistp256,
          SSHKexType.dh14Sha256
        ], hostkey: [
          SSHHostkeyType.ed25519,
          SSHHostkeyType.ecdsa256,
          SSHHostkeyType.ecdsa384,
          SSHHostkeyType.ecdsa521,
          SSHHostkeyType.rsaSha512,
          SSHHostkeyType.rsaSha256
        ], cipher: [
          SSHCipherType.aes256ctr,
          SSHCipherType.aes128ctr
        ], mac: [
          SSHMacType.hmacSha256,
          SSHMacType.hmacSha512
        ]),
        onVerifyHostKey: _verify,
        onPasswordRequest: keys == null ? _requestPassword : null);
    await client.authenticated.timeout(const Duration(minutes: 2));
    _password = null;
    if (!_verified) throw const TransportFailure('主机指纹未通过核对。');
    unawaited(
        client.done.then<void>((_) => finish(), onError: (_, __) => finish()));
    void check() {
      if (_closed || client.isClosed || !_verified) throw _disconnected;
    }

    check();
    final sftp = await _openSftp(client);
    check();
    if (sftp != null) _files = _LocalSftp(sftp);
    final shell = _terminal = await _openTerminal(client);
    check();
    if (shell == null && sftp == null) {
      throw const TransportFailure('已通过 SSH 认证，但终端和 SFTP 均不可用，请检查账号权限及服务配置。');
    }
    _owner.send((_Signal.ready, sftp != null, shell != null));
    if (shell != null) unawaited(_relay(shell));
  }

  void _handle(Object? event) {
    if (_closed) return;
    switch (event) {
      case _Signal.start:
        _start.complete();
      case (_Signal.verify, int id, bool accepted):
        final prompt = _challenge;
        if (prompt != null && !prompt.isCompleted && id == _id) {
          prompt.complete(accepted);
        }
      case (_Signal.consumed, int stream):
        _receipts.remove(stream)?.complete();
      case (_Signal.write, String text):
        _terminal?.write(Uint8List.fromList(utf8.encode(text)));
      case (_Signal.resize, int w, int h, int x, int y):
        _terminal?.resizeTerminal(w, h, x, y);
      case (int id, _FileRequest request):
        unawaited(_dispatch(id, request));
      default:
        // Stop or a malformed message both close this connection.
        finish();
    }
  }

  Future<void> _dispatch(int id, _FileRequest request) async {
    Object? value;
    try {
      value = await _files!.dispatch(request);
    } on SftpStatusError catch (e) {
      // Only a real status response may prove rejection of a submitted write.
      value = SftpStatusError(e.code, '服务器未完成文件请求。');
    } catch (_) {
      value = SftpAbortError('SFTP 请求未能核实。');
    }
    if (!_closed) _owner.send((id, value));
  }

  // One outstanding output message per stream. Keep both UTF-8 decoders
  // alive until EOF: SSHSession.done can precede the last data notification.
  Future<void> _drain(int id, Stream<Uint8List> source) async {
    await for (final part in source
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))) {
      if (_closed || _terminal == null) return;
      final receipt = _receipts[id] = Completer<void>();
      _owner.send((_Signal.text, id, part));
      await receipt.future;
    }
  }

  Future<void> _relay(SSHSession shell) async {
    final output = Future.wait<void>(
        [_drain(0, shell.stdout), _drain(1, shell.stderr)],
        eagerError: true);
    try {
      await Future.wait<void>([output.then<void>((_) {}), shell.done],
          eagerError: true);
    } catch (_) {
      // A failed PTY must not take down a still-usable SFTP channel.
    }
    if (_closed) return;
    _terminal = null;
    _shutdown(shell.close);
    _owner.send(_Signal.terminalDone);
    if (_files == null) finish();
  }

  void finish([TransportFailure reason = _disconnected]) {
    if (_closed) return;
    _closed = true;
    _password = null;
    _inbox.close();
    final prompt = _challenge;
    if (prompt != null && !prompt.isCompleted) prompt.complete(false);
    _shutdown(() => _terminal?.close());
    _shutdown(() => _files?.close());
    _shutdown(() => _client?.close());
    // Also releases pending library operations which never see a reply on a
    // broken socket. This entry point is used only from the spawned isolate.
    Isolate.exit(_owner, reason);
  }
}
