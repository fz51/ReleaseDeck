import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pinenacl/x25519.dart'
    show ByteList, ByteListExtension, SecretBox;
import 'package:releasedeck/direct_transfer.dart';

const _limit = Duration(seconds: 8);
final _local = InternetAddress.loopbackIPv4;
final _failure = throwsA(isA<TransferFailure>());

// An authenticated independent peer can deliberately violate the text protocol;
// the public sender's local validation must not mask receive-side tests.
class _Wire {
  _Wire(this.socket) {
    subscription = socket.listen((data) {
      chunks.add(data);
      buffered += data.length;
      _notify();
    }, onError: (Object _) {
      ended = true;
      _notify();
    }, onDone: () {
      ended = true;
      _notify();
    });
    socket.done.ignore();
  }
  final Socket socket;
  late final StreamSubscription<Uint8List> subscription;
  final chunks = Queue<Uint8List>();
  int offset = 0, buffered = 0;
  bool ended = false, closed = false;
  Completer<void>? wake;
  void _notify() {
    final waiting = wake;
    wake = null;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  Future<Uint8List> read(int count) async {
    final result = Uint8List(count);
    var at = 0;
    while (at < count) {
      while (chunks.isEmpty) {
        if (ended) throw StateError('isolated peer closed');
        await (wake ??= Completer<void>()).future.timeout(_limit);
      }
      final head = chunks.first;
      final take = (count - at) < (head.length - offset)
          ? count - at
          : head.length - offset;
      result.setRange(at, at + take, head, offset);
      at += take;
      offset += take;
      buffered -= take;
      if (offset == head.length) {
        chunks.removeFirst();
        offset = 0;
      }
    }
    return result;
  }

  Future<void> close() async {
    if (closed) return;
    closed = true;
    socket.destroy();
    ended = true;
    _notify();
    await subscription.cancel();
  }
}

class _Peer {
  _Peer(Socket socket, {required this.sender}) : wire = _Wire(socket);
  final bool sender;
  final _Wire wire;
  late final SecretBox box;
  int outgoing = 0, incoming = 0;

  static Future<_Peer> connect(String code) async {
    expect(code, startsWith('RD1-'));
    final raw = base64Url.decode('${code.substring(4)}=');
    expect(raw.length, 38);
    expect(raw.sublist(0, 4), [127, 0, 0, 1]);
    final port = raw[4] << 8 | raw[5];
    final peer = _Peer(await Socket.connect(_local, port), sender: true);
    addTearDown(peer.wire.close);
    await peer.handshake(Uint8List.fromList(raw.sublist(6)));
    return peer;
  }

  Future<void> handshake(Uint8List secret) async {
    final ours = Uint8List.fromList(List.generate(32, (i) => 73 + i));
    if (sender) {
      expect(String.fromCharCodes(await wire.read(4)), 'RD1!');
    } else {
      wire.socket.add(ascii.encode('RD1!'));
    }
    wire.socket.add(ours);
    await wire.socket.flush();
    final theirs = await wire.read(32);
    final key = Hmac(sha256, secret).convert([
      ...utf8.encode('ReleaseDeck direct v1'),
      ...(sender ? ours : theirs),
      ...(sender ? theirs : ours),
    ]);
    box = SecretBox(Uint8List.fromList(key.bytes));
    if (sender) {
      expect(await receive(), [4]);
    } else {
      await send([4]);
    }
  }

  Uint8List nonce(bool direction, int sequence) => (ByteData(24)
        ..setUint8(0, direction ? 1 : 2)
        ..setUint64(16, sequence))
      .buffer
      .asUint8List();

  Future<void> send(List<int> data) async {
    final cipher = box
        .encrypt(Uint8List.fromList(data), nonce: nonce(sender, outgoing++))
        .cipherText
        .asTypedList;
    final frame = Uint8List(4 + cipher.length);
    ByteData.sublistView(frame).setUint32(0, cipher.length);
    frame.setRange(4, frame.length, cipher);
    wire.socket.add(frame);
    await wire.socket.flush();
  }

  Future<Uint8List> receive() async {
    final header = ByteData.sublistView(await wire.read(4));
    final count = header.getUint32(0);
    if (count < 17 || count > 65552) throw StateError('unexpected frame size');
    return box.decrypt(ByteList(await wire.read(count)),
        nonce: nonce(!sender, incoming++));
  }

