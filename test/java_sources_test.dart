import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/java_sources.dart';
import 'package:releasedeck/private_workspace.dart';

void main() {
  late Directory root, source;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('java-sources-test-');
    source = await Directory('${root.path}/source').create();
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
  });

  Future<File> put(String relative, [String text = 'class Main {}\n']) async {
    final file = File('${source.path}/$relative');
    await file.parent.create(recursive: true);
    return file.writeAsString(text, flush: true);
  }

  Directory workspace() {
    final dir = privateWorkspace(root, 'compile-');
    return dir;
  }

  Matcher safeFailure() => isA<FormatException>()
      .having((error) => error.source, '无原始错误内容', isNull)
      .having((error) => error.message, '无原始路径', isNot(contains(root.path)))
      .having(
          (error) => error.message, '无秘密', isNot(contains('PRIVATE_VALUE')));

  void chmod(String path, int mode) {
    using((arena) {
      final change = DynamicLibrary.process().lookupFunction<
          Int32 Function(Pointer<Utf8>, Uint32),
          int Function(Pointer<Utf8>, int)>('chmod');
      expect(change(path.toNativeUtf8(allocator: arena), mode), 0);
    });
  }

  test('真实源码扫描和暂存：保留注释、包目录与UTF8原始字节，摘要不含根路径或时间', () async {
    const main = '/* 文件头\n * 离线 Java */\npackage demo;\n'
        'public class Main { String text = "中文😀"; }\n';
    const helper = '// header comment\npackage demo.util;\nclass Helper {}\n';
    final a = await put('demo/Main.java', main);
    await put('demo/util/Helper.java', helper);
    await Directory('${source.path}/empty').create();
    final snapshot = await JavaSources.scan(source);
    expect(snapshot.paths, ['demo/Main.java', 'demo/util/Helper.java']);
    expect(() => snapshot.paths.add('Injected.java'), throwsUnsupportedError);
    expect(
        snapshot.bytes, utf8.encode(main).length + utf8.encode(helper).length);
    expect(snapshot.root, source.absolute.path);
    final expected = sha256
        .convert(utf8.encode(jsonEncode([
          'ReleaseDeck/java-sources/v1',
          [
            ['demo/Main.java', sha256.convert(utf8.encode(main)).toString()],
            [
              'demo/util/Helper.java',
              sha256.convert(utf8.encode(helper)).toString()
            ],
          ]
        ])))
        .toString();
    expect(snapshot.digest, expected);
    final work = workspace();
    final sentinel = await File('${work.path}/keep').writeAsString('keep');
    await snapshot.stage(Directory('${work.path}/sources'));
    expect(await File('${work.path}/sources/demo/Main.java').readAsBytes(),
        utf8.encode(main));
    expect(
        await File('${work.path}/sources/demo/util/Helper.java').readAsString(),
        helper);
    expect(await Directory('${work.path}/sources/empty').exists(), isTrue);
    expect(await sentinel.readAsString(), 'keep');
    expect(await a.readAsString(), main);
    if (!Platform.isWindows) {
      expect(
          (await Directory('${work.path}/sources').stat()).mode & 0x1ff, 0x1c0);
    }
    await a.setLastModified(DateTime.utc(2020));
    final rescanned = await JavaSources.scan(source);
    expect(rescanned.digest, snapshot.digest);
    final second = await Directory('${root.path}/different').create();
    await Directory('${second.path}/demo/util').create(recursive: true);
    await File('${second.path}/demo/util/Helper.java').writeAsString(helper);
    await File('${second.path}/demo/Main.java').writeAsString(main);
    expect((await JavaSources.scan(second)).digest, expected);
    await File('${second.path}/demo/Main.java')
        .rename('${second.path}/demo/Other.java');
    expect((await JavaSources.scan(second)).digest, isNot(expected));
  });

  test('拒绝工程根、任意非java文件、隐藏内容及不兼容ASCII包类名称，不静默遗漏', () async {
    for (final name in [
      'pom.xml',
      'build.gradle',
      'README',
      'Main.class',
      'Main.JAVA',
      '.env',
      '.git/config',
      '.hidden/Main.java',
      'package-info.java',
      'module-info.java',
      'Main\$.java',
      '中文.java',
      'bad-name/Main.java',
      '2pkg/Main.java',
      'a b/Main.java',
      'CON.java',
      'util/PRN.java',
    ]) {
      final dir =
          await Directory('${root.path}/case${name.hashCode.abs()}').create();
      final file = File('${dir.path}/$name');
      await file.parent.create(recursive: true);
      await file.writeAsString('class Main {}');
      await expectLater(JavaSources.scan(dir), throwsA(safeFailure()));
    }
  });

  test('拒绝空树以及跨平台大小写文件和包目录冲突', () async {
    await Directory('${source.path}/empty').create();
    await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
    final hidden = await Directory('${root.path}/.source').create();
    await File('${hidden.path}/Main.java').writeAsString('class Main {}');
    await expectLater(JavaSources.scan(hidden), throwsA(safeFailure()));
    await put('Main.java');
    await put('main.java');
    if ((await source.list().toList()).length == 3) {
      await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
    }
    final other = await Directory('${root.path}/collision').create();
    await Directory('${other.path}/Com').create();
    await Directory('${other.path}/com').create();
    await File('${other.path}/Com/Main.java').writeAsString('class Main {}');
    if ((await other.list().toList()).length == 2) {
      await expectLater(JavaSources.scan(other), throwsA(safeFailure()));
    }
  });

  test('路径跳转、源根或祖先链接、文件链接、目录链接及悬空链接均拒绝', () async {
    final file = await put('Main.java');
    await expectLater(JavaSources.scan(Directory('${source.path}/../source')),
        throwsA(safeFailure()));
    if (Platform.isWindows) return;
    final alias = await Link('${root.path}/alias').create(source.path);
    await expectLater(
        JavaSources.scan(Directory(alias.path)), throwsA(safeFailure()));
    await Directory('${source.path}/pkg').create();
    await File('${source.path}/pkg/Other.java').writeAsString('class Other {}');
    await expectLater(JavaSources.scan(Directory('${alias.path}/pkg')),
        throwsA(safeFailure()));
    final linked = await Link('${source.path}/Copy.java').create(file.path);
    await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
    await linked.delete();
    final dirLink =
        await Link('${source.path}/linked').create('${source.path}/pkg');
    await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
    await dirLink.delete();
    await Link('${source.path}/Missing.java').create('${root.path}/absent');
    await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
  });

  test('拒绝系统、敏感配置路径及FIFO，不打开设备或阻塞等待管道', () async {
    if (Platform.isWindows) return;
    for (final path in ['/proc', '/dev', '/etc', '${root.path}/.ssh/source']) {
      await expectLater(
          JavaSources.scan(Directory(path)), throwsA(safeFailure()));
    }
    using((arena) {
      final mkfifo = DynamicLibrary.process().lookupFunction<
          Int32 Function(Pointer<Utf8>, Uint32),
          int Function(Pointer<Utf8>, int)>('mkfifo');
      expect(
          mkfifo(
              '${source.path}/Pipe.java'.toNativeUtf8(allocator: arena), 0x180),
          0);
    });
    await expectLater(
        JavaSources.scan(source).timeout(const Duration(seconds: 5)),
        throwsA(safeFailure()));
  });

  test('严格UTF8、无BOM、不可见控制字符，不把错误源码或路径放进异常', () async {
    final file = File('${source.path}/Main.java');
    for (final data in <List<int>>[
      [0xff, 0xfe, 0x00],
      [0xc0, 0xaf],
      [0xed, 0xa0, 0x80],
      [0xef, 0xbb, 0xbf, ...utf8.encode('class Main {}')],
      utf8.encode('class Main {\u0000}'),
      utf8.encode('//\u202e PRIVATE_VALUE\nclass Main {}'),
    ]) {
      await file.writeAsBytes(data, flush: true);
      await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
    }
    await file
        .writeAsString('/* 注释\r\n */\tclass Main { String text="中文😀"; }\n');
    expect((await JavaSources.scan(source)).paths, ['Main.java']);
  });

  test('检测常见硬编码凭据、私钥、URL用户信息及Java转义，不回显值', () async {
    for (final text in [
      'class Main { String password = "PRIVATE_VALUE"; }',
      'class Main { String dbPassword = "PRIVATE_VALUE"; }',
      'class Main { String api_key = "PRIVATE_VALUE"; }',
      r'class Main { String pass\u0077ord = "PRIVATE_VALUE"; }',
      r'class Main { String json = "{\"token\":\"PRIVATE_VALUE\"}"; }',
      '// https://user:PRIVATE_VALUE@example.invalid/path\nclass Main {}',
      '// Authorization: Bearer PRIVATE_VALUE_12345678\nclass Main {}',
      '// AKIA1234567890ABCDEF\nclass Main {}',
      '// ghp_123456789012345678901234567890\nclass Main {}',
      '// -----BEGIN OPENSSH PRIVATE KEY-----\n// PRIVATE_VALUE\nclass Main {}',
      '${' ' * (64 * 1024 - 12)}// -----BEGIN RSA PRIVATE KEY-----\nclass Main {}',
    ]) {
      await put('Main.java', text);
      await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
    }
    await put(
        'Main.java',
        'class Main { String password = System.getenv("PASSWORD"); '
            'String token = "placeholder"; String secret = "***"; }');
    expect((await JavaSources.scan(source)).paths, ['Main.java']);
  });

  test('文件数512允许、513拒绝；包目录数量受限', () async {
    for (var i = 0; i < 512; i++) {
      await put('C$i.java', 'class C$i {}');
    }
    expect((await JavaSources.scan(source)).paths.length, 512);
    await put('Extra.java');
    await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
    final dirs = await Directory('${root.path}/directories').create();
    await File('${dirs.path}/Main.java').writeAsString('class Main {}');
    for (var i = 0; i < 257; i++) {
      await Directory('${dirs.path}/p$i').create();
    }
    await expectLater(JavaSources.scan(dirs), throwsA(safeFailure()));
  });

  test('目录深度与180字节相对路径限制，在读取超限内容前拒绝', () async {
    final longest = '${'A' * 175}.java';
    await put(longest);
    expect((await JavaSources.scan(source)).paths, [longest]);
    await File('${source.path}/$longest').delete();
    await put('${'A' * 176}.java');
    await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
    await source.delete(recursive: true);
    await source.create();
    final allowed = '${List.filled(11, 'p').join('/')}/Main.java';
    await put(allowed);
    expect((await JavaSources.scan(source)).paths, [allowed]);
    await put('${List.filled(12, 'q').join('/')}/Main.java');
    await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
  });

  test('单件2MiB和总计16MiB允许，超过限制及时拒绝', () async {
    const size = 2 * 1024 * 1024;
    final data = Uint8List(size)..fillRange(0, size, 32);
    data.setRange(0, 13, utf8.encode('class Main {}'));
    for (var i = 0; i < 8; i++) {
      await File('${source.path}/Main$i.java').writeAsBytes(data);
    }
    expect((await JavaSources.scan(source)).bytes, 16 * 1024 * 1024);
    await File('${source.path}/Extra.java').writeAsString(' ');
    await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
    await source.delete(recursive: true);
    await source.create();
    final large =
        await File('${source.path}/Big.java').open(mode: FileMode.write);
    await large.truncate(size + 1);
    await large.close();
    await expectLater(JavaSources.scan(source), throwsA(safeFailure()));
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('扫描后的内容变更、增删、重命名、隐藏内容或空目录变化均拒绝暂存', () async {
    for (final kind in [
      'rewrite',
      'add',
      'delete',
      'rename',
      'hidden',
      'directory'
    ]) {
      source = await Directory('${root.path}/$kind').create();
      final file = await put('Main.java', 'class Main {}');
      final snapshot = await JavaSources.scan(source);
      final modified = (await file.stat()).modified;
      if (kind == 'rewrite') {
        await file.writeAsString('class Other{}', flush: true);
        await file.setLastModified(modified);
      } else if (kind == 'add' || kind == 'hidden') {
        await File('${source.path}/${kind == 'add' ? 'Added.java' : '.env'}')
            .writeAsString('added');
      } else if (kind == 'delete') {
        await file.delete();
      } else if (kind == 'rename') {
        await file.rename('${source.path}/Renamed.java');
      } else {
        await Directory('${source.path}/empty').create();
      }
      final work = workspace();
      final destination = Directory('${work.path}/sources');
      await expectLater(snapshot.stage(destination), throwsA(safeFailure()));
      expect(await destination.exists(), isFalse);
      expect(await source.exists(), isTrue);
    }
  });

  test('原文件或目录元数据变化、扫描后根路径被链接替换均拒绝', () async {
    final file = await put('Main.java');
    final snapshot = await JavaSources.scan(source);
    await file.setLastModified(DateTime.utc(2000));
    await expectLater(snapshot.stage(Directory('${workspace().path}/sources')),
        throwsA(safeFailure()));
    final fresh = await JavaSources.scan(source);
    if (Platform.isWindows) return;
    chmod(file.path, 0x180);
    await expectLater(fresh.stage(Directory('${workspace().path}/sources')),
        throwsA(safeFailure()));
    final again = await JavaSources.scan(source);
    final original = source.path;
    final moved = await source.rename('${root.path}/moved');
    await Link(original).create(moved.path);
    await expectLater(again.stage(Directory('${workspace().path}/sources')),
        throwsA(safeFailure()));
    expect(await File('${moved.path}/Main.java').exists(), isTrue);
  });

  test('暂存只能用私有sources路径，不覆盖既有文件、目录、链接或源树', () async {
    await put('Main.java');
    final snapshot = await JavaSources.scan(source);
    final occupied = workspace();
    final sentinel =
        await File('${occupied.path}/sources').writeAsString('existing');
    await expectLater(
        snapshot.stage(Directory(sentinel.path)), throwsA(safeFailure()));
    expect(await sentinel.readAsString(), 'existing');
    final hasDir = workspace();
    final existing = await Directory('${hasDir.path}/sources').create();
    await expectLater(snapshot.stage(existing), throwsA(safeFailure()));
    expect(await existing.list().isEmpty, isTrue);
    await expectLater(snapshot.stage(Directory('${workspace().path}/other')),
        throwsA(safeFailure()));
    await expectLater(snapshot.stage(Directory('${source.path}/sources')),
        throwsA(safeFailure()));
    if (!Platform.isWindows) {
      final public = await Directory('${root.path}/public').create();
      chmod(public.path, 0x1ed);
      await expectLater(snapshot.stage(Directory('${public.path}/sources')),
          throwsA(safeFailure()));
      expect(await public.list().isEmpty, isTrue);
      final external =
          await File('${root.path}/external').writeAsString('untouched');
      final linked = workspace();
      await Link('${linked.path}/sources').create(external.path);
      await expectLater(snapshot.stage(Directory('${linked.path}/sources')),
          throwsA(safeFailure()));
      expect(await external.readAsString(), 'untouched');
    }
  });

  test('同时暂存到同一路径只有一方能认领，后续重试保留既有输出', () async {
    await put('Main.java');
    final snapshot = await JavaSources.scan(source);
    final target = Directory('${workspace().path}/sources');
    Future<bool> attempt() async {
      try {
        await snapshot.stage(target);
        return true;
      } on FormatException {
        return false;
      }
    }

    final outcomes = await Future.wait([attempt(), attempt()]);
    expect(outcomes.where((value) => value).length, 1);
    expect(await File('${target.path}/Main.java').readAsString(),
        'class Main {}\n');
    await expectLater(snapshot.stage(target), throwsA(safeFailure()));
    expect(await File('${target.path}/Main.java').readAsString(),
        'class Main {}\n');
  });

  test('复制在工作isolate运行，复制期间源变化拒绝且不删除原件或工作区已有文件', () async {
    final data = Uint8List(32 * 1024)..fillRange(0, 32 * 1024, 32);
    for (var i = 0; i < 512; i++) {
      await File('${source.path}/C${i.toString().padLeft(3, '0')}.java')
          .writeAsBytes(data);
    }
    final snapshot = await JavaSources.scan(source);
    final work = workspace();
    final sentinel = await File('${work.path}/keep').writeAsString('untouched');
    final target = Directory('${work.path}/sources');
    var finished = false;
    final completion = snapshot
        .stage(target)
        .then<Object?>((_) => null, onError: (Object error) => error)
        .whenComplete(() => finished = true);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!await File('${target.path}/C000.java').exists() &&
        !finished &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(finished, isFalse, reason: '主isolate仍可响应，工作isolate继续复制');
    await File('${source.path}/C000.java')
        .writeAsString('class Changed {}', flush: true);
    expect(await completion, safeFailure());
    expect(await sentinel.readAsString(), 'untouched');
    expect(await File('${source.path}/C000.java').readAsString(),
        'class Changed {}');
    expect(await source.exists(), isTrue);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('复制期间输出中新增空目录也必须拒绝，不清理可能属于其他调用的条目', () async {
    final data = Uint8List(32 * 1024)..fillRange(0, 32 * 1024, 32);
    for (var i = 0; i < 256; i++) {
      await File('${source.path}/C${i.toString().padLeft(3, '0')}.java')
          .writeAsBytes(data);
    }
    final snapshot = await JavaSources.scan(source);
    final work = workspace();
    final target = Directory('${work.path}/sources');
    var finished = false;
    final completion = snapshot
        .stage(target)
        .then<Object?>((_) => null, onError: (Object error) => error)
        .whenComplete(() => finished = true);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!await File('${target.path}/C000.java').exists() &&
        !finished &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(finished, isFalse);
    final injected = await Directory('${target.path}/Injected').create();
    if (!Platform.isWindows) chmod(injected.path, 0x1c0);
    expect(await completion, safeFailure());
    expect(await injected.exists(), isTrue);
    expect(await File('${source.path}/C000.java').length(), data.length);
  }, timeout: const Timeout(Duration(seconds: 60)));
}
