import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_engine.dart';

final _cancelled = isA<FormatException>()
    .having((error) => error.message, 'message', '操作已取消')
    .having((error) => error.source, 'source', isNull);

Future<Directory> _workspace() async {
  final dir = await Directory.systemTemp.createTemp('rd-segments-test-');
  addTearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });
  return dir;
}

Future<File> _sample(Directory dir, String name, List<int> data) =>
    File.fromUri(dir.uri.resolve(name)).writeAsBytes(data, flush: true);

Map<String, Object> _reply() => {
      'v': 1,
      'ok': true,
      'sha256': sha256.convert([7]).toString(),
      'size': 1,
      'segments': base64.encode(sha256.convert([7]).bytes),
    };

// 独立临时工作目录下的固定测试核心，不替换真实构建产物或使用真实配置。
// 每个测试收尾后恢复 cwd；本文件中的测试顺序运行，不并发改变进程 cwd。
Future<void> _fakeCore(
    String program, Future<void> Function(Directory dir) check) async {
  final previous = Directory.current;
  final dir = await _workspace();
  final binDir =
      await Directory.fromUri(dir.uri.resolve('.dart_tool/rd-test-core/'))
          .create(recursive: true);
  final binary = File.fromUri(binDir.uri.resolve('ReleaseDeckCore'));
  await binary.writeAsString('#!/usr/bin/python3\n$program');
  final chmod = await Process.run('/bin/chmod', ['700', binary.path]);
  expect(chmod.exitCode, 0);
  Directory.current = dir;
  try {
    await check(dir);
  } finally {
    Directory.current = previous;
  }
}