  Future<List<List<int>>> remaining() async {
    final frames = <List<int>>[];
    try {
      for (var i = 0; i < 5; i++) {
        frames.add(await receive());
      }
      fail('isolated peer did not close');
    } on StateError catch (error) {
      if (error.message != 'isolated peer closed') rethrow;
    }
    return frames;
  }
}

Uint8List _metadata(List<int> body, {int? size, List<int>? digest}) {
  final result = Uint8List(36);
  ByteData.sublistView(result).setUint32(0, size ?? body.length);
  result.setRange(4, 36, digest ?? sha256.convert(body).bytes);
  return result;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory sandbox;
  final fileUses = <String>[],
      directoryUses = <String>[],
      clipboard = <String>[];
  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('rd-text-security-');
    addTearDown(() => sandbox.delete(recursive: true));
    fileUses.clear();
    directoryUses.clear();
    clipboard.clear();
    binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method.startsWith('Clipboard.')) clipboard.add(call.method);
      return null;
    });
    addTearDown(() => binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
  });

  Future<T> memoryOnly<T>(Future<T> Function() body) async {
    final owner = Zone.current;
    final value = await IOOverrides.runZoned(body,
        getSystemTempDirectory: () => sandbox,
        createFile: (path) {
          fileUses.add(path);
          return owner.run(() => File(path));
        },
        createDirectory: (path) {
          directoryUses.add(path);
          return owner.run(() => Directory(path));
        });
    expect(fileUses, isEmpty, reason: 'text protocol must not construct files');
    expect(directoryUses, isEmpty,
        reason: 'text protocol must not create storage workspaces');
    expect(await sandbox.list(recursive: true).toList(), isEmpty);
    expect(clipboard, isEmpty,
        reason:
            'neither receiving nor failing may read or write the clipboard');
    return value;
  }

  DirectTransfer session() {
    final value = DirectTransfer();
    addTearDown(value.cancel);
    return value;
  }

  Future<(_Peer, Future<void>, DirectTransfer)> malicious(
      List<int> metadata, Future<bool> Function(DirectTextOffer) accept) async {
    final receiver = session();
    final code = await receiver.listenText(_local, accept: accept);
    final rejected = expectLater(receiver.receivedText, _failure);
    final peer = await _Peer.connect(code);
    await peer.send([11]);
    expect(await peer.receive(), [12]);
    await peer.send(metadata);
    return (peer, rejected, receiver);
  }

  Future<void> noDeliveryReceipt(_Peer peer) async {
    final replies = await peer.remaining();
    expect(replies.any((frame) => frame.length == 1 && frame.single == 14),
        isFalse);
  }

  for (final text in ['\t明确同意后显示\n第二行🙂\t', 'a' * 32768]) {
    test(
        '合法正文显式同意后仅保留内存，不写文件或剪贴板 (${utf8.encode(text).length} B)',
        () => memoryOnly(() async {
              final receiver = session(), sender = session();
              var offered = 0;
              final code =
                  await receiver.listenText(_local, accept: (offer) async {
                offered++;
                expect(offer.size, utf8.encode(text).length);
                expect(
                    offer.sha256, sha256.convert(utf8.encode(text)).toString());
                expect(offer.peer, '127.0.0.1');
                return true;
              });
              await sender.sendText(code, text).timeout(_limit);
              expect(await receiver.receivedText.timeout(_limit), text);
              expect(offered, 1);
              expect(() => receiver.receivedBatch, throwsStateError);
            }));
  }

  test(
      '发送端未收到同意信号不发正文，拒绝后无回退或额外帧',
      () => memoryOnly(() async {
            final server = await ServerSocket.bind(_local, 0);
            addTearDown(server.close);
            final secret = Uint8List.fromList(List.generate(32, (i) => i + 1));
            final code = 'RD1-${base64Url.encode([
                  127,
                  0,
                  0,
                  1,
                  server.port >> 8,
                  server.port & 255,
                  ...secret
                ]).replaceAll('=', '')}';
            final arrived = server.first;
            final sender = session();
            final sending =
                expectLater(sender.sendText(code, 'private body'), _failure);
            final peer = _Peer(await arrived, sender: false);
            addTearDown(peer.wire.close);
            await server.close();
            await peer.handshake(secret);
            expect(await peer.receive(), [11]);
            await peer.send([12]);
            final header = await peer.receive();
            expect(header.length, 36);
            expect(ByteData.sublistView(header).getUint32(0), 12);
            await Future<void>.delayed(const Duration(milliseconds: 80));
            expect(peer.wire.buffered, 0,
                reason: 'body must not precede the explicit accept signal');
            await peer.send([0]);
            await sending.timeout(_limit);
            expect(await peer.remaining(), isEmpty);
          }));

  test(
      '取消待确认后拒绝提前到达正文及迟到同意，绝不发同意或成功回执',
      () => memoryOnly(() async {
            final offered = Completer<void>(), choice = Completer<bool>();
            final bytes = utf8.encode('must stay undisclosed');
            final (peer, rejected, receiver) =
                await malicious(_metadata(bytes), (_) {
              offered.complete();
              return choice.future;
            });
            await offered.future.timeout(_limit);
            await peer
                .send(bytes); // A hostile peer ignores the consent barrier.
            receiver.cancel();
            choice.complete(true);
            await rejected.timeout(_limit);
            final replies = await peer.remaining();
            expect(
                replies
                    .any((f) => f.length == 1 && [13, 14].contains(f.single)),
                isFalse);
            await expectLater(receiver.receivedText, _failure);
          }));

  for (final size in [0, directMaxTextBytes + 1, 0xffffffff]) {
    test(
        '远端声明非法长度 $size 在询问同意前拒绝',
        () => memoryOnly(() async {
              var asked = false;
              final (peer, rejected, _) =
                  await malicious(_metadata([65], size: size), (_) async {
                asked = true;
                return true;
              });
              await rejected.timeout(_limit);
              expect(asked, isFalse);
              await noDeliveryReceipt(peer);
            }));
  }
  for (final length in [35, 37]) {
    test(
        '固定元数据长度 $length 不匹配时拒绝，不解释成其他协议',
        () => memoryOnly(() async {
              var asked = false;
              final (peer, rejected, _) =
                  await malicious(List.filled(length, 1), (_) async {
                asked = true;
                return true;
              });
              await rejected.timeout(_limit);
              expect(asked, isFalse);
              await noDeliveryReceipt(peer);
            }));
  }

  final invalidBodies = <String, List<int>>{
    'NUL': utf8.encode('a\x00b'),
    'ESC': utf8.encode('a\x1b[31m'),
    'CR': utf8.encode('a\r\nb'),
    'C1': utf8.encode('a\u0085b'),
    'Bidi': utf8.encode('a\u202eb'),
    '零宽': utf8.encode('a\u200bb'),
    'BOM': [0xef, 0xbb, 0xbf, ...utf8.encode('body')],
    '段落分隔': utf8.encode('a\u2029b'),
    '空白': utf8.encode(' \t\n'),
    '错误UTF8': [0x61, 0xc3, 0x28],
    '代理UTF8': [0xed, 0xa0, 0x80],
  };
  for (final entry in invalidBodies.entries) {
    test(
        '认证且摘要正确的 ${entry.key} 正文也拒绝，不发成功回执',
        () => memoryOnly(() async {
              var asked = 0;
              final (peer, rejected, _) =
                  await malicious(_metadata(entry.value), (_) async {
                asked++;
                return true;
              });
              expect(await peer.receive(), [13]);
              await peer.send(entry.value);
              await rejected.timeout(_limit);
              expect(asked, 1);
              await noDeliveryReceipt(peer);
            }));
  }

  test(
      '摘要不符和传输途中断线均没有交付成功',
      () => memoryOnly(() async {
            final body = utf8.encode('not the promised digest');
            final (peer, rejected, _) = await malicious(
                _metadata(body, digest: sha256.convert([1]).bytes),
                (_) async => true);
            expect(await peer.receive(), [13]);
            await peer.send(body);
            await rejected.timeout(_limit);
            await noDeliveryReceipt(peer);
            final (broken, failed, _) = await malicious(
                _metadata(List.filled(100, 65)), (_) async => true);
            expect(await broken.receive(), [13]);
            broken.wire.socket
                .add((ByteData(4)..setUint32(0, 116)).buffer.asUint8List());
            broken.wire.socket.add([1, 2, 3]);
            await broken.wire.socket.flush();
            await broken.wire.close();
            await failed.timeout(_limit);
          }));

  test(
      '超长UTF8及特殊控制在发送前拒绝，连接计数为零',
      () => memoryOnly(() async {
            final server = await ServerSocket.bind(_local, 0);
            addTearDown(server.close);
            var connects = 0;
            final listener = server.listen((socket) {
              connects++;
              socket.destroy();
            });
            addTearDown(listener.cancel);
            final key = List<int>.filled(32, 7);
            final code = 'RD1-${base64Url.encode([
                  127,
                  0,
                  0,
                  1,
                  server.port >> 8,
                  server.port & 255,
                  ...key
                ]).replaceAll('=', '')}';
            for (final text in [
              '',
              ' \t\n',
              'a' * 32769,
              '中' * 10923,
              '\x00',
              '\r',
              '\u007f',
              '\u200f',
              '\ufeff',
              '\u2028',
              String.fromCharCode(0xd800),
              String.fromCharCode(0xdc00),
            ]) {
              expect(() => validateDirectText(text), _failure);
              await expectLater(session().sendText(code, text), _failure);
            }
            await Future<void>.delayed(const Duration(milliseconds: 30));
            expect(connects, 0);
          }));

  test(
      '文字发给文件接收模式不触发保存确认或降级',
      () => memoryOnly(() async {
            final receiver = session(), sender = session();
            var savedAsked = false;
            final code = await receiver.listen(_local, accept: (_) async {
              savedAsked = true;
              return sandbox;
            });
            final noFile = expectLater(receiver.received, _failure);
            await expectLater(
                sender.sendText(code, 'never a filename'), _failure);
            await noFile.timeout(_limit);
            expect(savedAsked, isFalse);
          }));

  test(
      '旧文件帧发给文字模式不询问同意、不出回执',
      () => memoryOnly(() async {
            final receiver = session();
            var asked = false;
            final code = await receiver.listenText(_local, accept: (_) async {
              asked = true;
              return true;
            });
            final failure = expectLater(receiver.receivedText, _failure);
            final peer = await _Peer.connect(code);
            await peer.send(utf8.encode(
                jsonEncode({'name': 'x.txt', 'size': 1, 'sha256': 'a' * 64})));
            await failure.timeout(_limit);
            expect(asked, isFalse);
            await noDeliveryReceipt(peer);
          }));
}
