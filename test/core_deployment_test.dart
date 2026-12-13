import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_engine.dart';

typedef _Item = ({File file, int size, bool archive});

final _safeError = isA<FormatException>()
    .having((e) => e.source, 'source', isNull)
    .having((e) => e.toString(), '去敏', isNot(contains('PRIVATE')));
final _cancelled = _safeError.having((e) => e.message, '取消', '操作已取消');

Future<Directory> _workspace() async {
  final dir = await Directory.systemTemp.createTemp('rd-PRIVATE-deployment-');
  addTearDown(() => dir.delete(recursive: true));
  return dir;
}

Future<_Item> _sample(Directory root, String name, List<int> bytes) async {
  final file =
      await File('${root.path}/$name').writeAsBytes(bytes, flush: true);
  return (file: file, size: bytes.length, archive: true);
}

_Item _plain(_Item item) => (file: item.file, size: item.size, archive: false);

// 独立构造小型 STORE 样本，避免依赖本机 zip 命令或把受损条目解压到磁盘。
// 各文件内容均为 abc，CRC32 为 0x352441c2。
Uint8List _zip(List<String> names,
    {int crc = 0x352441c2, int mode = 0x81a4, int method = 0}) {
  const le = Endian.little;
  final body = BytesBuilder(), directory = BytesBuilder();
  for (final name in names) {
    final text = ascii.encode(name);
    final local = ByteData(30)
      ..setUint32(0, 0x04034b50, le)
      ..setUint16(4, 20, le)
      ..setUint16(8, method, le)
      ..setUint16(12, 0x21, le)
      ..setUint32(14, crc, le)
      ..setUint32(18, 3, le)
      ..setUint32(22, 3, le)
      ..setUint16(26, text.length, le);
    final central = ByteData(46)
      ..setUint32(0, 0x02014b50, le)
      ..setUint16(4, 0x0314, le)
      ..setUint32(38, mode << 16, le)
      ..setUint32(42, body.length, le);
    final entry = central.buffer.asUint8List();
    entry.setRange(6, 32, local.buffer.asUint8List(), 4);
    directory
      ..add(entry)
      ..add(text);
    body
      ..add(local.buffer.asUint8List())
      ..add(text)
      ..add(const [97, 98, 99]);
  }
  final end = ByteData(22)
    ..setUint32(0, 0x06054b50, le)
    ..setUint16(8, names.length, le)
    ..setUint16(10, names.length, le)
    ..setUint32(12, directory.length, le)
    ..setUint32(16, body.length, le);
  body
    ..add(directory.takeBytes())
    ..add(end.buffer.asUint8List());
  return body.takeBytes();
}

