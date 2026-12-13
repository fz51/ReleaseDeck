import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_preview.dart';

const _mode = 0x81a4;

class _Handle implements SftpFile {
  _Handle(this.data);
  final Uint8List data;
  late int size = data.length;
  int mode = _mode;
  bool closed = false;
  final reads = <(int, int)>[];
  void Function()? onRead;
  bool extra = false;
  @override
  Future<SftpFileAttrs> stat() async =>
      SftpFileAttrs(size: size, mode: SftpFileMode.value(mode), modifyTime: 1);

  @override
  Future<Uint8List> readBytes({int? length, int offset = 0}) async {
    final n = length!;
    reads.add((offset, n));
    onRead?.call();
    if (extra) return Uint8List(n + 1);
    return data.sublist(offset, (offset + n).clamp(0, data.length));
  }

  @override
  Future<void> close() async => closed = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError('forbidden');
}

class _Client implements SftpClient {
  _Client(List<int> bytes) : file = _Handle(Uint8List.fromList(bytes));
  final _Handle file;
  int parent = 0x41ed;
  int opens = 0;
  String path = '/etc/settings.conf';
  ServerFile get entry => ServerFile(
      name: 'settings.conf',
      path: '/etc/settings.conf',
      size: file.size,
      mode: _mode,
      modified: 1);

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    expect(followLink, isFalse);
    if (path == '/etc') return SftpFileAttrs(mode: SftpFileMode.value(parent));
    return file.stat();
  }

  @override
  Future<SftpFile> open(String path,
      {SftpFileOpenMode mode = SftpFileOpenMode.read}) async {
    expect(mode, SftpFileOpenMode.read);
    expect(path, entry.path);
    opens++;
    return file;
  }

  @override
  Future<String> absolute(String path) async => this.path;

  Future<String> preview({bool Function()? current}) =>
      SftpServerPreview(this, isActive: () => true)
          .preview(entry, isCurrent: current);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError('forbidden');
}

