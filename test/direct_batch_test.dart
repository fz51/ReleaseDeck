import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_transfer.dart';

void main() {
  final local = InternetAddress.loopbackIPv4;
  const limit = Duration(seconds: 10);
  const names = ['说明 1.txt', '包二.zip', 'icon.bin'];
  final bytes = [
    [1, 2, 3],
    Uint8List.fromList(List.generate(65537, (n) => n % 251)),
    [19]
  ];
  late Directory root, dest;
  late List<File> files;
  late DirectTransfer rx, tx;
  File result(int i) => File('${dest.path}/${names[i]}');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('rd-batch-');
    addTearDown(() => root.delete(recursive: true));
    dest = await Directory('${root.path}/received').create();
    files = [
      for (var i = 0; i < names.length; i++)
        await File('${root.path}/${names[i]}').writeAsBytes(bytes[i])
    ];
    rx = DirectTransfer();
    tx = DirectTransfer();
    addTearDown(rx.cancel);
    addTearDown(tx.cancel);
  });

  Matcher failed(int count, {bool uncertain = false}) =>
      throwsA(isA<BatchTransferFailure>()
          .having((e) => e.completed, 'completed', count)
          .having((e) => e.uncertain, 'uncertain', uncertain));

  Future<void> failure(String code,
      {int saved = 0, int? confirmed, bool uncertain = false}) async {
    await Future.wait([
      expectLater(rx.receivedBatch, failed(saved)),
      expectLater(tx.sendBatch(code, files),
          failed(confirmed ?? saved, uncertain: uncertain))
    ]).timeout(limit);
  }

  void checkFirstOnly() {
    expect(dest.listSync().map((f) => f.path), [result(0).path]);
    expect(result(0).readAsBytesSync(), bytes.first);
  }

  test('一次手动配对预览全部名称、大小和摘要，逐项保存并回执', () async {
    final preview = Completer<List<TransferOffer>>();
    final choice = Completer<Directory?>();
    final incoming = <(int, int, int)>[], outgoing = <(int, int, int)>[];
    final commits = <String>[];
    final code = await rx.listenBatch(local,
        accept: (offers) {
          preview.complete(offers);
          return choice.future;
        },
        onProgress: (i, n, total) => incoming.add((i, n, total)),
        onSaved: (i) {
          expect(result(i).readAsBytesSync(), bytes[i]);
          commits.add('rx$i');
        });
    final sending = tx.sendBatch(code, files,
        onProgress: (i, n, total) => outgoing.add((i, n, total)),
        onSaved: (i) => commits.add('tx$i'));
    final offers = await preview.future.timeout(limit);
    expect(offers.map((e) => e.name), names);
    expect(offers.map((e) => e.size), bytes.map((b) => b.length));
    expect(offers.map((e) => e.sha256),
        bytes.map((b) => sha256.convert(b).toString()));
    expect(offers.map((e) => e.peer).toSet(), {'127.0.0.1'});
    expect(offers.clear, throwsUnsupportedError);
    expect(dest.listSync(), isEmpty);
    expect(incoming, isEmpty);
    expect(outgoing, isEmpty);
    choice.complete(dest);
    await sending.timeout(limit);
    final output = await rx.receivedBatch.timeout(limit);
    expect(output.map((f) => f.path),
        [for (var i = 0; i < names.length; i++) result(i).path]);
    expect(dest.listSync(), hasLength(names.length));
    expect(
        incoming, [(0, 3, 3), (1, 65536, 65537), (1, 65537, 65537), (2, 1, 1)]);
    expect(outgoing, incoming);
    expect(commits, ['rx0', 'tx0', 'rx1', 'tx1', 'rx2', 'tx2']);
    await expectLater(tx.sendBatch(code, files), failed(0));
  });

  test('拒绝整份清单后不发送任何正文', () async {
    var offered = 0;
    final code = await rx.listenBatch(local,
        accept: (offers) async {
          offered += offers.length;
          return null;
        },
        onProgress: (_, __, ___) => fail('拒收后仍在传输'));
    await failure(code);
    expect(offered, 3);
    expect(dest.listSync(), isEmpty);
  });

  test('单文件双向兼容，旧发送端可发给批量入口', () async {
    final code = await rx.listenBatch(local, accept: (offers) async {
      expect(offers.single.name, names.first);
      return dest;
    });
    await tx.send(code, files.first).timeout(limit);
    expect((await rx.receivedBatch).single.path, result(0).path);
    checkFirstOnly();

    final old = DirectTransfer(), fresh = DirectTransfer();
    addTearDown(old.cancel);
    addTearDown(fresh.cancel);
    final other = await old.listen(local, accept: (_) async => dest);
    await fresh.sendBatch(other, [files.last]).timeout(limit);
    expect((await old.received).readAsBytesSync(), bytes.last);
  });

  test('单文件接收端拒绝批量协商，不能降级为单发第一项', () async {
    var asked = false;
    final code = await rx.listen(local, accept: (_) async {
      asked = true;
      return dest;
    });
    // 旧版入口可先获取 Future，待发送端收到拒绝后再处理接收错误。
    final pending = rx.received;
    await expectLater(tx.sendBatch(code, files).timeout(limit), failed(0));
    await expectLater(pending, throwsA(isA<TransferFailure>()));
    expect(asked, isFalse);
    expect(dest.listSync(), isEmpty);
  });

  test('整批数量、大小、名称和合计边界校验', () {
    const max = directMaxFileBytes;
    const one = (name: 'x.txt', size: 1);
    final full = [for (var i = 0; i < 4; i++) (name: '$i', size: max)];
    validateDirectSelection(full);
    validateDirectSelection(
        [for (var i = 0; i < directMaxFiles; i++) (name: '$i', size: 1)]);
    for (final items in <List<({String name, int size})>>[
      [],
      [...full, one],
      [one, (name: 'X.TXT', size: 3)],
      [one, (name: '../dir', size: 1)],
      [one, (name: 'NUL.txt', size: 1)],
      [one, (name: 'bin', size: max + 1)],
      [one, (name: 'bin', size: 0)],
      [for (var i = 0; i <= directMaxFiles; i++) (name: '$i', size: 1)]
    ]) {
      expect(() => validateDirectSelection(items),
          throwsA(isA<TransferFailure>()));
    }
  });

  test('发送端拒绝同名、目录和链接，配对未被占用', () async {
    final code = await rx.listenBatch(local, accept: (_) async => dest);
    final bad = <File>[files.first, File(dest.path)];
    if (!Platform.isWindows) {
      final link = await Link('${root.path}/link').create(files.last.path);
      bad.add(File(link.path));
    }
    for (final item in bad) {
      final invalid = DirectTransfer();
      addTearDown(invalid.cancel);
      await expectLater(
          invalid.sendBatch(code, [files.first, item]), failed(0));
    }
    await tx.sendBatch(code, files).timeout(limit);
    expect(await rx.receivedBatch, hasLength(names.length));
  });

  test('最后一项预先存在，第一项也不会写入', () async {
    await result(2).writeAsString('已有');
    final code = await rx.listenBatch(local, accept: (_) async => dest);
    await failure(code);
    expect(dest.listSync(), hasLength(1));
    expect(result(2).readAsStringSync(), '已有');
  });

  test('第二项被同长度篡改，只保留第一项且不泄露被改内容', () async {
    final seen = <int>[];
    final code = await rx.listenBatch(local,
        accept: (_) async => dest,
        onSaved: (i) {
          if (i == 0) files[1].writeAsBytesSync(Uint8List(bytes[1].length));
        },
        onProgress: (i, _, __) => seen.add(i));
    await failure(code, saved: 1);
    expect(seen, [0]);
    checkFirstOnly();
  });

  test('第二项写入时出现同名目标不覆盖，第一项仍保留', () async {
    final code = await rx.listenBatch(local,
        accept: (_) async => dest,
        onProgress: (i, n, total) {
          if (i == 1 && n == total) result(1).writeAsStringSync('别的文件');
        });
    await failure(code, saved: 1);
    expect(result(0).readAsBytesSync(), bytes.first);
    expect(result(1).readAsStringSync(), '别的文件');
    expect(dest.listSync(), hasLength(2));
  });

  test('第二项传输中接收端取消，清理临时文件并保留已确认的第一项', () async {
    final saved = <int>[];
    final code = await rx.listenBatch(local,
        accept: (_) async => dest,
        onProgress: (i, _, __) {
          if (i == 1) rx.cancel();
        },
        onSaved: saved.add);
    await failure(code, saved: 1);
    expect(saved, [0]);
    checkFirstOnly();
  });

  test('发送端在第一次保存回执后取消，不开始后续传输', () async {
    final code = await rx.listenBatch(local, accept: (_) async => dest);
    await Future.wait([
      expectLater(rx.receivedBatch, failed(1)),
      expectLater(
          tx.sendBatch(code, files, onSaved: (_) => tx.cancel()), failed(1)),
    ]).timeout(limit);
    checkFirstOnly();
  });

  test('落盘后回执前取消，接收端计入已保存，发送端报告首项结果未明', () async {
    final saved = <int>[];
    final code = await rx.listenBatch(local,
        accept: (_) async => dest,
        onSaved: (i) {
          saved.add(i);
          rx.cancel();
        });
    await failure(code, saved: 1, confirmed: 0, uncertain: true);
    expect(saved, [0]);
    checkFirstOnly();
  });

  // 附近模式仅通过 127.0.0.1 单播测试，绝不向真实网络发公告。
  for (final approve in [false, true]) {
    test('附近批量一次双向核对，发送端${approve ? "同意后展示整份清单" : "拒绝则不展示清单"}', () async {
      final socket = await RawDatagramSocket.bind(local, 0);
      final port = socket.port;
      final closed = socket.drain<void>();
      socket.close();
      await closed;
      final nearRx = NearbyTransfer.loopback(port),
          nearTx = NearbyTransfer.loopback(port);
      addTearDown(nearRx.cancel);
      addTearDown(nearTx.cancel);
      final events =
          StreamIterator(NearbyTransfer.discover(loopbackPort: port));
      final inputs = <String>[], outputs = <String>[];
      final shown = <int>[];
      late NearbyPeer peer;
      try {
        expect(await events.moveNext().timeout(limit), isTrue);
        expect(events.current, isEmpty);
        await nearRx.advertiseBatch(local, verify: (code) async {
          inputs.add(code);
          return true;
        }, accept: (offers) async {
          shown.add(offers.length);
          return dest;
        });
        expect(await events.moveNext().timeout(limit), isTrue);
        peer = events.current.single;
        expect(peer.address, local);
      } finally {
        await events.cancel();
      }
      final sent = nearTx.sendNearbyBatch(peer, files, verify: (code) async {
        outputs.add(code);
        return approve;
      });
      if (approve) {
        await sent.timeout(limit);
        expect(await nearRx.receivedBatch, hasLength(names.length));
        expect(shown, [3]);
        for (var i = 0; i < names.length; i++) {
          expect(result(i).readAsBytesSync(), bytes[i]);
        }
      } else {
        await Future.wait([
          expectLater(sent, failed(0)),
          expectLater(nearRx.receivedBatch, failed(0))
        ]).timeout(limit);
        expect(shown, isEmpty);
        expect(dest.listSync(), isEmpty);
      }
      expect(outputs, hasLength(1));
      expect(inputs, outputs);
    });
  }
}
