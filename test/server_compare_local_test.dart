import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_compare_local.dart';
import 'package:releasedeck/server_preview.dart';

// 始终打开真实测试文件；可在字节边界伪造非 EOF 响应，或在关闭与复核之间换文件。
class _Probe implements File {
  _Probe(this.source, {this.extra = false, this.afterClose});
  final File source;
  final bool extra;
  final Future<void> Function()? afterClose;
  int opened = 0, closed = 0, bytes = 0, probes = 0;
  FileMode? requested;
  List<int>? buffer;

  Future<String> compare({bool Function()? current}) {
    final owner = Zone.current;
    return IOOverrides.runZoned(
      () => readLocalComparison(source, isCurrent: current ?? () => true),
      createFile: (name) => name == path ? this : owner.run(() => File(name)),
      fseGetType: (name, follow) =>
          owner.run(() => FileSystemEntity.type(name, followLinks: follow)),
      stat: (name) => owner.run(() => FileStat.stat(name)),
    );
  }

  @override
  String get path => source.path;
  @override
  Directory get parent => source.parent;
  @override
  Future<String> resolveSymbolicLinks() => source.resolveSymbolicLinks();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    opened++;
    requested = mode;
    return _Handle(this, await source.open(mode: FileMode.read));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Handle implements RandomAccessFile {
  _Handle(this.probe, this.input);
  final _Probe probe;
  final RandomAccessFile input;
  @override
  Future<int> length() => input.length();
  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) async {
    probe.buffer = buffer;
    final count = await input.readInto(buffer, start, end);
    probe.bytes += count;
    return count;
  }

  @override
  Future<int> readByte() async {
    probe.probes++;
    final next = await input.readByte();
    return next == -1 && probe.extra ? 65 : next;
  }