void main() {
  test('日志入口兼容服务、轮转及无扩展名系统日志，拒绝配置与凭据路径', () {
    for (final path in [
      '/work/events.log',
      '/work/app.log.1',
      '/work/web error.LOG',
      '/work/daemon.log-20260303',
      '/work/app.log.2026-11-04',
      '/work/catalina.out',
      '/work/access_log',
      '/work/error_log',
      '/work/app.err',
      '/work/trace.jsonl',
      '/work/app.ndjson',
      '/var/log/messages',
      '/var/log/syslog.1',
      '/var/log/secure',
      '/var/log/dmesg',
      '/var/log/maillog',
      '/var/log/stdout',
      '/var/log/cron',
      '/var/log/auth.log',
      '/var/log/stderr',
    ]) {
      expect(serverLogPathAllowed(path), isTrue, reason: path);
    }
    for (final path in [
      '/work/settings.conf',
      '/work/settings.conf.log',
      '/work/.env',
      '/work/db.ini',
      '/work/config.json',
      '/work/settings.yaml',
      '/work/.ssh/access.log',
      '/work/credentials.log',
      '/work/id_ed25519.log',
      '/work/secrets.log',
      '/work/key.pem.log',
      '/work/app.log.gz',
      '/work/../app.log',
      'access.log',
      '/work/./messages',
      '/work//syslog',
    ]) {
      expect(serverLogPathAllowed(path), isFalse, reason: path);
    }
  });

  final rejected = throwsA(isA<ServerPreviewFailure>());

  test('刚好 64 KiB 逐块读，跨块字段与多字节字符合并后脱敏，零字节也要核对', () async {
    final text = '${'a' * 16378}\npassword=must-hide\n';
    final bytes = utf8.encode('$text${'b' * (32767 - text.length)}中\n');
    final client = _Client(
        [...bytes, ...List.filled(serverPreviewLimit - bytes.length, 99)]);
    final value = await client.preview();
    expect(value, contains('password=[REDACTED]'));
    expect(value, isNot(contains('must-hide')));
    expect(value, contains('中'));
    expect(client.file.reads,
        [for (var i = 0; i < 4; i++) (i * 16384, 16384), (65536, 1)]);
    expect(client.file.closed, isTrue);
    expect(await _Client([]).preview(), isEmpty);
  });

  test('已达 64 KiB 但还能继续读时不得交付截断的前缀', () async {
    final client = _Client(List.filled(serverPreviewLimit + 1, 65))
      ..file.size = serverPreviewLimit;
    await expectLater(client.preview().then((s) => s.length), rejected);
    expect(client.file.reads.last, (serverPreviewLimit, 1));
    expect(client.file.closed, isTrue);
  });

  test('过大文件、父级链接、路径别名、密钥、跳转或特殊文件不打开', () async {
    for (final client in [
      _Client([1])..file.size = serverPreviewLimit + 1,
      _Client([1])..parent = 0xa1ff,
      _Client([1])..path = '/alias',
      _Client([1])..file.mode = 0x8180,
    ]) {
      await expectLater(client.preview(), rejected);
      expect(client.opens, 0);
    }
    for (final item in const [
      ServerFile(name: 'a', path: '/../a'),
      ServerFile(name: 'a', path: '/b'),
      ServerFile(name: 'a', path: '/a', regular: false),
      ServerFile(name: 'a', path: '/a', link: true),
      ServerFile(name: 'a', path: '/a', size: -1),
      ServerFile(name: 'A.PEM', path: '/A.PEM'),
      ServerFile(name: 'id_rsa', path: '/id_rsa'),
      ServerFile(name: 'host.key', path: '/host.key'),
      ServerFile(name: 'config', path: '/.ssh/config'),
    ]) {
      expect(() => checkServerPreview(item), rejected);
    }
  });

  test('伪造长度、超量返回、短读、内容截断或权限变化均不展示部分文本', () async {
    final revoked = _Client([65]);
    revoked.file.onRead = () => revoked.file.mode = 0x8100;
    final swapped = _Client([65]);
    swapped.file.onRead = () => swapped.parent = 0xa1ff;
    for (final client in [
      _Client([65, 66])..file.size = 1,
      _Client([65])..file.size = 2,
      _Client([65])..file.extra = true,
      revoked,
      swapped,
      _Client([0xe4, 0xb8]),
      _Client([65, 27, 66]),
      _Client(utf8.encode('PuTTY-User-Key-File-3: ssh-ed25519')),
      _Client(utf8.encode('ghp_${'x' * 26}')),
      _Client(utf8.encode('{"kty":"RSA","d":"value"}')),
    ]) {
      await expectLater(client.preview(), rejected);
      expect(client.file.closed, isTrue);
    }
  });

  test('配置凭据整行、续行、缩进块、跨行引号和不同命名方式都不泄露尾段', () async {
    const sample = 'host=demo\n'
        'db.password = unsafe value,unsafe-tail;more\n'
        'accessToken: unsafe-a\n  unsafe-more\n'
        'DB_PASS=unsafe-j\n'
        'options=-Ddb.password=unsafe-k; unsafe-l\n'
        'appSecret=unsafe-b\\\nunsafe-c\\\nunsafe-d\n'
        'private_key: |-\n  unsafe-e\n\n  unsafe-f\n'
        'client_secret="unsafe-g\nunsafe-h"\n'
        '密钥: unsafe-i\n'
        'url=https://user:unsafe-j@example.test/path\n'
        'port=8080\n';
    final value = await _Client(utf8.encode(sample)).preview();
    expect(value, isNot(contains('unsafe')));
    expect(value, contains('db.password = [REDACTED]'));
    expect(value, contains('host=demo'));
    expect(value, contains('port=8080'));
    expect(value.split('\n').length, sample.split('\n').length);
    expect(serverPreviewDisplay(value), value);
  });

  test('拒绝凭据文档、不可见控制、集群配置和私钥备份名称', () async {
    for (final text in [
      'kind: Secret\nstringData:\n  app: synthetic',
      'env:\n  - name: API_TOKEN\n    value: synthetic',
      '<property name="db.password" value="synthetic"/>',
      '<password>synthetic</password>',
      'pa\u200Bssword=synthetic',
      'sk-proj-${'x' * 26}',
      'eyJfake123.eyJtest234.abcdef',
    ]) {
      await expectLater(_Client(utf8.encode(text)).preview(), rejected);
    }
    for (final path in [
      '/.kube/config',
      '/.docker/config.json',
      '/.npmrc',
      '/id_rsa~',
      '/key.der'
    ]) {
      final file = ServerFile(name: path.split('/').last, path: path);
      expect(() => checkServerPreview(file), rejected);
    }
  });

  for (final entry in const {
    '凭据数组嵌套空数组': '{"credentials":[[],\n"CANARY"]}',
    '同行多个敏感字段': '{"password":"a","token":[\n"CANARY"]}',
    '用户信息中的查询样式字段': 'url=postgres://db:CANARY&token=abc@host/db',
    '内层引号包含闭括号': '{"dbSecret":[{"items":"]"},\n"CANARY"]}',
    '冒号和数组跨行': '{"credentials":\n[\n"CANARY"\n]}',
  }.entries) {
    test('遮盖回归 · ${entry.key}', () async {
      final text = 'host=demo\n${entry.value}\nport=8080\n';
      final value = await _Client(utf8.encode(text)).preview();
      expect(value, isNot(contains('CANARY')));
      expect(value, contains('[REDACTED]'));
      expect(value, contains('host=demo'));
      expect(value, contains('port=8080'));
      expect(value.split('\n').length, text.split('\n').length);
      expect(serverPreviewDisplay(value), value);
    });
  }

  test('关闭预览后停止请求后续字节并释放句柄', () async {
    var active = true;
    final client = _Client(Uint8List(serverPreviewLimit));
    client.file.onRead = () => active = false;
    await expectLater(client.preview(current: () => active), rejected);
    expect(client.file.reads, [(0, 16384)]);
    expect(client.file.closed, isTrue);
  });
}
