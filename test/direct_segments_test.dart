import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_engine.dart';
import 'package:releasedeck/direct_transfer.dart';

void main() {
  final loopback = InternetAddress.loopbackIPv4;
  late Directory inbox, home;
  late DirectTransfer tx, rx;
  late File first, second;

  setUp(() async {
    home = await Directory.systemTemp.createTemp('rd-index-');
    addTearDown(() => home.delete(recursive: true));
    inbox = await home.createTemp('inbox-');
    first =
        await File.fromUri(home.uri.resolve('one.bin')).writeAsString('abc');
    second =
        await File.fromUri(home.uri.resolve('two.bin')).writeAsString('xyz');
    tx = DirectTransfer();
    rx = DirectTransfer();
    addTearDown(tx.cancel);
    addTearDown(rx.cancel);
  });

  test('实际两段加密回环，末段不足一帧，Go 预检不计入接收回执和字节进度', () async {
    const size = CoreSegments.segmentSize + 137;
    final data = Uint8List(size);
    for (int i = 0; i < data.length; i++) {
      data[i] = ((i >> 15) + i) & 255;
    }
    await first.writeAsBytes(data);
    final digest = sha256.convert(data).toString();
    final events = <String>[];
    final offsets = <int>[];
    tx.onPrepared = (done, total) => events.add('ready $done/$total');
    final key = await rx.listenBatch(loopback, accept: (offers) async {
      expect(offers.map((e) => e.name), ['one.bin', 'two.bin']);
      expect(offers.first.sha256, digest);
      expect(inbox.listSync(), isEmpty);
      events.add('accept');
      return inbox;
    }, onProgress: (i, done, total) {
      if (i == 0) offsets.add(done);
    });
    await tx.sendBatch(key, [first, second],
        onSaved: (i) => events.add('saved $i'));
    final result = await rx.receivedBatch;
    expect(events, [
      'ready 0/2',
      'ready 1/2',
      'ready 2/2',
      'accept',
      'saved 0',
      'saved 1'
    ]);
    expect(offsets, [for (var i = 1; i <= 32; i++) i * 65536, size]);
    expect(
        (await sha256.bind(result.first.openRead()).first).toString(), digest);
    expect(await result.last.readAsString(), 'xyz');
    expect(tx.onPrepared, isNull);
  }, timeout: const Timeout(Duration(minutes: 2)));

  for (final cancel in [false, true]) {
    test(cancel ? '校验第二件前取消，不占用接收方的一次性连接' : '最后一件校验后再替换第一件，未发出无效清单且可重新配对',
        () async {
      var accepted = 0;
      final key = await rx.listenBatch(loopback, accept: (items) async {
        accepted++;
        return inbox;
      });
      tx.onPrepared = (done, total) {
        if (cancel && done == 1) tx.cancel();
        if (!cancel && done == total) first.writeAsStringSync('changed');
      };
      await expectLater(
          tx.sendBatch(key, [first, second]),
          throwsA(isA<BatchTransferFailure>()
              .having((e) => e.completed, 'saved', 0)
              .having((e) => e.uncertain, 'uncertain', isFalse)
              .having((e) => e.message, 'reason',
                  contains(cancel ? '已取消' : '变化'))));
      expect(accepted, 0);
      expect(inbox.listSync(), isEmpty);
      await DirectTransfer().send(key, second);
      expect(await (await rx.received).readAsString(), 'xyz');
      expect(accepted, 1);
    });
  }

  for (final change in ['删除', '大小改变', '替换为链接']) {
    test('选定后$change 时停止整次连接，恢复源文件不能解除重选要求', () async {
      final check = DirectSourceCheck(name: 'one.bin', size: 3);
      var requests = 0;
      final code = await rx.listenBatch(loopback, accept: (offers) async {
        requests++;
        return inbox;
      });
      if (change == '删除') {
        await first.delete();
      } else if (change == '大小改变') {
        await first.writeAsString('abcd');
      } else {
        await first.delete();
        await Link(first.path).create(second.path);
      }
      Future<void> blocked(DirectTransfer transfer) async {
        transfer.sourceChecks = [check];
        await expectLater(
            transfer.send(code, first),
            throwsA(isA<BatchTransferFailure>()
                .having((e) => e.completed, 'saved', 0)
                .having((e) => e.uncertain, 'uncertain', isFalse)
                .having((e) => e.message, 'reason', contains('重选'))));
        expect(check.needsSelection, isTrue);
        expect(transfer.sourceChecks, isNull);
        expect(requests, 0);
        expect(inbox.listSync(), isEmpty);
      }

      await blocked(tx);
      if (change == '替换为链接') await Link(first.path).delete();
      await first.writeAsString('abc');
      await blocked(DirectTransfer());
      final replacement = DirectSourceCheck(name: 'one.bin', size: 3);
      final fresh = DirectTransfer()..sourceChecks = [replacement];
      await fresh.send(code, first);
      expect((await rx.received).readAsStringSync(), 'abc');
      expect(requests, 1);
      expect(replacement.verified, isTrue);
      expect(fresh.sourceChecks, isNull);
      expect(second.readAsStringSync(), 'xyz');
    }, skip: change == '替换为链接' && Platform.isWindows);
  }
}
