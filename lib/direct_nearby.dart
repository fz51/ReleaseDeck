part of 'direct_transfer.dart';

typedef PairingVerification = Future<bool> Function(String digits);

const _discoveryPort = 44831;
final _group = InternetAddress('239.255.82.68');
const _protocol = 'RD2!';
const _namedProtocol = 'RDN2';
const directNicknameLimit = 20;
final _validNickname = RegExp(
    r'^[A-Za-z0-9\u3400-\u4dbf\u4e00-\u9fff]+(?:[ _-][A-Za-z0-9\u3400-\u4dbf\u4e00-\u9fff]+)*$');

/// 本机保存、网络入口和显示使用相同的严格字符集。空字符串仅表示不发布昵称。
String? directNicknameError(String value) {
  if (value.isEmpty) return null;
  if (value.length > directNicknameLimit) {
    return '昵称最多 $directNicknameLimit 个字符';
  }
  if (value == '匿名' || value.toLowerCase() == 'releasedeck') {
    return '请使用其他昵称，以免与匿名设备混淆';
  }
  if (RegExp(r'^\d{12}$').hasMatch(value.replaceAll(RegExp(r'[ _-]'), ''))) {
    return '昵称不能与 12 位核对码混淆';
  }
  if (!_validNickname.hasMatch(value)) {
    return '请用汉字、英文字母或数字，可用单个空格、短横线或下划线分隔';
  }
  return null;
}

// 名称提示和本次 ID 一致，不能据此信任某个设备。随机盐仅本次可见期间使用，
// 不是密钥。RD2 密钥协商仍绑定完整 ID，仍必须双方人工核对 12 位数字。
String _namedId(List<int> salt, List<int> name) => sha256
    .convert([...ascii.encode('ReleaseDeck RD2 nickname/'), ...salt, ...name])
    .toString()
    .substring(0, 32);

/// 公告仅是一条未认证的临时接收入口，不保存或信任设备身份。
class NearbyPeer {
  final InternetAddress address;
  final int port;
  final String id;
  final String nickname;
  const NearbyPeer(
      {required this.address,
      required this.port,
      required this.id,
      this.nickname = ''});
  String get number => id.substring(0, 8).toUpperCase();
  String get name => '${nickname.isEmpty ? "ReleaseDeck" : nickname} · $number';
  bool get _valid =>
      _private(address) &&
      port >= 1024 &&
      port <= 65535 &&
      directNicknameError(nickname) == null &&
      RegExp(r'^[0-9a-f]{32}$').hasMatch(id);

  // 旧版 38 字节公告始终保留。非匿名时另发带 16 字节公开盐和 UTF-8 昵称的扩展包。
  // 地址只取自 UDP 包来源，不接受公告指定跳转地址或任意显示字符串。
  static NearbyPeer? _parse(Datagram packet) {
    final data = packet.data;
    if (data.length < 38 ||
        data.length > 54 + directNicknameLimit * 3 ||
        !_private(packet.address)) {
      return null;
    }
    final kind = String.fromCharCodes(data, 0, 4);
    final id = String.fromCharCodes(data, 6, 38);
    var nickname = '';
    if (kind == _namedProtocol && data.length > 54) {
      final bytes = data.sublist(54);
      try {
        nickname = utf8.decode(bytes);
      } on FormatException {
        return null;
      }
      // UTF-8 解码器会吞掉开头的 BOM，拒绝非规范字节串。
      if (nickname.isEmpty ||
          directNicknameError(nickname) != null ||
          utf8.encode(nickname).length != bytes.length ||
          _namedId(data.sublist(38, 54), bytes) != id) return null;
    } else if (kind != _protocol || data.length != 38) {
      return null;
    }
    final peer = NearbyPeer(
        address: packet.address,
        port: (data[4] << 8) | data[5],
        id: id,
        nickname: nickname);
    return peer._valid ? peer : null;
  }
}

/// 生产模式只在用户指定的私网 IPv4 接口公告。测试模式严格限于回环单播。
class NearbyTransfer extends DirectTransfer {
  NearbyTransfer({super.pairingTimeout}) : _localPort = null;
  NearbyTransfer.loopback(int port, {super.pairingTimeout}) : _localPort = port;

  final int? _localPort;
  RawDatagramSocket? _announcer;
  Timer? _timer;

  @override
  void _stopAdvertising() {
    _timer?.cancel();
    _timer = null;
    _announcer?.close();
    _announcer = null;
  }

