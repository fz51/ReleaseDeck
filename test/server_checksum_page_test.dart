import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/server_checksum.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/server_preview.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _sha = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
const _path = '/work/orders-api-v2.8.1.zip';
const _endpoint = 'checksum.example.test:22';

class _PlainSession implements ServerSession, ServerPreviewSession {
  final events = StreamController<String>();
  final ended = Completer<void>();
  int lists = 0, reads = 0, previews = 0;
  final commands = <String>[];
  @override
  Stream<String> get output => events.stream;
  @override
  Future<void> get done => ended.future;
  @override
  Future<ServerDirectory> list(String path) async {
    lists++;
    return const ServerDirectory('/work', [
      ServerFile(
          name: 'orders-api-v2.8.1.zip',
          path: _path,
          size: 8 * 1024 * 1024,
          modified: 1797062400,
          mode: 0x81a4,
          uid: 1000,
          gid: 1000),
      ServerFile(
          name: 'id_rsa',
          path: '/work/id_rsa',
          size: 128,
          modified: 1797062400,
          mode: 0x81a4,
          uid: 1000,
          gid: 1000),
      ServerFile(
          name: 'locked.bin',
          path: '/work/locked.bin',
          size: 128,
          modified: 1797062400,
          mode: 0x8000,
          uid: 1000,
          gid: 1000),
      ServerFile(
          name: 'alias',
          path: '/work/alias',
          link: true,
          size: 16,
          modified: 1797062400,
          mode: 0xa1ff,
          uid: 1000,
          gid: 1000),
      ServerFile(
          name: 'folder',
          path: '/work/folder',
          directory: true,
          modified: 1797062400,
          mode: 0x41ed,
          uid: 1000,
          gid: 1000),
    ]);
  }

  @override
  Future<String> read(String path) async {
    reads++;
    return 'ROLE-MIX-LOG';
  }

  @override
  Future<String> preview(ServerFile file, {bool Function()? isCurrent}) async {
    previews++;
    return 'ROLE-MIX-PREVIEW';
  }

  @override
  void send(String line) => commands.add(line);
  @override
  void interrupt() => commands.add('interrupt');
  @override
  void close() {
    if (!ended.isCompleted) {
      ended.complete();
      unawaited(events.close());
    }
  }
}

class _Request {
  _Request(this.file, this.current, this.cancel, this.progress);
  final ServerFile file;
  final bool Function() current;
  final ServerTransferCancel cancel;
  final ServerTransferProgress? progress;
}

class _ChecksumSession extends _PlainSession implements ServerChecksumSession {
  final requests = <_Request>[];
  Completer<String>? pending;
  Object? error;
  String value = _sha;
  @override
  Future<String> checksum(ServerFile file,
      {required bool Function() isCurrent,
      required ServerTransferCancel cancel,
      ServerTransferProgress? onProgress}) {
    requests.add(_Request(file, isCurrent, cancel, onProgress));
    expect(isCurrent(), isTrue);
    expect(cancel.cancelled, isFalse);
    onProgress?.call(file.size ~/ 2, file.size, '远端读取');
    final waiting = pending;
    pending = null;
    // Deliberately ignore cancellation here: the real page must reject late
    // progress and results even from a misbehaving or already completed read.
    if (waiting != null) return waiting.future;
    final failure = error;
    if (failure != null) return Future<String>.error(failure);
    return Future<String>.value(value);
  }
}

class _Transport extends ServerTransport {
  _Transport({this.supported = true});
  final bool supported;
  final sessions = <_PlainSession>[];
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(await verify('verified'), isTrue);
    final session = supported ? _ChecksumSession() : _PlainSession();
    sessions.add(session);
    return session;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_CHECKSUM'] == '1';
  if (render) setUpAll(loadFonts);
  final copied = <String>[];
  Finder id(String value) => find.byKey(ValueKey(value));
  Finder button(String value) => id('server.checksum.$value');
  Finder menu([String path = _path]) => id('server.entry-menu.$path');

