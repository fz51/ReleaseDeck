import 'dart:async';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_transfer_stream.dart';
import 'package:releasedeck/server_files.dart';

const _block = 16 * 1024;
const _window = 8 * _block;

Uint8List _data(int length) => Uint8List.fromList(List.generate(
    length, (i) => (i * 37 + (i >> 8) * 19 + (i >> 16) * 41 + 11) % 251));

class _Read {
  _Read(this.offset, this.length);
  final int offset, length;
  final done = Completer<Uint8List>();
}

// Each synchronously submitted batch completes in reverse order, without wall
// clock sleeps or networking. Following short-read requests use the same queue.
class _Source {
  _Source(this.bytes, this.size, {this.shortReads = false});
  final Uint8List bytes;
  final int size;
  final bool shortReads;
  final calls = <_Read>[];
  final completed = <int>[];
  final _pending = <_Read>[];
  bool _scheduled = false;
  int active = 0, peak = 0;
  void Function(_Read)? onRead;
  Uint8List Function(_Read)? answer;

  Future<Uint8List> read(int offset, int length) {
    expect(offset, inInclusiveRange(0, size));
    expect(length, inInclusiveRange(1, _block));
    if (offset == size) {
      expect(length, 1, reason: '声明范围之后仅做一次单字节 EOF 检查');
    } else {
      expect(offset + length, lessThanOrEqualTo(size));
    }
    final call = _Read(offset, length);
    calls.add(call);
    _pending.add(call);
    active++;
    peak = active > peak ? active : peak;
    expect(active, lessThanOrEqualTo(8), reason: '未完成读取不能超过8个');
    onRead?.call(call);
    if (!_scheduled) {
      _scheduled = true;
      scheduleMicrotask(() {
        _scheduled = false;
        final group = _pending.reversed.toList();
        _pending.clear();
        for (final call in group) {
          completed.add(call.offset);
          if (answer != null) {
            call.done.complete(answer!(call));
            continue;
          }
          var count = call.offset >= bytes.length
              ? 0
              : min(call.length, bytes.length - call.offset);
          if (shortReads) count = min(count, 4093);
          call.done.complete(Uint8List.fromList(
              bytes.sublist(call.offset, call.offset + count)));
        }
      });
    }
    return call.done.future.whenComplete(() => active--);
  }

  int get eofReads => calls.where((call) => call.offset == size).length;
}

class _Stopped implements Exception {
  const _Stopped();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('乱序8路读取按原始偏移写入，每窗完成后累计进度且实际Go摘要与SHA256一致', () async {
    final bytes = _data(3 * _window + 37);
    final source = _Source(bytes, bytes.length);
    final output = BytesBuilder();
    final updates = <int>[];
    var writing = false;
    source.onRead = (_) {
      expect(writing, isFalse, reason: '上一窗写入未确认时不可读取下一窗');
    };
    final digest = await receiveSftpStream(
        size: bytes.length,
        read: source.read,
        write: (chunk) async {
          expect(writing, isFalse);
          expect(chunk.length, inInclusiveRange(1, _window));
          writing = true;
          final frozen = Uint8List.fromList(chunk);
          await Future<void>.value();
          expect(chunk, orderedEquals(frozen), reason: '等待写确认期间缓冲不得被复用');
          output.add(chunk);
          writing = false;
        },
        check: () {},
        progress: (done) {
          expect(writing, isFalse);
          expect(done, output.length);
          expect(done,
              updates.isEmpty ? greaterThan(0) : greaterThan(updates.last));
          updates.add(done);
        });
    expect(source.peak, 8);
    expect(source.completed.take(8),
        orderedEquals([for (var i = 7; i >= 0; i--) i * _block]));
    expect(source.eofReads, 1);
    expect(source.active, 0);
    expect(updates, [_window, 2 * _window, 3 * _window, bytes.length]);
    expect(output.takeBytes(), orderedEquals(bytes));
    expect(digest, sha256.convert(bytes).toString());
  });

  test('多次合法短读补足各自范围，乱序补读仍无重复、缺口或跨窗串接', () async {
    final bytes = _data(2 * _window + 257);
    final source = _Source(bytes, bytes.length, shortReads: true);
    final output = BytesBuilder();
    final progress = <int>[];
    final digest = await receiveSftpStream(
        size: bytes.length,
        read: source.read,
        write: (chunk) async => output.add(chunk),
        check: () {},
        progress: progress.add);
    expect(source.calls.length, greaterThan(17));
    expect(source.calls.any((call) => call.offset % _block != 0), isTrue);
    expect(source.peak, lessThanOrEqualTo(8));
    expect(source.eofReads, 1);
    expect(source.active, 0);
    expect(progress, [_window, 2 * _window, bytes.length]);
    expect(output.takeBytes(), orderedEquals(bytes));
    expect(digest, sha256.convert(bytes).toString());
  });

  test('写确认被挂起时没有下一窗读取或进度，释放后才继续', () async {
    final bytes = _data(_window + 19);
    final source = _Source(bytes, bytes.length);
    final entered = Completer<void>(), release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    final output = BytesBuilder();
    final progress = <int>[];
    var writes = 0;
    source.onRead = (call) {
      if (!release.isCompleted) {
        expect(call.offset, lessThan(_window), reason: '不能预读未确认写入之后的窗口');
      }
    };
    final work = receiveSftpStream(
        size: bytes.length,
        read: source.read,
        write: (chunk) async {
          if (writes++ == 0) {
            entered.complete();
            await release.future;
          }
          output.add(chunk);
        },
        check: () {},
        progress: progress.add);
    await entered.future.timeout(const Duration(seconds: 5));
    await Future<void>.value();
    expect(source.calls, hasLength(8));
    expect(progress, isEmpty);
    expect(output.length, 0);
    release.complete();
    expect(await work, sha256.convert(bytes).toString());
    expect(output.takeBytes(), orderedEquals(bytes));
    expect(progress, [_window, bytes.length]);
    expect(source.eofReads, 1);
  });

