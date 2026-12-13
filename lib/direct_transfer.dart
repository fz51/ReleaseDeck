import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pinenacl/tweetnacl.dart' show TweetNaCl;
import 'package:pinenacl/x25519.dart'
    show ByteList, ByteListExtension, SecretBox;

import 'clear_bytes.dart';
import 'core_engine.dart';
import 'direct_codec.dart';
import 'file_publish.dart' show publishReceivedFile;
import 'private_workspace.dart';
import 'transport_failure.dart' show TransportFailure;

part 'direct_nearby.dart';
part 'direct_batch.dart';
part 'direct_text.dart';
part 'direct_save_plan.dart';

class TransferFailure implements Exception {
  final String message;
  const TransferFailure(this.message);
  @override
  String toString() => message;
}

class TransferOffer {
  final String name, sha256, peer;
  final int size;
  const TransferOffer(
      {required this.name,
      required this.size,
      required this.sha256,
      required this.peer});
}

const _block = 64 * 1024;
const _idle = Duration(seconds: 30);
const _decision = Duration(minutes: 2);
typedef TransferProgress = void Function(int done, int total);
typedef TransferAcceptance = Future<Directory?> Function(TransferOffer offer);

Uint8List _random(int count) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(count, (_) => random.nextInt(256)));
}

FileSystemEntityType _type(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false);

bool _private(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  final ip = address.rawAddress;
  return address.address == '127.0.0.1' ||
      ip[0] == 10 ||
      (ip[0] == 172 && ip[1] >= 16 && ip[1] <= 31) ||
      (ip[0] == 192 && ip[1] == 168);
}

void validateDirectFile(String name, int size) {
  if (size < 1 || size > directMaxFileBytes) {
    throw const TransferFailure('请选择非空且不超过 2 GiB 的文件');
  }
  if (name.isEmpty ||
      name.trim() != name ||
      name.startsWith('.') ||
      name.endsWith('.') ||
      utf8.encode(name).length > 255 ||
      utf8.decode(utf8.encode(name)) != name ||
      RegExp(r'[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069/\\:*?"<>|]')
          .hasMatch(name) ||
      RegExp(r'^(CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³])$',
              caseSensitive: false)
          .hasMatch(name.split('.').first.trimRight())) {
    throw const TransferFailure('文件名不安全或不兼容目标平台');
  }
}

// 配对码只通过用户选择的可信渠道交换，包含版本、固定 IPv4、端口和一次性 256 位密钥。
class _Pair {
  final InternetAddress address;
  final int port;
  final Uint8List key;
  _Pair(this.address, this.port, this.key);
  String get code => 'RD1-${base64Url.encode([
            ...address.rawAddress,
            port >> 8,
            port & 255,
            ...key
          ]).replaceAll('=', '')}';
  static _Pair parse(String input) {
    const bad = TransferFailure('配对码无效，请重新配对');
    if (input.length > 128) throw bad;
    final text = input.trim();
    if (!RegExp(r'^RD1-[A-Za-z0-9_-]{51}$').hasMatch(text)) throw bad;
    final raw = base64Url.decode('${text.substring(4)}=');
    final pair = _Pair(InternetAddress.fromRawAddress(raw.sublist(0, 4)),
        (raw[4] << 8) | raw[5], raw.sublist(6));
    if (!_private(pair.address) || pair.port < 1024 || pair.code != text) {
      throw bad;
    }
    return pair;
  }
}

/// 每次配对只接受一个连接。内网地址由接收者明确选择，不向所有接口广播或监听。
class DirectTransfer {
  static Future<List<InternetAddress>> addresses() async {
    final interfaces =
        await NetworkInterface.list(type: InternetAddressType.IPv4);
    return [
      for (final interface in interfaces)
        for (final address in interface.addresses)
          if (!address.isLoopback && _private(address)) address
    ];
  }

  final Duration _lifetime;
  DirectTransfer({Duration pairingTimeout = const Duration(minutes: 5)})
      : _lifetime = pairingTimeout > const Duration(minutes: 5)
            ? const Duration(minutes: 5)
            : pairingTimeout;

  /// 仅表示本机已完成预检的件数，不代表建立了连接或收到保存回执。
  void Function(int completed, int total)? onPrepared;

  /// 由本机待发队列按发送顺序提供，手动配对及附近模式共用，绝不加入线上清单。
  List<DirectSourceCheck>? sourceChecks;

