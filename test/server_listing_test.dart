import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_listing.dart';

ServerFile _file(String name,
        {String? path,
        bool directory = false,
        bool link = false,
        bool regular = true,
        int size = 0,
        int? modified}) =>
    ServerFile(
        name: name,
        path: path ?? '/$name',
        directory: directory,
        link: link,
        regular: regular,
        size: size,
        modified: modified);

List<String> _names(ServerListingResult result) =>
    result.files.map((file) => file.name).toList();

void main() {
  test('按组和其他写入位筛选普通文件，保留原始快照并与隐藏和关键词叠加', () {
    ServerFile entry(String name, int? mode,
            {bool link = false, bool dir = false, bool regular = true}) =>
        ServerFile(
            name: name,
            path: '/$name',
            mode: mode,
            link: link,
            directory: dir,
            regular: regular);
    final items = [
      entry('data-a', 0x81b4), // 0664
      entry('other', 0x8182), // 0602
      entry('.data-b', 0x81b6), // 0666
      entry('data-read', 0x81a4),
      entry('data-unknown', null),
      entry('data-malformed', -1),
      entry('data-oversize', 0x181b4),
      entry('data-missing-type', 0x1b6),
      entry('data-link', 0x81b6, link: true),
      entry('data-dir', 0x41ff, dir: true),
      entry('data-special', 0x81b6, regular: false),
    ];
    final all = serverListing(items);
    expect(all.files, hasLength(items.length));
    expect(all.sharedWrites, 3);
    final hits = serverListing(items,
        onlySharedWrites: true, query: 'DATA', showHidden: false);
    expect(hits.sharedWrites, 1);
    expect(hits.excludedHidden, 1);
    expect(hits.files.single, same(items[0]));
    expect(_names(serverListing(items, onlySharedWrites: true)),
        ['.data-b', 'data-a', 'other']);
    expect(
        serverListing(items, onlySharedWrites: true, query: 'other')
            .files
            .single,
        same(items[1]));
  });

  test('空列表、空白查询和默认隐藏项行为保持原始输入', () {
    final empty = serverListing(const []);
    expect(empty.files, isEmpty);
    expect(empty.total, 0);
    expect(empty.hidden, 0);
    expect(empty.excludedHidden, 0);
    final source = [
      _file('z'),
      _file('.hidden'),
      _file('A'),
      _file('directory', directory: true, regular: false),
    ];
    final original = List<ServerFile>.from(source);
    final result = serverListing(source, query: ' \t\n ');
    expect(_names(result), ['directory', '.hidden', 'A', 'z']);
    expect(result.total, 4);
    expect(result.hidden, 1);
    expect(result.excludedHidden, 0);
    expect(source, orderedEquals(original));
    expect(source.first, same(original.first));
  });

  test('多词忽略大小写按空白AND过滤，统计覆盖完整源且不改名或路径', () {
    final source = [
      _file('Report 2026.csv'),
      _file('2026 REPORT final.txt'),
      _file('report 2025.csv'),
      _file('.Report 2026.secret'),
      _file('2026-only.txt'),
      _file('unrelated.txt', path: '/report-2026/unrelated.txt'),
    ];
    final result =
        serverListing(source, query: '  rEpOrT\t2026\n', showHidden: false);
    expect(_names(result), ['2026 REPORT final.txt', 'Report 2026.csv']);
    expect(result.total, 6);
    expect(result.hidden, 1);
    expect(result.excludedHidden, 1);
    expect(source.first.name, 'Report 2026.csv');
    expect(source.last.path, '/report-2026/unrelated.txt');
    expect(serverListing(source, query: 'not-present').files, isEmpty);
    expect(serverListing(source, query: 'not-present').total, 6);
    expect(serverListing(source, query: 'not-present').hidden, 1);
    expect(serverListing(source, query: 'not-present').excludedHidden, 0);
  });

  test('隐藏目录和文件统一排除，非前缀点保持可见', () {
    final source = [
      _file('.hidden-dir', directory: true, regular: false),
      _file('.hidden-file'),
      _file('visible.name'),
      _file('visible-dir', directory: true, regular: false),
    ];
    final result = serverListing(source, showHidden: false);
    expect(_names(result), ['visible-dir', 'visible.name']);
    expect(result.total, 4);
    expect(result.hidden, 2);
    expect(result.excludedHidden, 2);
    expect(serverListing(source).files, hasLength(4));
  });

  test('名称升降序均目录优先，同名path始终升序且不会修改不可变源', () {
    final source = List<ServerFile>.unmodifiable([
      _file('z-file'),
      _file('a-file'),
      _file('Z-dir', directory: true, regular: false),
      _file('A-dir', directory: true, regular: false),
      _file('same', path: '/z/same'),
      _file('same', path: '/a/same'),
    ]);
    expect(_names(serverListing(source)),
        ['A-dir', 'Z-dir', 'a-file', 'same', 'same', 'z-file']);
    final descending = serverListing(source, ascending: false);
    expect(_names(descending),
        ['Z-dir', 'A-dir', 'z-file', 'same', 'same', 'a-file']);
    expect(
        descending.files
            .where((file) => file.name == 'same')
            .map((file) => file.path),
        ['/a/same', '/z/same']);
    expect(source.first.name, 'z-file');
  });

  test('大小仅比较普通文件，链接特殊文件负大小始终排在已知大小后', () {
    final source = [
      _file('z-special', regular: false, size: 999999),
      _file('a-link', link: true, size: 999999),
      _file('b-negative', size: -1),
      _file('small', size: 3),
      _file('large', size: 90),
      _file('zero', size: 0),
      _file('directory', directory: true, regular: false, size: 1),
    ];
    expect(_names(serverListing(source, sort: ServerListingSort.size)), [
      'directory',
      'zero',
      'small',
      'large',
      'a-link',
      'b-negative',
      'z-special'
    ]);
    expect(
        _names(serverListing(source,
            sort: ServerListingSort.size, ascending: false)),
        [
          'directory',
          'large',
          'small',
          'zero',
          'a-link',
          'b-negative',
          'z-special'
        ]);
  });

  test('修改时间null始终置后，大小和时间相同按折叠名原名path稳定排序', () {
    final source = [
      _file('alpha', path: '/z/alpha', size: 5, modified: 20),
      _file('Alpha', size: 5, modified: 20),
      _file('ALPHA', size: 5, modified: 20),
      _file('alpha', path: '/a/alpha', size: 5, modified: 20),
    ];
    for (final sort in [ServerListingSort.size, ServerListingSort.modified]) {
      for (final ascending in [true, false]) {
        final result = serverListing(source, sort: sort, ascending: ascending);
        expect(_names(result), ['ALPHA', 'Alpha', 'alpha', 'alpha']);
        expect(result.files.map((file) => file.path),
            ['/ALPHA', '/Alpha', '/a/alpha', '/z/alpha']);
      }
    }
    final times = [
      _file('unknown'),
      _file('recent', modified: 200),
      _file('old', modified: 100),
    ];
    expect(_names(serverListing(times, sort: ServerListingSort.modified)),
        ['old', 'recent', 'unknown']);
    expect(
        _names(serverListing(times,
            sort: ServerListingSort.modified, ascending: false)),
        ['recent', 'old', 'unknown']);
  });

  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('真实127.0.0.1只读SFTP核验指纹认证后按名称大小时间筛选且不改远端', () async {
    final root =
        await Directory.systemTemp.createTemp('server-listing-fixture-');
    addTearDown(() => root.delete(recursive: true));
    final samples = await Directory('${root.path}/listing-samples').create();
    final small = File('${samples.path}/Report 2026 small.bin');
    final large = File('${samples.path}/report 2026 BIG.bin');
    await small.writeAsBytes([1, 2, 3]);
    await large.writeAsBytes(List.filled(40, 7));
    await small.setLastModified(DateTime.utc(2024, 1, 1));
    await large.setLastModified(DateTime.utc(2024, 1, 3));
    await File('${samples.path}/.report 2026 hidden').writeAsString('hidden');
    await Directory('${samples.path}/Report 2026 directory').create();
    await Link('${samples.path}/Report 2026 link').create(small.path);
    final process =
        await Process.start(python!, ['test/server_fixture.py', root.path]);
    final errors = process.stderr.transform(utf8.decoder).join();
    addTearDown(() async {
      await process.stdin.close();
      final code = await process.exitCode.timeout(const Duration(seconds: 5),
          onTimeout: () {
        process.kill();
        return -1;
      });
      if (code != 0) fail(await errors);
    });
    final config = jsonDecode(await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first) as Json;
    var verified = false;
    final host = ServerHost(
        id: 'f' * 32,
        name: '列表回环',
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    final session = await const ServerTransport()
        .open(host, Auth(config['password']), (fingerprint) async {
      verified = fingerprint == config['fingerprint'];
      return verified;
    });
    addTearDown(session.close);
    final output = session.output.listen((_) {});
    addTearDown(output.cancel);
    expect(verified, isTrue);
    final directory = await session.list('/listing-samples');
    expect(directory.files, hasLength(5));
    final original = List<ServerFile>.from(directory.files);
    final bySize = serverListing(directory.files,
        query: 'report 2026', showHidden: false, sort: ServerListingSort.size);
    expect(_names(bySize), [
      'Report 2026 directory',
      'Report 2026 small.bin',
      'report 2026 BIG.bin',
      'Report 2026 link'
    ]);
    expect(bySize.total, 5);
    expect(bySize.hidden, 1);
    expect(bySize.excludedHidden, 1);
    final descending = serverListing(directory.files,
        query: 'report 2026',
        showHidden: false,
        sort: ServerListingSort.size,
        ascending: false);
    expect(_names(descending), [
      'Report 2026 directory',
      'report 2026 BIG.bin',
      'Report 2026 small.bin',
      'Report 2026 link'
    ]);
    final byTime = serverListing(directory.files,
        query: '.bin', sort: ServerListingSort.modified);
    expect(_names(byTime), ['Report 2026 small.bin', 'report 2026 BIG.bin']);
    expect(directory.files, orderedEquals(original));
    expect(await small.readAsBytes(), [1, 2, 3]);
    expect(await large.length(), 40);
    expect((await small.lastModified()).toUtc(), DateTime.utc(2024, 1, 1));
    expect((await large.lastModified()).toUtc(), DateTime.utc(2024, 1, 3));
    expect(await File('${root.path}/auth').readAsString(), 'password\n');
  }, skip: python == null || Platform.isWindows);
}
