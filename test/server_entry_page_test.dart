import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_entries.dart';
import 'package:releasedeck/server_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Session implements ServerSession, ServerEntrySession {
  final stream = StreamController<String>();
  final ended = Completer<void>();
  Completer<void>? pending;
  ServerEntryFailure? failure;
  int lists = 0, creates = 0, renames = 0;
  String? target;
  ServerEntrySnapshot? source;
  bool closed = false;
  final files = <ServerFile>[
    const ServerFile(
        name: 'app.log',
        path: '/home/test/app.log',
        size: 2048,
        modified: 1700000000,
        mode: 0x81a4,
        uid: 1000,
        gid: 1000),
    const ServerFile(
        name: 'folder',
        path: '/home/test/folder',
        directory: true,
        modified: 1700000000,
        mode: 0x41c0),
    const ServerFile(
        name: 'link',
        path: '/home/test/link',
        link: true,
        regular: false,
        modified: 1700000000),
    const ServerFile(name: 'fifo', path: '/home/test/fifo', regular: false),
  ];
  @override
  Stream<String> get output => stream.stream;
  @override
  Future<void> get done => ended.future;
  @override
  Future<ServerDirectory> list(String path) async {
    lists++;
    return ServerDirectory('/home/test', [...files]);
  }

  @override
  Future<String> read(String path) async => 'log';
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

  @override
  Future<ServerEntryResult> createDirectory(String parent, String name) async {
    creates++;
    target = '$parent/$name';
    await pending?.future;
    if (failure != null) throw failure!;
    files.add(ServerFile(name: name, path: target!, directory: true));
    return ServerEntryResult(path: target!, directory: true);
  }

  @override
  Future<ServerEntryResult> renameEntry(
      ServerEntrySnapshot item, String name) async {
    renames++;
    source = item;
    target = '/home/test/$name';
    await pending?.future;
    if (failure != null) throw failure!;
    files.removeWhere((file) => file.path == item.path);
    files.add(ServerFile(
        name: name,
        path: target!,
        directory: item.directory,
        size: item.size ?? 0));
    return ServerEntryResult(path: target!, directory: item.directory);
  }
}

class _ReadOnly implements ServerSession {
  _ReadOnly(this.session);
  final _Session session;
  @override
  Stream<String> get output => session.output;
  @override
  Future<void> get done => session.done;
  @override
  Future<ServerDirectory> list(String path) => session.list(path);
  @override
  Future<String> read(String path) => session.read(path);
  @override
  void send(String line) => session.send(line);
  @override
  void interrupt() => session.interrupt();
  @override
  void close() => session.close();
}

class _Transport extends ServerTransport {
  _Transport({this.readOnly = false});
  final bool readOnly;
  final session = _Session();
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(await verify('known-pin'), isTrue);
    return readOnly ? _ReadOnly(session) : session;
  }
}

