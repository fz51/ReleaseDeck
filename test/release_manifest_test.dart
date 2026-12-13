import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/release_manifest.dart';

ReleaseItem item(String name,
        {List<String> deps = const [],
        String file = 'app.zip',
        int size = 1}) =>
    ReleaseItem(
        name: name,
        fileName: file,
        version: 'v1',
        sha256: 'a' * 64,
        size: size,
        dependsOn: deps);
ReleaseManifest manifest(List<ReleaseItem> items) => ReleaseManifest(
    project: '支付网关', projectId: 'd' * 64, version: 'v10.1', items: items);

void main() {
  late Directory work;
  File local(String name) => File('${work.path}/$name');
  setUp(() async {
    work = await Directory.systemTemp.createTemp('release-manifest-');
    addTearDown(() => work.delete(recursive: true));
  });

  test('清单冻结输入，重启反序列化后保持摘要和稳定依赖顺序', () {
    final deps = ['api'];
    final entries = [
      item('web', deps: deps),
      item('cache'),
      item('api'),
      item('other')
    ];
    final plan = manifest(entries);
    deps.clear();
    entries.clear();
    expect(plan.ordered.map((e) => e.name), ['cache', 'api', 'web', 'other']);
    expect(() => plan.items.clear(), throwsUnsupportedError);
    expect(() => plan.ordered.clear(), throwsUnsupportedError);
    expect(
        () => plan.items.first.dependsOn.add('other'), throwsUnsupportedError);
    final text = jsonEncode(plan);
    final loaded = ReleaseManifest.fromJson(jsonDecode(text));
    expect(loaded.digest, sha256.convert(utf8.encode(text)).toString());
    expect(loaded.digest, plan.digest);
    expect(loaded.items.first.template, 'static');
    expect(loaded.items.first.dependsOn, ['api']);
    expect(
        ReleaseManifest.fromJson({...plan.toJson(), 'projectId': '1' * 32})
            .digest,
        isNot(plan.digest));
  });

  test('拒绝缺失、重复、自引用和循环依赖以及超限清单', () {
    for (final list in <List<ReleaseItem>>[
      [],
      [item('a'), item('A')],
      [
        item('a', deps: ['missing'])
      ],
      [
        item('a', deps: ['b']),
        item('b', deps: ['c']),
        item('c', deps: ['a'])
      ],
      List.generate(65, (i) => item('svc$i')),
      List.generate(5, (i) => item('svc$i', size: 2 * 1024 * 1024 * 1024)),
    ]) {
      expect(() => manifest(list), throwsFormatException);
    }
    expect(() => item('a', deps: ['a']), throwsFormatException);
    expect(() => item('a', deps: ['b', 'B']), throwsFormatException);
    expect(() => item('a', size: 0), throwsFormatException);
    expect(() => item('a', size: 2 * 1024 * 1024 * 1024 + 1),
        throwsFormatException);
  });

  test('拒绝危险文件名、非法类型、歧义身份和额外连接字段', () {
    for (final file in [
      '',
      '.',
      '..',
      '../x',
      r'..\x',
      r'C:\test',
      'a:b',
      'NUL.txt',
      'lpt1',
      'a.',
      'x\n.php',
      '网' * 90
    ]) {
      expect(() => item('api', file: file), throwsFormatException);
    }
    final entry = item('api').toJson();
    for (final patch in <Map<String, dynamic>>[
      {
        'dependsOn': [1]
      },
      {'sha256': 'x' * 64},
      {'size': 1.0},
      {'version': '../v1'},
      {'compatibility': 'token=secret'},
      {'compatibility': 'D:/home/test'},
      {'compatibility': 'https://private.example'},
      {'template': 'run --shell'},
      {'host': 'private.example'}
    ]) {
      expect(() => ReleaseItem.fromJson({...entry, ...patch}),
          throwsFormatException);
    }
    final m = manifest([item('a')]).toJson();
    for (final patch in <Map<String, dynamic>>[
      {'projectId': 'ab'},
      {'schema': 2},
      {
        'items': [null]
      },
      {'password': 'test'}
    ]) {
      expect(() => ReleaseManifest.fromJson({...m, ...patch}),
          throwsFormatException);
    }
  });

  test('跨端提取同名多制品，原文件与离线包删除后仍可读取，清理可重复', () async {
    final bytes = Uint8List.fromList(List.generate(900000, (i) => i % 256));
    final a = await local('a/网站.zip').create(recursive: true);
    final b = await local('b/网站.zip').create(recursive: true);
    await a.writeAsBytes(bytes);
    await b.writeAsString('second');
    final m = manifest([
      await ReleaseItem.fromFile('web', 'v1', a,
          dependsOn: ['api'], compatibility: '需要 API v2'),
      await ReleaseItem.fromFile('api', 'v2', b, template: 'java')
    ]);
    final pack = local('版本.rdbundle');
    await ReleaseBundle.write(pack, m, {'web': a, 'api': b});
    final raw = await pack.readAsBytes();
    expect(utf8.decode(raw, allowMalformed: true), isNot(contains(work.path)));
    await a.delete();
    await b.delete();
    final bundle = await ReleaseBundle.open(pack);
    addTearDown(bundle.close);
    await pack.delete();
    expect(bundle.manifest.digest, m.digest);
    expect(bundle.manifest.items.first.compatibility, '需要 API v2');
    expect(bundle.manifest.items.last.template, 'java');
    final one = bundle.files['web']!;
    final two = bundle.files['api']!;
    expect(one.path, isNot(two.path));
    expect(await one.readAsBytes(), orderedEquals(bytes));
    expect(await two.readAsString(), 'second');
    await Future.wait([bundle.close(), bundle.close()]);
    expect(await one.parent.parent.exists(), isFalse);
  });

  test('直接暂存独立副本，源文件等长变化也会阻止写出和暂存', () async {
    final file = await local('app.jar').writeAsString('abc');
    final m = manifest([await ReleaseItem.fromFile('api', 'v2', file)]);
    final files = {'api': file};
    final bundle = await ReleaseBundle.fromFiles(m, files);
    addTearDown(bundle.close);
    await file.writeAsString('xyz');
    expect(await bundle.files['api']!.readAsString(), 'abc');
    final out = local('release.rdbundle');
    await expectLater(ReleaseBundle.fromFiles(m, files), throwsFormatException);
    await expectLater(
        ReleaseBundle.write(out, m, files), throwsFormatException);
    await expectLater(
        ReleaseBundle.write(out, m, {'other': file}), throwsFormatException);
    expect(await work.list().map((f) => f.path).toList(), [file.path]);
    await out.writeAsString('existing');
    await expectLater(ReleaseBundle.write(out, m, files),
        throwsA(isA<FileSystemException>()));
    expect(await out.readAsString(), 'existing');
  });

  test('数据、清单篡改、错误长度、截断或尾随数据均拒绝', () async {
    final file = await local('a.txt').writeAsString('testdata');
    final plan = manifest([await ReleaseItem.fromFile('api', 'v1', file)]);
    final out = local('release.rdbundle');
    await ReleaseBundle.write(out, plan, {'api': file});
    final raw = await out.readAsBytes();
    for (final broken in [
      raw.sublist(0, 21),
      raw.sublist(0, raw.length - 1),
      [...raw, 0],
      [...raw]..[0] = 0,
      [...raw]..[4] = 255,
      [...raw]..[8] ^= 1,
      [...raw]..[42] ^= 1,
      [...raw]..[raw.length - 1] ^= 1,
    ]) {
      await out.writeAsBytes(broken);
      await expectLater(ReleaseBundle.open(out), throwsFormatException);
    }
    // 即使重算包头摘要，伪造者也不能越过字段和路径检查。
    final json = jsonEncode(plan);
    for (final text in [
      json.replaceFirst('a.txt', '../outside.txt'),
      json.replaceFirst('{', '{"schema":1,'),
      json.replaceFirst('"size":8', '"size":999999999999'),
    ]) {
      final bytes = utf8.encode(text);
      final prefix = ByteData(8)
        ..setUint32(0, 0x52444231)
        ..setUint32(4, bytes.length);
      await out.writeAsBytes([
        ...prefix.buffer.asUint8List(),
        ...sha256.convert(bytes).bytes,
        ...bytes,
        ...utf8.encode('testdata')
      ]);
      await expectLater(ReleaseBundle.open(out), throwsFormatException);
    }
  });

  test('制品和包不能引用符号链接', () async {
    final file = await local('app.jar').writeAsString('abc');
    final link = await Link(local('proxy').path).create(file.path);
    await expectLater(ReleaseItem.fromFile('api', 'v1', File(link.path)),
        throwsFormatException);
    await expectLater(
        ReleaseBundle.open(File(link.path)), throwsFormatException);
    final m = manifest([await ReleaseItem.fromFile('api', 'v1', file)]);
    await expectLater(ReleaseBundle.write(File(link.path), m, {'api': file}),
        throwsA(isA<FileSystemException>()));
    expect(await file.readAsString(), 'abc');
  }, skip: Platform.isWindows);
}
