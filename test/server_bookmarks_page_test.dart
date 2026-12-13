import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_bookmarks.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_page.dart';
import 'package:releasedeck/server_navigation.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _host = ServerHost(
    id: '11111111111111111111111111111111',
    name: '目录测试',
    host: 'first.test',
    user: 'test');

class _Session implements ServerSession {
  final stream = StreamController<String>();
  final ended = Completer<void>();
  final lists = <String>[];
  final reads = <String>[];
  bool missing = false, closed = false;
  @override
  Stream<String> get output => stream.stream;
  @override
  Future<void> get done => ended.future;
  @override
  Future<ServerDirectory> list(String path) async {
    lists.add(path);
    final actual = path == '.' ? '/home/test' : path;
    if (actual == '/missing' || (missing && actual == '/home/test/a')) {
      throw const TransportFailure('目录已不存在或没有权限，未离开原目录。');
    }
    return ServerDirectory(actual, [
      if (actual == '/home/test') ...[
        const ServerFile(name: 'a', path: '/home/test/a', directory: true),
        const ServerFile(name: 'b', path: '/home/test/b', directory: true),
      ],
      ServerFile(
          name: 'app.log',
          path: actual == '/' ? '/app.log' : '$actual/app.log',
          size: 10),
    ]);
  }

  @override
  Future<String> read(String path) async {
    reads.add(path);
    return 'safe-log';
  }

  @override
  void send(String line) {}
  @override
  void interrupt() {}
  @override
  void close() {
    if (closed) return;
    closed = true;
    ended.complete();
    unawaited(stream.close());
  }
}

class _Transport extends ServerTransport {
  final sessions = <_Session>[];
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    if (!await verify('known-pin')) throw const TransportFailure('拒绝未核验主机');
    final session = _Session();
    sessions.add(session);
    return session;
  }
}