  _Channel? _activeChannel;
  ServerSocket? _server;
  Socket? _socket;
  ConnectionTask<Socket>? _connecting;
  Future<List<File>>? _received;
  Future<File>? _singleReceived;
  Future<String>? _receivedText;
  bool _used = false;
  final _stop = Completer<void>();

  Future<List<File>> get receivedBatch =>
      _received ?? (throw StateError('请先启动接收'));
  Future<File> get received => _singleReceived ??=
      (receivedBatch.then((files) => files.single)..ignore());

  void _stopAdvertising() {}

  void cancel() {
    _stopAdvertising();
    if (!_stop.isCompleted) _stop.complete();
    _activeChannel?.close();
    _connecting?.cancel();
    _socket?.destroy();
    _server?.close();
  }

  void _check() {
    if (_stop.isCompleted) throw const TransferFailure('传输已取消');
  }

  void _start() {
    _check();
    if (_used) throw const TransferFailure('此次配对已使用，请重新配对');
    _used = true;
  }

  Future<String> listen(InternetAddress address,
          {required TransferAcceptance accept, TransferProgress? onProgress}) =>
      _listen(address, _Inbox.single(accept, onProgress), _manual);

  Future<String> listenBatch(InternetAddress address,
          {required BatchAcceptance accept,
          BatchProgress? onProgress,
          BatchSaved? onSaved}) =>
      _listen(address, _Inbox(accept, onProgress, onSaved), _manual);

  Future<String> listenPlanned(InternetAddress address,
          {required PlannedAcceptance accept,
          BatchProgress? onProgress,
          BatchSaved? onSaved}) =>
      _listen(address, _Inbox.planned(accept, onProgress, onSaved), _manual);

  Future<(String, Future<void> Function(_Channel))> _manual(
      ServerSocket server) async {
    final pair = _Pair(server.address, server.port, _random(32));
    return (
      pair.code,
      (_Channel channel) => channel.handshake(pair.key, sender: false)
    );
  }

  Future<String> _listen(
      InternetAddress address,
      _Inbox? inbox,
      Future<(String, Future<void> Function(_Channel))> Function(ServerSocket)
          prepare,
      {DirectTextAcceptance? text}) async {
    if ((inbox == null) == (text == null)) throw StateError('请选择一种接收模式');
    _start();
    if (!_private(address)) throw const TransferFailure('请选择本机局域网 IPv4 地址');
    try {
      final server = _server = await ServerSocket.bind(address, 0, backlog: 1);
      _check();
      final (label, authenticate) = await prepare(server);
      _check();
      Future<_Channel> acceptChannel() async {
        final socket = _socket = await server.first.timeout(_lifetime);
        _stopAdvertising();
        await server.close();
        _server = null;
        _check();
        if (!_private(socket.remoteAddress)) {
          throw const TransferFailure('仅接受局域网连接');
        }
        final channel = _activeChannel = _Channel(socket);
        await authenticate(channel);
        _check();
        return channel;
      }

      // 调用方可能要等界面显示配对码后才开始等待结果。两类结果严格分离，
      // 文字会话不会建立文件结果、收件目录或文件回执。
      if (inbox != null) {
        final state = _BatchState(inbox.saved);
        _received = state.track(() => _run(
            () async => _receiveFiles(await acceptChannel(), inbox, state)));
        _received!.ignore();
      } else {
        _receivedText =
            _run(() async => _readText(await acceptChannel(), text!));
        _receivedText!.ignore();
      }
      return label;
    } catch (error) {
      _stopAdvertising();
      await _server?.close();
      _check();
      if (error is TransferFailure) rethrow;
      throw const TransferFailure('无法启动接收，请检查局域网权限和所选地址');
    }
  }

  Future<T> _run<T>(Future<T> Function() action) async {
    try {
      return await action();
    } catch (error) {
      _check();
      if (error is TransferFailure) rethrow;
      if (error is TimeoutException) {
        throw const TransferFailure('配对或传输超时，请重新配对');
      }
      if (error is FileSystemException) {
        throw const TransferFailure('无法读写文件，请确认权限和剩余空间');
      }
      throw const TransferFailure('连接中断或配对失败，请核实接收结果后重新配对');
    } finally {
      if (!_stop.isCompleted) _stop.complete();
      _stopAdvertising();
      _connecting?.cancel();
      _connecting = null;
      _activeChannel?.close();
      _activeChannel = null;
      onPrepared = null;
      sourceChecks = null;
      await _server?.close();
      _server = null;
      _socket?.destroy();
      _socket = null;
    }
  }

