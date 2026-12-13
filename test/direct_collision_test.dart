import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_transfer.dart';

void main() {
  final local = InternetAddress.loopbackIPv4;
  const limit = Duration(seconds: 10);
  late Directory root, dest;
  late DirectTransfer receiver, sender;
  late File first, second;
  File target(String name) => File('${dest.path}/$name');
  File existing(String name) => target(name)..writeAsStringSync('原文件');
  TransferOffer offer(String name) =>
      TransferOffer(name: name, size: 10, sha256: 'a' * 64, peer: '127.0.0.1');
  DirectSavePlan preview(List<String> names) =>
      DirectSavePlan.preview(dest, names.map(offer).toList());

  setUp(() {
    root = Directory.systemTemp.createTempSync('rd-collision-');
    addTearDown(() => root.deleteSync(recursive: true));
    dest = Directory('${root.path}/inbox')..createSync();
    first = File('${root.path}/report.zip')..writeAsStringSync('第一份');
    second = File('${root.path}/readme.txt')..writeAsStringSync('第二份');
    receiver = DirectTransfer();
    sender = DirectTransfer();
    addTearDown(receiver.cancel);
    addTearDown(sender.cancel);
  });

  test('预览只读，避开占用的编号、整批所有原名和其他已生成名', () {
    existing('report.zip');
    existing('report (2).zip');
    existing('归档.tar.gz');
    existing('README');
    final plan =
        preview(['report.zip', 'REPORT (3).zip', '归档.tar.gz', 'README']);
    expect(plan.hasConflicts, isTrue);
    expect(plan.names,
        ['report (4).zip', 'REPORT (3).zip', '归档 (2).tar.gz', 'README (2)']);
    expect(plan.names.clear, throwsUnsupportedError);
    expect(plan.keepBoth().names, same(plan.names));
    expect(dest.listSync(), hasLength(4));
  });

  test('长名称在 UTF-8 边界裁剪，扩展名过长则拒绝', () {
    final prefix = '文' * 83;
    final names = ['$prefix甲.7', '$prefix乙.7'];
    for (final name in names) {
      existing(name);
    }
    final plan = preview(names);
    expect(plan.names, ['$prefix (2).7', '$prefix (3).7']);
    expect(utf8.encode(plan.names.first), hasLength(255));
    final longSuffix = 'f.${'x' * 253}';
    existing(longSuffix);
    expect(() => preview([longSuffix]), throwsA(isA<TransferFailure>()));
  }, skip: Platform.isWindows);

  test('拒绝批内重名、危险路径、换行及伪造展示方向的控制字符', () {
    final invalid = throwsA(isA<TransferFailure>());
    expect(() => preview(['name', 'NAME']), invalid);
    for (final name in [
      '../report.zip',
      r'..\report.zip',
      'NUL.txt',
      'bad.',
      '.hidden',
      for (final control in [
        '\u061c',
        '\u200e',
        '\u200f',
        '\u2028',
        '\u2029',
        '\u202e'
      ])
        'a.txt$control另存为  b.txt'
    ]) {
      expect(() => preview([name]), invalid);
    }
    expect(preview(['工程师👩‍💻.pdf']).hasConflicts, isFalse);
    Directory(target('folder').path).createSync();
    expect(() => preview(['folder']), invalid);
    expect(() => DirectSavePlan.preview(Directory(''), [offer('a')]), invalid);
  });

  test('不跟随目标链接，也不占用仅有悬空链接的候选名', () {
    Link(target('alias').path).createSync(first.path);
    expect(() => preview(['alias']), throwsA(isA<TransferFailure>()));
    existing('report.zip');
    Link(target('report (2).zip').path).createSync('${root.path}/missing');
    expect(preview(['report.zip']).names, ['report (3).zip']);
    expect(first.readAsStringSync(), '第一份');
  }, skip: Platform.isWindows);

  test('旧单文件发送入口等待明确批准后另存，保留原文件和回执', () async {
    final original = existing('report.zip');
    final decision = Completer<DirectSavePlan?>();
    final pending = Completer<DirectSavePlan>();
    final commits = <int>[];
    var bytes = 0;
    final code = await receiver.listenPlanned(local,
        accept: (offers) {
          pending.complete(DirectSavePlan.preview(dest, offers));
          return decision.future;
        },
        onSaved: commits.add,
        onProgress: (_, n, __) => bytes = n);
    final sending = sender.send(code, first);
    final plan = await pending.future.timeout(limit);
    expect(plan.names, ['report (2).zip']);
    expect(bytes, 0);
    expect(dest.listSync(), hasLength(1));
    decision.complete(plan.keepBoth());
    await sending.timeout(limit);
    final copy = await receiver.received.timeout(limit);
    expect(copy.uri.pathSegments.last, 'report (2).zip');
    expect(copy.readAsBytesSync(), first.readAsBytesSync());
    expect(commits, [0]);
    expect(bytes, first.lengthSync());
    expect(original.readAsStringSync(), '原文件');
  });

  Future<void> failure(String code, {int saved = 0}) async {
    final failed = throwsA(isA<BatchTransferFailure>()
        .having((e) => e.completed, '已保存/确认', saved)
        .having((e) => e.uncertain, '结果未明', isFalse));
    await Future.wait([
      expectLater(receiver.receivedBatch, failed),
      expectLater(sender.sendBatch(code, [first, second]), failed)
    ]).timeout(limit);
  }

  test('只预览不批准时整批拒绝，无正文和部分保存', () async {
    final original = existing('readme.txt');
    var bytes = 0;
    final code = await receiver.listenPlanned(local,
        accept: (items) async => DirectSavePlan.preview(dest, items),
        onProgress: (_, n, __) => bytes += n);
    await failure(code);
    expect(bytes, 0);
    expect(original.readAsStringSync(), '原文件');
    expect(dest.listSync(), hasLength(1));
  });

  test('批准仅对本次请求生效，无法重放同名同摘要的其他请求', () async {
    existing('report.zip');
    final code = await receiver.listenPlanned(local, accept: (items) async {
      final others = [
        for (final item in items)
          TransferOffer(
              name: item.name,
              size: item.size,
              sha256: item.sha256,
              peer: item.peer)
      ];
      return DirectSavePlan.preview(dest, others).keepBoth();
    });
    await failure(code);
    expect(dest.listSync(), hasLength(1));
  });

  test('预览后保存目录被移走，不能写入同路径新建的目录', () async {
    existing('readme.txt');
    final code = await receiver.listenPlanned(local, accept: (items) async {
      final plan = DirectSavePlan.preview(dest, items);
      dest.renameSync('${root.path}/old');
      dest.createSync();
      return plan.keepBoth();
    });
    await failure(code);
    expect(dest.listSync(), isEmpty);
    expect(File('${root.path}/old/readme.txt').readAsStringSync(), '原文件');
  });

  test('确认前末项候选名被占用，首项也不写入且不改号', () async {
    final original = existing('readme.txt');
    final code = await receiver.listenPlanned(local, accept: (items) async {
      final plan = DirectSavePlan.preview(dest, items);
      target(plan.names.last).writeAsStringSync('抢先建立');
      return plan.keepBoth();
    });
    await failure(code);
    expect(dest.listSync(), hasLength(2));
    expect(original.readAsStringSync(), '原文件');
    expect(target('readme (2).txt').readAsStringSync(), '抢先建立');
  });

  test('传输中末项竞争落盘时保留已确认前缀，不覆盖、不改号、无残留', () async {
    final one = existing('report.zip'), two = existing('readme.txt');
    final commits = <int>[];
    final code = await receiver.listenPlanned(local,
        accept: (items) async => DirectSavePlan.preview(dest, items).keepBoth(),
        onSaved: commits.add,
        onProgress: (i, n, total) {
          if (i == 1 && n == total) {
            target('readme (2).txt').writeAsStringSync('抢先建立');
          }
        });
    await failure(code, saved: 1);
    expect(commits, [0]);
    expect(dest.listSync(), hasLength(4));
    expect(one.readAsStringSync(), '原文件');
    expect(two.readAsStringSync(), '原文件');
    expect(target('report (2).zip').readAsStringSync(), '第一份');
    expect(target('readme (2).txt').readAsStringSync(), '抢先建立');
  });
}