  Future<void> show(WidgetTester t, Finder finder) async {
    if (finder.evaluate().isEmpty) {
      await t.scrollUntilVisible(finder, 140,
          scrollable: find
              .byWidgetPredicate((w) =>
                  w is Scrollable && w.axisDirection == AxisDirection.down)
              .first);
    }
    await Scrollable.ensureVisible(t.element(finder), alignment: .5);
    await t.pump(const Duration(milliseconds: 80));
  }

  Future<void> tap(WidgetTester t, Finder finder, {bool settle = true}) async {
    await show(t, finder);
    await t.tap(finder);
    await t.pump();
    if (settle) {
      await t.pumpAndSettle();
    } else {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> connect(WidgetTester t) async {
    await t.tap(id('server.connect'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 320));
    await t.enterText(find.byType(TextField).last, 'ephemeral-checksum-auth');
    await t.tap(find.text('连接'));
    await t.pumpAndSettle();
    await tap(t, find.text('文件'));
  }

  Future<(_Transport, ServerRepository)> open(WidgetTester t,
      {bool supported = true, bool dark = false, GlobalKey? screen}) async {
    copied.clear();
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add(call.arguments['text'] as String);
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final repository = ServerRepository(prefs);
    await repository.save([
      ServerHost(
          id: 'a' * 32,
          name: '订单平台 · 预发布',
          host: 'checksum.example.test',
          user: 'ops')
    ]);
    await repository.trust(_endpoint, 'verified');
    final store = DeckStore(prefs);
    final transport = _Transport(supported: supported);
    addTearDown(() {
      for (final session in transport.sessions) {
        session.close();
      }
    });
    ThemeData? theme;
    if (screen != null) {
      await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
      await t.pumpAndSettle();
      final app = t.widget<MaterialApp>(find.byType(MaterialApp));
      theme = dark ? app.darkTheme : app.theme;
    }
    final page = MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        home: ServerWorkspace(store: store, transport: transport));
    await t.pumpWidget(
        screen == null ? page : RepaintBoundary(key: screen, child: page));
    await t.pumpAndSettle();
    await connect(t);
    return (transport, repository);
  }

  Future<void> inspect(WidgetTester t) async {
    await tap(t, menu());
    expect(find.text('核对 SHA-256'), findsOneWidget);
    await tap(t, find.text('核对 SHA-256'));
    expect(button('expect'), findsOneWidget);
  }

  void noResult() {
    for (final text in ['摘要一致', '摘要不一致', '已计算远端摘要', _sha]) {
      expect(find.text(text), findsNothing);
    }
    expect(copied, isEmpty);
  }

  void noOtherRole(_PlainSession session) {
    expect(session.reads, 0);
    expect(session.previews, 0);
    expect(session.commands, isEmpty);
  }

  void noPersistence(ServerRepository repo) {
    final prefs = repo.preferences;
    final persisted = prefs.getKeys().map(prefs.get).join();
    for (final value in [_sha, 'ephemeral-checksum-auth', 'REMOTE-CANARY']) {
      expect(persisted, isNot(contains(value)));
    }
  }

  Completer<String> hold(_ChecksumSession session) {
    final pending = session.pending = Completer<String>();
    addTearDown(() {
      if (!pending.isCompleted) pending.complete(_sha);
    });
    return pending;
  }

  for (final phone in [false, true]) {
    final device = phone ? 'phone' : 'desktop';
    testWidgets('文件核对样图 $device 显式读取和精确摘要比较', (t) async {
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final screen = GlobalKey();
      final (transport, repo) = await open(t, dark: phone, screen: screen);
      final session = transport.sessions.single as _ChecksumSession;
      expect(session.requests, isEmpty);
      await inspect(t);
      expect(session.requests, isEmpty, reason: '打开菜单和弹窗不能自动读取远端正文');
      await t.enterText(
          button('expect'), phone ? '0' * 64 : _sha.toUpperCase());
      FocusManager.instance.primaryFocus?.unfocus();
      await tap(t, button('start'));
      expect(find.text(phone ? '摘要不一致' : '摘要一致'), findsOneWidget);
      expect(find.text(_sha), findsOneWidget);
      expect(session.requests, hasLength(1));
      final file = session.requests.single.file;
      expect(file.path, _path);
      expect(file.modified, 1797062400);
      expect(file.mode, 0x81a4);
      expect(file.uid, 1000);
      expect(file.gid, 1000);
      expect(copied, isEmpty);
      noOtherRole(session);
      noPersistence(repo);
      if (render) await capture(t, screen, 'server-checksum-$device');
      await tap(t, button('copy'));
      expect(copied, [_sha]);
      expect(session.requests, hasLength(1), reason: '复制只使用当前受检快照，不额外触发远端读取');
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('无预期值可显式计算，非法预期不读取，重开不复用旧结果', (t) async {
    final (transport, _) = await open(t);
    final session = transport.sessions.single as _ChecksumSession;
    await inspect(t);
    for (final invalid in ['a' * 63, 'g' * 64, 'a' * 65]) {
      await t.enterText(button('expect'), invalid);
      await tap(t, button('start'));
      expect(session.requests, isEmpty);
      noResult();
    }
    await t.enterText(button('expect'), '');
    await tap(t, button('start'));
    expect(find.text('已计算远端摘要'), findsOneWidget);
    expect(session.requests, hasLength(1));
    await tap(t, button('close'));
    await inspect(t);
    noResult();
    expect(session.requests, hasLength(1));
    noOtherRole(session);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('链接、目录、无读权限和敏感文件不出现摘要入口', (t) async {
    final (transport, _) = await open(t);
    final session = transport.sessions.single as _ChecksumSession;
    for (final path in [
      '/work/id_rsa',
      '/work/locked.bin',
      '/work/alias',
      '/work/folder'
    ]) {
      await tap(t, menu(path));
      expect(find.text('核对 SHA-256'), findsNothing);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
    }
    await tap(t, menu());
    expect(find.text('核对 SHA-256'), findsOneWidget);
    expect(session.requests, isEmpty);
    noOtherRole(session);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('没有校验能力的会话只保留既有角色，不出现假入口', (t) async {
    final (transport, _) = await open(t, supported: false);
    await tap(t, menu());
    expect(find.text('核对 SHA-256'), findsNothing);
    expect(find.text('只读预览'), findsOneWidget);
    noOtherRole(transport.sessions.single);
    expect(copied, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  for (final close in [false, true]) {
    testWidgets('${close ? '关闭' : '取消'}后迟到摘要和进度不交付，错误也不泄漏', (t) async {
      final (transport, _) = await open(t);
      final session = transport.sessions.single as _ChecksumSession;
      final pending = hold(session);
      await inspect(t);
      await tap(t, button('start'), settle: false);
      expect(session.requests, hasLength(1));
      final request = session.requests.single;
      expect(request.current(), isTrue);
      await tap(t, button(close ? 'close' : 'stop'), settle: false);
      expect(request.cancel.cancelled, isTrue);
      request.progress?.call(
          request.file.size, request.file.size, 'LATE-PROGRESS-REMOTE-CANARY');
      if (close) {
        pending.completeError(
            StateError('REMOTE-CANARY /private/path password=hidden'));
      } else {
        pending.complete(_sha);
      }
      await t.pumpAndSettle();
      noResult();
      expect(find.textContaining('REMOTE-CANARY', findRichText: true),
          findsNothing);
      noOtherRole(session);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  for (final pendingRead in [false, true]) {
    testWidgets('撤销后重信相同指纹清除${pendingRead ? '在途' : '已完成'}摘要授权', (t) async {
      final (transport, repo) = await open(t);
      final session = transport.sessions.single as _ChecksumSession;
      final pending = pendingRead ? hold(session) : null;
      await inspect(t);
      await tap(t, button('start'), settle: !pendingRead);
      if (!pendingRead) {
        expect(find.text('已计算远端摘要'), findsOneWidget);
      }
      await repo.forget(_endpoint);
      if (pendingRead) expect(session.requests.single.cancel.cancelled, isTrue);
      await repo.trust(_endpoint, 'verified');
      await t.pump(const Duration(seconds: 3));
      if (pending != null) pending.complete(_sha);
      await t.pumpAndSettle();
      noResult();
      expect(find.text('连接授权已变化或无法核验，请重新连接。'), findsOneWidget);
      if (button('copy').evaluate().isNotEmpty) {
        await tap(t, button('copy'));
      }
      expect(copied, isEmpty);
      expect(session.requests, hasLength(1));
      noPersistence(repo);
      noOtherRole(session);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('切后台后迟到摘要作废，回前台不自动重新读取', (t) async {
    final (transport, _) = await open(t);
    final session = transport.sessions.single as _ChecksumSession;
    final pending = hold(session);
    addTearDown(() =>
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await inspect(t);
    await tap(t, button('start'), settle: false);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    pending.complete(_sha);
    await t.pumpAndSettle();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    noResult();
    expect(session.requests, hasLength(1));
    noOtherRole(session);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('账号变更使在途读取失效，不把旧角色的摘要交给新账号', (t) async {
    final (transport, repo) = await open(t);
    final session = transport.sessions.single as _ChecksumSession;
    final pending = hold(session);
    await inspect(t);
    await tap(t, button('start'), settle: false);
    await repo.save([
      ServerHost(
          id: 'a' * 32,
          name: '订单平台 · 预发布',
          host: 'checksum.example.test',
          user: 'auditor')
    ]);
    await t.pump(const Duration(seconds: 3));
    pending.complete(_sha);
    await t.pumpAndSettle();
    noResult();
    expect(session.requests, hasLength(1));
    noOtherRole(session);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('断线关闭弹窗，重连同路径的结果不被旧会话覆盖', (t) async {
    final (transport, _) = await open(t);
    final first = transport.sessions.single;
    await tap(t, id('sessions.add'));
    await connect(t);
    final second = transport.sessions.last as _ChecksumSession;
    final pending = hold(second);
    await inspect(t);
    await tap(t, button('start'), settle: false);
    second.close();
    await t.pumpAndSettle();
    expect(button('close'), findsNothing);
    await connect(t);
    final fresh = transport.sessions.last as _ChecksumSession;
    fresh.value = 'd' * 64;
    await inspect(t);
    await tap(t, button('start'));
    expect(find.text(fresh.value), findsOneWidget);
    pending.complete(_sha);
    await t.pumpAndSettle();
    expect(find.text(fresh.value), findsOneWidget);
    expect(find.text(_sha), findsNothing);
    expect(fresh.requests, hasLength(1));
    expect(second.requests, hasLength(1));
    await tap(t, button('close'));
    await tap(t, id('sessions.select.1'));
    expect(first.ended.isCompleted, isFalse);
    expect((first as _ChecksumSession).requests, isEmpty);
    expect(copied, isEmpty);
    noOtherRole(first);
    noOtherRole(second);
    noOtherRole(fresh);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('原文异常不展示或复制，正常重试不复用失败结果', (t) async {
    final (transport, repo) = await open(t);
    final session = transport.sessions.single as _ChecksumSession;
    session.error = StateError('REMOTE-CANARY host=private password=hidden');
    await inspect(t);
    await tap(t, button('start'));
    noResult();
    expect(
        find.textContaining('REMOTE-CANARY', findRichText: true), findsNothing);
    session.error = null;
    await tap(t, button('start'));
    expect(find.text('已计算远端摘要'), findsOneWidget);
    expect(session.requests, hasLength(2));
    expect(copied, isEmpty);
    noPersistence(repo);
    noOtherRole(session);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
}
