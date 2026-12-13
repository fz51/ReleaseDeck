import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_transfer.dart';

// Keep real files, reads, transport, crypto and acknowledgements. Only control
// the exact instant when another process would replace a just-closed source.
class _ObservedSource implements File {
  _ObservedSource(this.file, this.closed);
  final File file;
  final Future<void> Function() closed;

  @override
  File get absolute => this;
  @override
  String get path => file.path;
  @override
  Uri get uri => file.uri;
  @override
  Future<FileStat> stat() => file.stat();
  @override
  FileStat statSync() => file.statSync();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    expect(mode, FileMode.read);
    return _Handle(await file.open(mode: mode), closed);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Handle implements RandomAccessFile {
  _Handle(this.inner, this.closed);
  final RandomAccessFile inner;
  final Future<void> Function() closed;

  @override
  Future<int> length() => inner.length();
  @override
  Future<Uint8List> read(int bytes) => inner.read(bytes);
  @override
  Future<void> close() async {
    await inner.close();
    await closed();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final size in [223, 131073]) {
    test('已确认最后一帧但关闭源文件时等长替换 · $size 字节不发保存请求', () async {
      final root = await Directory.systemTemp.createTemp('rd-last-ack-');
      addTearDown(() => root.delete(recursive: true));
      final file = File.fromUri(root.absolute.uri.resolve('sample.bin'));
      final data = Uint8List(size)..[0] = 45;
      await file.writeAsBytes(data, flush: true);
      final before = await file.lastModified();
      final inbox = await root.createTemp('receive-');
      final tx = DirectTransfer(), rx = DirectTransfer();
      addTearDown(tx.cancel);
      addTearDown(rx.cancel);
      var sent = 0, received = 0, closed = 0, saved = 0;
      final code = await rx.listenBatch(InternetAddress.loopbackIPv4,
          accept: (_) async => inbox,
          onProgress: (_, n, __) => received = n,
          onSaved: (_) => saved++);
      final observed = _ObservedSource(file, () async {
        expect(sent, size);
        expect(received, size);
        data[size - 1] ^= 1;
        await file.writeAsBytes(data, flush: true);
        await file.setLastModified(before.add(const Duration(seconds: 3)));
        closed++;
      });
      final sentResult = tx.sendBatch(code, [observed],
          onProgress: (_, n, __) => sent = n, onSaved: (_) => saved++);
      final failure = isA<BatchTransferFailure>()
          .having((e) => e.uncertain, '保存请求已写出', isFalse)
          .having((e) => e.completed, '成功件数', 0);
      await Future.wait([
        expectLater(sentResult,
            throwsA(failure.having((e) => e.message, '原因', contains('变化')))),
        expectLater(rx.receivedBatch, throwsA(failure)),
      ]);
      expect(closed, 1);
      expect(await file.length(), size);
      expect(saved, 0);
      expect(inbox.listSync(), isEmpty);
    });
  }
}