  /// 只收公告，不发查询。取消订阅时立即释放 UDP 监听，最多保持五分钟。
  static Stream<List<NearbyPeer>> discover({int? loopbackPort}) {
    final local = loopbackPort != null;
    final peers = <String, ({NearbyPeer peer, Duration seen})>{};
    final clock = Stopwatch()..start();
    late final StreamController<List<NearbyPeer>> events;
    Timer? refresh;
    RawDatagramSocket? socket;
    Completer<void>? closed;
    bool stopped = false, changed = false;

    void stop() {
      if (stopped) return;
      stopped = true;
      refresh?.cancel();
      socket?.close();
      events.close();
    }

    void fail() {
      if (stopped) return;
      events.addError(const TransferFailure('无法接收附近设备公告，请检查局域网权限或改用手动配对'));
      stop();
    }

    void update() {
      if (stopped) return;
      final now = clock.elapsed;
      if (now >= const Duration(minutes: 5)) {
        stop();
        return;
      }
      final before = peers.length;
      peers.removeWhere((_, v) => now - v.seen > const Duration(seconds: 6));
      if (!events.isPaused && (changed || before != peers.length)) {
        events.add(List.unmodifiable(peers.values.map((v) => v.peer)));
        changed = false;
      } else if (before != peers.length) {
        changed = true;
      }
    }

    Future<void> start() async {
      try {
        final udp = await RawDatagramSocket.bind(
            local ? InternetAddress.loopbackIPv4 : InternetAddress.anyIPv4,
            loopbackPort ?? _discoveryPort,
            reuseAddress: !local);
        if (stopped) {
          udp.close();
          return;
        }
        socket = udp;
        udp.writeEventsEnabled = false;
        if (!local) {
          final networks =
              await NetworkInterface.list(type: InternetAddressType.IPv4);
          if (stopped) return;
          var joined = false;
          for (final network in networks) {
            if (!network.addresses.any((a) => _private(a) && !a.isLoopback)) {
              continue;
            }
            try {
              udp.joinMulticast(_group, network);
              joined = true;
            } on SocketException {
              continue;
            }
          }
          if (!joined) {
            fail();
            return;
          }
        }
        closed = Completer<void>();
        udp.listen(
            (event) {
              if (stopped || event != RawSocketEvent.read) return;
              final packet = udp.receive();
              if (packet == null || packet.address.isLoopback != local) return;
              final peer = NearbyPeer._parse(packet);
              if (peer == null) return;
              final key = '${peer.address.address}:${peer.port}/${peer.id}';
              final previous = peers[key]?.peer;
              if (previous == null) {
                if (peers.length >= 32) return;
                changed = true;
              } else if (previous.nickname.isEmpty &&
                  peer.nickname.isNotEmpty) {
                changed = true;
              }
              // 同一入口的新旧公告可能交错到达，不能让匿名兼容包把昵称抹掉。
              final visible =
                  previous != null && peer.nickname.isEmpty ? previous : peer;
              peers[key] = (peer: visible, seen: clock.elapsed);
            },
            onError: (Object _) => fail(),
            onDone: () {
              closed!.complete();
              stop();
            });
        refresh =
            Timer.periodic(const Duration(milliseconds: 400), (_) => update());
        events.add(const []);
      } catch (_) {
        fail();
      }
    }

    events = StreamController<List<NearbyPeer>>(
        onListen: start,
        onCancel: () async {
          stop();
          await closed?.future;
        });
    return events.stream;
  }

  Future<String> advertise(
    InternetAddress address, {
    required PairingVerification verify,
    required TransferAcceptance accept,
    String nickname = '',
    TransferProgress? onProgress,
  }) =>
      _advertise(address, verify, _Inbox.single(accept, onProgress), nickname);

  Future<String> advertiseBatch(
    InternetAddress address, {
    required PairingVerification verify,
    required BatchAcceptance accept,
    String nickname = '',
    BatchProgress? onProgress,
    BatchSaved? onSaved,
  }) =>
      _advertise(
          address, verify, _Inbox(accept, onProgress, onSaved), nickname);

  Future<String> advertisePlanned(
    InternetAddress address, {
    required PairingVerification verify,
    required PlannedAcceptance accept,
    String nickname = '',
    BatchProgress? onProgress,
    BatchSaved? onSaved,
  }) =>
      _advertise(address, verify, _Inbox.planned(accept, onProgress, onSaved),
          nickname);

  Future<String> _advertise(InternetAddress address, PairingVerification verify,
      _Inbox? inbox, String nickname,
      {DirectTextAcceptance? text}) async {
    final error = directNicknameError(nickname);
    if (error != null) throw TransferFailure(error);
    final local = _localPort != null;
    if (address.isLoopback != local || !_private(address)) {
      throw const TransferFailure('请选择本机私网 IPv4 地址');
    }
    return _listen(address, inbox, (server) async {
      final salt = _random(16);
      final name = utf8.encode(nickname);
      final id = nickname.isEmpty
          ? salt.map((v) => v.toRadixString(16).padLeft(2, '0')).join()
          : _namedId(salt, name);
      final peer = NearbyPeer(
          address: address, port: server.port, id: id, nickname: nickname);
      final endpoint = [peer.port >> 8, peer.port & 255, ...id.codeUnits];
      final packets = [
        [..._protocol.codeUnits, ...endpoint],
        if (nickname.isNotEmpty)
          [..._namedProtocol.codeUnits, ...endpoint, ...salt, ...name],
      ];
      final udp = _announcer = await RawDatagramSocket.bind(address, 0);
      _check();
      if (!local) {
        // Flutter 3.16 的 multicastInterface setter 不可用，直接设置 IP_MULTICAST_IF。
        udp.setRawOption(RawSocketOption(RawSocketOption.levelIPv4,
            RawSocketOption.IPv4MulticastInterface, address.rawAddress));
        udp.multicastHops = 1;
      }
      final dest = local ? InternetAddress.loopbackIPv4 : _group;
      void announce() {
        for (final data in packets) {
          if (udp.send(data, dest, _localPort ?? _discoveryPort) !=
              data.length) {
            throw const TransferFailure('无法发送附近设备公告');
          }
        }
      }

      announce();
      _timer = Timer.periodic(const Duration(seconds: 2), (_) {
        try {
          announce();
        } catch (_) {
          cancel();
        }
      });
      return (
        peer.name,
        (_Channel channel) => _pair(channel, id, false, verify)
      );
    }, text: text);
  }

