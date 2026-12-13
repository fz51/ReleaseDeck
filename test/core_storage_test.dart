import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_engine.dart';
import 'package:releasedeck/private_workspace.dart';

const _maxFree = 0x7fffffffffffffff;
const _maxSize = 1 << 31, _maxCarry = 1 << 50, _maxReserve = 1 << 40;
final _safeFailure = isA<FormatException>()
    .having((e) => e.source, 'source', isNull)
    .having((e) => e.toString(), '去敏', isNot(contains('PRIVATE')));

CoreStorageInput _item({
  int target = 1,
  int inbox = 2,
  int targetFree = 100,
  int inboxFree = 100,
  int size = 10,
  int expanded = -1,
  int carryTarget = 0,
  int carryInbox = 0,
}) =>
    (
      target: target,
      inbox: inbox,
      targetFree: targetFree,
      inboxFree: inboxFree,
      size: size,
      expanded: expanded,
      carryTarget: carryTarget,
      carryInbox: carryInbox,
    );

// 第 2 行两卷均不足。第 3 行交换两卷角色，仍须计入第 2 行的留存。
// 同一卷允许不同账号报告不同可用空间，但初始留存不能随行变化。
List<CoreStorageInput> _batch() => [
      _item(
          inbox: 1,
          targetFree: 140,
          inboxFree: 140,
          size: 60,
          carryTarget: 10,
          carryInbox: 10),
      _item(
          target: 2,
          inbox: 1,
          targetFree: 80,
          inboxFree: 120,
          size: 50,
          expanded: 80,
          carryTarget: 4,
          carryInbox: 10),
      _item(
          targetFree: 125,
          inboxFree: 150,
          size: 40,
          expanded: 0,
          carryTarget: 10,
          carryInbox: 4),
      _item(
          inbox: 1,
          targetFree: 170,
          inboxFree: 170,
          size: 20,
          expanded: 70,
          carryTarget: 10,
          carryInbox: 10),
      _item(
          target: 2,
          targetFree: 125,
          inboxFree: 125,
          size: 20,
          expanded: 5,
          carryTarget: 4,
          carryInbox: 4),
      _item(target: 2, inbox: 3, targetFree: 140, size: 30, carryTarget: 4),
    ];

const _expected = [
  [10, 120, 0, 0, 70, 0, 0],
  [4, 130, 70, 50, 84, -64, -10],
  [70, 40, 84, 40, 70, 5, 16],
  [70, 90, 0, 0, 140, 0, 0],
  [84, 40, 0, 0, 89, -9, 0],
  [89, 30, 0, 30, 119, 11, 60],
];

List<int> _values(CoreStorageResult row) => [
      row.priorTarget,
      row.targetPeak,
      row.priorInbox,
      row.inboxPeak,
      row.retainedAfter,
      row.targetMargin,
      row.inboxMargin,
    ];

