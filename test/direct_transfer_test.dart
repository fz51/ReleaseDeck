import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:releasedeck/release_manifest.dart';

void main() {
  final local = InternetAddress.loopbackIPv4;
  final failure = throwsA(isA<TransferFailure>());
  late Directory work, saved;
  late File source;
  late DirectTransfer sender, receiver;
  final payload = Uint8List.fromList(List.generate(180001, (i) => i % 256));
  const name = '验收 版本.bin';
  File destination() => File('${saved.path}/$name');
  setUp(() async {
    work = await Directory.systemTemp.createTemp('rd-transfer-test-');
    addTearDown(() => work.delete(recursive: true));
    saved = await Directory('${work.path}/receive').create();
    source = await File('${work.path}/$name').writeAsBytes(payload);
    sender = DirectTransfer();
    receiver = DirectTransfer();
    addTearDown(sender.cancel);
    addTearDown(receiver.cancel);
  });

  Future<void> failed(String code) async {
    await Future.wait([
      expectLater(receiver.received, failure),
      expectLater(sender.send(code, source), failure)
    ]).timeout(const Duration(seconds: 10));
  }

  test('真实 TCP 回环只在接收确认后发送，核对元数据、进度、文件及保存回执', () async {
    final incoming = Completer<TransferOffer>();
    final confirm = Completer<Directory?>();
    final sent = <int>[], got = <int>[];
    final code = await receiver.listen(local,
        accept: (offer) {
          incoming.complete(offer);
          return confirm.future;
        },
        onProgress: (n, total) => got.add(n));
    final outgoing =
        sender.send(code, source, onProgress: (n, total) => sent.add(n));
    final info = await incoming.future.timeout(const Duration(seconds: 5));
    expect(info.name, name);
    expect(info.peer, '127.0.0.1');
    expect(info.size, payload.length);
    expect(info.sha256, sha256.convert(payload).toString());
    expect(sent, isEmpty);
    expect(got, isEmpty);
    expect(saved.listSync(), isEmpty);
    confirm.complete(saved);
    await outgoing;
    final result = await receiver.received;
    expect(result.path, destination().path);
    expect(await result.readAsBytes(), orderedEquals(payload));
    expect(sent.last, payload.length);
    expect(got, sent);
    expect(got.length, greaterThan(1));
    await expectLater(
        receiver.listen(local, accept: (_) async => saved), failure);
    await expectLater(DirectTransfer().send(code, source), failure);
  });

  test('离线发布包经直传到另一端，在删除原包后仍可按清单导入', () async {
    final input = File('test/fixtures/site-v1.zip');
    final item = await ReleaseItem.fromFile('web', 'v1', input);
    final plan = ReleaseManifest(
        project: '离线验收', projectId: 'e' * 64, version: 'v1', items: [item]);
    final bundle = File('${work.path}/site.rdbundle');
    await ReleaseBundle.write(bundle, plan, {'web': input});
    final code = await receiver.listen(local, accept: (_) async => saved);
    await sender.send(code, bundle);
    await bundle.delete();
    final output = await ReleaseBundle.open(await receiver.received);
    addTearDown(output.close);
    expect(output.manifest.digest, plan.digest);
    expect(await output.files['web']!.readAsBytes(), await input.readAsBytes());
  });

  test('拒绝接收不发送正文，不产生落盘文件', () async {
    final code = await receiver.listen(local, accept: (_) async => null);
    await failed(code);
    expect(saved.listSync(), isEmpty);
  });

  test('错误密钥无法提交文件信息，不弹出接收确认', () async {
    var asked = false;
    final code = await receiver.listen(local, accept: (_) async {
      asked = true;
      return saved;
    });
    final altered = code.replaceRange(24, 25, code[24] == 'A' ? 'B' : 'A');
    await failed(altered);
    expect(asked, isFalse);
    expect(saved.listSync(), isEmpty);
  });

  test('接收前已有同名文件，不覆盖也不写入临时文件', () async {
    await destination().writeAsString('保留');
    final code = await receiver.listen(local, accept: (_) async => saved);
    await failed(code);
    expect(await destination().readAsString(), '保留');
    expect(saved.listSync(), hasLength(1));
  });

  test('传输中出现同名文件也不覆盖并清理残留', () async {
    final code = await receiver.listen(local,
        accept: (_) async => saved,
        onProgress: (n, total) {
          if (!destination().existsSync()) {
            destination().writeAsStringSync('保留');
          }
        });
    await failed(code);
    expect(await destination().readAsString(), '保留');
    expect(saved.listSync(), hasLength(1));
  });

  test('确认前等长修改首块，无任何正文抵达接收方', () async {
    final received = <int>[];
    final code = await receiver.listen(local,
        accept: (_) async {
          await source.writeAsBytes(Uint8List(payload.length));
          return saved;
        },
        onProgress: (n, _) => received.add(n));
    await failed(code);
    expect(received, isEmpty);
    expect(saved.listSync(), isEmpty);
  });

  test('第一块确认前更改下一块，接收端只见到原第一块', () async {
    final received = <int>[];
    final code = await receiver.listen(local,
        accept: (_) async => saved,
        onProgress: (n, _) {
          received.add(n);
          if (received.length == 1) {
            final changed = Uint8List.fromList(payload);
            changed[n] ^= 1;
            source.writeAsBytesSync(changed, flush: true);
          }
        });
    await failed(code);
    expect(received, [64 * 1024]);
    expect(saved.listSync(), isEmpty);
  });

  File pending() => File('${saved.listSync().single.path}/payload');

  test('落盘后等长篡改，拒绝发布损坏文件和发送成功回执', () async {
    var changed = false;
    final code = await receiver.listen(local,
        accept: (_) async => saved,
        onProgress: (n, total) {
          if (n != total) return;
          pending().writeAsBytesSync(Uint8List(payload.length), flush: true);
          changed = true;
        });
    await failed(code);
    expect(changed, isTrue);
    expect(saved.listSync(), isEmpty);
  });

  test('落盘复核时取消，不发布文件也不留临时内容', () async {
    final owner = Zone.current;
    var cancelled = false;
    final code = await IOOverrides.runZoned(
        () => receiver.listen(local, accept: (_) async => saved),
        // 只注入写入完成后的同步 stat。Dart 3.2 的默认 IOOverrides
        // 异步类型查询会误报已有核心不存在，因此保留原区域的真实实现。
        fseGetType: (path, follow) =>
            owner.run(() => FileSystemEntity.type(path, followLinks: follow)),
        statSync: (path) {
          // 已关闭写入句柄，第一次检查临时文件大小后，在异步重读期间取消。
          if (!cancelled && path.endsWith('/payload')) {
            cancelled = true;
            scheduleMicrotask(receiver.cancel);
          }
          return owner.run(() => FileStat.statSync(path));
        });
    await failed(code);
    expect(cancelled, isTrue);
    expect(saved.listSync(), isEmpty);
  });

  test('临时文件换成内容相同的符号链接也不交付或修改外部文件权限', () async {
    final before = source.statSync();
    var replaced = false;
    final code = await receiver.listen(local,
        accept: (_) async => saved,
        onProgress: (n, total) {
          if (n != total) return;
          final file = pending();
          file.deleteSync();
          Link(file.path).createSync(source.path);
          replaced = true;
        });
    await failed(code);
    expect(replaced, isTrue);
    expect(saved.listSync(), isEmpty);
    expect(await source.readAsBytes(), orderedEquals(payload));
    expect(source.statSync().mode, before.mode);
  }, skip: Platform.isWindows);

  test('拒绝带尾斜线的目录链接', () async {
    final link = await Link('${work.path}/redirect').create(saved.path);
    final code = await receiver.listen(local,
        accept: (_) async => Directory('${link.path}/'));
    await failed(code);
    expect(saved.listSync(), isEmpty);
  }, skip: Platform.isWindows);

  test('发布前出现同名链接不替换也不跟随', () async {
    final target = await File('${work.path}/keep').writeAsString('保留');
    final code = await receiver.listen(local,
        accept: (_) async => saved,
        onProgress: (n, total) {
          if (n == total) Link(destination().path).createSync(target.path);
        });
    await failed(code);
    expect(await Link(destination().path).target(), target.path);
    expect(await target.readAsString(), '保留');
    expect(saved.listSync(), hasLength(1));
  }, skip: Platform.isWindows);

  test('配对过期和等待连接时取消均关闭监听', () async {
    final timed =
        DirectTransfer(pairingTimeout: const Duration(milliseconds: 60));
    addTearDown(timed.cancel);
    final code = await timed.listen(local, accept: (_) async => saved);
    await expectLater(
        timed.received.timeout(const Duration(seconds: 2)), failure);
    await expectLater(sender.send(code, source), failure);
    await receiver.listen(local, accept: (_) async => saved);
    receiver.cancel();
    await expectLater(
        receiver.received.timeout(const Duration(seconds: 2)), failure);
  });

  test('等待接收确认时取消，无需继续等选择目录', () async {
    final blocked = Completer<Directory?>();
    final code = await receiver.listen(local, accept: (_) {
      receiver.cancel();
      return blocked.future;
    });
    await failed(code);
    blocked.complete(saved);
    expect(saved.listSync(), isEmpty);
  });

  test('双向传输中主动取消，都能及时结束且不保留残留文件', () async {
    for (var i = 0; i < 8; i++) {
      final rx = DirectTransfer(), tx = DirectTransfer();
      addTearDown(rx.cancel);
      addTearDown(tx.cancel);
      final code = await rx.listen(local,
          accept: (_) async => saved,
          onProgress: (n, total) {
            if (i.isEven) rx.cancel();
          });
      await Future.wait([
        expectLater(rx.received.timeout(const Duration(seconds: 5)), failure),
        expectLater(
            tx.send(code, source, onProgress: (n, total) {
              if (i.isOdd) tx.cancel();
            }).timeout(const Duration(seconds: 5)),
            failure),
      ]);
      expect(saved.listSync(), isEmpty);
    }
  });

  test('拒绝超长数据帧，未认证时不弹出确认', () async {
    var asked = false;
    final code = await receiver.listen(local, accept: (_) async {
      asked = true;
      return saved;
    });
    final bytes = base64Url.decode('${code.substring(4)}=');
    final port = bytes[4] * 256 + bytes[5];
    final peer = await Socket.connect(local, port);
    addTearDown(peer.destroy);
    peer.add([...Uint8List(32), 255, 255, 255, 255]);
    await peer.flush();
    await expectLater(
        receiver.received.timeout(const Duration(seconds: 3)), failure);
    expect(asked, isFalse);
    expect(saved.listSync(), isEmpty);
  });

  test('拒绝任意接口监听、无效配对码、空文件和不安全名称', () async {
    await expectLater(
        receiver.listen(InternetAddress.anyIPv4, accept: (_) async => saved),
        failure);
    for (final invalid in [
      'missing',
      'ftp://example.invalid',
      'RD1-${'A' * 51}'
    ]) {
      await expectLater(DirectTransfer().send(invalid, source), failure);
    }
    final safe = DirectTransfer();
    addTearDown(safe.cancel);
    final code = await safe.listen(local, accept: (_) async => saved);
    final hidden = await File('${work.path}/.bad').writeAsString('test');
    await expectLater(DirectTransfer().send(code, hidden), failure);
    await source.writeAsBytes([]);
    await expectLater(sender.send(code, source), failure);
    safe.cancel();
    await expectLater(safe.received, failure);
  });
}