void _check(CoreArtifactCheck result, List<int> bytes, String? problem,
    {int expanded = 0, int files = 0}) {
  expect(result.sha256, sha256.convert(bytes).toString());
  if (problem == null) {
    expect(result.archive, isNull);
    return;
  }
  final archive = result.archive!;
  expect(archive.problem, problem);
  expect(archive.expandedBytes, expanded);
  expect(archive.files, files);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ffi in [false, true]) {
    final label = ffi ? 'FFI' : '进程';
    ReleaseCore core() => ffi ? ReleaseCore.ffiTest : ReleaseCore.instance;

    test('$label · 同路径按逐件标志核对，扩展名不决定是否检查 ZIP，原输入修改不影响结果', () async {
      final dir = await _workspace();
      final site = await File('test/fixtures/site-v2.zip').readAsBytes();
      final stored = _zip(['doc/a', 'doc/b', 'c']);
      final blob = ascii.encode('PRIVATE-not-a-zip');
      final a = await _sample(dir, '站点 #1.bin', site);
      final b = await _sample(dir, 'PRIVATE.zip', blob);
      final c = await _sample(dir, 'other.dat', stored);
      final items = [a, _plain(b), _plain(a), b, c, a, _plain(c)];
      final pending = core().deployment(items);
      items.clear();
      final checks = await pending;
      expect(checks, hasLength(7));
      _check(checks[0], site, '', expanded: 619, files: 2);
      _check(checks[1], blob, null);
      _check(checks[2], site, null);
      _check(checks[3], blob, 'format');
      _check(checks[4], stored, '', expanded: 9, files: 3);
      _check(checks[5], site, '', expanded: 619, files: 2);
      _check(checks[6], stored, null);
      expect(() => checks.clear(), throwsUnsupportedError);
      expect(await dir.list().length, 3);
      expect(await a.file.readAsBytes(), site);
    });

    test('$label · 七类 ZIP 问题只返回固定代码和零预算，保留各自真实 SHA-256', () async {
      final dir = await _workspace();
      final cases = {
        'format': Uint8List.fromList([0x50, 0x4b, 3, 4]),
        'path': _zip(['ok', '../PRIVATE']),
        'conflict': _zip(['PRIVATE/child', 'PRIVATE']),
        'link': _zip(['PRIVATE'], mode: 0xa1ff),
        'limit': _zip(['${'d/' * 64}PRIVATE']),
        'unsupported': _zip(['PRIVATE'], method: 12),
        'crc': _zip(['PRIVATE'], crc: 0),
      };
      final items = [
        for (final entry in cases.entries)
          await _sample(dir, 'PRIVATE-${entry.key}.zip', entry.value)
      ];
      final checks = await core().deployment(items);
      expect(checks, hasLength(items.length));
      for (final (i, entry) in cases.entries.indexed) {
        _check(checks[i], entry.value, entry.key);
        expect(await items[i].file.readAsBytes(), entry.value);
      }
      expect(await dir.list().length, cases.length);
    });

    test('$label · 文件失效或越界拒绝整批，损坏归档不能掩盖文件访问错误', () async {
      final dir = await _workspace();
      final item = await _sample(dir, 'PRIVATE.zip', [7]);
      final invalid = <List<_Item>>[
        [],
        List.filled(65, item),
        [item, (file: item.file, size: 0, archive: true)],
        [item, (file: item.file, size: 2, archive: false)],
        [item, (file: File(dir.path), size: 1, archive: true)],
        [
          item,
          (file: File('${dir.path}/PRIVATE-missing'), size: 1, archive: true)
        ],
      ];
      if (!Platform.isWindows) {
        final link =
            await Link('${dir.path}/PRIVATE-alias').create(item.file.path);
        invalid.add([item, (file: File(link.path), size: 1, archive: true)]);
      }
      for (final items in invalid) {
        await expectLater(core().deployment(items), throwsA(_safeError));
      }
      _check((await core().deployment([item])).single, [7], 'format');
    });

    test('$label · 已取消及异常完成的取消信号不交付结果，不影响下一次核对', () async {
      final dir = await _workspace();
      final bytes = _zip(['ok']);
      final item = await _sample(dir, 'a.zip', bytes);
      await expectLater(core().deployment([item], cancel: Future<void>.value()),
          throwsA(_cancelled));
      final stop = Completer<void>();
      final pending = expectLater(
          core().deployment([item, _plain(item)], cancel: stop.future),
          throwsA(_cancelled));
      stop.completeError(StateError('PRIVATE-cancellation'));
      await pending;
      _check((await core().deployment([item])).single, bytes, '',
          expanded: 3, files: 1);
    });

    test('$label · 64 件长路径超过两帧，拆分后仍保持逐件摘要、检查标志和错误顺序', () async {
      var dir = await _workspace();
      for (var i = 0; i < 11; i++) {
        dir = await Directory('${dir.path}/${'文' * 70}').create();
      }
      final good = _zip(['a', 'b']);
      final bad = _zip(['PRIVATE'], crc: 0);
      final a = await _sample(dir, 'one " # %.bin', good);
      final b = await _sample(dir, 'two.zip', bad);
      final cycle = [a, _plain(b), b, _plain(a)];
      final items = [for (var i = 0; i < 64; i++) cycle[i % cycle.length]];
      final paths = [for (final item in items) item.file.absolute.path];
      expect(utf8.encode(jsonEncode(paths)).length, greaterThan(2 * 65536));
      final checks = await core().deployment(items);
      expect(checks, hasLength(64));
      for (var i = 0; i < checks.length; i += 4) {
        _check(checks[i], good, '', expanded: 6, files: 2);
        _check(checks[i + 1], bad, null);
        _check(checks[i + 2], bad, 'crc');
        _check(checks[i + 3], good, null);
      }
    }, skip: !Platform.isLinux);
  }

  test('进程 · 拒绝错位、越界、类型混淆或含额外内容的核对回执，整批不交付', () async {
    // 仅临时目录中的测试进程返回预置内容，不替换真实核心。
    final dir = await _workspace();
    final bin = await Directory('${dir.path}/.dart_tool/rd-test-core')
        .create(recursive: true);
    final script = File('${bin.path}/ReleaseDeckCore');
    await script.writeAsString(r'''#!/usr/bin/python3
import json, sys
request = json.load(sys.stdin)
assert set(request) == {'v', 'op', 'paths', 'sizes', 'archives'}
assert request['v'] == 1 and request['op'] == 'deployment'
assert request['archives'] == [False, True]
assert request['paths'][0] == request['paths'][1]
with open('reply.json', 'rb') as reply:
    sys.stdout.buffer.write(reply.read())
''');
    expect((await Process.run('/bin/chmod', ['700', script.path])).exitCode, 0);
    final reply = File('${bin.path}/reply.json');
    final bytes = _zip(['PRIVATE']);
    final item = await _sample(dir, 'PRIVATE.bin', bytes);
    final items = [_plain(item), item];
    final digest = sha256.convert(bytes).toString();
    const valid = {'expandedBytes': 3, 'files': 1, 'problem': ''};
    const error = {'expandedBytes': 0, 'files': 0, 'problem': 'format'};
    final normal = <String, Object>{
      'v': 1,
      'ok': true,
      'sha256': [digest, digest],
      'sizes': [item.size, item.size],
      'inspections': [null, valid],
    };
    final invalid = <Map<String, Object>>[
      {...normal, 'extra': 'PRIVATE'},
      {
        ...normal,
        'sha256': [digest, 'PRIVATE']
      },
      {
        ...normal,
        'sizes': [item.size, item.size + 1]
      },
      {
        ...normal,
        'inspections': [null]
      },
      {
        ...normal,
        'inspections': [valid, null]
      },
      {
        ...normal,
        'inspections': [valid, valid]
      },
      for (final entry in [
        null,
        {...valid, 'path': 'PRIVATE'},
        {...valid, 'expandedBytes': 3.0},
        {...valid, 'expandedBytes': -1},
        {...valid, 'expandedBytes': 2147483649},
        {...valid, 'files': 1.0},
        {...valid, 'files': 0},
        {...valid, 'files': 20001},
        {...error, 'files': 1},
        {...error, 'expandedBytes': 1},
        {...error, 'problem': 'PRIVATE'},
      ])
        {
          ...normal,
          'inspections': [null, entry]
        },
    ];
    final previous = Directory.current;
    Directory.current = dir;
    try {
      await reply.writeAsString(jsonEncode(normal));
      final result = await ReleaseCore.instance.deployment(items);
      _check(result.first, bytes, null);
      _check(result.last, bytes, '', expanded: 3, files: 1);
      final badReply =
          _safeError.having((e) => e.message, '回执校验', contains('返回无效结果'));
      for (final (i, response) in invalid.indexed) {
        await reply.writeAsString(jsonEncode(response));
        await expectLater(
            ReleaseCore.instance.deployment(items), throwsA(badReply),
            reason: '异常回执 $i');
      }
    } finally {
      Directory.current = previous;
    }
  }, skip: !Platform.isLinux);
}
