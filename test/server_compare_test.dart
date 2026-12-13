import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_compare.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_preview.dart';

const left = ServerFile(name: 'left.txt', path: '/ops/left.txt');
const right = ServerFile(name: 'right.txt', path: '/ops/right.txt');
final selection = CompareSelection(left, [left, right]);
final refused = throwsA(isA<ServerPreviewFailure>());

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Future<ComparedText> real(String a, String b) => selection.compare(
        remote: right,
        read: (entry) async => entry == left ? a : b,
        isCurrent: () => true,
        checkIdentity: () async {},
      );

  test('真实 Go 进程只接收复用行号，多段差异可还原两边的脱敏内容', () async {
    final data = await real(
        '配置=订单\r\nport=9001\r\npassword=ONE\r\nx=0\r\na=1\r\n',
        '配置=订单\nport=9002\npassword=TWO\nx=0\na=2\nb=4');
    expect(data.changes, [(start: 1, end: 3), (start: 5, end: 8)]);
    expect(data.rows.where((r) => r.left != null).map((r) => r.text),
        ['配置=订单', 'port=9001', 'password=[REDACTED]', 'x=0', 'a=1']);
    expect(data.rows.where((r) => r.right != null).map((r) => r.text),
        ['配置=订单', 'port=9002', 'password=[REDACTED]', 'x=0', 'a=2', 'b=4']);
    expect(data.ending, '仅左侧有末尾换行');
    expect(data.same, isFalse);
    expect(data.removed, 2);
    expect(data.added, 3);
    expect(data.rows.first, (left: 1, right: 1, text: '配置=订单'));
    expect(data.rows.last, (left: null, right: 6, text: 'b=4'));
  });

  test('真实 Go 进程区分连续空行、空白、末行结束与空内容', () async {
    final data = await real('\n\n\t \n', '\n\n \t\n');
    expect(data.changes, [(start: 2, end: 4)]);
    expect(data.rows[2].text, '\t ');
    expect((await real('', '\n')).added, 1);
    expect((await real('a', 'a\n')).same, isFalse);
    expect((await real('a\r\n', 'a\n')).same, isTrue);
  });

  test('最多 4096 个实际行，超限不向 Go 发送请求', () async {
    final data = await real('行\n' * 4096, '行\n' * 4096);
    expect(data.rows, hasLength(4096));
    expect(data.same, isTrue);
    var invoked = false;
    await expectLater(
        selection.compare(
            remote: right,
            read: (entry) async => entry == left ? 'a' : "${'行\n' * 4096}z",
            isCurrent: () => true,
            checkIdentity: () async {},
            computeSteps: (a, b) async {
              invoked = true;
              return [];
            }),
        refused);
    expect(invoked, isFalse);
  });

  test('同路径复刻对象、重名条目和跨目录条目都不发起读取', () async {
    final fake = ServerFile(name: right.name, path: right.path);
    const another = ServerFile(name: 'note.txt', path: '/ops/sub/note.txt');
    expect(
        CompareSelection(left, [left, right, fake, another]).options, isEmpty);
    expect(() => CompareSelection(left, [left, left, right]), refused);
    expect(() => CompareSelection(left, [right]), refused);
    var reads = 0;
    for (final other in [fake, another, left, null]) {
      await expectLater(
          selection.compare(
              remote: other,
              isCurrent: () => true,
              checkIdentity: () async {},
              read: (entry) async {
                reads++;
                return 'untrusted';
              }),
          refused);
    }
    expect(reads, 0);
  });

  test('本机对照脱敏后完全相同，但原字节等长替换也须拒绝', () async {
    final temp = await Directory.systemTemp.createTemp('rd-comparison-test-');
    addTearDown(() => temp.delete(recursive: true));
    final file = File('${await temp.resolveSymbolicLinks()}/app.conf');
    const content = 'port=9011\npassword=FIRST\n';
    await file.writeAsString(content);
    final old = await file.lastModified();
    var ran = false;
    await expectLater(
        selection.compare(
            local: file,
            read: (_) async => content,
            isCurrent: () => true,
            checkIdentity: () async {},
            computeSteps: (a, b) async {
              ran = true;
              expect(a, b);
              await file.writeAsString(content.replaceFirst('FIRST', 'AFTER'));
              await file.setLastModified(old);
              return [0, 0];
            }),
        refused);
    expect(ran, isTrue);
  }, skip: !Platform.isLinux && !Platform.isWindows);

  test('后端错误及异常回执不产生伪一致结论', () async {
    for (final result in [
      <int>[],
      [0],
      [1],
      [-1],
      [-1, 2],
      [-1, 1, 1],
      null
    ]) {
      await expectLater(
          selection.compare(
              remote: right,
              read: (entry) async => entry.name,
              isCurrent: () => true,
              checkIdentity: () async {},
              computeSteps: (a, b) async =>
                  result ?? (throw StateError('CANARY-FAILURE'))),
          throwsA(isA<ServerPreviewFailure>()
              .having((e) => e.message, 'message', isNot(contains('CANARY')))));
    }
  });
}