  Future<void> send(String code, File file,
      {TransferProgress? onProgress}) async {
    final pair = _Pair.parse(code);
    return _send(pair.address, pair.port, file, onProgress,
        (channel) => channel.handshake(pair.key, sender: true));
  }

  Future<void> sendBatch(String code, List<File> files,
      {BatchProgress? onProgress, BatchSaved? onSaved}) async {
    late final _Pair pair;
    try {
      pair = _Pair.parse(code);
    } on TransferFailure catch (e) {
      throw BatchTransferFailure(e.message, completed: 0);
    }
    return _sendFiles(pair.address, pair.port, files, onProgress, onSaved,
        (channel) => channel.handshake(pair.key, sender: true));
  }

  Future<void> _send(
          InternetAddress address,
          int port,
          File file,
          TransferProgress? onProgress,
          Future<void> Function(_Channel) authenticate) =>
      _sendFiles(address, port, [file],
          (_, n, total) => onProgress?.call(n, total), null, authenticate);

  Future<_Channel> _connect(InternetAddress address, int port,
      Future<void> Function(_Channel) authenticate) async {
    _check();
    final task = _connecting = await Socket.startConnect(address, port);
    _check();
    final socket = _socket = await task.socket.timeout(_idle);
    _connecting = null;
    _check();
    final channel = _activeChannel = _Channel(socket);
    await authenticate(channel);
    _check();
    return channel;
  }

  Future<void> _sendFiles(
      InternetAddress address,
      int port,
      List<File> files,
      BatchProgress? progress,
      BatchSaved? saved,
      Future<void> Function(_Channel) authenticate) {
    final state = _BatchState(saved);
    return state.track(() async {
      _start();
      await _run(() async {
        final sources = await _prepareFiles(files);
        final channel = await _connect(address, port, authenticate);
        await channel.sendOffers(sources);
        for (var i = 0; i < sources.length; i++) {
          _check();
          await _sendItem(sources[i], channel, state,
              (done, total) => progress?.call(i, done, total));
        }
      });
    });
  }

  static Directory _destination(Directory folder) {
    if (folder.path.isEmpty || folder.path.contains('\u0000')) {
      throw const TransferFailure('保存目录无效');
    }
    final absolute = folder.absolute;
    final path = absolute.parent.path == absolute.path
        ? absolute.path
        : absolute.path.replaceFirst(
            Platform.isWindows ? RegExp(r'[/\\]+$') : RegExp(r'/+$'), '');
    if (_type(path) != FileSystemEntityType.directory) {
      throw const TransferFailure('保存目录无效');
    }
    // 只解析一次用户选定的目录，后续操作避免再次经过可变的上级链接。
    return Directory(Directory(path).resolveSymbolicLinksSync());
  }

