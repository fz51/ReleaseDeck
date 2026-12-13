import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_draft.dart';
import 'package:releasedeck/server_entries.dart';
import 'package:releasedeck/server_preview.dart';

const _copy = 'app.conf.draft';
final _refused = throwsA(isA<ServerPreviewFailure>());

ServerFile _file(
        {String path = '/repo/app.conf',
        int size = 1,
        int? mode = 0x81a4,
        bool link = false,
        bool directory = false}) =>
    ServerFile(
        name: path.split('/').last,
        path: path,
        mode: mode,
        size: size,
        modified: 1700000000,
        uid: 1000,
        gid: 1000,
        directory: directory,
        link: link);

String _digest(String raw) => sha256.convert(utf8.encode(raw)).toString();

ServerDraft _open(String raw, {String? display, String? digest}) =>
    ServerDraft.verified(_file(size: utf8.encode(raw).length), display ?? raw,
        digest ?? _digest(raw));

void main() {
  test('仅允许业务目录下可读的常规文本和配置快照', () {
    for (final name in ['app.conf', 'worker.YAML', '说明.txt', _copy]) {
      expect(canDraft(_file(path: '/repo/$name')), isTrue, reason: name);
    }
    for (final file in [
      _file(link: true),
      _file(directory: true),
      _file(mode: null),
      _file(mode: 0xa1ff),
      _file(mode: 0x89a4),
      _file(mode: 0x8000),
      _file(size: serverPreviewLimit + 1),
      for (final path in [
        '/app.conf',
        '/repo/start.sh',
        '/repo/../app.conf',
        '/repo/.app.conf',
        '/etc/app.conf',
        '/usr/local/etc/app.conf',
        '/var/lib/app.conf',
        '/repo/.ssh/app.conf',
        '/repo/secrets/app.conf',
        '/repo/token.json',
      ])
        _file(path: path),
    ]) {
      expect(canDraft(file), isFalse, reason: file.path);
      expect(() => ServerDraft.verified(file, 'x', _digest('x')), _refused);
    }
  });

  test('原始摘要区分同长度的 BOM + LF 与无 BOM 的三处 CRLF，另存保留编码', () {
    const display = '地点=杭州\nport=8321\nend\n';
    const edited = '端口=8322\n';
    for (final bom in ['', '\ufeff']) {
      for (final eol in ['\n', '\r\n']) {
        String raw(String text) => '$bom${text.replaceAll('\n', eol)}';
        final draft = _open(raw(display), display: display);
        expect(draft.sha256, _digest(raw(display)));
        expect(draft.bom, bom.isNotEmpty);
        expect(draft.crlf, eol == '\r\n');
        expect(draft.checkedBytes(_copy, edited), utf8.encode(raw(edited)));
      }
    }
    expect(() => _open(display, digest: _digest('other')), _refused);
    expect(() => _open('a\r\nb\n', display: 'a\nb\n'), _refused);
    expect(() => _open('a\rb', display: 'a\nb'), _refused);
  });

  test('按含 BOM 和 CRLF 的实际 UTF-8 字节及物理行数限制副本', () {
    final multi = '界' * 21843;
    final body = '${multi}ab';
    final raw = '\ufeff$body\r\n';
    expect(utf8.encode(raw), hasLength(serverPreviewLimit));
    final draft = _open(raw, display: '$body\n');
    expect(
        draft.checkedBytes(_copy, 'xy$multi\n'), hasLength(serverPreviewLimit));
    expect(() => draft.checkedBytes(_copy, 'x$body\n'), _refused);
    expect(() => _open('\ufeffx$body\r\n', display: 'x$body\n'), _refused);
    final lines = 'a\n' * 4096;
    expect(draft.checkedBytes(_copy, lines), isNotEmpty);
    expect(() => draft.checkedBytes(_copy, '${lines}z'), _refused);
    expect(() => draft.checkedBytes(_copy, ' \t\n'), _refused);
  });

  test('源文和修改内容都拒绝隐藏字符、控制字符、凭据和既有遮盖标记', () {
    final draft = _open('port=8321');
    for (final value in [
      'a\u200bb',
      'a\u00adb',
      'a\u202eb',
      'a\ufffdb',
      'a\x00b',
      'a\x1bb',
      'password=example',
      'value=[REDACTED]',
      'Bearer ***',
      'a\r\nb',
    ]) {
      expect(() => _open(value), _refused);
      expect(() => draft.checkedBytes(_copy, value), _refused);
    }
  });

  test('拒绝跨目录、敏感名称、非副本后缀、原名及内容未改', () {
    final file = _file(path: '/repo/App.draft');
    final draft = ServerDraft.verified(file, 'x', _digest('x'));
    final invalid = throwsA(isA<ServerEntryFailure>());
    for (final name in [
      '../x.draft',
      '.x.draft',
      'credentials.draft',
      'app.conf',
      'app.draft',
      'NUL.draft'
    ]) {
      expect(() => draft.checkedBytes(name, 'y'), invalid, reason: name);
    }
    expect(() => draft.checkedBytes(_copy, 'x'), invalid);
  });

  test('差异计算仅收到复用的整数行号，尾换行单独核对，摘要取落盘字节', () async {
    final draft = _open('\ufeff甲\r\n乙\r\n甲\r\n', display: '甲\n乙\n甲\n');
    final requests = <List<int>>[];
    final review = await draft.review(_copy, '甲\n乙\n甲', compute: (a, b) async {
      requests.addAll([a, b]);
      return [0, 0, 0];
    });
    expect(requests, [
      [1, 2, 1],
      [1, 2, 1]
    ]);
    expect(review.diff.changes, isEmpty);
    expect(review.diff.same, isFalse);
    expect(review.diff.leftTerminated, isTrue);
    expect(review.diff.rightTerminated, isFalse);
    expect(review.path, '/repo/$_copy');
    const raw = '\ufeff甲\r\n乙\r\n甲';
    expect(review.size, utf8.encode(raw).length);
    expect(review.sha256, _digest(raw));
  });

  test('差异步骤虚报一致、遗漏、越界或异常均不得生成确认单', () async {
    final draft = _open('a\nb');
    for (final steps in <List<int>>[
      [0, 0],
      [0, -1],
      [0, 2],
      [0, -1, -1, 1],
      [0, -1, 1, 0, 0],
    ]) {
      await expectLater(
          draft.review(_copy, 'a\nc', compute: (_, __) async => steps),
          _refused);
    }
    await expectLater(
        draft.review(_copy, 'a\nc',
            compute: (_, __) async => throw StateError('invalid')),
        _refused);
  });
}
