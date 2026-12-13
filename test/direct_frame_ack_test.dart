// An independent RD1 receiver observes ciphertext bytes before granting ACK.
// The sender uses the public DirectTransfer API and the actual desktop Go core.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:pinenacl/x25519.dart'
    show ByteList, ByteListExtension, SecretBox;
import 'package:releasedeck/core_host.dart';
import 'package:releasedeck/direct_transfer.dart';

const _frame = 64 * 1024, _segment = 2 * 1024 * 1024;
const _size = _segment + 3 * _frame + 137;
const _limit = Duration(seconds: 20);
const _quiet = Duration(milliseconds: 250);

class _Closed implements Exception {}

/// A single permanent socket subscription counts even incomplete extra frames.
/// Negative assertions never start a read that could consume a later ACK frame.
class _Wire {
  _Wire(this.socket) {
    subscription = socket.listen((data) {
      chunks.add(data);
      buffered += data.length;
      total += data.length;
      _notify();
    }, onError: (Object _) => _end(), onDone: _end);
    socket.done.ignore();
    socket.setOption(SocketOption.tcpNoDelay, true);
  }
  final Socket socket;
  late final StreamSubscription<Uint8List> subscription;
  final chunks = Queue<Uint8List>();
  final ended = Completer<void>();
  Completer<void>? wake;
  int offset = 0, buffered = 0, total = 0;
  bool closed = false;

  void _notify() {
    final waiting = wake;
    wake = null;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  void _end() {
    if (!ended.isCompleted) ended.complete();
    _notify();
  }

  Future<Uint8List> read(int count) async {
    final bytes = Uint8List(count);
    var at = 0;
    while (at < count) {
      while (chunks.isEmpty) {
        if (ended.isCompleted) throw _Closed();
        await (wake ??= Completer<void>()).future.timeout(_limit);
      }
      final chunk = chunks.first;
      final left = chunk.length - offset;
      final take = count - at < left ? count - at : left;
      bytes.setRange(at, at + take, chunk, offset);
      at += take;
      offset += take;
      buffered -= take;
      if (offset == chunk.length) {
        chunks.removeFirst();
        offset = 0;
      }
    }
    return bytes;
  }

  Future<void> silent() async {
    expect(buffered, 0, reason: '前帧ACK尚未发出，后续帧的长度头或密文也不能提前抵达。');
    final before = total;
    await Future<void>.delayed(_quiet);
    expect(total, before, reason: '扣住ACK期间不能传来任何额外字节，包括最终提交。');
    expect(buffered, 0);
  }

  Future<void> close() async {
    if (closed) return;
    closed = true;
    socket.destroy();
    _end();
    await subscription.cancel();
  }
}

class _Receiver {
  _Receiver(this.wire);
  final _Wire wire;
  late final SecretBox box;
  int incoming = 0, outgoing = 0;

  Uint8List _nonce(bool sender, int sequence) => (ByteData(24)
        ..setUint8(0, sender ? 1 : 2)
        ..setUint64(16, sequence))
      .buffer
      .asUint8List();

  Future<void> handshake(Uint8List secret) async {
    final ours = Uint8List.fromList(List.generate(32, (i) => 93 + i));
    wire.socket.add(ascii.encode('RD1!'));
    wire.socket.add(ours);
    await wire.socket.flush();
    final theirs = await wire.read(32);
    final key = Hmac(sha256, secret).convert([
      ...utf8.encode('ReleaseDeck direct v1'),
      ...theirs,
      ...ours,
    ]);
    box = SecretBox(Uint8List.fromList(key.bytes));
    await signal(4);
  }

  Future<void> signal(int value) async {
    final cipher = box
        .encrypt(Uint8List.fromList([value]), nonce: _nonce(false, outgoing++))
        .cipherText
        .asTypedList;
    final packet = Uint8List(4 + cipher.length);
    ByteData.sublistView(packet).setUint32(0, cipher.length);
    packet.setRange(4, packet.length, cipher);
    wire.socket.add(packet);
    await wire.socket.flush();
  }

  Future<Uint8List> receive() async {
    final header = await wire.read(4);
    final length = ByteData.sublistView(header).getUint32(0);
    expect(length, inInclusiveRange(17, _frame + 16));
    return box.decrypt(ByteList(await wire.read(length)),
        nonce: _nonce(true, incoming++));
  }
}

class _Case {
  const _Case(this.name, this.operation, this.gate, [this.changeAt]);
  final String name, operation;
  final int gate;
  final int? changeAt;
}

class _Run {
  _Run(this.source, this.payload, this.sender, this.receiver, this.result,
      this.progress, this.prepared, this.settled);
  final File source;
  final Uint8List payload;
  final DirectTransfer sender;
  final _Receiver receiver;
  final Future<TransferFailure?> result;
  final List<int> progress, prepared;
  final bool Function() settled;