  Future<File> _save(Directory folder, TransferOffer offer, _Channel channel,
      TransferProgress? progress, void Function() published,
      {required bool batch, required String saveName}) async {
    if (_type(folder.path) != FileSystemEntityType.directory ||
        folder.resolveSymbolicLinksSync() != folder.path) {
      throw const TransferFailure('保存目录已变化');
    }
    final result = File('${folder.path}/$saveName');
    if (_type(result.path) != FileSystemEntityType.notFound) {
      await channel.signal(0);
      throw const TransferFailure('同名文件已存在，请更换目录');
    }
    _check();
    final work = privateWorkspace(folder, '.releasedeck-receive-');
    final part = File('${work.path}/payload');
    bool safeDirectory() =>
        _type(folder.path) == FileSystemEntityType.directory &&
        folder.resolveSymbolicLinksSync() == folder.path &&
        _type(work.path) == FileSystemEntityType.directory;
    const changed = TransferFailure('接收文件落盘校验失败，未保存');
    FileStat checkedStat() {
      _check();
      if (!safeDirectory() || _type(part.path) != FileSystemEntityType.file) {
        throw changed;
      }
      final stat = part.statSync();
      if (stat.size != offer.size) throw changed;
      return stat;
    }

    var created = false;
    var awaitingReceipt = false;
    try {
      _check();
      if (!safeDirectory()) throw changed;
      part.createSync(exclusive: true);
      created = true;
      final output = await part.open(mode: FileMode.write);
      try {
        _check();
        await channel.signal(1);
        final hash =
            await _receiveContent(offer.size, channel, output, progress);
        if (hash != offer.sha256 || (await channel.receive(1)).single != 2) {
          throw const TransferFailure('接收内容未通过 SHA-256 或发送方确认');
        }
        awaitingReceipt = batch;
        await output.flush();
      } finally {
        await output.close();
      }
      // 接收摘要只证明网络字节完整。重读已关闭的临时文件，拒绝被截断、替换或链接的内容。
      final before = checkedStat();
      try {
        final actual = await ReleaseCore.instance
            .digest(part, offer.size, cancel: _stop.future);
        if (actual != offer.sha256) throw changed;
      } on FormatException {
        _check();
        throw const TransferFailure('接收文件未能通过本机复核，未保存。请检查文件和发布核心。');
      }
      final after = checkedStat();
      if (before.modified != after.modified ||
          before.changed != after.changed) {
        throw changed;
      }
      _check();
      // 最后一步也由操作系统拒绝同名目标，无占位文件及后续覆盖窗口。
      try {
        publishReceivedFile(part, result);
      } on TransportFailure catch (e) {
        if (_type(result.path) != FileSystemEntityType.notFound) {
          throw const TransferFailure('同名文件已存在，请更换目录');
        }
        throw TransferFailure(e.message);
      }
      awaitingReceipt = false;
      published();
      // 成功落盘后不可因最终回执丢失而删除文件。
      try {
        await channel.signal(3);
      } catch (_) {}
      return result;
    } catch (_) {
      // 已收到提交，但尚未发布。尽量明确答复本项未保存，断线时仍由对端提示核实。
      if (awaitingReceipt && !_stop.isCompleted) {
        try {
          await channel.signal(_notSaved);
        } catch (_) {}
      }
      rethrow;
    } finally {
      // 只移除本次临时文件，不清空被替换的目录，也不因清理失败否认已完成的保存。
      try {
        if (safeDirectory()) {
          final type =
              created ? _type(part.path) : FileSystemEntityType.notFound;
          if (type == FileSystemEntityType.link) {
            Link(part.path).deleteSync();
          } else if (type == FileSystemEntityType.file) {
            part.deleteSync();
          }
          work.deleteSync();
        }
      } on FileSystemException {
        // 临时目录可能已经被系统清理，或含有并非本次创建的文件。
      }
    }
  }

  Future<String> _receiveContent(int size, _Channel channel,
      RandomAccessFile output, TransferProgress? progress) async {
    final file = size >= 4096 ? DirectFileDigest(size) : null;
    var done = 0;
    String? smallHash;
    while (done < size) {
      _check();
      final n = min(_block, size - done);
      final chunk = await channel.receive(n, file: file);
      try {
        if (chunk.length != n) throw const TransferFailure('文件长度不符或传输中断');
        _check();
        await output.writeFrom(chunk);
        if (file == null) smallHash = sha256.convert(chunk).toString();
      } finally {
        clearBytes(chunk);
      }
      _check();
      done += n;
      progress?.call(done, size);
      _check();
      await channel.signal(5);
    }
    return file?.result ?? smallHash ?? (throw const TransferFailure('文件为空'));
  }
}

// 双方各提供 32 字节新鲜随机数。HMAC 派生本次连接专用密钥，方向和序号
// 决定每帧唯一 nonce，XSalsa20-Poly1305 同时保护配对确认、元数据、正文和回执。
class _Channel {
  final Socket socket;
  final StreamIterator<Uint8List> _stream;
  Uint8List _pending = Uint8List(0);
  late final SecretBox _box;
  DirectCodec? _codec;
  bool _closed = false;
  DirectCodec get _worker {
    if (_closed) throw const TransferFailure('会话已关闭');
    return _codec ??= DirectCodec(_box.asTypedList);
  }

  void close() {
    _closed = true;
    _codec?.close();
    _codec = null;
  }

  // 大段校验与数据帧加解密通过本会话专用通道交给随包 Go 核心。接收地址、
  // 认证材料、帧序号和提交规则由原通道维护。短小的控制帧在本地处理。
  Future<bool> matches(Uint8List segment, String hash) async {
    if (segment.length < 4096) {
      return sha256.convert(segment).toString() == hash;
    }
    return _worker.matches(segment, hash);
  }

  late final bool _sender;
  int _out = 0, _in = 0;
  _Channel(this.socket) : _stream = StreamIterator(socket) {
    socket.done.ignore();
    socket.setOption(SocketOption.tcpNoDelay, true);
  }