  for (final mode in ['overlong', 'truncated', 'trailing', 'overlong-eof']) {
    test('$mode 返回拒绝摘要，额外内容不写入，失败窗口不报完成进度', () async {
      const size = _window + 19;
      final payload = _data(size + (mode == 'trailing' ? 1 : 0));
      final source = _Source(
          mode == 'truncated'
              ? Uint8List.sublistView(payload, 0, size - 3)
              : payload,
          size);
      if (mode == 'overlong' || mode == 'overlong-eof') {
        source.answer = (call) {
          if (mode == 'overlong' && call.offset == 0 ||
              mode == 'overlong-eof' && call.offset == size) {
            return Uint8List(call.length + 1);
          }
          final count = call.offset >= payload.length
              ? 0
              : min(call.length, payload.length - call.offset);
          return Uint8List.fromList(
              payload.sublist(call.offset, call.offset + count));
        };
      }
      final output = BytesBuilder();
      final progress = <int>[];
      await expectLater(
          receiveSftpStream(
              size: size,
              read: source.read,
              write: (chunk) async => output.add(chunk),
              check: () {},
              progress: progress.add),
          throwsA(isA<ServerTransferFailure>()));
      await Future<void>.delayed(Duration.zero);
      expect(source.active, 0);
      if (mode == 'overlong') {
        expect(output.length, 0);
        expect(progress, isEmpty);
        expect(source.eofReads, 0);
      } else if (mode == 'truncated') {
        expect(output.length, _window);
        expect(progress, [_window]);
        expect(source.eofReads, 0);
      } else {
        final saved = output.takeBytes();
        expect(saved.length, lessThanOrEqualTo(size));
        expect(saved, orderedEquals(payload.sublist(0, saved.length)));
        expect(progress.every((n) => n == _window || n == size), isTrue);
        expect(progress.isEmpty ? 0 : progress.last, saved.length);
        expect(source.eofReads, 1);
      }
    });
  }

  test('零长度只检查一次EOF，返回标准空内容SHA256', () async {
    final source = _Source(Uint8List(0), 0);
    final progress = <int>[];
    var writes = 0;
    final digest = await receiveSftpStream(
        size: 0,
        read: source.read,
        write: (chunk) async {
          expect(chunk, isEmpty);
          writes++;
        },
        check: () {},
        progress: progress.add);
    expect(digest, sha256.convert(const <int>[]).toString());
    expect(writes, lessThanOrEqualTo(1));
    expect(source.calls, hasLength(1));
    expect(source.eofReads, 1);
    expect(progress.length, lessThanOrEqualTo(1));
    expect(progress.every((value) => value == 0), isTrue);
  });

  for (final phase in ['before', 'read', 'write', 'progress', 'eof']) {
    test('$phase 阶段check抛原异常，停止后不再发读请求或交付摘要', () async {
      const marker = _Stopped();
      final bytes = _data(phase == 'eof' ? 17 : 2 * _window + 17);
      final source = _Source(bytes, bytes.length);
      final progress = <int>[];
      var stopped = phase == 'before';
      int? atStop;
      var writes = 0;
      source.onRead = (call) {
        if (phase == 'read' || phase == 'eof' && call.offset == bytes.length) {
          stopped = true;
        }
      };
      await expectLater(
          receiveSftpStream(
              size: bytes.length,
              read: source.read,
              write: (_) async {
                writes++;
                if (phase == 'write') stopped = true;
              },
              check: () {
                if (stopped) {
                  atStop ??= source.calls.length;
                  throw marker;
                }
              },
              progress: (done) {
                progress.add(done);
                if (phase == 'progress') stopped = true;
              }),
          throwsA(same(marker)));
      await Future<void>.delayed(Duration.zero);
      expect(atStop, isNotNull);
      expect(source.calls.length, atStop, reason: 'check抛出后不能再续读，包括短读和EOF');
      expect(source.active, 0);
      if (phase == 'before') {
        expect(source.calls, isEmpty);
        expect(writes, 0);
        expect(progress, isEmpty);
      } else if (phase == 'read') {
        expect(writes, 0);
        expect(progress, isEmpty);
      } else if (phase == 'write') {
        expect(writes, 1);
        expect(progress, isEmpty);
      } else if (phase == 'progress') {
        expect(writes, 1);
        expect(progress, [_window]);
      }
    });
  }

  test('写入失败不报进度或读取下一窗，结束后独立调用仍能完成核验', () async {
    final bytes = _data(2 * _window + 9);
    final source = _Source(bytes, bytes.length);
    final progress = <int>[];
    var writes = 0;
    await expectLater(
        receiveSftpStream(
            size: bytes.length,
            read: source.read,
            write: (_) async {
              writes++;
              throw const ServerTransferFailure('合成写入失败。');
            },
            check: () {},
            progress: progress.add),
        throwsA(isA<ServerTransferFailure>()));
    expect(writes, 1);
    expect(progress, isEmpty);
    expect(source.calls, hasLength(8));
    expect(source.eofReads, 0);
    expect(source.active, 0);
    final fresh = _Source(_data(19), 19);
    final output = BytesBuilder();
    final digest = await receiveSftpStream(
        size: 19,
        read: fresh.read,
        write: (chunk) async => output.add(chunk),
        check: () {},
        progress: (_) {});
    expect(output.takeBytes(), orderedEquals(_data(19)));
    expect(digest, sha256.convert(_data(19)).toString());
  });
}
