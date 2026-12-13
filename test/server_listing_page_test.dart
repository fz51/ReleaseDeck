import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_listing.dart';
import 'package:releasedeck/server_page.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Session implements ServerSession {
  final stream = StreamController<String>();
  final ended = Completer<void>();
  int lists = 0, reads = 0;
  bool closed = false, protectedRead = false;
  @override
  Stream<String> get output => stream.stream;
  @override
  Future<void> get done => ended.future;
  @override
  Future<ServerDirectory> list(String path) async {
    lists++;
    if (protectedRead) throw const TransportFailure('读取目录失败：权限不足，请核对。');
    return const ServerDirectory('/home/test', [
      ServerFile(name: 'folder', path: '/home/test/folder', directory: true),
      ServerFile(
          name: 'web error.log',
          path: '/home/test/web error.log',
          size: 20,
          modified: 200),
      ServerFile(
          name: 'web access.log',
          path: '/home/test/web access.log',
          size: 10,
          modified: 100),
      ServerFile(name: '.hidden', path: '/home/test/.hidden', size: 1),
      ServerFile(
          name: 'link', path: '/home/test/link', link: true, regular: false),
    ]);
  }

  @override
  Future<String> read(String path) async {
    reads++;
    return 'safe output';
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
    expect(await verify('known-pin'), isTrue);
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
    await tester.enterText(find.byType(TextField).last, 'not-persisted');
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('文件'));
    await tester.pumpAndSettle();
  }

  Future<({SharedPreferences prefs, _Transport transport})> open(
      WidgetTester tester,
      {Preferences? defaults}) async {
    const host = ServerHost(
        id: 'a1111111111111111111111111111111',
        name: '隔离列表',
        host: 'listing.test',
        user: 'test');
    SharedPreferences.setMockInitialValues({
      ServerRepository.hostKey: jsonEncode([host]),
      ServerRepository.pinKey: jsonEncode({'listing.test:22': 'known-pin'})
    });
    final prefs = await SharedPreferences.getInstance();
    if (defaults != null) await DeckStore(prefs).savePreferences(defaults);
    final transport = _Transport();
    await tester.pumpWidget(MaterialApp(
        home: ServerPage(store: DeckStore(prefs), transport: transport)));
    await tester.pumpAndSettle();
    await connect(tester);
    return (prefs: prefs, transport: transport);
  }

  testWidgets('新连接沿用已保存的隐藏项偏好，本次临时显示不会跨会话', (tester) async {
    final state = await open(tester,
        defaults: const Preferences(showHiddenRemote: false));
    final store = DeckStore(state.prefs);
    final toggle = find.byKey(const ValueKey('server.listing-hidden'));
    Future<void> expectHidden() async {
      await reveal(tester, 'server.listing-hidden');
      expect(tester.widget<FilterChip>(toggle).selected, isFalse);
      expect(find.textContaining('4 / 5 项 · 已隐藏 1 项'), findsOneWidget);
      expect(find.text('.hidden'), findsNothing);
    }

    await expectHidden();
    await tap(tester, 'server.listing-hidden');
    expect(find.text('.hidden'), findsOneWidget);
    expect(state.transport.sessions.single.lists, 1);
    expect(store.preferences().showHiddenRemote, isFalse);
    await tap(tester, 'server.connect', delta: -180);
    await connect(tester);
    await expectHidden();
    expect(state.transport.sessions, hasLength(2));
    await store.savePreferences(const Preferences(showHiddenRemote: true));
    await tester.pumpAndSettle();
    await expectHidden();
    await tap(tester, 'server.connect', delta: -180);
    await connect(tester);
    await reveal(tester, 'server.listing-hidden');
    expect(tester.widget<FilterChip>(toggle).selected, isTrue);
    expect(find.text('.hidden'), findsOneWidget);
    expect(state.transport.sessions, hasLength(3));
    expect(state.transport.sessions.every((s) => s.lists == 1 && s.reads == 0),
        isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('多词过滤、隐藏计数、排序和空态恢复只处理快照；窄窗键盘可清空', (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final state = await open(tester);
    final session = state.transport.sessions.single;
    await reveal(tester, 'server.file-filter');
    await tester.enterText(
        find.byKey(const ValueKey('server.file-filter')), 'WEB error');
    await tester.pumpAndSettle();
    expect(find.textContaining('1 / 5 项'), findsOneWidget);
    expect(find.text('web error.log'), findsOneWidget);
    expect(find.text('web access.log'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('server.file-filter')))
            .controller!
            .text,
        isEmpty);
    await tap(tester, 'server.listing-hidden');
    expect(find.textContaining('4 / 5 项 · 已隐藏 1 项'), findsOneWidget);
    await reveal(tester, 'server.file-filter', delta: -180);
    await tester.enterText(
        find.byKey(const ValueKey('server.file-filter')), 'no match');
    await tester.pumpAndSettle();
    await tap(tester, 'server.listing-reset');
    expect(find.textContaining('5 / 5 项 · 已隐藏 0 项'), findsOneWidget);
    await tap(tester, 'server.listing-sort', delta: -180);
    await tester.tap(find.text('大小').last);
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<DropdownButtonFormField<ServerListingSort>>(
                find.byKey(const ValueKey('server.listing-sort')))
            .initialValue,
        ServerListingSort.size);
    await tap(tester, 'server.listing-direction');
    expect(
        tester
            .widget<IconButton>(
                find.byKey(const ValueKey('server.listing-direction')))
            .tooltip,
        contains('当前降序'));
    expect(session.lists, 1);
    expect(session.reads, 0);
    session.protectedRead = true;
    await Scrollable.ensureVisible(tester.element(find.text('读取目录')),
        alignment: 0.5);
    await tester.pump();
    await tester.tap(find.text('读取目录'));
    await tester.pumpAndSettle();
    await reveal(tester, 'server.file-filter');
    await tester.enterText(
        find.byKey(const ValueKey('server.file-filter')), 'empty result');
    await tester.pumpAndSettle();
    await reveal(tester, 'server.error', delta: -180);
    expect(
        tester
            .widget<SelectableText>(find.byKey(const ValueKey('server.error')))
            .data,
        contains('权限不足'));
    expect(tester.takeException(), isNull);
  });

  List<String> watchClipboard(WidgetTester tester) {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    return copied;
  }

  Future<void> copyPath(WidgetTester tester) async {
    await tester.tap(find.text('复制完整路径'));
    await tester.pumpAndSettle();
  }

  testWidgets('复制完整路径 · 文件名保留空格，链接只复制自身，当前目录使用已读取路径', (tester) async {
    final copied = watchClipboard(tester);
    final state = await open(tester);
    final session = state.transport.sessions.single;
    for (final name in ['web error.log', 'link']) {
      await tap(tester, 'server.entry-menu./home/test/$name');
      await copyPath(tester);
      expect(copied.last, '/home/test/$name');
    }
    await tap(tester, 'server.copy-directory', delta: -180);
    expect(
        copied, ['/home/test/web error.log', '/home/test/link', '/home/test']);
    expect(session.lists, 1);
    expect(session.reads, 0);
    expect(state.prefs.getKeys().map(state.prefs.get).join(),
        isNot(contains('/home/test')));
  });

  testWidgets('复制完整路径 · 长按打开条目菜单后取消，不打开文件或写入剪贴板', (tester) async {
    final copied = watchClipboard(tester);
    final session = (await open(tester)).transport.sessions.single;
    const key = 'server.file./home/test/web error.log';
    await reveal(tester, key);
    await tester.longPress(find.byKey(const ValueKey(key)));
    await tester.pumpAndSettle();
    expect(find.text('复制完整路径'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('复制完整路径'), findsNothing);
    expect(copied, isEmpty);
    expect(session.lists, 1);
    expect(session.reads, 0);
  });

  testWidgets('复制完整路径 · 地址草稿与列表不一致时拒绝复制目录及条目', (tester) async {
    final copied = watchClipboard(tester);
    final session = (await open(tester)).transport.sessions.single;
    final address = find.byKey(const ValueKey('server.path'));
    await reveal(tester, 'server.path');
    await tester.enterText(address, '/unconfirmed');
    await tester.pumpAndSettle();
    await tap(tester, 'server.copy-directory', delta: -180);
    await tap(tester, 'server.entry-menu./home/test/web error.log');
    await copyPath(tester);
    await reveal(tester, 'server.path', delta: -180);
    expect(tester.widget<TextField>(address).controller!.text, '/unconfirmed');
    expect(copied, isEmpty);
    expect(session.lists, 1);
    expect(session.reads, 0);
  });

  testWidgets('复制完整路径 · 菜单打开期间撤销后重新信任同一指纹，旧选择仍然失效', (tester) async {
    final copied = watchClipboard(tester);
    final state = await open(tester);
    final session = state.transport.sessions.single;
    await tap(tester, 'server.entry-menu./home/test/web error.log');
    expect(find.text('复制完整路径'), findsOneWidget);
    final repository = ServerRepository(state.prefs);
    await repository.forget('listing.test:22');
    await repository.trust('listing.test:22', 'known-pin');
    expect(repository.pins['listing.test:22'], 'known-pin');
    await copyPath(tester);
    expect(copied, isEmpty);
    expect(session.lists, 1);
    expect(session.reads, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('文件名仅显式复制，不写日志和偏好；重连恢复默认视图', (tester) async {
    final copied = watchClipboard(tester);
    final state = await open(tester);
    final session = state.transport.sessions.single;
    expect(copied, isEmpty);
    await tap(tester, 'server.entry-menu./home/test/web error.log');
    await tester.tap(find.text('复制文件名'));
    await tester.pumpAndSettle();
    expect(copied, ['web error.log']);
    expect(session.reads, 0);
    expect(session.lists, 1);
    expect(state.prefs.getKeys().map(state.prefs.get).join(),
        isNot(contains('web error.log')));
    await tap(tester, 'server.listing-hidden', delta: -180);
    await tap(tester, 'server.listing-direction');
    await reveal(tester, 'server.file-filter', delta: -180);
    await tester.enterText(
        find.byKey(const ValueKey('server.file-filter')), 'error');
    await tester.pumpAndSettle();
    await tap(tester, 'server.connect', delta: -180);
    await connect(tester);
    await reveal(tester, 'server.file-filter');
    expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('server.file-filter')))
            .controller!
            .text,
        isEmpty);
    expect(
        tester
            .widget<FilterChip>(
                find.byKey(const ValueKey('server.listing-hidden')))
            .selected,
        isTrue);
    expect(
        tester
            .widget<IconButton>(
                find.byKey(const ValueKey('server.listing-direction')))
            .tooltip,
        contains('当前升序'));
    expect(state.transport.sessions.last.lists, 1);
  });
}