  Future<Uint8List> _read(int size) async {
    if (size <= _pending.length) {
      final ready = Uint8List.sublistView(_pending, 0, size);
      _pending = Uint8List.sublistView(_pending, size);
      return ready;
    }
    final data = Uint8List(size);
    var offset = 0;
    while (offset < size) {
      if (_pending.isEmpty) {
        if (!await _stream.moveNext()) {
          throw const TransferFailure('对方已断开，未确认接收结果');
        }
        _pending = _stream.current;
      }
      final n = min(size - offset, _pending.length);
      data.setRange(offset, offset + n, _pending);
      offset += n;
      _pending = Uint8List.sublistView(_pending, n);
    }
    return data;
  }

  Future<void> handshake(Uint8List secret, {required bool sender}) async {
    _sender = sender;
    final ours = _random(32);
    // 接收端先声明协议；发送端不会向未知服务主动发送数据。
    const protocol = 'RD1!';
    if (sender) {
      final greeting = await _read(protocol.length).timeout(_idle);
      if (String.fromCharCodes(greeting) != protocol) {
        throw const TransferFailure('对方不支持这个配对版本');
      }
    } else {
      socket.add(protocol.codeUnits);
    }
    socket.add(ours);
    await socket.flush().timeout(_idle);
    final theirs = await _read(32).timeout(_idle);
    final key = Hmac(sha256, secret).convert([
      ...utf8.encode('ReleaseDeck direct v1'),
      ...(sender ? ours : theirs),
      ...(sender ? theirs : ours),
    ]);
    _box = SecretBox(Uint8List.fromList(key.bytes));
    if (sender) {
      if ((await receive(1)).single != 4) throw const TransferFailure('配对失败');
    } else {
      await signal(4);
    }
  }

  Uint8List _nonce(bool sender, int index) => (ByteData(24)
        ..setUint8(0, sender ? 1 : 2)
        ..setUint64(16, index))
      .buffer
      .asUint8List();

  Future<void> signal(int value) => send([value]);

  Future<void> send(List<int> plain, {bool text = false}) async {
    await _writeFrame(await _seal(plain, text: text));
  }

  // 预封装只消耗本方向的序号，绝不向对端写入。出错时整条连接作废。
  Future<Uint8List> _seal(List<int> plain,
      {DirectFileDigest? file, bool text = false}) async {
    if (_closed) throw const TransferFailure('会话已关闭');
    final nonce = _nonce(_sender, _out++);
    final bytes = plain is Uint8List ? plain : Uint8List.fromList(plain);
    final Uint8List frame;
    if (file == null && (text || bytes.length < 4096)) {
      final encrypted =
          _box.encrypt(bytes, nonce: nonce).cipherText.asTypedList;
      frame = Uint8List(4 + encrypted.length);
      ByteData.sublistView(frame).setUint32(0, encrypted.length);
      frame.setRange(4, frame.length, encrypted);
    } else {
      frame = await _worker.sealFrame(bytes, nonce, file: file);
    }
    return frame;
  }

  Future<void> _writeFrame(Uint8List frame) async {
    if (_closed) throw const TransferFailure('会话已关闭');
    socket.add(frame);
    await socket.flush().timeout(_idle);
  }

  Future<Uint8List> receive(int limit,
      {Duration timeout = _idle,
      DirectFileDigest? file,
      bool text = false}) async {
    final header = await _read(4).timeout(timeout);
    final size = ByteData.sublistView(header).getUint32(0);
    if (size <= SecretBox.macBytes || size > limit + SecretBox.macBytes) {
      throw const TransferFailure('传输数据长度无效');
    }
    final data = await _read(size).timeout(_idle);
    try {
      final nonce = _nonce(!_sender, _in++);
      if (file == null && (text || size - SecretBox.macBytes < 4096)) {
        return _box.decrypt(ByteList(data), nonce: nonce);
      }
      return await _worker.open(data, nonce, file: file);
    } catch (_) {
      throw const TransferFailure('配对码错误或数据校验失败');
    }
  }

  TransferOffer _offer(Object? data) {
    if (data is! Map<String, dynamic> ||
        data.length != 3 ||
        data['name'] is! String ||
        data['size'] is! int ||
        data['sha256'] is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(data['sha256'])) {
      throw const TransferFailure('文件信息无效');
    }
    validateDirectFile(data['name'], data['size']);
    return TransferOffer(
        name: data['name'],
        size: data['size'],
        sha256: data['sha256'],
        peer: socket.remoteAddress.address);
  }
}
