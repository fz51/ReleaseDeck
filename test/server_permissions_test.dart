import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_connection.dart' show ServerFile;
import 'package:releasedeck/server_permissions.dart';

ServerFile _file(
        {String path = '/report.txt',
        String? name,
        int? mode = 0x81a4, // 普通文件 0644
        int? uid = 1000,
        int? gid = 1000,
        int? modified = 1700000000,
        int size = 12,
        bool directory = false,
        bool regular = true,
        bool link = false}) =>
    ServerFile(
        path: path,
        name: name ?? path.split('/').last,
        mode: mode,
        uid: uid,
        gid: gid,
        modified: modified,
        size: size,
        directory: directory,
        regular: regular,
        link: link);

void main() {
  test('逐位核对组和其他用户的全部组合，只接受严格子集，属主 r-x 保持不变', () {
    const owner = 0x140;
    for (var before = 0; before < 64; before++) {
      final file = _file(mode: 0x8000 | owner | before);
      expect(serverPermissionError(file) == null, before != 0);
      for (var after = 0; after < 64; after++) {
        final error = serverPermissionError(file, mode: owner | after);
        expect(error == null, after != before && (before & after) == after,
            reason: '$before -> $after');
      }
    }
  });

  test('允许 0644 到 0640 或 0600，拒绝属主增减、跨组转移、特殊位、无变化及完整 mode', () {
    for (final path in [
      '/report.txt',
      '/home/ops/app/日报 1.txt',
      '/srv/site/report.txt',
      '/var/www/site/report.txt',
      '/opt/app/release.jar',
    ]) {
      final file = _file(path: path);
      expect(serverPermissionError(file), isNull, reason: path);
      expect(serverPermissionError(file, mode: 0x1a0), isNull, reason: path);
      expect(serverPermissionError(file, mode: 0x180), isNull, reason: path);
      for (final mode in [-1, 0, 0x100, 0x1c0, 0x1a4, 0x380, 0x8180]) {
        expect(serverPermissionError(file, mode: mode), isNotNull);
      }
    }
    expect(serverPermissionError(_file(mode: 0x81a0), mode: 0x184), isNotNull);
    expect(serverPermissionError(_file(mode: 0x8180)), contains('已无权限'));
  });

  test('阻止特殊权限、非普通文件、属主不可读和不完整或越界的属性', () {
    for (final file in [
      _file(directory: true),
      _file(link: true),
      _file(regular: false),
      _file(mode: null),
      _file(mode: 0x41a4),
      _file(mode: 0xa1a4),
      _file(mode: 0x80a4),
      for (final bit in [0x200, 0x400, 0x800]) _file(mode: 0x81a4 | bit),
      _file(uid: null),
      _file(gid: null),
      _file(modified: null),
      _file(uid: -1),
      _file(gid: 0x100000000),
      _file(size: -1),
      _file(size: 0x80000001),
    ]) {
      expect(serverPermissionError(file), isNotNull);
      expect(serverPermissionError(file, mode: 0x180), isNotNull);
    }
  });

  test('阻止冒用名称、隐藏或敏感路径、系统目录、异常字符与目录越界', () {
    expect(serverPermissionError(_file(name: 'other.txt')), isNotNull);
    for (final path in [
      'report.txt',
      '~/report.txt',
      '/srv/../report.txt',
      '/srv//report.txt',
      '/srv/.cache/report.txt',
      '/srv/.hidden',
      '/srv/CON.txt',
      '/srv/ends.',
      '/srv/bad\nname',
      '/srv/file\u202eexe',
      '/srv/id_ed25519',
      '/srv/token.cfg',
      '/srv/credentials/report.txt',
      '/proc/version',
      '/etc/hosts',
      '/usr/bin/report',
      '/usr/local/sbin/report',
      '/var/lib/registry.db',
    ]) {
      expect(serverPermissionError(_file(path: path)), isNotNull, reason: path);
    }
  });
}
