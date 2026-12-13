import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_engine.dart';

final _cancelled = isA<FormatException>()
    .having((error) => error.message, 'message', '操作已取消')
    .having((error) => error.source, 'source', isNull);
final _safeError = isA<FormatException>()
    .having((error) => error.source, 'source', isNull)
    .having((error) => error.message, '去敏', isNot(contains('PRIVATE')));

Future<Directory> _temp() async {
  final result = await Directory.systemTemp.createTemp('rd-core-batch-');
  addTearDown(() async {
    if (await result.exists()) await result.delete(recursive: true);
  });
  return result;
}

Future<File> _file(Directory root, String name, List<int> data) =>
    File('${root.path}/$name').writeAsBytes(data, flush: true);

void _chmod(String path) {
  using((arena) {
    final call = DynamicLibrary.process().lookupFunction<
        Int32 Function(Pointer<Utf8>, Uint32),
        int Function(Pointer<Utf8>, int)>('chmod');
    expect(call(path.toNativeUtf8(allocator: arena), 0x1c0), 0);
  });
}

const _reply = '''
result = {'v': 1, 'ok': True, 'sha256': [hashlib.sha256(open(path, 'rb').read()).hexdigest() for path in request['paths']], 'sizes': request['sizes']}
print(json.dumps(result))
''';

// 仅在当前测试进程临时 cwd 创建固定协议夹具，不替换真实 Go 核心。
Future<void> _fakeCore(String body,
    Future<void> Function(Directory root, Directory bin) check) async {
  final old = Directory.current;
  final root = await _temp();
  final bin = await Directory('${root.path}/.dart_tool/rd-test-core')
      .create(recursive: true);
  final script = File('${bin.path}/ReleaseDeckCore');
  await script.writeAsString('''#!/usr/bin/python3
import hashlib, json, os, pathlib, sys, time
raw = sys.stdin.buffer.read()
request = json.loads(raw)
with open('calls.jsonl', 'a') as calls:
    calls.write(json.dumps({'bytes': len(raw), 'count': len(request['paths'])}) + '\\n')
$body
''');
  _chmod(script.path);
  Directory.current = root;
  try {
    await check(root, bin);
  } finally {
    Directory.current = old;
  }
}

Future<List<Map<String, dynamic>>> _calls(Directory bin) async {
  final file = File('${bin.path}/calls.jsonl');
  if (!await file.exists()) return [];
  return (await file.readAsLines())
      .map((line) => jsonDecode(line) as Map<String, dynamic>)
      .toList();
}

