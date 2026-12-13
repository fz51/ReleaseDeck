part of 'direct_transfer.dart';

const directMaxTextBytes = 32 * 1024;
const _textRequest = 11, _textReady = 12, _textAccepted = 13, _textReceipt = 14;
const _textUnsupported = TransferFailure('请确认两端都支持文字直传且已切换到文字模式，再重新配对。');
const _invalidText = TransferFailure('文字含不支持的控制字符、隐藏字符或无效编码。');
const _invalidSize = TransferFailure('文字须为 1 至 32768 个 UTF-8 字节。');
final _unsafeText = RegExp(
    r'[\x00-\x08\x0b-\x1f\x7f-\x9f\p{Cf}\p{Cs}\p{Zl}\p{Zp}]',
    unicode: true);

Uint8List _encodeText(String text) {
  if (text.isEmpty || text.length > directMaxTextBytes) throw _invalidSize;
  if (_unsafeText.hasMatch(text)) throw _invalidText;
  if (text.trim().isEmpty) throw const TransferFailure('请输入非空白文字。');
  final bytes = utf8.encode(text);
  if (bytes.length > directMaxTextBytes) throw _invalidSize;
  // 不允许编码器用替代字符默默改写孤立代理项。
  if (utf8.decode(bytes) != text) throw _invalidText;
  return bytes;
}

/// 保留原始空格、制表符和换行，不自动裁剪或规范化正文。
int validateDirectText(String text) => _encodeText(text).length;

typedef DirectTextAcceptance = Future<bool> Function(DirectTextOffer offer);

/// 同意前只有固定长度的元数据，不存在可被解释为文件名或文字预览的字段。
final class DirectTextOffer {
  final int size;
  final String sha256, peer;
  const DirectTextOffer._(this.size, this.sha256, this.peer);
}

extension DirectTextTransfer on DirectTransfer {
  Future<String> listenText(InternetAddress address,
          {required DirectTextAcceptance accept}) =>
      _listen(address, null, _manual, text: accept);

  Future<String> get receivedText =>
      _receivedText ?? (throw StateError('请先启动文字接收'));

  Future<void> sendText(String code, String text) async {
    final pair = _Pair.parse(code);
    return _sendText(pair.address, pair.port, text,
        (channel) => channel.handshake(pair.key, sender: true));
  }

  Future<void> _sendText(InternetAddress address, int port, String text,
      Future<void> Function(_Channel) authenticate) async {
    _start();
    await _run(() async {
      final body = _encodeText(text);
      try {
        final channel = await _connect(address, port, authenticate);
        // 在既有的 RD1/RD2 双向认证和加密帧之内协商。旧端只看到
        // 一个不能构成文件清单的信号，不会收到元数据或正文。
        await channel.signal(_textRequest);
        try {
          if ((await channel.receive(1)).single != _textReady) {
            throw _textUnsupported;
          }
        } on TransferFailure {
          throw _textUnsupported;
        }
        _check();
        final header = Uint8List(36);
        ByteData.sublistView(header).setUint32(0, body.length);
        header.setRange(4, 36, sha256.convert(body).bytes);
        await channel.send(header);
        final answer = await channel.receive(1, timeout: _decision + _idle);
        if (answer.single != _textAccepted) {
          throw const TransferFailure('接收方未同意接收文字。');
        }
        _check();
        try {
          // 文字正文留在应用内存中，不经过文件加速通道。
          await channel.send(body, text: true);
          if ((await channel.receive(1)).single != _textReceipt) {
            throw const TransferFailure('文字回执无效。');
          }
        } catch (_) {
          throw const TransferFailure('未收到文字接收回执，请先向对方核实，再决定是否重发。');
        }
      } finally {
        body.fillRange(0, body.length, 0);
      }
    });
  }

  Future<String> _readText(
      _Channel channel, DirectTextAcceptance accept) async {
    try {
      if ((await channel.receive(1)).single != _textRequest) {
        throw _textUnsupported;
      }
    } on TransferFailure {
      throw _textUnsupported;
    }
    await channel.signal(_textReady);
    final header = await channel.receive(36);
    if (header.length != 36) throw _textUnsupported;
    final size = ByteData.sublistView(header).getUint32(0);
    if (size < 1 || size > directMaxTextBytes) throw _invalidSize;
    final digest = Digest(header.sublist(4)).toString();
    final offer =
        DirectTextOffer._(size, digest, channel.socket.remoteAddress.address);
    _check();
    final agreed =
        await Future.any([accept(offer), _stop.future.then((_) => false)])
            .timeout(_decision);
    _check();
    if (!agreed) {
      await channel.signal(0);
      throw const TransferFailure('已拒绝接收文字。');
    }
    await channel.signal(_textAccepted);
    final body = await channel.receive(size, text: true);
    try {
      _check();
      if (body.length != size || sha256.convert(body).toString() != digest) {
        throw const TransferFailure('文字长度或 SHA-256 校验未通过。');
      }
      final String text;
      try {
        text = utf8.decode(body);
      } on FormatException {
        throw _invalidText;
      }
      // 严格 UTF-8 解码会消费开头的 BOM，仍需再核对长度。
      if (validateDirectText(text) != size) throw _invalidText;
      _check();
      await channel.signal(_textReceipt);
      _check();
      return text;
    } finally {
      body.fillRange(0, body.length, 0);
    }
  }
}

extension NearbyTextTransfer on NearbyTransfer {
  Future<String> advertiseText(
    InternetAddress address, {
    required PairingVerification verify,
    required DirectTextAcceptance accept,
    String nickname = '',
  }) =>
      _advertise(address, verify, null, nickname, text: accept);

  Future<void> sendNearbyText(
    NearbyPeer peer,
    String text, {
    required PairingVerification verify,
  }) async {
    if (!peer._valid || peer.address.isLoopback != (_localPort != null)) {
      throw const TransferFailure('附近设备地址无效');
    }
    return _sendText(peer.address, peer.port, text,
        (channel) => _pair(channel, peer.id, true, verify));
  }
}
