import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/static_site.dart';

void main() {
  late Directory root, source;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('static-site-test-');
    source = await Directory('${root.path}/source').create();
    addTearDown(() => root.delete(recursive: true));
  });

  Future<File> put(String relative, [String value = 'public content']) async {
    final file = File('${source.path}/$relative');
    await file.parent.create(recursive: true);
    return file.writeAsString(value);
  }

  Future<Directory> workspace() async {
    final directory = await StaticSite.createWorkspace();
    addTearDown(() => directory.delete(recursive: true));
    return directory;
  }

  test('私有工作区为空且 POSIX 权限固定0700，公开暂存目录仍被拒绝', () async {
    await put('index.html');
    final preview = await StaticSite.scan(source);
    final private = await workspace();
    expect(await private.list().isEmpty, isTrue);
    if (!Platform.isWindows) {
      expect((await private.stat()).mode & 0x1ff, 0x1c0);
      final public = await Directory('${root.path}/public').create();
      final changed = await Process.run('python3', [
        '-B',
        '-c',
        'import os,sys;os.chmod(sys.argv[1],0o755)',
        public.path
      ]);
      expect(changed.exitCode, 0);
      await expectLater(preview.build(public), throwsFormatException);
      expect(await public.list().isEmpty, isTrue);
    }
    expect((await preview.build(private)).uri.pathSegments.last, 'site.zip');
  });

  test('嵌套中文文件生成规范STORE ZIP，实际runner安全解包可安装', () async {
    await put('index.html', '<h1>离线网站</h1>');
    await put('资源/页面.html', '中文内容');
    await File('${source.path}/资源/data.bin').writeAsBytes([0, 1, 2, 255]);
    await Directory('${source.path}/空目录').create();
    final preview = await StaticSite.scan(source);
    expect(preview.paths, ['index.html', '资源/data.bin', '资源/页面.html']);
    expect(preview.bytes,
        utf8.encode('<h1>离线网站</h1>').length + utf8.encode('中文内容').length + 4);
    expect(() => preview.paths.add('injected'), throwsUnsupportedError);
    final zip = await preview.build(await workspace());
    final raw = await zip.readAsBytes();
    expect(latin1.decode(raw), isNot(contains(source.path)));
    final unpacked = await Directory('${root.path}/unpacked').create();
    final process = await Process.run('python3', [
      '-B',
      '-c',
      r'''
import importlib.util,json,pathlib,stat,sys,zipfile
archive,destination,runner=map(pathlib.Path,sys.argv[1:])
with zipfile.ZipFile(archive) as bundle:
    assert bundle.testzip() is None
    assert all(i.compress_type==zipfile.ZIP_STORED for i in bundle.infolist())
    assert all(i.flag_bits & 0x800 for i in bundle.infolist())
    assert all(i.date_time==(1980,1,1,0,0,0) for i in bundle.infolist())
    assert all(stat.S_IFMT(i.external_attr >> 16)==(stat.S_IFDIR if i.is_dir() else stat.S_IFREG) for i in bundle.infolist())
spec=importlib.util.spec_from_file_location('isolated_runner',runner)
module=importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
module.unpack_zip(archive,destination)
assert (destination/'index.html').read_text()=='<h1>离线网站</h1>'
assert (destination/'资源'/'页面.html').read_text()=='中文内容'
assert (destination/'资源'/'data.bin').read_bytes()==bytes([0,1,2,255])
assert (destination/'空目录').is_dir()
print(json.dumps({'files':3,'safe':True}))
''',
      zip.path,
      unpacked.path,
      File('assets/runner.py').absolute.path
    ]);
    expect(process.exitCode, 0, reason: process.stderr.toString());
    expect(jsonDecode(process.stdout.toString()), {'files': 3, 'safe': true});
  });

  test('同名同内容在新扫描后字节确定，不携带源路径或mtime', () async {
    final file = await put('index.html', 'same bytes');
    await put('assets/logo.svg', '<svg/>');
    final first = await StaticSite.scan(source);
    final firstZip = await first.build(await workspace());
    await file.setLastModified(DateTime.utc(2020, 1, 2));
    final second = await StaticSite.scan(source);
    final secondZip = await second.build(await workspace());
    expect(await firstZip.readAsBytes(), await secondZip.readAsBytes());
  });

  test('隐藏文件和疑似密钥拒绝且不静默忽略', () async {
    for (final path in [
      '.env',
      '.env.production',
      '.git/config',
      '.DS_Store',
      '.well-known/value',
      'id_ed25519',
      'server.pem',
      'private.key',
      'credentials.json',
      'secret.txt',
      'api-key.json'
    ]) {
      final caseDir =
          await Directory('${root.path}/case-${path.hashCode}').create();
      final file = File('${caseDir.path}/$path');
      await file.parent.create(recursive: true);
      await file.writeAsString('content');
      await expectLater(
          StaticSite.scan(caseDir),
          throwsA(isA<FormatException>()
              .having((e) => e.message, 'reason', contains('整理'))));
    }
  });

  test('常见凭据、URL认证和跨块私钥检测不回显秘密', () async {
    for (final value in [
      '-----BEGIN OPENSSH PRIVATE KEY-----\nPRIVATE_SECRET\n-----END OPENSSH PRIVATE KEY-----',
      '${'x' * (64 * 1024 - 12)}-----BEGIN RSA PRIVATE KEY-----\nPRIVATE_SECRET',
      '{"password":"PRIVATE_SECRET"}',
      '{"token":"PRIVATE_SECRET"}',
      'password=PRIVATE_SECRET',
      'export API_KEY=PRIVATE_SECRET',
      'Authorization: Bearer PRIVATE_SECRET_VALUE',
      'https://user:PRIVATE_SECRET@example.invalid/path',
      'AKIA1234567890ABCDEF',
      'ghp_123456789012345678901234567890',
    ]) {
      await put('index.html', value);
      await expectLater(
          StaticSite.scan(source),
          throwsA(isA<FormatException>()
              .having((e) => e.message, 'no raw secret',
                  isNot(contains('PRIVATE_SECRET')))
              .having((e) => e.message, 'no source path',
                  isNot(contains(source.path)))));
    }
    await put('index.html',
        '<input name="password"> password: "" token: "placeholder"');
    expect((await StaticSite.scan(source)).paths, ['index.html']);
  });

  test('拒绝链接、链接根目录和特殊文件', () async {
    if (Platform.isWindows) return;
    final outside = await File('${root.path}/outside').writeAsString('outside');
    final link = await Link('${source.path}/link').create(outside.path);
    await expectLater(StaticSite.scan(source), throwsFormatException);
    await link.delete();
    final linkedRoot = await Link('${root.path}/linked').create(source.path);
    await expectLater(
        StaticSite.scan(Directory(linkedRoot.path)), throwsFormatException);
    final pipe = '${source.path}/pipe';
    final made = await Process.run(
        'python3', ['-B', '-c', 'import os,sys;os.mkfifo(sys.argv[1])', pipe]);
    expect(made.exitCode, 0);
    await expectLater(StaticSite.scan(source), throwsFormatException);
  });

  test('大小写冲突和路径跳转被拒绝', () async {
    await put('A.html');
    await put('a.html');
    if (await source.list().length == 2) {
      await expectLater(StaticSite.scan(source), throwsFormatException);
    }
    final actual = await Directory('${root.path}/actual').create();
    await File('${actual.path}/index.html').writeAsString('hello');
    await expectLater(StaticSite.scan(Directory('${source.path}/../actual')),
        throwsFormatException);
  });

  test('扫描后改动、增删、移走或新增隐藏内容均拒绝并保留源文件', () async {
    for (final kind in ['content', 'add', 'delete', 'move', 'hidden']) {
      final caseDir = await Directory('${root.path}/$kind').create();
      final file =
          await File('${caseDir.path}/index.html').writeAsString('first');
      final preview = await StaticSite.scan(caseDir);
      if (kind == 'content') {
        final time = (await file.stat()).modified;
        await file.writeAsString('other');
        await file.setLastModified(time);
      } else if (kind == 'add' || kind == 'hidden') {
        await File('${caseDir.path}/${kind == 'hidden' ? '.env' : 'new.txt'}')
            .writeAsString('new');
      } else if (kind == 'delete') {
        await file.delete();
      } else {
        await file.rename('${caseDir.path}/renamed.html');
      }
      final output = await workspace();
      await expectLater(preview.build(output), throwsFormatException);
      expect(await output.list().isEmpty, isTrue);
      expect(await caseDir.exists(), isTrue);
    }
  });

  test('空目录、过深目录、超限文件在读取前拒绝', () async {
    await expectLater(StaticSite.scan(source), throwsFormatException);
    var deep = source;
    for (var i = 0; i < 64; i++) {
      deep = await Directory('${deep.path}/d').create();
    }
    await File('${deep.path}/index.html').writeAsString('deep');
    await expectLater(StaticSite.scan(source), throwsFormatException);
    await source.delete(recursive: true);
    await source.create();
    final file =
        await File('${source.path}/big.bin').open(mode: FileMode.write);
    await file.truncate(2 * 1024 * 1024 * 1024 + 1);
    await file.close();
    await expectLater(StaticSite.scan(source), throwsFormatException);
  });

  test('构建期间源文件被更改或增添时清理本次ZIP，不删除源文件', () async {
    final small = await put('a.html', 'first');
    final large = await File('${source.path}/z.bin').open(mode: FileMode.write);
    await large.truncate(32 * 1024 * 1024);
    await large.close();
    final preview = await StaticSite.scan(source);
    final output = await workspace();
    var finished = false;
    final completion = preview
        .build(output)
        .then<Object>((file) => file, onError: (Object error) => error)
        .whenComplete(() => finished = true);
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (!await File('${output.path}/site.zip').exists() &&
        !finished &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(finished, isFalse, reason: '大文件构建应在工作 isolate 中继续执行');
    await small.writeAsString('edited');
    await put('late.txt', 'new');
    expect(await completion, isA<FormatException>());
    expect(await output.list().isEmpty, isTrue);
    expect(await small.readAsString(), 'edited');
    expect(await File('${source.path}/late.txt').exists(), isTrue);
  });

  test('超过20000个条目拒绝', () async {
    final generated = await Process.run('python3', [
      '-B',
      '-c',
      'from pathlib import Path;import sys;p=Path(sys.argv[1]);'
          '[(p/str(i)).touch() for i in range(20001)]',
      source.path
    ]);
    expect(generated.exitCode, 0);
    await expectLater(StaticSite.scan(source), throwsFormatException);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('暂存不得位于源目录内或覆盖已有内容，两个构建排他', () async {
    await put('index.html');
    final preview = await StaticSite.scan(source);
    final occupied = await workspace();
    final sentinel =
        await File('${occupied.path}/site.zip').writeAsString('existing');
    await expectLater(preview.build(occupied), throwsFormatException);
    expect(await sentinel.readAsString(), 'existing');
    final inside = await Directory('${source.path}/output').create();
    await expectLater(preview.build(inside), throwsFormatException);
    await inside.delete();
    // 删除会改变源目录时间，须重新明确扫描后再构建。
    final current = await StaticSite.scan(source);
    final target = await workspace();
    Future<bool> attempt() async {
      try {
        await current.build(target);
        return true;
      } on FormatException {
        return false;
      }
    }

    final results = await Future.wait([attempt(), attempt()]);
    expect(results.where((value) => value).length, 1);
    expect(await File('${target.path}/site.zip').length(), greaterThan(0));
  });
}