Future<int> _marker(Directory bin, String name) async {
  final file = File('${bin.path}/$name');
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(seconds: 10)) {
    if (await file.exists()) {
      final result = int.tryParse(await file.readAsString());
      if (result != null) return result;
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  throw StateError('测试核心未报告启动');
}

Future<List<({File file, int size})>> _longItems(Directory root) async {
  var dir = root;
  // 每个目录名210 UTF8字节，完整路径低于Go的4096字节上限；64条明显超64KiB。
  for (var i = 0; i < 12; i++) {
    dir = await Directory('${dir.path}/${'文' * 70}').create();
  }
  final files = [
    await _file(dir, 'one " # %.bin', [1]),
    await _file(dir, 'two.bin', [2, 3]),
    await _file(dir, 'three.bin', [4, 5, 6]),
  ];
  return [for (var i = 0; i < 64; i++) (file: files[i % 3], size: i % 3 + 1)];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ffi in [false, true]) {
    final label = ffi ? 'FFI' : '进程';
    ReleaseCore core() => ffi ? ReleaseCore.ffiTest : ReleaseCore.instance;

    test('$label · 一到64件、不同内容与重复路径同序返回不可变SHA，输入变动不改在途快照', () async {
      final dir = await _temp();
      final data = [
        Uint8List.fromList([7]),
        Uint8List.fromList(List.generate(65539, (i) => i & 255)),
        Uint8List.fromList(List.generate(262151, (i) => (i * 17) & 255)),
      ];
      final files = <File>[];
      for (var i = 0; i < data.length; i++) {
        files.add(await _file(dir, '中文 #1 %2e-$i.bin', data[i]));
      }
      expect(await core().digests([(file: files[0], size: 1)]),
          [sha256.convert(data[0]).toString()]);
      final items = [
        for (var i = 0; i < 64; i++)
          (file: files[i % 3], size: data[i % 3].length)
      ];
      final pending = core().digests(items);
      items
        ..clear()
        ..add((file: File('${dir.path}/PRIVATE-missing'), size: 0));
      final result = await pending;
      expect(result, [
        for (var i = 0; i < 64; i++) sha256.convert(data[i % 3]).toString()
      ]);
      expect(() => result.add('a' * 64), throwsUnsupportedError);
      expect(await files[2].readAsBytes(), data[2]);
    });

    test('$label · 拒绝数量、单件大小、总大小、缺失、目录、链接和长度不符，整批不交付', () async {
      final dir = await _temp();
      final good = await _file(dir, 'good.bin', [7]);
      final invalid = <List<({File file, int size})>>[
        [],
        List.filled(65, (file: good, size: 1)),
        [(file: good, size: 0)],
        [(file: good, size: -1)],
        [(file: good, size: 2147483649)],
        List.filled(5, (file: good, size: 2147483648)),
        [(file: good, size: 2)],
        [(file: good, size: 1), (file: File(dir.path), size: 1)],
        [
          (file: good, size: 1),
          (file: File('${dir.path}/PRIVATE-missing'), size: 1)
        ],
      ];
      if (!Platform.isWindows) {
        final alias = await Link('${dir.path}/alias').create(good.path);
        invalid.add([(file: good, size: 1), (file: File(alias.path), size: 1)]);
      }
      for (final items in invalid) {
        await expectLater(core().digests(items), throwsA(_safeError));
      }
      expect(await core().digests([(file: good, size: 1)]), [
        sha256.convert([7]).toString()
      ]);
    });

    test('$label · UTF8和JSON转义长路径按字节拆批，仍逐项核验顺序与内容', () async {
      final dir = await _temp();
      final items = await _longItems(dir);
      expect(await core().digests(items), [
        for (var i = 0; i < 64; i++)
          sha256
              .convert(const [
                [1],
                [2, 3],
                [4, 5, 6]
              ][i % 3])
              .toString()
      ]);
    }, skip: Platform.isWindows);

    test('$label · 预先完成及错误完成的取消信号被消费，后续请求独立', () async {
      final dir = await _temp();
      final file = await _file(dir, 'one.bin', [7]);
      final items = [(file: file, size: 1)];
      await expectLater(core().digests(items, cancel: Future<void>.value()),
          throwsA(_cancelled));
      final stop = Completer<void>();
      final checked = expectLater(
          core().digests(items, cancel: stop.future), throwsA(_cancelled));
      stop.completeError(StateError('PRIVATE cancellation'));
      await checked;
      expect(
          (await core().digests(items)).single, sha256.convert([7]).toString());
    });
  }

  test('进程和FFI并发，失败不泄漏部分列表、状态或其他文件的结果', () async {
    final dir = await _temp();
    final files = [
      for (var i = 0; i < 8; i++) await _file(dir, '$i.bin', [i, i + 1])
    ];
    await Future.wait(List.generate(8, (i) async {
      final core = i.isEven ? ReleaseCore.instance : ReleaseCore.ffiTest;
      await expectLater(
          core.digests([(file: files[i], size: 1)]), throwsA(_safeError));
      final result = await core
          .digests([(file: files[i], size: 2), (file: files[i], size: 2)]);
      expect(result, List.filled(2, sha256.convert([i, i + 1]).toString()));
    }));
  });

  test('协议精确字节边界：65536字节单批，65537字节才拆为两个batch', () async {
    await _fakeCore(_reply, (root, bin) async {
      final overhead = utf8
          .encode(jsonEncode({
            'v': 1,
            'op': 'batch',
            'paths': List.filled(64, ''),
            'sizes': List.filled(64, 1)
          }))
          .length;
      final pathLength = (65536 - overhead) ~/ 64;
      final wanted = pathLength - 2; // /a 最短文件名占2字节。
      var dir = root;
      while (dir.path.length < wanted) {
        final remaining = wanted - dir.path.length;
        var length = remaining - 1 > 180 ? 180 : remaining - 1;
        if (remaining - length - 1 == 1) length--;
        dir = await Directory('${dir.path}/${'d' * length}').create();
      }
      final base = await _file(dir, 'a', [7]);
      final missing = 65536 - overhead - pathLength * 64;
      final exact = await _file(dir, 'a' * (missing + 1), [7]);
      final over = await _file(dir, 'a' * (missing + 2), [7]);
      List<({File file, int size})> input(File last) =>
          [...List.filled(63, (file: base, size: 1)), (file: last, size: 1)];
      expect((await ReleaseCore.instance.digests(input(exact))).length, 64);
      final once = await _calls(bin);
      expect(once, [
        {'bytes': 65536, 'count': 64}
      ]);
      expect((await ReleaseCore.instance.digests(input(over))).length, 64);
      final all = await _calls(bin);
      expect(all.length, 3);
      expect(all.skip(1).map((row) => row['count']), [63, 1]);
      expect(all.every((row) => row['bytes'] <= 65536), isTrue);
    });
  }, skip: !Platform.isLinux);

  test('总计8GiB允许、超过8GiB拒绝且不发送；不是逐件协议回退', () async {
    await _fakeCore(
        "print(json.dumps({'v':1,'ok':True,'sha256':['a'*64 for _ in request['paths']],'sizes':request['sizes']}))",
        (root, bin) async {
      final file = File('${root.path}/sparse.bin');
      final handle = await file.open(mode: FileMode.write);
      await handle.truncate(2147483648);
      await handle.close();
      expect(
          await ReleaseCore.instance
              .digests(List.filled(4, (file: file, size: 2147483648))),
          List.filled(4, 'a' * 64));
      expect(await _calls(bin), hasLength(1));
      await expectLater(
          ReleaseCore.instance
              .digests(List.filled(5, (file: file, size: 2147483648))),
          throwsA(_safeError));
      expect(await _calls(bin), hasLength(1));
    });
  }, skip: !Platform.isLinux);

  test('拒绝畸形批量响应、错误长度/类型/摘要/字段及后端错误，无原文泄漏', () async {
    final valid = {
      'v': 1,
      'ok': true,
      'sha256': ['a' * 64],
      'sizes': [1]
    };
    final malformed = <Map<String, Object>>[
      {...valid, 'sha256': []},
      {
        ...valid,
        'sha256': ['A' * 64]
      },
      {
        ...valid,
        'sha256': ['a' * 63]
      },
      {
        ...valid,
        'sha256': [7]
      },
      {...valid, 'sizes': []},
      {
        ...valid,
        'sizes': [1.0]
      },
      {
        ...valid,
        'sizes': [2]
      },
      {...valid, 'extra': 'PRIVATE'},
      {...valid}..remove('sizes'),
      {'v': 1, 'ok': false, 'error': 'changed'},
      {'v': 1, 'ok': false, 'error': 'PRIVATE'},
    ];
    for (final reply in malformed) {
      await _fakeCore('print(${jsonEncode(jsonEncode(reply))})',
          (root, bin) async {
        final file = await _file(root, 'one.bin', [7]);
        await expectLater(ReleaseCore.instance.digests([(file: file, size: 1)]),
            throwsA(_safeError));
        expect(await _calls(bin), hasLength(1));
      });
    }
  }, skip: !Platform.isLinux);

  test('分批间前件同长度改写即整次拒绝，即使mtime恢复也不交付旧SHA', () async {
    await _fakeCore('''
marker = pathlib.Path('first-path')
if marker.exists():
    path = marker.read_text()
    stat = os.stat(path)
    with open(path, 'wb') as out:
        out.write(b'X')
    os.utime(path, ns=(stat.st_atime_ns,stat.st_mtime_ns))
else:
    marker.write_text(request['paths'][0])
$_reply
''', (root, bin) async {
      final items = await _longItems(root);
      await expectLater(
          ReleaseCore.instance.digests(items), throwsA(_safeError));
      expect((await _calls(bin)).length, greaterThan(1));
    });
  }, skip: !Platform.isLinux);

  test('后续小批次错误时不交付前批结果，也不静默改成sha256逐件调用', () async {
    await _fakeCore(
        '''
if len(pathlib.Path('calls.jsonl').read_text().splitlines()) > 1:
    print(json.dumps({'v':1,'ok':False,'error':'changed'}))
else:
$_reply
'''
            .replaceFirst('else:\n$_reply',
                'else:\n${_reply.trim().split('\n').map((line) => '    $line').join('\n')}'),
        (root, bin) async {
      await expectLater(ReleaseCore.instance.digests(await _longItems(root)),
          throwsA(_safeError));
      expect(await _calls(bin), hasLength(2));
    });
  }, skip: !Platform.isLinux);

  test('取消第二小批次会等待该子进程退出，不发送第三批或泄漏部分结果', () async {
    await _fakeCore('''
if len(pathlib.Path('calls.jsonl').read_text().splitlines()) > 1:
    pathlib.Path('started').write_text(str(os.getpid()))
    time.sleep(30)
$_reply
''', (root, bin) async {
      final stop = Completer<void>();
      final operation = ReleaseCore.instance
          .digests(await _longItems(root), cancel: stop.future);
      final checked = expectLater(operation, throwsA(_cancelled));
      final pid = await _marker(bin, 'started');
      stop.completeError(StateError('PRIVATE cancellation'));
      await checked.timeout(const Duration(seconds: 5));
      expect(await Directory('/proc/$pid').exists(), isFalse);
      expect(await _calls(bin), hasLength(2));
    });
  }, skip: !Platform.isLinux);

  test('真实进程/FFI批量在途取消与独立并发请求互不污染', () async {
    final dir = await _temp();
    final file = File('${dir.path}/sparse.bin');
    final handle = await file.open(mode: FileMode.write);
    await handle.truncate(256 * 1024 * 1024);
    await handle.close();
    final small = await _file(dir, 'small.bin', [7]);
    for (final core in [ReleaseCore.instance, ReleaseCore.ffiTest]) {
      final stop = Completer<void>();
      var completed = false;
      final operation = core.digests(
          [(file: small, size: 1), (file: file, size: 256 * 1024 * 1024)],
          cancel: stop.future).whenComplete(() => completed = true);
      final checked = expectLater(operation, throwsA(_cancelled));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(completed, isFalse);
      stop.complete();
      expect(await core.digests([(file: small, size: 1)]), [
        sha256.convert([7]).toString()
      ]);
      await checked.timeout(const Duration(seconds: 30));
    }
  });
}