void main() {
  Future<_Session> open(WidgetTester tester, {bool readOnly = false}) async {
    const host = ServerHost(
        id: '11111111111111111111111111111111',
        name: '隔离测试',
        host: 'first.test',
        user: 'test');
    SharedPreferences.setMockInitialValues({
      ServerRepository.hostKey: jsonEncode([host]),
      ServerRepository.pinKey: jsonEncode({'first.test:22': 'known-pin'}),
    });
    final transport = _Transport(readOnly: readOnly);
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(MaterialApp(
        home: ServerPage(store: DeckStore(prefs), transport: transport)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('server.connect')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, 'not-saved');
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('文件'));
    await tester.pumpAndSettle();
    return transport.session;
  }

  Future<void> visible(WidgetTester tester, Key key) async {
    await tester.scrollUntilVisible(find.byKey(key), 180,
        scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(find.byKey(key));
    await tester.pump();
  }

  Future<void> mkdir(WidgetTester tester) async {
    await visible(tester, const ValueKey('server.mkdir'));
    await tester.tap(find.byKey(const ValueKey('server.mkdir')));
    await tester.pumpAndSettle();
  }

  Future<void> menu(WidgetTester tester, String path) async {
    final key = ValueKey('server.entry-menu.$path');
    await visible(tester, key);
    await tester.tap(find.byKey(key));
    await tester.pumpAndSettle();
  }

  testWidgets('目录创建展示端点与完整目标，取消及非法名字均不写，确认只执行一次', (tester) async {
    final session = await open(tester);
    await mkdir(tester);
    expect(find.text('新建单层目录'), findsOneWidget);
    expect(find.text('test@first.test:22'), findsOneWidget);
    expect(session.creates, 0);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(session.creates, 0);
    await mkdir(tester);
    await tester.enterText(
        find.byKey(const ValueKey('server.entry-name')), '../escape');
    await tester.tap(find.byKey(const ValueKey('server.entry-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('单一文件名'), findsOneWidget);
    expect(session.creates, 0);
    await tester.enterText(
        find.byKey(const ValueKey('server.entry-name')), '新目录');
    await tester.pumpAndSettle();
    expect(find.text('/home/test/新目录'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('server.entry-confirm')));
    await tester.pumpAndSettle();
    expect(session.creates, 1);
    expect(session.target, '/home/test/新目录');
    expect(session.lists, 2);
    expect(find.textContaining('目录已新建'), findsWidgets);
  });

  testWidgets('文件与目录可同目录改名，展示源快照；链接和特殊文件只有只读属性', (tester) async {
    final session = await open(tester);
    await menu(tester, '/home/test/app.log');
    await tester.tap(find.text('查看属性'));
    await tester.pumpAndSettle();
    expect(find.text('/home/test/app.log'), findsOneWidget);
    expect(find.text('2.0 KiB（2048 B）'), findsOneWidget);
    expect(find.text('权限 0644'), findsOneWidget);
    expect(find.text('UID 1000 · GID 1000'), findsOneWidget);
    expect(find.textContaining('· 本地'), findsWidgets);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await menu(tester, '/home/test/app.log');
    await tester.tap(find.text('同目录重命名'));
    await tester.pumpAndSettle();
    expect(find.text('/home/test/app.log'), findsWidgets);
    expect(session.renames, 0);
    await tester.enterText(
        find.byKey(const ValueKey('server.entry-name')), 'APP.LOG');
    await tester.tap(find.byKey(const ValueKey('server.entry-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('仅修改大小写'), findsOneWidget);
    await tester.enterText(
        find.byKey(const ValueKey('server.entry-name')), 'renamed.log');
    await tester.tap(find.byKey(const ValueKey('server.entry-confirm')));
    await tester.pumpAndSettle();
    expect(session.renames, 1);
    expect(session.source!.size, 2048);
    expect(session.source!.modified, 1700000000);
    expect(session.target, '/home/test/renamed.log');
    await menu(tester, '/home/test/folder');
    await tester.tap(find.text('同目录重命名'));
    await tester.pumpAndSettle();
    expect(
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('目录内容大小未统计')),
        findsOneWidget);
    await tester.enterText(
        find.byKey(const ValueKey('server.entry-name')), 'renamed-folder');
    await tester.tap(find.byKey(const ValueKey('server.entry-confirm')));
    await tester.pumpAndSettle();
    expect(session.renames, 2);
    expect(session.source!.directory, isTrue);
    for (final path in ['/home/test/link', '/home/test/fifo']) {
      await menu(tester, path);
      expect(find.text('查看属性'), findsOneWidget);
      expect(find.text('同目录重命名'), findsNothing);
      await tester.tap(find.text('查看属性'));
      await tester.pumpAndSettle();
      expect(find.textContaining('不操作'), findsWidgets);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('执行中禁切换和二次写，未知结果必须刷新核对，已知权限失败不显示成功', (tester) async {
    final session = await open(tester);
    session.pending = Completer<void>();
    await mkdir(tester);
    await tester.enterText(
        find.byKey(const ValueKey('server.entry-name')), 'pending');
    await tester.tap(find.byKey(const ValueKey('server.entry-confirm')));
    await tester.pump();
    expect(session.creates, 1);
    await tester.scrollUntilVisible(
        find.byKey(const ValueKey('server.host')), -200,
        scrollable: find.byType(Scrollable).first);
    await tester.pump();
    expect(
        tester
            .widget<DropdownButton<String>>(
                find.byKey(const ValueKey('server.host')))
            .onChanged,
        isNull);
    expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('server.connect')))
            .onPressed,
        isNull);
    await visible(tester, const ValueKey('server.mkdir'));
    expect(
        tester
            .widget<OutlinedButton>(find.byKey(const ValueKey('server.mkdir')))
            .onPressed,
        isNull);
    session.failure = const ServerEntryFailure('响应丢失，需独立核对', uncertain: true);
    session.pending!.complete();
    await tester.pumpAndSettle();
    expect(session.lists, 1);
    await tester.scrollUntilVisible(
        find.byKey(const ValueKey('server.entry-review')), -180,
        scrollable: find.byType(Scrollable).first);
    expect(find.byKey(const ValueKey('server.entry-review')), findsOneWidget);
    await visible(tester, const ValueKey('server.mkdir'));
    expect(
        tester
            .widget<OutlinedButton>(find.byKey(const ValueKey('server.mkdir')))
            .onPressed,
        isNull);
    await tester.scrollUntilVisible(
        find.byKey(const ValueKey('server.entry-review-refresh')), -180,
        scrollable: find.byType(Scrollable).first);
    await Scrollable.ensureVisible(
        tester
            .element(find.byKey(const ValueKey('server.entry-review-refresh'))),
        alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('server.entry-review-refresh')));
    await tester.pumpAndSettle();
    expect(session.lists, 2);
    expect(find.byKey(const ValueKey('server.entry-review')), findsNothing);
    session.pending = null;
    session.failure = const ServerEntryFailure('服务器拒绝目录操作：权限不足。');
    await mkdir(tester);
    await tester.enterText(
        find.byKey(const ValueKey('server.entry-name')), 'denied');
    await tester.tap(find.byKey(const ValueKey('server.entry-confirm')));
    await tester.pumpAndSettle();
    expect(session.creates, 2);
    expect(session.lists, 2);
    await tester.scrollUntilVisible(
        find.byKey(const ValueKey('server.error')), -180,
        scrollable: find.byType(Scrollable).first);
    expect(
        tester
            .widget<SelectableText>(find.byKey(const ValueKey('server.error')))
            .data,
        contains('权限不足'));
    expect(find.textContaining('目录已新建'), findsNothing);
    expect(find.byKey(const ValueKey('server.entry-review')), findsNothing);
  });
  testWidgets('未提供目录写能力的会话没有空入口，仍可查看属性', (tester) async {
    final session = await open(tester, readOnly: true);
    expect(find.byKey(const ValueKey('server.mkdir')), findsNothing);
    await menu(tester, '/home/test/app.log');
    expect(find.text('同目录重命名'), findsNothing);
    await tester.tap(find.text('查看属性'));
    await tester.pumpAndSettle();
    expect(find.text('权限 0644'), findsOneWidget);
    expect(session.creates, 0);
    expect(session.renames, 0);
  });
}