void main() {
  Future<void> reveal(WidgetTester tester, String key,
      {double delta = 180}) async {
    final finder = find.byKey(ValueKey(key));
    if (finder.evaluate().isEmpty) {
      await tester.scrollUntilVisible(finder, delta,
          scrollable: find.byType(Scrollable).first);
    }
    await Scrollable.ensureVisible(tester.element(finder), alignment: 0.5);
    await tester.pump();
  }

  Future<void> tap(WidgetTester tester, String key,
      {double delta = 180}) async {
    await reveal(tester, key, delta: delta);
    await tester.tap(find.byKey(ValueKey(key)));
    await tester.pumpAndSettle();
  }

  Future<void> connect(WidgetTester tester) async {
    await reveal(tester, 'server.connect', delta: -180);
    await tester.tap(find.byKey(const ValueKey('server.connect')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(
        find.byType(TextField).last, 'password-not-persisted');
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
  }

  Future<({SharedPreferences prefs, _Transport transport})> open(
      WidgetTester tester,
      {GlobalKey<NavigatorState>? navigator}) async {
    SharedPreferences.setMockInitialValues({
      ServerRepository.hostKey: jsonEncode([_host]),
      ServerRepository.pinKey: jsonEncode({_host.service.pinKey: 'known-pin'}),
    });
    final prefs = await SharedPreferences.getInstance();
    final transport = _Transport();
    await tester.pumpWidget(MaterialApp(
        navigatorKey: navigator,
        home: ServerPage(store: DeckStore(prefs), transport: transport)));
    await tester.pumpAndSettle();
    await connect(tester);
    expect(transport.sessions.single.lists, isEmpty);
    await tester.tap(find.text('文件'));
    await tester.pumpAndSettle();
    return (prefs: prefs, transport: transport);
  }

  Future<void> visit(WidgetTester tester, String path) async {
    await reveal(tester, 'server.path', delta: -180);
    await tester.enterText(find.byKey(const ValueKey('server.path')), path);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
  }

  String path(WidgetTester tester) => tester
      .widget<TextField>(find.byKey(const ValueKey('server.path')))
      .controller!
      .text;

  Future<void> shortcut(WidgetTester tester, LogicalKeyboardKey key,
      {LogicalKeyboardKey? modifier}) async {
    if (modifier != null) await tester.sendKeyDownEvent(modifier);
    try {
      await tester.sendKeyEvent(key);
    } finally {
      if (modifier != null) await tester.sendKeyUpEvent(modifier);
    }
    await tester.pumpAndSettle();
  }

  EditableText editor(WidgetTester tester, String key) =>
      tester.widget<EditableText>(find.descendant(
          of: find.byKey(ValueKey(key)), matching: find.byType(EditableText)));

  void expectSelected(WidgetTester tester, String key, String text) {
    final field = editor(tester, key);
    expect(field.focusNode.hasPrimaryFocus, isTrue);
    expect(field.controller.text, text);
    expect(field.controller.selection.start, 0);
    expect(field.controller.selection.end, text.length);
  }

  testWidgets('SFTP 长路径只构建可见目录，中文、空格与转义字符使用原值', (tester) async {
    final reads = <String>[];
    Future<void> show(String path, {bool enabled = true}) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: SizedBox(
                  width: 390,
                  child: ServerDirectoryTrail(
                      directory: path,
                      enabled: enabled,
                      browse: reads.add,
                      refresh: () => fail('unexpected refresh'),
                      copy: () => fail('unexpected copy'))))));
      await tester.pumpAndSettle();
    }

    await show('/中文 # %2F/v1');
    await tester.tap(find.byKey(const ValueKey('server.crumb.1')));
    await tester.pump();
    expect(reads, ['/中文 # %2F']);
    await show('/中文 # %2F/v1', enabled: false);
    await tester.tap(find.byKey(const ValueKey('server.crumb.1')));
    expect(reads, hasLength(1));
    await show("${'/a' * 1700}/latest");
    expect(find.text('latest'), findsOneWidget);
    expect(find.byType(TextButton).evaluate().length, lessThan(40));
    await tester.tap(find.byKey(const ValueKey('server.crumb.0')));
    expect(reads, ['/中文 # %2F', '/']);
    for (final invalid in [
      'relative',
      '/a//b',
      '/a/../b',
      '/a/./b',
      '/a/\u202Efile',
      '/a/\nfile'
    ]) {
      await show(invalid);
      expect(find.byType(TextButton), findsNothing);
      expect(find.byType(IconButton), findsNothing);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('收起文件工具保留筛选，Ctrl+L 恢复地址，未读取的草稿不能折叠', (tester) async {
    final state = await open(tester);
    await tap(tester, 'server.file-filter');
    await tester.enterText(
        find.byKey(const ValueKey('server.file-filter')), 'app');
    await tester.pumpAndSettle();
    await tap(tester, 'server.toggle-file-tools', delta: -180);
    expect(find.byKey(const ValueKey('server.path')), findsNothing);
    expect(editor(tester, 'server.file-filter').controller.text, 'app');
    await tap(tester, 'server.file-filter');
    await shortcut(tester, LogicalKeyboardKey.keyL,
        modifier: LogicalKeyboardKey.controlLeft);
    expectSelected(tester, 'server.path', '/home/test');
    await tester.enterText(
        find.byKey(const ValueKey('server.path')), '/not-yet-confirmed');
    await tester.pumpAndSettle();
    await tap(tester, 'server.toggle-file-tools', delta: -180);
    expect(path(tester), '/not-yet-confirmed');
    expect(state.transport.sessions.single.lists, ['.']);
    expect(state.transport.sessions.single.reads, isEmpty);
  });

  testWidgets('SFTP 文件面板 · Ctrl+L 和 Ctrl+F 切换焦点并全选，Esc 只恢复当前输入框',
      (tester) async {
    final state = await open(tester);
    final session = state.transport.sessions.single;
    await tap(tester, 'server.file-filter');
    await tester.enterText(
        find.byKey(const ValueKey('server.file-filter')), 'app');
    await tester.pumpAndSettle();
    const ctrl = LogicalKeyboardKey.controlLeft;
    await shortcut(tester, LogicalKeyboardKey.keyL, modifier: ctrl);
    expectSelected(tester, 'server.path', '/home/test');
    await tester.enterText(
        find.byKey(const ValueKey('server.path')), '/draft/not-read');
    await tester.pumpAndSettle();
    await shortcut(tester, LogicalKeyboardKey.keyF, modifier: ctrl);
    expectSelected(tester, 'server.file-filter', 'app');
    await shortcut(tester, LogicalKeyboardKey.keyL, modifier: ctrl);
    expectSelected(tester, 'server.path', '/draft/not-read');
    await shortcut(tester, LogicalKeyboardKey.escape);
    expect(path(tester), '/home/test');
    expect(editor(tester, 'server.file-filter').controller.text, 'app');
    await tap(tester, 'server.file-filter');
    await shortcut(tester, LogicalKeyboardKey.escape);
    expect(editor(tester, 'server.file-filter').controller.text, isEmpty);
    expect(path(tester), '/home/test');
    expect(session.lists, ['.']);
    expect(session.reads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SFTP 文件面板 · F5 只刷新已读取目录，编辑未提交时不请求也不覆盖草稿', (tester) async {
    final state = await open(tester);
    final session = state.transport.sessions.single;
    await tap(tester, 'server.path');
    await visit(tester, '/home/test/a');
    await tap(tester, 'server.file-filter');
    await shortcut(tester, LogicalKeyboardKey.f5);
    expect(session.lists, ['.', '/home/test/a', '/home/test/a']);
    await tap(tester, 'server.path', delta: -180);
    await tester.enterText(
        find.byKey(const ValueKey('server.path')), '/home/test/b');
    await tester.pumpAndSettle();
    await shortcut(tester, LogicalKeyboardKey.f5);
    expect(path(tester), '/home/test/b');
    expect(session.lists, ['.', '/home/test/a', '/home/test/a']);
    await shortcut(tester, LogicalKeyboardKey.escape);
    expect(path(tester), '/home/test/a');
    expect(session.lists, ['.', '/home/test/a', '/home/test/a']);
    expect(session.reads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SFTP 文件面板 · 读取失败后 F5 不重试未核实路径，Esc 恢复上次成功位置', (tester) async {
    final state = await open(tester);
    final session = state.transport.sessions.single;
    await tap(tester, 'server.path');
    await visit(tester, '/home/test/b');
    await visit(tester, '/missing');
    await tap(tester, 'server.path', delta: -180);
    expect(path(tester), '/missing');
    await shortcut(tester, LogicalKeyboardKey.f5);
    expect(path(tester), '/missing');
    expect(session.lists, ['.', '/home/test/b', '/missing']);
    await shortcut(tester, LogicalKeyboardKey.escape);
    expect(path(tester), '/home/test/b');
    expect(session.lists, ['.', '/home/test/b', '/missing']);
    await tap(tester, 'server.path', delta: -180);
    await shortcut(tester, LogicalKeyboardKey.f5);
    expect(session.lists, ['.', '/home/test/b', '/missing', '/home/test/b']);
    expect(session.reads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SFTP 文件面板 · 窄窗 Alt+↑ 和面包屑逐级跳转，根目录不再读取父级，前后历史可用', (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final state = await open(tester);
    final session = state.transport.sessions.single;
    const alt = LogicalKeyboardKey.altLeft;
    await tap(tester, 'server.path');
    await visit(tester, '/home/test/a');
    await tap(tester, 'server.path', delta: -180);
    await shortcut(tester, LogicalKeyboardKey.arrowUp, modifier: alt);
    expect(path(tester), '/home/test');
    await tap(tester, 'server.crumb.1', delta: -180);
    expect(path(tester), '/home');
    await tap(tester, 'server.crumb.0', delta: -180);
    expect(path(tester), '/');
    await tap(tester, 'server.path', delta: -180);
    await shortcut(tester, LogicalKeyboardKey.arrowUp, modifier: alt);
    expect(path(tester), '/');
    expect(session.lists, ['.', '/home/test/a', '/home/test', '/home', '/']);
    await tap(tester, 'server.path', delta: -180);
    await shortcut(tester, LogicalKeyboardKey.arrowLeft, modifier: alt);
    expect(path(tester), '/home');
    await tap(tester, 'server.path', delta: -180);
    await shortcut(tester, LogicalKeyboardKey.arrowRight, modifier: alt);
    expect(path(tester), '/');
    expect(session.lists, [
      '.',
      '/home/test/a',
      '/home/test',
      '/home',
      '/',
      '/home',
      '/',
    ]);
    expect(session.reads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成功目录才进入前后历史，失败不改变位置；日志返回原目录不再读取', (tester) async {
    final state = await open(tester);
    final session = state.transport.sessions.single;
    await visit(tester, '/home/test/a');
    await visit(tester, '/home/test/b');
    await tap(tester, 'server.directory-back', delta: -180);
    expect(path(tester), '/home/test/a');
    await tap(tester, 'server.directory-forward');
    expect(path(tester), '/home/test/b');
    await visit(tester, '/missing');
    // The editable path may contain the attempted path; file rows and the
    // successful history still belong to b until a read succeeds.
    // The error notice and listing filters can push the lazy rows off screen.
    await reveal(tester, 'server.file./home/test/b/app.log');
    expect(
        find
            .byKey(const ValueKey('server.file./home/test/b/app.log'))
            .hitTestable(),
        findsOneWidget);
    await tap(tester, 'server.directory-back', delta: -180);
    expect(path(tester), '/home/test/a');
    await tap(tester, 'server.file./home/test/a/app.log');
    expect(session.reads, ['/home/test/a/app.log']);
    final count = session.lists.length;
    await tap(tester, 'server.files-return', delta: -180);
    expect(path(tester), '/home/test/a');
    expect(session.lists.length, count);
    await tap(tester, 'server.directory-forward');
    expect(path(tester), '/home/test/b');
    await tester.tap(find.byKey(const ValueKey('server.path')));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pumpAndSettle();
    expect(path(tester), '/home/test/a');
  });

  testWidgets('收藏仅显式保存；管理和取消不读远端，失效路径可移除；重连不自动定位', (tester) async {
    final state = await open(tester);
    final session = state.transport.sessions.single;
    await visit(tester, '/home/test/a');
    await tap(tester, 'server.bookmark-toggle', delta: -180);
    final saved = state.prefs.getString(ServerBookmarkRepository.key)!;
    expect(saved, contains('/home/test/a'));
    expect(saved, isNot(contains('password-not-persisted')));
    final count = session.lists.length;
    await tap(tester, 'server.bookmarks');
    expect(find.text('常用目录'), findsOneWidget);
    expect(session.lists.length, count);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await visit(tester, '/home/test/b');
    await tap(tester, 'server.bookmarks', delta: -180);
    await tester
        .tap(find.byKey(const ValueKey('server.bookmark.locate./home/test/a')));
    await tester.pumpAndSettle();
    expect(session.lists.last, '/home/test/a');
    await visit(tester, '/home/test/b');
    session.missing = true;
    await tap(tester, 'server.bookmarks', delta: -180);
    await tester
        .tap(find.byKey(const ValueKey('server.bookmark.locate./home/test/a')));
    await tester.pumpAndSettle();
    expect(session.lists.last, '/home/test/a');
    final afterMissing = session.lists.length;
    await tap(tester, 'server.bookmarks', delta: -180);
    await tester
        .tap(find.byKey(const ValueKey('server.bookmark.remove./home/test/a')));
    await tester.pumpAndSettle();
    expect(session.lists.length, afterMissing);
    expect(find.text('尚无收藏。在文件页读取目录后可收藏当前位置。'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    session.missing = false;
    await visit(tester, '/home/test/a');
    await tap(tester, 'server.bookmark-toggle', delta: -180);
    await tap(tester, 'server.connect', delta: -180);
    await connect(tester);
    expect(state.transport.sessions.last.lists, isEmpty);
    await tester.tap(find.text('文件'));
    await tester.pumpAndSettle();
    expect(state.transport.sessions.last.lists, ['.']);
    await tap(tester, 'server.bookmarks');
    expect(find.text('/home/test/a'), findsOneWidget);
  });

  testWidgets('信任撤销使旧收藏失效，后台路由和窄窗不自动读，键盘能关闭收藏框', (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final navigator = GlobalKey<NavigatorState>();
    final state = await open(tester, navigator: navigator);
    final session = state.transport.sessions.single;
    await visit(tester, '/home/test/a');
    await tap(tester, 'server.bookmark-toggle', delta: -180);
    final count = session.lists.length;
    unawaited(navigator.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('其他页面')))));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 20));
    expect(session.lists.length, count);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    await tap(tester, 'server.bookmarks', delta: -180);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('常用目录'), findsNothing);
    expect(session.lists.length, count);
    final bookmarks = find.byKey(const ValueKey('server.bookmarks'));
    final openSaved = tester.widget<OutlinedButton>(bookmarks).onPressed!;
    await ServerRepository(state.prefs).forget(_host.service.pinKey);
    expect(session.closed, isTrue);
    await ServerRepository(state.prefs)
        .trust(_host.service.pinKey, 'known-pin');
    // 连下一帧前已排队的点击也不能重新打开旧列表。
    openSaved();
    await tester.pumpAndSettle();
    expect(session.lists.length, count);
    expect(state.transport.sessions, hasLength(1));
    expect(find.text('常用目录'), findsNothing);
    expect(find.textContaining('/home/test/a'), findsNothing);
    expect(bookmarks, findsNothing);
    expect(find.byKey(const ValueKey('server.bookmark-toggle')), findsNothing);
    await reveal(tester, 'server.error');
    expect(find.textContaining('授权已变化'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('真实127.0.0.1只读SFTP：目录历史、日志和显式收藏重建相互独立', () async {
    final root =
        await Directory.systemTemp.createTemp('server-bookmark-fixture-');
    addTearDown(() => root.delete(recursive: true));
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
    final host = ServerHost(
        id: 'a' * 32,
        name: '本机隔离',
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    SharedPreferences.setMockInitialValues({
      ServerRepository.pinKey:
          jsonEncode({host.service.pinKey: config['fingerprint']})
    });
    final prefs = await SharedPreferences.getInstance();
    String? verified;
    final session = await const ServerTransport()
        .open(host, Auth(config['password']), (pin) async {
      if (pin != config['fingerprint']) return false;
      verified = pin;
      return true;
    });
    addTearDown(session.close);
    final output = session.output.listen((_) {});
    addTearDown(output.cancel);
    final history = ServerDirectoryHistory();
    final first = await session.list('/');
    history.visit(first.path);
    final sub = await session.list('/sub');
    history.visit(sub.path);
    final repository = ServerBookmarkRepository(prefs);
    final handle = await repository.bind(
        host: host.host,
        port: host.port,
        user: host.user,
        fingerprint: verified!);
    expect(await repository.load(handle), isEmpty);
    await repository.set(handle, sub.path, true);
    expect(await session.read('/app.log'), contains('last-line-only'));
    expect(history.back, '/');
    final back = await session.list(history.back!);
    history.visit(back.path, direction: -1);
    expect(history.forward, '/sub');
    final restarted = ServerBookmarkRepository(prefs);
    final resumed = await restarted.bind(
        host: host.host,
        port: host.port,
        user: host.user,
        fingerprint: verified!);
    expect(await restarted.load(resumed), ['/sub']);
    final located = await session.list((await restarted.load(resumed)).single);
    expect(located.path, '/sub');
    expect(await File('${root.path}/existing.bin').readAsString(),
        'existing-target');
    expect(prefs.getString(ServerBookmarkRepository.key),
        isNot(contains(config['password'])));
  }, skip: python == null ? '需显式配置隔离SSH测试Python' : false);
}
