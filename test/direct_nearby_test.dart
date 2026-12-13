import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_transfer.dart';

void main() {
  // 仅使用专门的回环单播构造器。真实组播和局域网接口均不在自动化测试范围。
  final local = InternetAddress.loopbackIPv4;
  final failure = throwsA(isA<TransferFailure>());
  const limit = Duration(seconds: 8);
  late int port;
  late Directory work, dest;
  late File file;
  late NearbyTransfer rx, tx;
  final payload = Uint8List.fromList(List.generate(131073, (i) => i % 251));

  setUp(() async {
    final socket = await RawDatagramSocket.bind(local, 0);
    port = socket.port;
    final closed = socket.drain<void>();
    socket.close();
    await closed;
    work = await Directory.systemTemp.createTemp('rd-nearby-');
    dest = await Directory('${work.path}/dest').create();
    file = await File('${work.path}/private.zip').writeAsBytes(payload);
    rx = NearbyTransfer.loopback(port);
    tx = NearbyTransfer.loopback(port);
    addTearDown(() async {
      tx.cancel();
      rx.cancel();
      await work.delete(recursive: true);
    });
  });

  Future<NearbyPeer> announce(
      PairingVerification verify, TransferAcceptance accept) async {
    final events = StreamIterator(NearbyTransfer.discover(loopbackPort: port));
    try {
      expect(await events.moveNext().timeout(limit), isTrue);
      expect(events.current, isEmpty);
      final label = await rx.advertise(local, verify: verify, accept: accept);
      expect(await events.moveNext().timeout(limit), isTrue);
      final peer = events.current.single;
      expect(peer.address, local);
      expect(peer.name, label);
      expect(peer.id, matches(RegExp(r'^[a-f0-9]{32}$')));
      return peer;
    } finally {
      await events.cancel();
    }
  }

  test('公告仅含固定协议、端口和临时随机 ID，取消和到期都关闭单次入口', () async {
    final udp = await RawDatagramSocket.bind(local, port);
    addTearDown(udp.close);
    final announcements = StreamIterator(udp);
    addTearDown(announcements.cancel);
    Future<String> capture(NearbyTransfer receiver) async {
      final name = await receiver.advertise(local,
          verify: (_) async => false, accept: (_) async => null);
      while (await announcements.moveNext().timeout(limit)) {
        if (announcements.current != RawSocketEvent.read) continue;
        final packet = udp.receive()!;
        final data = packet.data;
        expect(packet.address, local);
        expect(data.length, 38);
        expect(ascii.decode(data.sublist(0, 4)), 'RD2!');
        expect((data[4] << 8) | data[5], inInclusiveRange(1024, 65535));
        final id = ascii.decode(data.sublist(6));
        expect(id, matches(RegExp(r'^[a-f0-9]{32}$')));
        expect(name, 'ReleaseDeck · ${id.substring(0, 8).toUpperCase()}');
        return id;
      }
      fail('未收到回环公告');
    }

    final first = await capture(rx);
    rx.cancel();
    await expectLater(rx.received.timeout(limit), failure);
    rx = NearbyTransfer.loopback(port,
        pairingTimeout: const Duration(milliseconds: 300));
    expect(await capture(rx), isNot(first));
    await expectLater(rx.received.timeout(limit), failure);
  });

  test('被动目录过滤畸形公告、去重、移除失联设备，关闭后释放 UDP 端口', () async {
    final stream = StreamIterator(NearbyTransfer.discover(loopbackPort: port));
    addTearDown(stream.cancel);
    expect(await stream.moveNext().timeout(limit), isTrue);
    final udp = await RawDatagramSocket.bind(local, 0);
    addTearDown(udp.close);
    final good = [...'RD2!'.codeUnits, 42, 1, ...('a' * 32).codeUnits];
    for (final data in [
      good.sublist(1),
      [...good, 0],
      [...'RD1!'.codeUnits, ...good.skip(4)],
      [...good.take(4), 0, 80, ...good.skip(6)],
      [...good.take(6), ...('/' * 32).codeUnits],
      good,
      good,
    ]) {
      udp.send(data, local, port);
    }
    expect(await stream.moveNext().timeout(limit), isTrue);
    expect(stream.current.single.id, 'a' * 32);
    expect(stream.current.single.port, 10753);
    expect(
        await stream.moveNext().timeout(const Duration(seconds: 15)), isTrue);
    expect(stream.current, isEmpty);
    await stream.cancel();
    (await RawDatagramSocket.bind(local, port, reuseAddress: false)).close();
  });

  test('UDP 选设备、TCP 两端逐一核对、再确认文件和目录、分块加密保存', () async {
    final senderCode = Completer<String>(), receiverCode = Completer<String>();
    final senderYes = Completer<bool>(), receiverYes = Completer<bool>();
    final offer = Completer<TransferOffer>();
    final approval = Completer<Directory?>();
    final progress = <int>[];
    final peer = await announce((digits) {
      receiverCode.complete(digits);
      return receiverYes.future;
    }, (incoming) {
      offer.complete(incoming);
      return approval.future;
    });
    final send = tx.sendNearby(peer, file,
        verify: (digits) {
          senderCode.complete(digits);
          return senderYes.future;
        },
        onProgress: (done, total) => progress.add(done));
    final digits = await senderCode.future.timeout(limit);
    expect(await receiverCode.future.timeout(limit), digits);
    expect(digits, matches(RegExp(r'^\d{3}( \d{3}){3}$')));
    senderYes.complete(true);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(offer.isCompleted, isFalse);
    receiverYes.complete(true);
    final incoming = await offer.future.timeout(limit);
    expect(incoming.name, 'private.zip');
    expect(incoming.size, payload.length);
    expect(incoming.peer, '127.0.0.1');
    expect(incoming.sha256, sha256.convert(payload).toString());
    expect(dest.listSync(), isEmpty);
    expect(progress, isEmpty);
    approval.complete(dest);
    await send.timeout(limit);
    final saved = await rx.received.timeout(limit);
    expect(await saved.readAsBytes(), payload);
    expect(progress, [65536, 131072, payload.length]);
    await expectLater(
        tx.sendNearby(peer, file, verify: (_) async => true), failure);
  });

  test('一端未确认时，线上仅有承诺、揭示和认证帧，不发送元数据', () async {
    final approval = Completer<bool>();
    final peer = await announce((_) => approval.future, (_) async => null);
    // 回环内计数，不记录任何明文、密钥或数据帧。
    final counter = await ServerSocket.bind(local, 0);
    addTearDown(counter.close);
    final ready = Completer<void>();
    var sent = 0;
    const confirmation = 32 + 64 + 2 * (4 + 16 + 1);
    final start = counter.first;
    final send = expectLater(
        tx.sendNearby(
            NearbyPeer(address: local, port: counter.port, id: peer.id), file,
            verify: (_) async => true),
        failure);
    final client = await start.timeout(limit);
    client.done.ignore();
    addTearDown(client.destroy);
    final server = await Socket.connect(local, peer.port);
    server.done.ignore();
    addTearDown(server.destroy);
    client.listen((data) {
      sent += data.length;
      if (sent >= confirmation && !ready.isCompleted) ready.complete();
      server.add(data);
    }, onDone: server.destroy);
    server.listen(client.add, onDone: client.destroy);
    await ready.future.timeout(limit);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(sent, confirmation);
    approval.complete(false);
    await expectLater(rx.received.timeout(limit), failure);
    await send.timeout(limit);
    expect(sent, confirmation);
  });

  for (final rejectAtSender in [true, false]) {
    test('${rejectAtSender ? "发送" : "接收"}端拒绝核对，不泄露文件信息，也不等待另一端批准', () async {
      final pending = Completer<bool>();
      bool offered = false;
      final peer = await announce(
          (_) => rejectAtSender ? pending.future : Future.value(false),
          (_) async {
        offered = true;
        return dest;
      });
      await Future.wait([
        expectLater(rx.received, failure),
        expectLater(
            tx.sendNearby(peer, file,
                verify: (_) =>
                    rejectAtSender ? Future.value(false) : pending.future),
            failure),
      ]).timeout(limit);
      expect(offered, isFalse);
      expect(dest.listSync(), isEmpty);
    });
  }

  test('双方核对后仍能单独拒绝文件，不创建临时目录', () async {
    bool offered = false;
    final peer = await announce((_) async => true, (_) async {
      offered = true;
      return null;
    });
    await Future.wait([
      expectLater(rx.received, failure),
      expectLater(
          tx.sendNearby(peer, file, verify: (_) async => true), failure),
    ]).timeout(limit);
    expect(offered, isTrue);
    expect(dest.listSync(), isEmpty);
  });

  for (final invalid in ['公告 ID 被替换', '错误承诺', '低阶公钥', '跨协议手动配对']) {
    test('$invalid 时禁止弹出核对或授权页面', () async {
      bool called = false;
      Future<bool> verify(String _) async {
        called = true;
        return true;
      }

      final peer = await announce(verify, (_) async {
        called = true;
        return dest;
      });
      final failed = expectLater(rx.received, failure);
      if (invalid == '公告 ID 被替换') {
        final other = NearbyPeer(address: local, port: peer.port, id: '0' * 32);
        await expectLater(
            tx.sendNearby(other, file, verify: verify).timeout(limit), failure);
      } else if (invalid == '跨协议手动配对') {
        final code = base64Url.encode([
          ...local.rawAddress,
          peer.port >> 8,
          peer.port & 255,
          ...Uint8List(32)
        ]).replaceAll('=', '');
        await expectLater(
            DirectTransfer().send('RD1-$code', file).timeout(limit), failure);
      } else {
        final socket = await Socket.connect(local, peer.port);
        socket.done.ignore();
        addTearDown(socket.destroy);
        final reveal = Uint8List(64);
        final commit = sha256.convert([
          ...utf8.encode('ReleaseDeck nearby v2/${peer.id}'),
          1,
          ...reveal
        ]).bytes;
        socket.add(invalid == '低阶公钥' ? commit : Uint8List(32));
        socket.add(reveal);
        await socket.flush();
      }
      await failed.timeout(limit);
      expect(called, isFalse);
      expect(dest.listSync(), isEmpty);
    });
  }

  test('昵称仅接受 20 个受限字符，非法昵称在绑定前拒绝', () async {
    for (final name in ['', '书房电脑', '桌面_2', 'Office A-1', '文' * 20]) {
      expect(directNicknameError(name), isNull);
    }
    for (final name in [
      '书' * 21,
      ' room',
      'room ',
      'room  A',
      '-room',
      'a_',
      'a/b',
      'a\\b',
      'a.b',
      '__',
      'a\nb',
      'a\u202eb',
      'a\u200bb',
      'a\u0000b',
      '设备💻',
      '123 456 789 012',
      '匿名',
      'releaseDECK',
    ]) {
      expect(directNicknameError(name), isNotNull, reason: '非法昵称 $name');
      await expectLater(
          rx.advertise(local,
              nickname: name,
              verify: (_) async => true,
              accept: (_) async => dest),
          failure);
    }
    await expectLater(
        rx.advertise(local,
            verify: (_) async => false, accept: (_) async => null),
        completes);
    rx.cancel();
    await expectLater(rx.received, failure);
  });

  test('昵称公告附带兼容 RD2 包，每次编号更新，仅凭旧包也能经 12 位核对传输', () async {
    final udp = await RawDatagramSocket.bind(local, port);
    addTearDown(udp.close);
    final stream = StreamIterator(udp);
    addTearDown(stream.cancel);
    Future<Uint8List> readPacket() async {
      while (await stream.moveNext().timeout(limit)) {
        if (stream.current != RawSocketEvent.read) continue;
        final packet = udp.receive()!;
        expect(packet.address, local);
        return packet.data;
      }
      fail('未收到本地公告');
    }

    final name = '文' * 20;
    String? receiverCode, senderCode;
    Future<NearbyPeer> capture() async {
      final label = await rx.advertise(local,
          nickname: name,
          verify: (code) async {
            receiverCode = code;
            return true;
          },
          accept: (_) async => dest);
      final old = await readPacket();
      final ext = await readPacket();
      expect(old.length, 38);
      expect(ascii.decode(old.sublist(0, 4)), 'RD2!');
      expect(ext.length, 114);
      expect(ascii.decode(ext.sublist(0, 4)), 'RDN2');
      expect(ext.sublist(4, 38), old.sublist(4));
      expect(utf8.decode(ext.sublist(54)), name);
      final id = ascii.decode(old.sublist(6));
      final peer =
          NearbyPeer(address: local, port: (old[4] << 8) | old[5], id: id);
      expect(peer.nickname, isEmpty);
      expect(label, '$name · ${peer.number}');
      return peer;
    }

    final previous = await capture();
    rx.cancel();
    await expectLater(rx.received, failure);
    rx = NearbyTransfer.loopback(port);
    final legacy = await capture();
    expect(legacy.id, isNot(previous.id));
    await tx.sendNearby(legacy, file, verify: (code) async {
      senderCode = code;
      return true;
    }).timeout(limit);
    expect(senderCode, matches(RegExp(r'^\d{3}( \d{3}){3}$')));
    expect(receiverCode, senderCode);
    expect(await (await rx.received).readAsBytes(), payload);
  });

  test('被动目录混合新旧公告，不接受篡改昵称、失配编号、异常编码或不可见字符', () async {
    final events = StreamIterator(NearbyTransfer.discover(loopbackPort: port));
    addTearDown(events.cancel);
    expect(await events.moveNext().timeout(limit), isTrue);
    final udp = await RawDatagramSocket.bind(local, 0);
    addTearDown(udp.close);

    List<int> named(List<int> bytes) {
      final salt = Uint8List(16);
      final id = sha256
          .convert(
              [...ascii.encode('ReleaseDeck RD2 nickname/'), ...salt, ...bytes])
          .toString()
          .substring(0, 32);
      return [...'RDN2'.codeUnits, 42, 1, ...id.codeUnits, ...salt, ...bytes];
    }

    final packet = named(utf8.encode('书房电脑'));
    final legacy = [...'RD2!'.codeUnits, ...packet.sublist(4, 38)];
    void send(List<int> bytes) => udp.send(bytes, local, port);
    for (final invalid in [
      named([]),
      named([0xff]),
      named(utf8.encode('\ufeff伪装')),
      named(utf8.encode('书房\u202e电脑')),
      named(utf8.encode('A' * 21)),
      named(utf8.encode('文' * 21)),
      [...packet.take(54), ...utf8.encode('厨房电脑')],
      [...packet.take(6), ...('b' * 32).codeUnits, ...packet.skip(38)],
    ]) {
      send(invalid);
    }
    send(legacy);
    expect(await events.moveNext().timeout(limit), isTrue);
    final first = events.current.single;
    expect(first.nickname, isEmpty);
    send(packet);
    send(legacy);
    expect(await events.moveNext().timeout(limit), isTrue);
    expect(events.current.single.nickname, '书房电脑');
    expect(events.current.single.number, first.number);
    expect(events.current.single.address, local);
    send(legacy);
    send([...'RD2!'.codeUnits, 42, 2, ...('c' * 32).codeUnits]);
    expect(await events.moveNext().timeout(limit), isTrue);
    expect(events.current, hasLength(2));
    expect(events.current.first.nickname, '书房电脑');
  });
}