  Future<void> sendNearby(
    NearbyPeer peer,
    File file, {
    required PairingVerification verify,
    TransferProgress? onProgress,
  }) async {
    if (!peer._valid || peer.address.isLoopback != (_localPort != null)) {
      throw const TransferFailure('附近设备地址无效');
    }
    return _send(peer.address, peer.port, file, onProgress,
        (channel) => _pair(channel, peer.id, true, verify));
  }

  Future<void> sendNearbyBatch(
    NearbyPeer peer,
    List<File> files, {
    required PairingVerification verify,
    BatchProgress? onProgress,
    BatchSaved? onSaved,
  }) async {
    if (!peer._valid || peer.address.isLoopback != (_localPort != null)) {
      throw const BatchTransferFailure('附近设备地址无效', completed: 0);
    }
    return _sendFiles(peer.address, peer.port, files, onProgress, onSaved,
        (channel) => _pair(channel, peer.id, true, verify));
  }

  // 双方必须都先承诺自己的临时公钥及随机数，才揭示其内容。角色、公告 ID 和
  // 协议版本都参与承诺及密钥派生，避免反射、跨会话替换或退回手动配对。
  Future<void> _pair(_Channel channel, String id, bool sender,
      PairingVerification verify) async {
    const invalid = TransferFailure('附近配对验证失败，请重新选择设备');
    final context = utf8.encode('ReleaseDeck nearby v2/$id');
    final private = _random(32);
    final public = TweetNaCl.crypto_scalarmult_base(Uint8List(32), private);
    final reveal = Uint8List.fromList([...public, ..._random(32)]);
    List<int> commit(bool sending, Uint8List bytes) =>
        sha256.convert([...context, sending ? 1 : 2, ...bytes]).bytes;
    Future<Uint8List> read(int n) => channel._read(n).timeout(_idle);
    Future<void> put(List<int> bytes) {
      channel.socket.add(bytes);
      return channel.socket.flush().timeout(_idle);
    }

    final hello = '$_protocol$id';
    if (sender) {
      if (String.fromCharCodes(await read(hello.length)) != hello) {
        throw invalid;
      }
    } else {
      await put(hello.codeUnits);
    }
    await put(commit(sender, reveal));
    final expected = await read(32);
    await put(reveal);
    final other = await read(64);
    final actual = commit(!sender, other);
    var mismatch = 0;
    for (var i = 0; i < 32; i++) {
      mismatch |= expected[i] ^ actual[i];
    }
    if (mismatch != 0 || other[31] >= 128) throw invalid;
    final shared = TweetNaCl.crypto_scalarmult(
        Uint8List(32), private, other.sublist(0, 32));
    private.fillRange(0, 32, 0);
    if (shared.fold<int>(0, (a, b) => a | b) == 0) throw invalid;

    final transcript = sha256.convert([
      ...context,
      ...(sender ? reveal : other),
      ...(sender ? other : reveal)
    ]);
    // HKDF-SHA256 分别派生会话密钥和人工核对码。核对码不发上网络。
    final prk = Hmac(sha256, transcript.bytes).convert(shared);
    shared.fillRange(0, 32, 0);
    Digest expand(String label) =>
        Hmac(sha256, prk.bytes).convert([...ascii.encode(label), 1]);
    channel._sender = sender;
    channel._box = SecretBox(Uint8List.fromList(expand('file channel').bytes));
    await channel.signal(6);
    if ((await channel.receive(1)).single != 6) throw invalid;
    final digits = (BigInt.parse(expand('compare').toString().substring(0, 16),
                radix: 16) %
            BigInt.from(1000000000000))
        .toString()
        .padLeft(12, '0');
    final code = RegExp(r'\d{3}').allMatches(digits).map((m) => m[0]).join(' ');
    _check();
    Future<void> localDecision() async {
      final yes =
          await Future.any([verify(code), _stop.future.then((_) => false)])
              .timeout(_decision);
      _check();
      if (!yes) throw const TransferFailure('未确认核对码，已停止传输');
      await channel.signal(7);
    }

    Future<void> remoteDecision() async {
      if ((await channel.receive(1, timeout: _decision + _idle)).single != 7) {
        throw invalid;
      }
    }

    await Future.wait([localDecision(), remoteDecision()], eagerError: true);
  }
}
