import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/ssh_key_input.dart';

/// These are inert envelopes. Key parsing and authentication are covered by
/// the ephemeral loopback fixture. Real user files must never enter this test.
const _sample =
    '-----BEGIN OPENSSH PRIVATE KEY-----\nexample\n-----END OPENSSH PRIVATE KEY-----';

void main() {
  group('SSH 授权文件输入', () {
    late Directory root;
    late File file;

    setUp(() async {
      final temp = await Directory.systemTemp.createTemp('rd-key-ui-');
      root = Directory(await temp.resolveSymbolicLinks());
      file = File('${root.path}${Platform.pathSeparator}合成 文件');
      await file.writeAsString(_sample);
      if (!Platform.isWindows) {
        final result = await Process.run('chmod', ['600', file.path]);
        expect(result.exitCode, 0);
      }
    });
    tearDown(() => root.delete(recursive: true));

    Future<String> read(File file) =>
        SshKeyInput.readFile(file.path, active: () => true);

    Matcher safeError([String? portion]) => throwsA(predicate<Object>((e) =>
        e is FormatException &&
        SshKeyInput.isInputError(e) &&
        e.source == null &&
        !e.toString().contains(root.path) &&
        !e.toString().contains('example') &&
        !e.toString().contains('合成 文件') &&
        (portion == null || e.message.contains(portion))));

    test('中文、空格、无扩展名、CRLF 和传统 RSA 外层，读取不修改原件', () async {
      final data = '${_sample.replaceAll('\n', '\r\n')}\r\n';
      await file.writeAsString(data);
      final before = await file.stat();
      expect(await read(file) == _sample, isTrue);
      expect(await file.readAsString() == data, isTrue);
      expect((await file.stat()).modified, before.modified);
      expect(await root.list().length, 1);
      final rsa = _sample.replaceAll('OPENSSH', 'RSA');
      await file.writeAsString(rsa);
      expect(await read(file) == rsa, isTrue);
    });

    test('取消时停止读取，不保留文件句柄', () async {
      for (final cutoff in [0, 1, 4, 7, 10]) {
        var calls = 0;
        await expectLater(
            SshKeyInput.readFile(file.path, active: () => calls++ < cutoff),
            safeError('取消'));
      }
      await file.delete();
      expect(await file.exists(), isFalse);
    });

    test('按文件字节限制允许恰好 64 KiB，拒绝超限和空文件', () async {
      final v = _sample.replaceFirst('example',
          'a' * (SshKeyInput.limit - _sample.length + 'example'.length));
      await file.writeAsString(v);
      expect((await read(file)).length, SshKeyInput.limit);
      await file.writeAsString('$v\n');
      await expectLater(read(file), safeError('64 KiB'));
      await file.writeAsString('');
      await expectLater(read(file), safeError());
    });

    test('拒绝非文本、公钥、多个块、缺失或异种结尾及其他私钥格式', () async {
      for (final text in [
        'ssh-ed25519 example',
        '$_sample\n$_sample',
        _sample.replaceAll('END OPENSSH', 'END RSA'),
        _sample.replaceAll('OPENSSH ', ''),
        _sample.replaceAll('OPENSSH', 'ENCRYPTED'),
        _sample.replaceFirst('example', ''),
        _sample.replaceFirst('example', 'x\x00y'),
        _sample.replaceFirst('example', '非 ASCII'),
        _sample.replaceFirst('example', 'x\ry'),
        _sample.substring(0, _sample.length - 1),
      ]) {
        await file.writeAsString(text);
        await expectLater(read(file), safeError());
      }
      await file.writeAsBytes([...ascii.encode(_sample), 255]);
      await expectLater(read(file), safeError());
    });

    test('拒绝目录和消失的文件，错误不包含路径', () async {
      await expectLater(read(File(root.path)), safeError());
      await file.delete();
      await expectLater(read(file), safeError());
    });

    test('拒绝宽权限和父目录或末端链接，不改权限', () async {
      final linked = Link('${root.path}/alias');
      await linked.create(file.path);
      await expectLater(read(File(linked.path)), safeError());
      final directory = Directory('${root.path}/folder');
      await directory.create();
      final folderLink = Link('${root.path}/shortcut');
      await folderLink.create(directory.path);
      final inside = await file.rename('${directory.path}/key');
      await expectLater(read(File('${folderLink.path}/key')), safeError());
      expect((await Process.run('chmod', ['644', inside.path])).exitCode, 0);
      await expectLater(read(inside), safeError('权限'));
      expect((await inside.stat()).mode & 0x1ff, 0x1a4);
    }, skip: Platform.isWindows);

    test('不接受相对路径、控制字符、越级、UNC、设备名及 Windows 附加数据流', () {
      expect(SshKeyInput.validPath(r'C:\Users\张三\.ssh\key', windows: true),
          isTrue);
      expect(SshKeyInput.validPath('/home/alice/.ssh/id_key', windows: false),
          isTrue);
      for (final path in [
        r'\\server\share\key',
        r'\\?\C:\data\key',
        r'C:\tmp\secret:file',
        r'C:\tmp\NUL.txt',
        r'C:\tmp\CON',
        r'C:relative',
        r'C:\temp\..\key',
        r'C:\tmp\key.',
        r'C:\short \key',
        'C:/tmp/line\nbreak'
      ]) {
        expect(SshKeyInput.validPath(path, windows: true), isFalse);
      }
      for (final path in [
        '../key',
        '/tmp/../key',
        '/tmp//key',
        '/tmp/key\n',
        '/tmp/key\u200b',
        '/tmp/./key',
        '/tmp/key ',
        'file:///tmp/key'
      ]) {
        expect(SshKeyInput.validPath(path, windows: false), isFalse);
      }
    });
  });
}