Future<void> _rejectInputs(ReleaseCore core) async {
  for (final reserve in [-1, _maxReserve + 1]) {
    await expectLater(
        core.storage([_item()], reserve: reserve), throwsA(_safeFailure));
  }
  for (final rows in <List<CoreStorageInput>>[
    [],
    List.filled(257, _item()),
    <Object>['PRIVATE'].cast<CoreStorageInput>(),
    for (final id in [0, 513]) ...[
      [_item(target: id)],
      [_item(inbox: id)],
    ],
    [_item(targetFree: -1)],
    [_item(inboxFree: -1)],
    [_item(size: 0)],
    [_item(size: _maxSize + 1)],
    [_item(expanded: -2)],
    [_item(expanded: _maxSize + 1)],
    for (final carry in [-1, _maxCarry + 1]) ...[
      [_item(carryTarget: carry)],
      [_item(carryInbox: carry)],
    ],
    [_item(inbox: 1, inboxFree: 101)],
    [_item(inbox: 1, carryInbox: 1)],
    [_item(), _item(carryTarget: 10)],
    [_item(), _item(carryInbox: 1)],
    [_item(), _item(target: 2, inbox: 1, carryInbox: 1)],
    [_item(), _item(target: 2, inbox: 1, carryTarget: 1)],
  ]) {
    await expectLater(core.storage(rows, reserve: 0), throwsA(_safeFailure));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ffi in [false, true]) {
    final label = ffi ? 'FFI' : '进程';
    ReleaseCore core() => ffi ? ReleaseCore.ffiTest : ReleaseCore.instance;

    test('$label · 同卷取两阶段峰值，跨卷分开扣减，负余量不截断后续预算', () async {
      final rows = _batch();
      final pending = core().storage(rows, reserve: 10);
      rows.clear();
      final result = await pending;
      expect(result.map(_values), _expected);
      expect(() => result.clear(), throwsUnsupportedError);
    });

    test('$label · 256 步满载保留 64 位整数精度，不截断或溢出', () async {
      final item = _item(
          target: 512,
          inbox: 511,
          targetFree: _maxFree,
          inboxFree: 0,
          size: _maxSize,
          expanded: _maxSize,
          carryTarget: _maxCarry,
          carryInbox: _maxCarry);
      final result =
          await core().storage(List.filled(256, item), reserve: _maxReserve);
      expect(result, hasLength(256));
      for (final (index, row) in result.indexed) {
        final prior = _maxCarry + index * _maxSize;
        expect(
            _values(row),
            [
              prior,
              2 * _maxSize,
              _maxCarry,
              _maxSize,
              prior + _maxSize,
              _maxFree - prior - 2 * _maxSize - _maxReserve,
              -_maxCarry - _maxSize - _maxReserve,
            ],
            reason: '第 $index 行');
      }
    });

    test('$label · 越界、同卷不一致、跨行初始留存变化均拒绝，后续独立', () async {
      final backend = core();
      await _rejectInputs(backend);
      final result = await backend.storage([_item()], reserve: 0);
      expect(_values(result.single), [0, 10, 0, 10, 10, 90, 90]);
    });
  }

  test('进程 · 只发送匿名数字，拒绝重复键、增删行、错序、逐列少算或伪造放行', () async {
    // 只在独占临时目录内切换到测试进程，不替换已构建的 Go 核心。
    final root = privateWorkspace(Directory.systemTemp, 'rd-storage-test-');
    addTearDown(() => root.delete(recursive: true));
    final bin = await Directory('${root.path}/.dart_tool/rd-test-core')
        .create(recursive: true);
    final script = File('${bin.path}/ReleaseDeckCore');
    await script.writeAsString(r'''#!/usr/bin/python3
import sys
with open('requests', 'ab') as log:
    log.write(sys.stdin.buffer.read() + b'\n')
with open('reply', 'rb') as stream:
    sys.stdout.buffer.write(stream.read())
''');
    expect((await Process.run('/bin/chmod', ['700', script.path])).exitCode, 0);
    final requests = File('${bin.path}/requests');
    final reply = File('${bin.path}/reply');
    const core = ReleaseCore.instance;
    Future<List<CoreStorageResult>> check() =>
        core.storage(_batch(), reserve: 10);
    final previous = Directory.current;
    Directory.current = root;
    try {
      await _rejectInputs(core);
      expect(await requests.exists(), isFalse);
      const good = {'v': 1, 'ok': true, 'rows': _expected};
      await reply.writeAsString(jsonEncode(good));
      expect((await check()).map(_values), _expected);
      expect(jsonDecode(await requests.readAsString()), {
        'v': 1,
        'op': 'storage',
        'reserve': 10,
        'rows': [
          [1, 1, 140, 140, 60, -1, 10, 10],
          [2, 1, 80, 120, 50, 80, 4, 10],
          [1, 2, 125, 150, 40, 0, 10, 4],
          [1, 1, 170, 170, 20, 70, 10, 10],
          [2, 2, 125, 125, 20, 5, 4, 4],
          [2, 3, 140, 100, 30, -1, 4, 0],
        ],
      });

      final invalidRows = <Object?>[
        null,
        {},
        [],
        [null, ..._expected.skip(1)],
        _expected.reversed.toList(),
        _expected.skip(1).toList(),
        [..._expected, _expected.last],
        for (final bad in [
          [10, 120, 0, 0, 70, 0],
          [10, 120, 0, 0, 70, 0, 0, 0],
          [10, 120, 0, 0, 70, 0.0, 0],
          [10, 120, 0, 0, 70, false, 0],
          [10, 120, 0, 0, 70, 'PRIVATE', 0],
          [10, 120, 1, 0, 70, 0, 0],
          [10, 120, 0, 60, 70, 0, 0],
          [10, 120, 0, 0, 70, 0, 1],
        ])
          [bad, ..._expected.skip(1)],
      ];
      for (var column = 0; column < 7; column++) {
        final forged = [
          for (final row in _expected) [...row]
        ];
        forged[1][column] = column < 5 ? forged[1][column] - 1 : 0;
        invalidRows.add(forged);
      }
      final validRows = jsonEncode(_expected);
      final malformed = [
        jsonEncode({'v': 1, 'ok': false, 'error': 'invalid'}),
        jsonEncode({...good, 'extra': 'PRIVATE'}),
        jsonEncode({...good, 'v': 1.0}),
        jsonEncode({...good, 'ok': 1}),
        for (final rows in invalidRows) jsonEncode({...good, 'rows': rows}),
        '{"v":1,"ok":false,"ok":true,"rows":$validRows}',
        '{"v":1,"ok":true,"rows":[],"ro\\u0077s":$validRows}',
        'PRIVATE malformed JSON',
      ];
      for (final (index, payload) in malformed.indexed) {
        await reply.writeAsString(payload);
        await expectLater(check(), throwsA(_safeFailure), reason: '回执 $index');
      }
      await reply.writeAsString(jsonEncode(good));
      expect((await check()).map(_values), _expected);
    } finally {
      Directory.current = previous;
    }
  }, skip: !Platform.isLinux);
}