  @override
  Future<void> close() async {
    await input.close();
    probe.closed++;
    await probe.afterClose?.call();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory home;
  setUp(() async {
    final temp = await Directory.systemTemp.createTemp('rd-compare-');
    home = Directory(await temp.resolveSymbolicLinks());
    addTearDown(() => temp.delete(recursive: true));
  });

  File local(String name) => File(
      '${home.path}${Platform.pathSeparator}${name.replaceAll('/', Platform.pathSeparator)}');
  Future<String> read(File file) =>
      readLocalComparison(file, isCurrent: () => true);
  Matcher denied() => throwsA(isA<ServerPreviewFailure>().having(
      (e) => e.message,
      '固定安全提示',
      allOf(isNot(contains(home.path)), isNot(contains('CANARY')))));

  test('空文件与跨块 UTF-8 在 64 KiB 边界完整返回，超出一字节不打开文件', () async {
    final file = await local('环境 100% #1.txt').create();
    expect(await read(file), isEmpty);
    final maxText = '${'界' * (serverPreviewLimit ~/ 3)}a';
    expect(utf8.encode(maxText), hasLength(serverPreviewLimit));
    await file.writeAsString(maxText);
    final exact = _Probe(file);
    expect(await exact.compare(), maxText);
    expect(exact.requested, FileMode.read);
    expect(exact.bytes, serverPreviewLimit);
    expect(exact.probes, 1);
    expect(exact.closed, 1);
    expect(exact.buffer, everyElement(0));
    await file.writeAsString('${maxText}b');
    final oversized = _Probe(file);
    await expectLater(oversized.compare(), denied());
    expect(oversized.opened, 0);
  });

  test('先完整读取再脱敏，跨块口令、嵌套数组和 URL 均与远端预览一致，原文不写回', () async {
    final text = '${'x\n' * 8190}password=one CANARY_A\r\n'
        '{"credentials":[[],\n"CANARY_B"]}\n'
        'url=postgres://ops:CANARY_C&token=abc@host/db\n'
        'port=8080\n';
    final file = await local('settings.conf').writeAsString(text);
    final displayed = await read(file);
    expect(displayed, serverPreviewDisplay(text));
    expect(displayed, isNot(contains('CANARY')));
    expect(displayed, contains('password=[REDACTED]'));
    expect(displayed, contains('port=8080'));
    expect(await file.readAsString(), text);
    expect(await home.list().map((entry) => entry.path).toList(), [file.path]);
  });

  test('拒绝无效 UTF-8、二进制、控制或隐形字符、私钥和凭据文档', () async {
    final file = local('CANARY.txt');
    for (final data in <List<int>>[
      [0xc0, 0xaf],
      [0xf0, 0x9f, 0x98],
      [65, 0, 66],
      utf8.encode('CANARY\u001b[31m'),
      utf8.encode('pass\u2060word=CANARY'),
      utf8.encode('-----BEGIN OPENSSH PRIVATE KEY-----\nCANARY'),
      utf8.encode('kind: Secret\ndata:\n  value: CANARY'),
      utf8.encode('{"kty":"RSA","d":"CANARY"}'),
    ]) {
      await file.writeAsBytes(data);
      await expectLater(read(file), denied());
    }
  });

  test('路径越界、目录、缺失文件、敏感项及其子目录均不能交付本机文本', () async {
    for (final name in [
      'id_ed25519',
      'private.pem',
      '.env.production',
      '.ssh/config',
      '.AWS/config',
      '.gnupg/a',
      '.kube/ctx',
      '.docker/config.json',
      'credentials/CANARY.txt',
      'bad\u202ename.txt',
    ]) {
      final file = local(name);
      await file.parent.create(recursive: true);
      await file.writeAsString('CANARY');
      final probe = _Probe(file);
      await expectLater(probe.compare(), denied());
      expect(probe.opened, 0, reason: name);
    }
    await local('ok.txt').writeAsString('CANARY');
    for (final file in [
      File(home.path),
      File('CANARY.txt'),
      local('CANARY-missing.txt'),
      local('.ssh/../ok.txt'),
      local('./ok.txt'),
      if (Platform.isWindows)
        File('${local('ok.txt').path}:CANARY')
      else
        File(r'C:\CANARY.txt'),
    ]) {
      await expectLater(read(file), denied());
    }
  });

  test('末级链接和祖先链接即使指向同一份文件也被拒绝', () async {
    final source = await local('real/sub/ok.txt').create(recursive: true);
    await source.writeAsString('CANARY');
    final leaf = await Link(local('alias.txt').path).create(source.path);
    await Link(local('alias').path).create(local('real').path);
    await expectLater(read(File(leaf.path)), denied());
    await expectLater(read(local('alias/sub/ok.txt')), denied());
    expect(await read(source), 'CANARY');
  }, skip: Platform.isWindows);

  test('即使句柄与路径声明相同长度，EOF 响应异常时也不交付截断文本', () async {
    for (final size in [0, 15, serverPreviewLimit]) {
      final file = await local('sample.txt').writeAsString('a' * size);
      final probe = _Probe(file, extra: true);
      await expectLater(probe.compare(), denied());
      expect(probe.bytes, size);
      expect(probe.probes, 1);
      expect(probe.closed, 1);
    }
  });

  test('读取后长度、时间戳或父目录身份改变，丢弃旧内容', () async {
    for (final change in ['size', 'time', if (!Platform.isWindows) 'link']) {
      final file = await local('$change/notes.txt').create(recursive: true);
      await file.writeAsString('CANARY');
      final probe = _Probe(file, afterClose: () async {
        if (change == 'size') {
          await file.writeAsString('changed length');
        } else if (change == 'time') {
          await file.setLastModified(DateTime.utc(2000));
        } else {
          final path = file.parent.path;
          final moved = await file.parent.rename(local('moved').path);
          await Link(path).create(moved.path);
        }
      });
      await expectLater(probe.compare(), denied());
      expect(probe.bytes, 6);
      expect(probe.closed, 1);
    }
  });

  test('初始失权、读取中撤权、关闭后撤权与回调异常均不返回结果或内部错误', () async {
    final file = await local('CANARY.txt').writeAsString('x\n' * 20000);
    final blocked = _Probe(file);
    await expectLater(blocked.compare(current: () => false), denied());
    expect(blocked.opened, 0);
    await expectLater(
        readLocalComparison(file,
            isCurrent: () => throw ServerPreviewFailure('CANARY ${file.path}')),
        denied());
    final partial = _Probe(file);
    await expectLater(
        partial.compare(current: () => partial.bytes == 0), denied());
    expect(partial.bytes, inInclusiveRange(1, 39999));
    expect(partial.probes, 0);
    expect(partial.closed, 1);
    expect(partial.buffer, everyElement(0));
    final after = _Probe(file);
    await expectLater(
        after.compare(current: () => after.closed == 0), denied());
    expect(after.closed, 1);
  });
}
