import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deployment_upload.dart';
import 'package:releasedeck/private_workspace.dart';
import 'package:releasedeck/transport_failure.dart';

const _window = 128 * 1024;
const _batch = 512 * 1024;
final _rejected = throwsA(isA<TransportFailure>());

Uint8List _data(int size) {
  final bytes = Uint8List(size);
  for (var i = 0; i < size; i++) {
    bytes[i] = (i * 37 + (i >> 9) + (i >> 17)) % 251;
  }
  return bytes;
}

void main() {
  late File file;
  setUp(() {
    final root = privateWorkspace(Directory.systemTemp, 'rd-deploy-upload-');
    addTearDown(() => root.delete(recursive: true));
    file = File.fromUri(root.uri.resolve('artifact.bin'));
  });

  test('发布上传 · 真实 Go 流式摘要逐字节对应写入内容，进度只统计已确认的数据', () async {
    for (final size in [
      1,
      _window - 1,
      _window,
      _window + 1,
      _batch - 1,
      _batch,
      _batch + 1,
      3 * _batch + 71,
    ]) {
      final data = _data(size);
      await file.writeAsBytes(data, flush: true);
      final received = BytesBuilder();
      final confirmed = <double>[], progress = <double>[];
      var writing = false;
      final digest = await uploadVerifiedBytes(
          file: file,
          expectedSize: size,
          write: (chunk, offset) async {
            expect(writing, isFalse);
            expect(offset, received.length);
            expect(chunk.length, inInclusiveRange(1, _batch));
            writing = true;
            await Future<void>.delayed(Duration.zero);
            received.add(chunk);
            confirmed.add(received.length / size);
            writing = false;
          },
          progress: (value) {
            expect(writing, isFalse);
            expect(value, received.length / size);
            progress.add(value);
          });
      final uploaded = received.takeBytes();
      expect(listEquals(uploaded, data), isTrue, reason: '长度 $size');
      expect(digest, sha256.convert(uploaded).toString());
      expect(progress, confirmed);
      expect(progress.last, 1.0);
      expect(listEquals(await file.readAsBytes(), data), isTrue);
    }
  });

  test('发布上传 · 空文件和长度不符在首次写入前拒绝', () async {
    var writes = 0;
    final progress = <double>[];
    for (final (size, expected) in [
      (0, 0),
      (1, 0),
      (1, -1),
      (1, 2),
      (2, 1),
      (1, (1 << 31) + 1)
    ]) {
      await file.writeAsBytes(_data(size), flush: true);
      await expectLater(
          uploadVerifiedBytes(
              file: file,
              expectedSize: expected,
              write: (_, __) async {
                writes++;
              },
              progress: progress.add),
          _rejected);
    }
    expect(writes, 0);
    expect(progress, isEmpty);
  });

  test('发布上传 · 选取后认证期间等长改写时拒绝首次写入', () async {
    final data = _data(_window + 1);
    await file.writeAsBytes(data, flush: true);
    await file.setLastModified(DateTime.utc(2021));
    final selected = await deploymentUploadSource(file);
    data[0] ^= 1;
    await file.writeAsBytes(data, flush: true);
    await file.setLastModified(DateTime.utc(2024));
    var writes = 0;
    final progress = <double>[];
    await expectLater(
        uploadVerifiedBytes(
            file: file,
            expectedSize: data.length,
            selected: selected,
            write: (_, __) async {
              writes++;
            },
            progress: progress.add),
        _rejected);
    expect(writes, 0);
    expect(progress, isEmpty);
  });

  for (final change in ['追加', '截断', '等长改写', '等长替换']) {
    test('发布上传 · 首批写入期间源文件$change，禁止返回摘要', () async {
      final data = _data(2 * _batch + 17);
      await file.writeAsBytes(data, flush: true);
      // 分离时间戳，不靠延时或文件系统的亚秒精度来辨认同长度修改。
      await file.setLastModified(DateTime.utc(2021));
      var changed = false;
      await expectLater(
          uploadVerifiedBytes(
              file: file,
              expectedSize: data.length,
              write: (chunk, offset) async {
                if (offset != 0) return;
                switch (change) {
                  case '追加':
                    await file
                        .writeAsBytes([1], mode: FileMode.append, flush: true);
                  case '截断':
                    await file.writeAsBytes([1], flush: true);
                  case '等长改写':
                  case '等长替换':
                    final target = change == '等长改写'
                        ? file
                        : File.fromUri(file.parent.uri.resolve('other.bin'));
                    data[0] ^= 1;
                    data[data.length - 1] ^= 1;
                    await target.writeAsBytes(data, flush: true);
                    await target.setLastModified(DateTime.utc(2024));
                    if (change == '等长替换') await target.rename(file.path);
                }
                changed = true;
              }),
          _rejected);
      expect(changed, isTrue);
      if (change.startsWith('等长')) {
        expect(listEquals(await file.readAsBytes(), data), isTrue);
      }
    }, skip: change == '等长替换' && Platform.isWindows);
  }

  for (final immediate in [true, false]) {
    test('发布上传 · ${immediate ? "首批同步" : "第二批异步"}写入失败不报告未确认进度', () async {
      const size = 2 * _batch + 33;
      await file.writeAsBytes(_data(size));
      const failure = TransportFailure('测试写入失败');
      final offsets = <int>[];
      final progress = <double>[];
      var first = 0;
      await expectLater(
          uploadVerifiedBytes(
              file: file,
              expectedSize: size,
              write: (chunk, offset) {
                offsets.add(offset);
                if (immediate) throw failure;
                if (offset == 0) {
                  first = chunk.length;
                  return Future<void>.value();
                }
                return Future<void>.delayed(Duration.zero, () => throw failure);
              },
              progress: progress.add),
          _rejected);
      expect(offsets, immediate ? [0] : [0, first]);
      expect(progress, immediate ? isEmpty : equals([first / size]));
    });
  }

  for (final phase in ['开始前', '写入等待中', '首次进度回调后']) {
    test('发布上传 · $phase 断线，不继续下批或交付摘要', () async {
      const size = 2 * _batch + 1;
      await file.writeAsBytes(_data(size));
      var active = phase != '开始前', interrupted = false;
      var writes = 0;
      final progress = <double>[];
      await expectLater(
          uploadVerifiedBytes(
              file: file,
              expectedSize: size,
              ensureActive: () {
                if (!active) {
                  interrupted = true;
                  throw const TransportFailure('测试已断线');
                }
              },
              write: (_, __) async {
                writes++;
                await Future<void>.delayed(Duration.zero);
                if (phase == '写入等待中') active = false;
              },
              progress: (value) {
                progress.add(value);
                if (phase == '首次进度回调后') active = false;
              }),
          _rejected);
      expect(interrupted, isTrue);
      expect(writes, phase == '开始前' ? 0 : 1);
      expect(progress, phase == '首次进度回调后' ? hasLength(1) : isEmpty);
    });
  }

  test('发布上传 · 随包核心不可用时没有 Dart 降级摘要，下次独立调用仍可用', () async {
    final data = _data(_window + 1);
    await file.writeAsBytes(data);
    var writes = 0;
    final progress = <double>[];
    Future<String> upload() => uploadVerifiedBytes(
        file: file,
        expectedSize: data.length,
        write: (_, __) async {
          writes++;
        },
        progress: progress.add);
    // 与 CoreStreamDigest 的测试相同，只拦截本次调用中测试核心的 lstat。
    // 其他路径交给外层 Zone，不改全局 IOOverrides 和实际核心文件。
    final owner = Zone.current;
    final binary = File(Platform.isWindows
            ? '.dart_tool/rd-test-core/ReleaseDeckCore.exe'
            : '.dart_tool/rd-test-core/ReleaseDeckCore')
        .absolute
        .path;
    var blocked = false;
    await expectLater(
        IOOverrides.runZoned(upload, fseGetType: (path, follow) async {
          if (path == binary && !follow) {
            blocked = true;
            return FileSystemEntityType.notFound;
          }
          return owner
              .run(() => FileSystemEntity.type(path, followLinks: follow));
        }),
        _rejected);
    expect(blocked, isTrue);
    expect(writes, 0);
    expect(progress, isEmpty);
    expect(await upload(), sha256.convert(data).toString());
    expect(writes, greaterThan(0));
    expect(progress.last, 1.0);
  });
}