  Future<void> body(int index) async {
    final bytes = await receiver.receive();
    final start = index * _frame;
    final end =
        start + _frame < payload.length ? start + _frame : payload.length;
    expect(bytes.length, end - start);
    expect(
        listEquals(bytes, Uint8List.sublistView(payload, start, end)), isTrue,
        reason: '每帧必须是原文件对应偏移的认证明文。');
  }
}

Future<_Run> _start() async {
  // flutter_tester deliberately uses the packaged process rather than FFI.
  expect(CoreHost.tester, isTrue);
  expect(CoreHost.embedded, isFalse);
  final home = await Directory.systemTemp.createTemp('rd-frame-ack-');
  addTearDown(() => home.delete(recursive: true));
  final payload = Uint8List(_size);
  for (var i = 0; i < payload.length; i++) {
    payload[i] = (i * 13 + (i >> 15) + 41) & 255;
  }
  final source =
      await File('${home.path}/ack-boundary.bin').writeAsBytes(payload);
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(server.close);
  final secret = Uint8List.fromList(List.generate(32, (i) => i + 7));
  final code = 'RD1-${base64Url.encode([
        127,
        0,
        0,
        1,
        server.port >> 8,
        server.port & 255,
        ...secret
      ]).replaceAll('=', '')}';
  final arrival = server.first.timeout(_limit);
  final sender = DirectTransfer();
  addTearDown(sender.cancel);
  final progress = <int>[], prepared = <int>[];
  sender.onPrepared = (done, _) => prepared.add(done);
  var settled = false;
  final result = sender.send(code, source, onProgress: (done, total) {
    expect(total, _size);
    progress.add(done);
  }).then<TransferFailure?>((_) {
    settled = true;
    return null;
  }, onError: (Object error, StackTrace trace) {
    settled = true;
    if (error is TransferFailure) return error;
    Error.throwWithStackTrace(error, trace);
  });
  result.ignore();
  final peer = _Receiver(_Wire(await arrival));
  addTearDown(peer.wire.close);
  await server.close();
  await peer.handshake(secret);
  final offer = jsonDecode(utf8.decode(await peer.receive()));
  expect(offer is Map<String, dynamic>, isTrue);
  expect(offer.keys.toSet(), {'name', 'size', 'sha256'});
  expect(offer['name'], 'ack-boundary.bin');
  expect(offer['size'], _size);
  expect(offer['sha256'], sha256.convert(payload).toString());
  expect(prepared, [0, 1], reason: '必须已由真实Go完成源文件预检。');
  expect(progress, isEmpty);
  await peer.signal(1);
  return _Run(
      source, payload, sender, peer, result, progress, prepared, () => settled);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('真实Go RD1 · 首帧、2MiB边界和尾帧ACK前均无后续字节，最终提交只在尾ACK后', () async {
    final run = await _start();
    final peer = run.receiver;
    const frames = (_size + _frame - 1) ~/ _frame;
    for (var i = 0; i < frames; i++) {
      await run.body(i);
      if (i == 0 || i == 31 || i == 32 || i == frames - 1) {
        await peer.wire.silent();
        expect(run.settled(), isFalse);
        expect(run.progress, [for (var j = 1; j <= i; j++) j * _frame]);
      }
      await peer.signal(5);
    }
    expect(await peer.receive(), [2], reason: '尾帧ACK后才允许发出最终提交。');
    expect(run.progress.last, _size);
    await peer.signal(3);
    expect(await run.result.timeout(_limit), isNull);
    await peer.wire.ended.future.timeout(_limit);
    expect(peer.wire.buffered, 0);
    expect(await run.source.length(), _size);
  }, timeout: const Timeout(Duration(minutes: 2)));

  for (final scenario in const [
    _Case('错误ACK', 'wrong-ack', 1),
    _Case('接收端断流', 'disconnect', 1),
    _Case('发送方取消', 'cancel', 1),
    _Case('首段下一帧源变化', 'change', 1, _frame + 11),
    _Case('首帧ACK前未来第二段变化', 'change', 1, _segment + 11),
    _Case('2MiB边界ACK前第二段变化', 'change', 32, _segment + 11),
    _Case('第二段内部ACK前源变化', 'change', 33, _segment + _frame + 11),
  ]) {
    test('真实Go RD1 · ${scenario.name}后不发送下一帧或最终提交', () async {
      final run = await _start();
      final peer = run.receiver;
      for (var i = 0; i < scenario.gate; i++) {
        await run.body(i);
        if (i + 1 < scenario.gate) await peer.signal(5);
      }
      await peer.wire.silent();
      expect(
          run.progress, [for (var i = 1; i < scenario.gate; i++) i * _frame]);
      expect(run.settled(), isFalse);
      final before = peer.wire.total;
      if (scenario.operation == 'wrong-ack') {
        await peer.signal(0);
      } else if (scenario.operation == 'disconnect') {
        // Socket.close half-closes the output stream (FIN). Keep its input
        // subscription alive to detect any improperly sent subsequent frame.
        await peer.wire.socket.close().timeout(_limit);
      } else if (scenario.operation == 'cancel') {
        run.sender.cancel();
      } else {
        final changed = Uint8List.fromList(run.payload);
        changed[scenario.changeAt!] ^= 1;
        final stamp = await run.source.lastModified();
        await run.source.writeAsBytes(changed, flush: true);
        // Deterministically visible on Windows and coarse-mtime filesystems.
        await run.source.setLastModified(stamp.add(const Duration(seconds: 2)));
        expect(await run.source.length(), _size);
        await peer.signal(5);
      }
      final failure = await run.result.timeout(_limit);
      expect(
          failure,
          isA<BatchTransferFailure>()
              .having((e) => e.completed, '已确认保存件数', 0)
              .having((e) => e.uncertain, '已发最终提交', isFalse));
      await peer.wire.ended.future.timeout(_limit);
      expect(peer.wire.total, before, reason: '错误/断流/取消/源变化后，不能多发任何帧或提交字节。');
      expect(peer.wire.buffered, 0, reason: '连未完成的帧头或密文前缀也不能提前排入socket。');
      expect(run.progress, [
        for (var i = 1;
            i <=
                (scenario.operation == 'change'
                    ? scenario.gate
                    : scenario.gate - 1);
            i++)
          i * _frame
      ]);
      expect(await run.source.length(), _size);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