Future<int> _started(Directory dir, String name) async {
  final marker = File.fromUri(dir.uri.resolve('.dart_tool/rd-test-core/$name'));
  final watch = Stopwatch()..start();
  while (true) {
    if (await marker.exists()) {
      final pid = int.tryParse(await marker.readAsString());
      if (pid != null) return pid;
    }
    if (watch.elapsed > const Duration(seconds: 5)) {
      fail('测试子进程未报告启动');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ffi in [false, true]) {
    final label = ffi ? 'FFI' : '进程';
    ReleaseCore engine() => ffi ? ReleaseCore.ffiTest : ReleaseCore.instance;
    test('$label · 整包与连续 2MiB 原始块摘要，短末段不补零也不受流分块影响', () async {
      final dir = await _workspace();
      const block = CoreSegments.segmentSize;
      expect(block, 2097152);
      final file = File('${dir.path}/中文 #1 %2e.bin');
      for (final size in [1, block - 1, block, block + 19, 2 * block + 3]) {
        final bytes = Uint8List.fromList(
            List<int>.generate(size, (i) => (i * 17 + i ~/ 65536) & 255));
        await file.writeAsBytes(bytes, flush: true);
        final result = await engine().segments(file, size);
        final count = (size + block - 1) ~/ block;
        expect(result.sha256, sha256.convert(bytes).toString());
        expect(result.count, count);
        for (var i = 0; i < count; i++) {
          final end = (i + 1) * block < size ? (i + 1) * block : size;
          final expected =
              sha256.convert(bytes.sublist(i * block, end)).toString();
          expect(result.digestAt(i), expected);
          expect(result.digestAt(i), expected); // 读取不会消耗或修改结果。
        }
        expect(() => result.digestAt(-1), throwsRangeError);
        expect(() => result.digestAt(count), throwsRangeError);
        expect(await file.readAsBytes(), bytes);
      }
    });

    test('$label · 空文件仅 digest 接受，拒绝越界、长度不符、链接及目录且不泄露路径', () async {
      final dir = await _workspace();
      final file = await _sample(dir, 'PRIVATE-PATH.bin', []);
      expect(await engine().digest(file, 0), sha256.convert([]).toString());
      await expectLater(engine().segments(file, 0), throwsFormatException);
      await file.writeAsBytes([7]);
      for (final size in [-1, 0, 2, 2147483649]) {
        await expectLater(engine().segments(file, size), throwsFormatException);
      }
      final candidates = <File>[
        File(dir.path),
        File.fromUri(dir.uri.resolve('PRIVATE-MISSING.bin')),
      ];
      if (!Platform.isWindows) {
        final alias = await Link('${dir.path}/alias').create(file.path);
        candidates.add(File(alias.path));
      }
      for (final candidate in candidates) {
        await expectLater(
            engine().segments(candidate, 1),
            throwsA(isA<FormatException>()
                .having((error) => error.source, 'source', isNull)
                .having((error) => error.toString(), '去敏',
                    isNot(contains(dir.path)))));
      }
      expect((await engine().segments(file, 1)).count, 1);
    });

    test('$label · 已取消与错误完成的取消信号均不交付摘要，之后调用独立成功', () async {
      final dir = await _workspace();
      final file = await _sample(dir, 'cancel.bin', [7]);
      await expectLater(
          engine().segments(file, 1, cancel: Future<void>.value()),
          throwsA(_cancelled));
      final stop = Completer<void>();
      final check = expectLater(
          engine().digest(file, 1, cancel: stop.future), throwsA(_cancelled));
      stop.completeError(StateError('PRIVATE cancellation error'));
      await check;
      expect(await engine().digest(file, 1), sha256.convert([7]).toString());
    });
  }

  test('进程和 FFI · 并发文件、错误与分段结果不串用', () async {
    final dir = await _workspace();
    final files = <File>[];
    final data = <Uint8List>[];
    for (var i = 0; i < 8; i++) {
      data.add(Uint8List.fromList(List<int>.generate(
          CoreSegments.segmentSize + i + 1, (j) => (j + i * 31) & 255)));
      files.add(await _sample(dir, 'concurrent-$i.bin', data[i]));
    }
    await Future.wait(List.generate(8, (i) async {
      final core = i.isEven ? ReleaseCore.instance : ReleaseCore.ffiTest;
      await expectLater(core.segments(files[i], 1), throwsFormatException);
      final result = await core.segments(files[i], data[i].length);
      expect(result.sha256, sha256.convert(data[i]).toString());
      expect(result.count, 2);
      expect(result.digestAt(1),
          sha256.convert(data[i].sublist(CoreSegments.segmentSize)).toString());
    }));
  });

  test('进程 · 严格拒绝非规范 base64、段数、字段、摘要及超 64KiB 输出', () async {
    final valid = _reply();
    final encoded = valid['segments'] as String;
    final malformed = <String>[
      jsonEncode(
          {...valid, 'segments': encoded.substring(0, encoded.length - 1)}),
      jsonEncode({...valid, 'segments': '${encoded.substring(0, 42)}B='}),
      jsonEncode({...valid, 'segments': '${encoded.substring(0, 42)} ='}),
      jsonEncode({...valid, 'segments': base64.encode(List.filled(64, 0))}),
      jsonEncode({
        ...valid,
        'segments': base64.encode(List.filled(32, 255)).replaceAll('/', '_')
      }),
      jsonEncode(
          {...valid, 'sha256': (valid['sha256'] as String).toUpperCase()}),
      jsonEncode({...valid, 'size': 1.0}),
      jsonEncode({...valid, 'extra': 'PRIVATE FIELD'}),
      jsonEncode({...valid}..remove('segments')),
      '${jsonEncode(valid)} PRIVATE-TRAILING',
      'x' * 65537,
    ];
    for (final text in malformed) {
      await _fakeCore(
          'import sys\nsys.stdin.buffer.read()\n'
          'sys.stdout.write(${jsonEncode(text)})\n', (dir) async {
        final file = await _sample(dir, 'sample.bin', [7]);
        await expectLater(
            ReleaseCore.instance.segments(file, 1),
            throwsA(isA<FormatException>()
                .having((error) => error.source, 'source', isNull)
                .having((error) => error.toString(), '去敏',
                    isNot(contains('PRIVATE')))));
      });
    }
  }, skip: !Platform.isLinux);

  test('进程 · 已发命令取消等待实际退出，迟到旧信号不会终止新请求', () async {
    await _fakeCore('''
import json, os, sys, time
request = json.load(sys.stdin)
size = request['size']
if size > 1:
    with open('started-' + str(size), 'w') as marker:
        marker.write(str(os.getpid()))
    time.sleep(30)
response = json.loads(${jsonEncode(jsonEncode(_reply()))})
if request['op'] == 'sha256':
    response.pop('segments')
print(json.dumps(response))
''', (dir) async {
      final file = await _sample(dir, 'one.bin', [7]);
      final oldStop = Completer<void>();
      expect(await ReleaseCore.instance.digest(file, 1, cancel: oldStop.future),
          sha256.convert([7]).toString());
      // 前一调用已完成；让新请求停留在已启动的子进程内。
      final activeStop = Completer<void>();
      final pending = expectLater(
          ReleaseCore.instance.segments(file, 2, cancel: activeStop.future),
          throwsA(_cancelled));
      final pid = await _started(dir, 'started-2');
      oldStop.completeError(StateError('late PRIVATE error'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await Directory('/proc/$pid').exists(), isTrue);
      final clock = Stopwatch()..start();
      activeStop.complete();
      await pending.timeout(const Duration(seconds: 5));
      expect(clock.elapsed, lessThan(const Duration(seconds: 5)));
      expect(await Directory('/proc/$pid').exists(), isFalse);
      // 第二个旧信号也不能影响下一轮，验证回调没有复用。
      final nextStop = Completer<void>();
      final next = expectLater(
          ReleaseCore.instance.digest(file, 3, cancel: nextStop.future),
          throwsA(_cancelled));
      final nextPid = await _started(dir, 'started-3');
      nextStop.completeError(StateError('PRIVATE cancellation'));
      await next.timeout(const Duration(seconds: 5));
      expect(await Directory('/proc/$nextPid').exists(), isFalse);
    });
  }, skip: !Platform.isLinux);

  test('真实 Go 进程 · 大文件在途取消 digest 和 segments，不等待完整哈希完成', () async {
    final dir = await _workspace();
    final file = File.fromUri(dir.uri.resolve('sparse-process.bin'));
    const size = 2147483648;
    final handle = await file.open(mode: FileMode.write);
    await handle.truncate(size);
    await handle.close();
    for (final segmentMode in [false, true]) {
      final stop = Completer<void>();
      var completed = false;
      final operation = (segmentMode
              ? ReleaseCore.instance.segments(file, size, cancel: stop.future)
              : ReleaseCore.instance.digest(file, size, cancel: stop.future))
          .whenComplete(() => completed = true);
      final checked = expectLater(operation, throwsA(_cancelled));
      // 真实 Go 核心读普通稀疏文件；短延时让请求走过文件预检和启动流程。
      // 精确 PID 收尾与迟到信号行为由前面的受控进程夹具另外核对。
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(completed, isFalse);
      final clock = Stopwatch()..start();
      stop.complete();
      await checked.timeout(const Duration(seconds: 5));
      expect(clock.elapsed, lessThan(const Duration(seconds: 5)));
    }
  });

  test('真实 FFI · 在途只读取消后等原生收尾，丢弃结果并保持并发与后续调用可用', () async {
    final dir = await _workspace();
    final large = File.fromUri(dir.uri.resolve('sparse.bin'));
    final handle = await large.open(mode: FileMode.write);
    await handle.truncate(256 * 1024 * 1024);
    await handle.close();
    final small = await _sample(dir, 'small.bin', [7, 8, 9]);
    final stop = Completer<void>();
    var completed = false;
    final operation = ReleaseCore.ffiTest
        .segments(large, 256 * 1024 * 1024, cancel: stop.future)
        .whenComplete(() => completed = true);
    final check = expectLater(operation, throwsA(_cancelled));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(completed, isFalse);
    stop.complete();
    final other = await ReleaseCore.ffiTest.segments(small, 3);
    expect(other.sha256, sha256.convert([7, 8, 9]).toString());
    await check.timeout(const Duration(seconds: 30));
    expect(completed, isTrue);
    expect(await ReleaseCore.ffiTest.digest(small, 3), other.sha256);
    // 原生调用结束后文件句柄释放，可独占删除，未留下常驻子进程。
    await large.delete();
  });
}
