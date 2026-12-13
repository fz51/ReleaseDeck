import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_engine.dart';
import 'package:releasedeck/private_workspace.dart';

final _safeFailure = isA<FormatException>()
    .having((e) => e.source, 'source', isNull)
    .having((e) => e.toString(), '去敏', isNot(contains('PRIVATE')));

// 按回执重放增删，重复行允许任一等长最优对齐。
void _replay(List<int> left, List<int> right, List<int> steps, int retained) {
  var i = 0, j = 0;
  final rebuilt = <int>[];
  for (final step in steps) {
    switch (step) {
      case -1:
        i++;
      case 0:
        rebuilt.add(left[i++]);
        j++;
      case 1:
        rebuilt.add(right[j++]);
      default:
        fail('未知行操作');
    }
  }
  expect(i, left.length);
  expect(j, right.length);
  expect(rebuilt, right);
  expect(steps.where((step) => step == 0), hasLength(retained));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ffi in [false, true]) {
    final label = ffi ? 'FFI' : '进程';
    ReleaseCore core() => ffi ? ReleaseCore.ffiTest : ReleaseCore.instance;

    test('$label · 两端允许为空，行编号在请求前冻结，返回步骤不可变', () async {
      final backend = core();
      expect(await backend.lineChanges([], []), isEmpty);
      expect(await backend.lineChanges([1, 8192], []), [-1, -1]);
      expect(await backend.lineChanges([], [8192, 1]), [1, 1]);
      final left = [1, 2], right = [2, 3];
      final pending = backend.lineChanges(left, right);
      left[1] = 8192;
      right.clear();
      final steps = await pending;
      expect(steps, [-1, 0, 1]);
      expect(() => steps.clear(), throwsUnsupportedError);
      expect(await backend.lineChanges([1, 2, 1], [1, 2, 1]), [0, 0, 0]);
      final a = [1, 2, 1], b = [1, 1, 2];
      _replay(a, b, await backend.lineChanges(a, b), 2);
    });

    test('$label · 4096 行边界真实往返，覆盖最长回执与整体偏移', () async {
      final backend = core();
      final a = List<int>.generate(4096, (i) => i + 1);
      final b = List<int>.generate(4096, (i) => i + 4097);
      final disjoint = await backend.lineChanges(a, b);
      expect(disjoint, hasLength(8192));
      _replay(a, b, disjoint, 0);
      final moved = [...b.skip(1), b.first];
      final shifted = await backend.lineChanges(b, moved);
      expect(shifted, [-1, ...List.filled(4095, 0), 1]);
      _replay(b, moved, shifted, 4095);
    });
  }

  test('进程 · 无效编号不发送，协议仅传两组编号，失败及异常回执均不交付', () async {
    // 仅在本测试的私有临时目录创建固定进程夹具，不修改实际核心。
    final root = privateWorkspace(Directory.systemTemp, 'rd-lines-test-');
    addTearDown(() => root.delete(recursive: true));
    final bin = await Directory('${root.path}/.dart_tool/rd-test-core')
        .create(recursive: true);
    final script = File('${bin.path}/ReleaseDeckCore');
    await script.writeAsString(r'''#!/usr/bin/python3
import sys
with open('requests.jsonl', 'ab') as log:
    log.write(sys.stdin.buffer.read() + b'\n')
with open('reply', 'rb') as stream:
    payload = stream.read()
if payload == b'FAIL':
    sys.stderr.write('PRIVATE failure')
    sys.exit(1)
sys.stdout.buffer.write(payload)
''');
    expect((await Process.run('/bin/chmod', ['700', script.path])).exitCode, 0);
    final requests = File('${bin.path}/requests.jsonl');
    final reply = File('${bin.path}/reply');
    const core = ReleaseCore.instance;
    Future<List<int>> compare() => core.lineChanges([1, 2], [2, 3]);
    final previous = Directory.current;
    Directory.current = root;
    try {
      final invalid = <List<int>>[
        [0],
        [-1],
        [1, 8193],
        List.filled(4097, 1),
        <Object>[1, 'PRIVATE'].cast<int>(),
      ];
      for (final ids in invalid) {
        await expectLater(core.lineChanges(ids, []), throwsA(_safeFailure));
        await expectLater(core.lineChanges([], ids), throwsA(_safeFailure));
      }
      expect(await requests.exists(), isFalse);

      const good = {
        'v': 1,
        'ok': true,
        'steps': [-1, 0, 1]
      };
      await reply.writeAsString(jsonEncode(good));
      expect(await compare(), [-1, 0, 1]);
      expect(jsonDecode(await requests.readAsString()), {
        'v': 1,
        'op': 'lines',
        'left': [1, 2],
        'right': [2, 3],
      });

      final malformed = <Object?>[
        null,
        'PRIVATE',
        {'v': 1, 'ok': true},
        {...good, 'v': 1.0},
        {...good, 'ok': 1},
        {...good, 'extra': 'PRIVATE'},
        {'v': 1, 'ok': false, 'error': 'invalid'},
        for (final steps in [
          null,
          'PRIVATE',
          [],
          [-1, null, 1],
          [-1, false, 1],
          [-1, 0.0, 1],
          [-1, '0', 1],
          [-2, 0, 1],
          [-1, 0, 2],
          [0, 0], // 不同编号冒充未变化
          [-1, 0], // 右侧未耗尽
          [1, -1], // 两侧均未耗尽
          [-1, 0, -1], // 左侧越界
          [1, 1, 1], // 右侧越界
          [-1, -1, 1, 1, 1], // 超过步数上限
          [-1, -1, 1, 1], // 同一增删块漏掉可保留的编号
          [1, 1, -1, -1],
        ])
          {...good, 'steps': steps},
      ];
      for (final (i, value) in malformed.indexed) {
        await reply.writeAsString(jsonEncode(value));
        await expectLater(compare(), throwsA(_safeFailure), reason: '回执 $i');
      }
      await reply.writeAsString(jsonEncode({
        ...good,
        'steps': [0]
      }));
      await expectLater(core.lineChanges([], []), throwsA(_safeFailure));
      for (final payload in [
        'FAIL',
        'PRIVATE invalid JSON',
        'x' * 65537,
        '{"v":1,"ok":false,"ok":true,"steps":[-1,0,1]}',
        r'{"v":1,"ok":true,"steps":[],"st\u0065ps":[-1,0,1]}',
      ]) {
        await reply.writeAsString(payload);
        await expectLater(compare(), throwsA(_safeFailure));
      }
      await reply.writeAsString(jsonEncode(good));
      expect(await compare(), [-1, 0, 1]);
    } finally {
      Directory.current = previous;
    }
  }, skip: !Platform.isLinux);
}
