import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_linux/path_provider_linux.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_bookmarks.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_logs.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_linux/shared_preferences_linux.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'server_log_fakes.dart';

const _endpoint = 'bookmark.example.test:22';
const _pin = 'fixture-ed25519-fingerprint';
const _otherPin = 'replacement-ed25519-fingerprint';
final _failure = isA<ServerBookmarkFailure>();

class _SupportPath extends PathProviderLinux {
  _SupportPath(this.home);
  final Directory home;

  @override
  Future<String?> getApplicationSupportPath() async => home.path;
}

Future<SharedPreferences> _preferences(
    {Map<String, String> pins = const {_endpoint: _pin},
    Map<String, String> projectPins = const {}}) async {
  SharedPreferences.setMockInitialValues({
    ServerRepository.pinKey: jsonEncode(pins),
    'releaseDeck.v1': jsonEncode(Deck(pins: projectPins)),
  });
  return SharedPreferences.getInstance();
}

Future<ServerBookmarkHandle> _bind(ServerBookmarkRepository repository,
        {String host = 'bookmark.example.test',
        int port = 22,
        String user = 'ops',
        String fingerprint = _pin}) =>
    repository.bind(
        host: host, port: port, user: user, fingerprint: fingerprint);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('显式收藏在隔离 Linux 文件中持久化，重建后仍按账号加载且历史与日志不落盘', () async {
    final home = await Directory.systemTemp.createTemp('bookmark-persistence-');
    final originalStore = SharedPreferencesStorePlatform.instance;
    addTearDown(() async {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = originalStore;
      await home.delete(recursive: true);
    });
    // 仅重定向到测试临时目录；不得读写运行机器正常应用配置。
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = SharedPreferencesLinux()
      ..pathProvider = _SupportPath(home);
    final preferences = await SharedPreferences.getInstance();
    await ServerRepository(preferences).trust(_endpoint, _pin);
    final repository = ServerBookmarkRepository(preferences);
    final handle = await _bind(repository);
    final before = preferences.getString(ServerBookmarkRepository.key);
    final history = ServerDirectoryHistory()
      ..visit('/unbookmarked-private-history')
      ..visit('/another-unbookmarked-directory');
    final logs = ServerLogFollower()..bind(handle.scope);
    await logs.poll(
        MemoryLogs('password=fixture-password\nprivate-log-content\n',
            block: 65536),
        '/unbookmarked-fixture.log');
    expect(history.back, '/unbookmarked-private-history');
    expect(logs.text, contains('private-log-content'));
    expect(preferences.getString(ServerBookmarkRepository.key), before);
    await repository.set(handle, '/srv/显式收藏', true);
    await repository.set(handle, '/', true);

    // 重置插件和 SharedPreferences 缓存，以新实例从实际文件读取。
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = SharedPreferencesLinux()
      ..pathProvider = _SupportPath(home);
    final reopened = await SharedPreferences.getInstance();
    final restored = ServerBookmarkRepository(reopened);
    final rebound = await _bind(restored);
    expect(await restored.load(rebound), ['/srv/显式收藏', '/']);
    expect(await restored.load(await _bind(restored, user: 'another-user')),
        isEmpty);
    final files =
        await home.list(recursive: true).where((e) => e is File).toList();
    expect(files, isNotEmpty);
    final persisted =
        (await Future.wait(files.map((file) => File(file.path).readAsString())))
            .join('\n');
    expect(persisted, contains('显式收藏'));
    for (final secret in [
      'fixture-password',
      'private-log-content',
      '/unbookmarked-private-history',
      '/another-unbookmarked-directory',
      '/unbookmarked-fixture.log',
    ]) {
      expect(persisted, isNot(contains(secret)));
    }
    expect(reopened.getKeys(), {
      ServerRepository.pinKey,
      ServerBookmarkRepository.key,
    });
    await ServerRepository(reopened).forget(_endpoint);
    await ServerRepository(reopened).trust(_endpoint, _pin);
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = SharedPreferencesLinux()
      ..pathProvider = _SupportPath(home);
    final afterRevocation =
        ServerBookmarkRepository(await SharedPreferences.getInstance());
    await expectLater(afterRevocation.load(rebound), throwsA(_failure));
    await expectLater(afterRevocation.set(rebound, '/not-resurrected', true),
        throwsA(_failure));
    expect(await afterRevocation.load(await _bind(afterRevocation)), isEmpty);
  }, skip: !Platform.isLinux);

  test('收藏新增、重复、移除和返回值修改不影响已保存数据', () async {
    final preferences = await _preferences();
    final repository = ServerBookmarkRepository(preferences);
    final handle = await _bind(repository);
    expect(await repository.load(handle), isEmpty);
    await repository.set(handle, '/srv/one', true);
    await repository.set(handle, '/srv/two', true);
    expect(await repository.set(handle, '/srv/one', true),
        ['/srv/two', '/srv/one']);
    final loaded = await repository.load(handle);
    loaded.add('/not-explicitly-saved');
    expect(await repository.load(handle), ['/srv/two', '/srv/one']);
    expect(await repository.set(handle, '/missing', false),
        ['/srv/two', '/srv/one']);
    await repository.set(handle, '/srv/one', false);
    expect(await repository.set(handle, '/srv/two', false), isEmpty);
    expect(
        (jsonDecode(preferences.getString(ServerBookmarkRepository.key)!)
            as Map)['rows'],
        isEmpty);
  });

  test('收藏按 SSH 规范端点核对大小写和 IPv6，撤销后原始拼写均失效', () async {
    final prefs = await _preferences(pins: {});
    final servers = ServerRepository(prefs);
    final repo = ServerBookmarkRepository(prefs);
    for (final host in ['OPS.Example.test', '2001:DB8::a']) {
      final service = Service(
          name: 'ops', host: host, port: 2222, user: 'deploy', root: '~/ops');
      expect(service.pinKey,
          host.contains(':') ? '[2001:db8::a]:2222' : 'ops.example.test:2222');
      await servers.trust(service.pinKey, _pin);
      final original = await _bind(repo, host: host, port: 2222);
      final other = await _bind(repo, host: host.toLowerCase(), port: 2222);
      await repo.set(original, '/srv/first', true);
      expect(await repo.load(other), isEmpty);
      await repo.set(other, '/srv/second', true);
      expect(await repo.load(original), ['/srv/first']);
      await servers.forget(service.pinKey);
      await servers.trust(service.pinKey, _pin);
      for (final handle in [original, other]) {
        await expectLater(repo.load(handle), throwsA(_failure));
      }
      expect(
          await repo.load(await _bind(repo, host: host, port: 2222)), isEmpty);
    }
  });

  test('同一指纹下账号、端口、主机和主机原始拼写严格隔离', () async {
    final preferences = await _preferences(pins: {
      _endpoint: _pin,
      'bookmark.example.test:2222': _pin,
      'other.example.test:22': _pin,
    });
    final repository = ServerBookmarkRepository(preferences);
    final handles = [
      await _bind(repository),
      await _bind(repository, user: 'another-user'),
      await _bind(repository, port: 2222),
      await _bind(repository, host: 'other.example.test'),
      await _bind(repository, host: 'BOOKMARK.example.test'),
    ];
    expect(handles.map((handle) => handle.scope).toSet(), hasLength(5));
    for (var i = 0; i < handles.length; i++) {
      await repository.set(handles[i], '/scope-$i', true);
    }
    for (var i = 0; i < handles.length; i++) {
      expect(await repository.load(handles[i]), ['/scope-$i']);
    }
  });

  test('绑定必须匹配当前已核验指纹且不接受无效身份', () async {
    final preferences = await _preferences();
    final repository = ServerBookmarkRepository(preferences);
    await expectLater(
        _bind(repository, fingerprint: _otherPin), throwsA(_failure));
    await expectLater(
        _bind(repository, host: 'untrusted.example.test'), throwsA(_failure));
    for (final options in [
      (host: '', port: 22, user: 'ops', fingerprint: _pin),
      (host: 'bookmark.example.test', port: 0, user: 'ops', fingerprint: _pin),
      (
        host: 'bookmark.example.test',
        port: 65536,
        user: 'ops',
        fingerprint: _pin
      ),
      (host: 'bookmark.example.test', port: 22, user: '', fingerprint: _pin),
      (host: 'bookmark.example.test', port: 22, user: 'ops', fingerprint: ''),
    ]) {
      await expectLater(
          repository.bind(
              host: options.host,
              port: options.port,
              user: options.user,
              fingerprint: options.fingerprint),
          throwsA(_failure));
    }
    expect(preferences.containsKey(ServerBookmarkRepository.key), isFalse);
  });

  test('撤销后重新信任相同指纹，持久化修订仍拒绝旧 handle', () async {
    final preferences = await _preferences();
    final repository = ServerBookmarkRepository(preferences);
    final old = await _bind(repository);
    await repository.set(old, '/old-saved', true);
    await ServerRepository(preferences).forget(_endpoint);
    await ServerRepository(preferences).trust(_endpoint, _pin);
    // 模拟重启，必须保留磁盘里的撤销修订而不能只依赖内存 token。
    SharedPreferences.resetStatic();
    final reopened = await SharedPreferences.getInstance();
    final restored = ServerBookmarkRepository(reopened);
    await expectLater(restored.load(old), throwsA(_failure));
    await expectLater(
        restored.set(old, '/resurrected', true), throwsA(_failure));
    final fresh = await _bind(restored);
    expect(fresh.revision, greaterThan(old.revision));
    expect(await restored.load(fresh), isEmpty);
    expect(await restored.set(fresh, '/fresh', true), ['/fresh']);
  });

  test('主机指纹变化清空该端点所有账号，其他端点保留，同指纹保存不撤销', () async {
    final preferences = await _preferences(pins: {
      _endpoint: _pin,
      'other.example.test:22': _pin,
    });
    final repository = ServerBookmarkRepository(preferences);
    final first = await _bind(repository);
    final second = await _bind(repository, user: 'another-user');
    final unrelated = await _bind(repository, host: 'other.example.test');
    await repository.set(first, '/first', true);
    await repository.set(second, '/second', true);
    await repository.set(unrelated, '/unrelated', true);
    final servers = ServerRepository(preferences);
    await servers.trust(_endpoint, _pin);
    expect(await repository.load(first), ['/first']);
    await servers.trust(_endpoint, _otherPin);
    await expectLater(repository.load(first), throwsA(_failure));
    await expectLater(
        repository.set(second, '/stale', true), throwsA(_failure));
    expect(await repository.load(unrelated), ['/unrelated']);
    final replacement = await _bind(repository, fingerprint: _otherPin);
    expect(replacement.scope, isNot(first.scope));
    expect(await repository.load(replacement), isEmpty);
  });

  test('DeckStore pin 变化也撤销收藏，移除后相同指纹恢复不复活旧授权', () async {
    final preferences =
        await _preferences(pins: {}, projectPins: {_endpoint: _pin});
    final repository = ServerBookmarkRepository(preferences);
    final old = await _bind(repository);
    await repository.set(old, '/project-saved', true);
    final deckStore = DeckStore(preferences);
    await deckStore.save(const Deck(pins: {_endpoint: _pin}));
    expect(await repository.load(old), ['/project-saved']);
    await deckStore.save(const Deck());
    await deckStore.save(const Deck(pins: {_endpoint: _pin}));
    await expectLater(repository.load(old), throwsA(_failure));
    await expectLater(
        repository.set(old, '/resurrected', true), throwsA(_failure));
    expect(await repository.load(await _bind(repository)), isEmpty);
  });

  test('损坏旧 deck 可用有效配置修复，修复会全局撤销旧收藏授权', () async {
    final preferences = await _preferences(pins: {
      _endpoint: _pin,
      'other.example.test:22': _pin,
    });
    final repository = ServerBookmarkRepository(preferences);
    final old = await _bind(repository);
    final unrelated = await _bind(repository, host: 'other.example.test');
    await repository.set(old, '/old', true);
    await repository.set(unrelated, '/unrelated-old', true);
    await preferences.setString('releaseDeck.v1', '{damaged-original-deck');
    await DeckStore(preferences).save(const Deck());
    expect(DeckStore(preferences).load().pins, isEmpty);
    await expectLater(repository.load(old), throwsA(_failure));
    await expectLater(repository.load(unrelated), throwsA(_failure));
    await expectLater(
        repository.set(old, '/not-resurrected', true), throwsA(_failure));
    expect(await repository.load(await _bind(repository)), isEmpty);
    expect(
        await repository
            .load(await _bind(repository, host: 'other.example.test')),
        isEmpty);
    // 全局撤销也必须跨 SharedPreferences 实例重建保留。
    SharedPreferences.resetStatic();
    final restored =
        ServerBookmarkRepository(await SharedPreferences.getInstance());
    await expectLater(restored.load(old), throwsA(_failure));
    expect(await restored.set(await _bind(restored), '/after-repair', true),
        ['/after-repair']);
  });

  test('两个信任命名空间冲突时绑定、读取、写入拒绝，原始 pin 和收藏保持', () async {
    final preferences = await _preferences(projectPins: {_endpoint: _pin});
    final repository = ServerBookmarkRepository(preferences);
    final handle = await _bind(repository);
    await repository.set(handle, '/saved', true);
    await preferences.setString(
        'releaseDeck.v1', jsonEncode(const Deck(pins: {_endpoint: _otherPin})));
    final before = preferences.getString(ServerBookmarkRepository.key);
    final localPin = preferences.getString(ServerRepository.pinKey);
    final projectPin = preferences.getString('releaseDeck.v1');
    await expectLater(_bind(repository), throwsA(_failure));
    await expectLater(
        _bind(repository, fingerprint: _otherPin), throwsA(_failure));
    await expectLater(repository.load(handle), throwsA(_failure));
    await expectLater(
        repository.set(handle, '/not-saved', true), throwsA(_failure));
    expect(preferences.getString(ServerBookmarkRepository.key), before);
    expect(preferences.getString(ServerRepository.pinKey), localPin);
    expect(preferences.getString('releaseDeck.v1'), projectPin);
  });

  test('不同仓库和 SharedPreferences 实例的多 scope 并发更新不覆盖', () async {
    final firstPreferences = await _preferences();
    final first = ServerBookmarkRepository(firstPreferences);
    final firstHandle = await _bind(first);
    SharedPreferences.resetStatic();
    final second =
        ServerBookmarkRepository(await SharedPreferences.getInstance());
    final sameHandle = await _bind(second);
    final otherHandle = await _bind(second, user: 'another-user');
    await Future.wait([
      for (var i = 0; i < 20; i++) ...[
        first.set(firstHandle, '/first-$i', true),
        second.set(sameHandle, '/second-$i', true),
        second.set(otherHandle, '/other-$i', true),
      ]
    ]);
    expect(
        await first.load(firstHandle),
        unorderedEquals([
          for (var i = 0; i < 20; i++) ...['/first-$i', '/second-$i']
        ]));
    expect(await second.load(otherHandle),
        unorderedEquals([for (var i = 0; i < 20; i++) '/other-$i']));
  });

  test('清理和排队写入共享锁，清理后的旧 handle 无法重新写回', () async {
    final preferences = await _preferences();
    final repository = ServerBookmarkRepository(preferences);
    final old = await _bind(repository);
    final before = repository.set(old, '/before-clear', true);
    final clear =
        ServerBookmarkRepository(preferences).clearEndpoint(_endpoint);
    final stale = expectLater(
        repository.set(old, '/after-clear', true), throwsA(_failure));
    await Future.wait([before, clear, stale]);
    expect(await repository.load(await _bind(repository)), isEmpty);
  });

  test('拒绝相对段、空段、控制字符和链接别名格式，合法绝对目录可收藏', () async {
    final preferences = await _preferences();
    final repository = ServerBookmarkRepository(preferences);
    final handle = await _bind(repository);
    await repository.set(handle, '/kept', true);
    final before = preferences.getString(ServerBookmarkRepository.key);
    for (final path in [
      '',
      '.',
      '..',
      'relative',
      '~/directory',
      '//directory',
      '/directory/',
      '/a//b',
      '/./a',
      '/a/../b',
      '/a/./b',
      '/a\\b',
      '/a\ncommand',
      '/a\x00b',
      '/a\x7fb',
      '/a\x85b',
      '/a\u202eb',
      '/a\u2066b',
      '/${'x' * 4096}',
    ]) {
      expect(serverBookmarkPath(path), isFalse, reason: path);
      await expectLater(repository.set(handle, path, true), throwsA(_failure),
          reason: path);
      expect(preferences.getString(ServerBookmarkRepository.key), before);
    }
    for (final path in [
      '/',
      '/srv/中文 🧪',
      '/a/.hidden',
      '/a/name..part',
      '/a#b'
    ]) {
      expect(serverBookmarkPath(path), isTrue, reason: path);
      expect(await repository.set(handle, path, true), contains(path));
    }
  });

  test('每账号最多 50 个显式目录，拒绝超限保留已保存数据并可先删除再新增', () async {
    final preferences = await _preferences();
    final repository = ServerBookmarkRepository(preferences);
    final handle = await _bind(repository);
    for (var i = 0; i < 50; i++) {
      await repository.set(handle, '/directory-$i', true);
    }
    final before = preferences.getString(ServerBookmarkRepository.key);
    await expectLater(
        repository.set(handle, '/overflow', true), throwsA(_failure));
    expect(preferences.getString(ServerBookmarkRepository.key), before);
    await repository.set(handle, '/directory-0', false);
    final paths = await repository.set(handle, '/replacement', true);
    expect(paths, hasLength(50));
    expect(paths, contains('/replacement'));
    expect(paths, isNot(contains('/directory-0')));
  });

  test('跨账号累计长目录超过512KiB时拒绝写入，原文档仍可重建读取和删除', () async {
    const limit = 512 * 1024;
    final preferences = await _preferences();
    final repository = ServerBookmarkRepository(preferences);
    final handles = [
      for (var i = 0; i < 3; i++) await _bind(repository, user: 'account-$i'),
    ];
    final saved = [for (var i = 0; i < handles.length; i++) <String>[]];
    String? rejectedPath;
    var rejectedAccount = -1;
    for (var i = 0; i < 150; i++) {
      final account = i % handles.length;
      final prefix = '/p${i.toString().padLeft(3, '0')}-';
      final path = '$prefix${'x' * (4096 - prefix.length)}';
      expect(path, hasLength(4096));
      final before = preferences.getString(ServerBookmarkRepository.key);
      try {
        await repository.set(handles[account], path, true);
        saved[account].add(path);
        expect(preferences.getString(ServerBookmarkRepository.key)!.length,
            lessThanOrEqualTo(limit));
      } on ServerBookmarkFailure {
        rejectedPath = path;
        rejectedAccount = account;
        expect(preferences.getString(ServerBookmarkRepository.key), before);
        expect(before!.length, greaterThan(limit - 8192));
        expect(before.length, lessThanOrEqualTo(limit));
        // 此时每个账号还未触及50条限制，拒绝来源是总文档长度。
        expect(saved.every((paths) => paths.length < 50), isTrue);
        break;
      }
    }
    expect(rejectedPath, isNotNull);
    SharedPreferences.resetStatic();
    final restored =
        ServerBookmarkRepository(await SharedPreferences.getInstance());
    for (var i = 0; i < handles.length; i++) {
      expect(await restored.load(handles[i]), saved[i]);
    }
    final removed = saved.first.removeAt(0);
    expect(await restored.set(handles.first, removed, false), saved.first);
    expect(await restored.load(handles.first), saved.first);
    expect(await restored.set(handles[rejectedAccount], rejectedPath!, true),
        contains(rejectedPath));
  });

  test('损坏收藏拒绝所有修改及信任变更，保留原始数据；修复后锁继续可用', () async {
    final corruptions = [
      '{broken-json',
      jsonEncode({'schema': 2, 'revisions': {}, 'rows': {}}),
      jsonEncode({
        'schema': 1,
        'revisions': {_endpoint: -1},
        'rows': {}
      }),
      jsonEncode({
        'schema': 1,
        'revisions': {_endpoint: '0'},
        'rows': {}
      }),
      jsonEncode({
        'schema': 1,
        'revisions': {},
        'rows': {'bad-scope': {}}
      }),
      jsonEncode({
        'schema': 1,
        'revisions': {},
        'rows': {
          'a' * 64: {
            'endpoint': _endpoint,
            'pin': 'b' * 64,
            'revision': 0,
            'paths': ['/duplicate', '/duplicate']
          }
        }
      }),
      jsonEncode({
        'schema': 1,
        'revisions': {},
        'rows': {
          'a' * 64: {
            'endpoint': _endpoint,
            'pin': 'b' * 64,
            'revision': 0,
            'paths': ['/a/../b']
          }
        }
      }),
      ' ' * (512 * 1024 + 1),
    ];
    for (final corrupt in corruptions) {
      final preferences = await _preferences();
      final repository = ServerBookmarkRepository(preferences);
      final handle = await _bind(repository);
      await repository.set(handle, '/preserved', true);
      final valid = preferences.getString(ServerBookmarkRepository.key)!;
      await preferences.setString(ServerBookmarkRepository.key, corrupt);
      final pins = preferences.getString(ServerRepository.pinKey);
      for (final action in <Future<Object?> Function()>[
        () => _bind(repository),
        () => repository.load(handle),
        () => repository.set(handle, '/not-saved', true),
        () async {
          await repository.clearEndpoint(_endpoint);
          return null;
        },
        () async {
          await ServerRepository(preferences).forget(_endpoint);
          return null;
        },
        () async {
          await ServerRepository(preferences).trust(_endpoint, _otherPin);
          return null;
        },
        () async {
          await DeckStore(preferences)
              .save(const Deck(pins: {_endpoint: _otherPin}));
          return null;
        },
      ]) {
        await expectLater(action(), throwsA(_failure));
        expect(preferences.getString(ServerBookmarkRepository.key), corrupt);
        expect(preferences.getString(ServerRepository.pinKey), pins);
        expect(DeckStore(preferences).load().pins, isEmpty);
      }
      await preferences.setString(ServerBookmarkRepository.key, valid);
      expect(await repository.load(handle), ['/preserved']);
      expect(await repository.set(handle, '/after-repair', true),
          ['/preserved', '/after-repair']);
    }
  });

  test('目录历史仅提交已成功访问，后退前进和分叉不会越界或重复', () {
    final history = ServerDirectoryHistory();
    expect(history.back, isNull);
    expect(history.forward, isNull);
    history.visit('/');
    history.visit('/srv');
    history.visit('/srv/app');
    expect(history.back, '/srv');
    expect(history.forward, isNull);
    // 失败读取不调用 visit，位置和两侧候选保持不变。
    expect(history.back, '/srv');
    history.visit('/srv', direction: -1);
    expect(history.back, '/');
    expect(history.forward, '/srv/app');
    history.visit('/srv/app', direction: 1);
    expect(history.back, '/srv');
    history.visit('/srv/app');
    expect(history.back, '/srv');
    history.visit('/srv', direction: -1);
    history.visit('/different-branch');
    expect(history.back, '/srv');
    expect(history.forward, isNull);
    history.visit('/srv', direction: -1);
    history.visit('/', direction: -1);
    expect(history.back, isNull);
    expect(history.forward, '/srv');
    history.clear();
    expect(history.back, isNull);
    expect(history.forward, isNull);
    history.visit('/new-session');
    expect(history.back, isNull);
  });

  test('目录历史最多保留100个成功目录，分叉后前进内容失效', () {
    final history = ServerDirectoryHistory();
    for (var i = 0; i < 105; i++) {
      history.visit('/directory-$i');
    }
    var traversed = 0;
    while (history.back != null) {
      final previous = history.back!;
      history.visit(previous, direction: -1);
      traversed++;
    }
    expect(traversed, 99);
    expect(history.forward, '/directory-6');
    history.visit('/directory-6', direction: 1);
    expect(history.back, '/directory-5');
    history.visit('/branched');
    expect(history.forward, isNull);
    expect(history.back, '/directory-6');
  });
}
