import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/log_redaction.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_preview.dart';
import 'package:releasedeck/server_preview_dialog.dart';
import 'package:releasedeck/server_logs.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _source = 'Alpha=1\npassword=fixture-secret\nalpha=2\n';

class _Session
    implements ServerSession, ServerPreviewSession, ServerLogSession {
  final events = StreamController<String>();
  final end = Completer<void>();
  Completer<String>? pending;
  String value = _source;
  int lists = 0, logs = 0, previews = 0;
  @override
  Future<void> get done => end.future;
  @override
  Stream<String> get output => events.stream;
  @override
  Future<ServerDirectory> list(String path) async {
    lists++;
    return ServerDirectory('/work', [
      ServerFile(
          name: 'app.ini',
          path: '/work/app.ini',
          size: utf8.encode(value).length),
      const ServerFile(name: 'events.log', path: '/work/events.log', size: 21),
      const ServerFile(
          name: 'settings.conf', path: '/work/settings.conf', size: 21),
      const ServerFile(name: 'id_rsa', path: '/work/id_rsa', size: 12),
      const ServerFile(name: 'huge.txt', path: '/work/huge.txt', size: 65537),
      const ServerFile(name: 'alias', path: '/work/alias', link: true)
    ]);
  }

  @override
  Future<String> read(String path) async {
    logs++;
    return 'log window\npassword=a CANARY\n';
  }

  @override
  Future<ServerLogRead> readLog(String path, {ServerLogCursor? cursor}) async {
    logs++;
    throw StateError('不应请求配置的增量日志。');
  }

  @override
  Future<String> preview(ServerFile file, {bool Function()? isCurrent}) async {
    previews++;
    final waiting = pending;
    pending = null;
    if (waiting != null) return waiting.future;
    return serverPreviewDisplay(value);
  }

  @override
  void send(String line) => fail('unexpected input');
  @override
  void interrupt() => fail('unexpected interrupt');
  @override
  void close() {
    if (!end.isCompleted) end.complete();
    unawaited(events.close());
  }
}

class _Transport extends ServerTransport {
  _Transport(this.sample);
  final String sample;
  final sessions = <_Session>[];
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(await verify('verified'), isTrue);
    final session = _Session()..value = sample;
    sessions.add(session);
    return session;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_PREVIEW'] == '1';
  if (render) setUpAll(loadFonts);
  final copied = <String>[];
  Finder id(String name) => find.byKey(ValueKey(name));
  Finder button(String name) => id('server.preview-$name');
  Finder entry([String name = 'app.ini']) => id('server.file./work/$name');
  Future<void> show(WidgetTester t, Finder finder, {double delta = 140}) async {
    if (finder.evaluate().isEmpty) {
      await t.scrollUntilVisible(finder, delta,
          scrollable: find
              .byWidgetPredicate((w) =>
                  w is Scrollable && w.axisDirection == AxisDirection.down)
              .first);
    }
    await Scrollable.ensureVisible(t.element(finder), alignment: 0.5);
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder finder) async {
    await show(t, finder);
    await t.tap(finder);
    await t.pumpAndSettle();
  }

  Future<void> connect(WidgetTester t) async {
    await t.tap(id('server.connect'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 320));
    await t.enterText(find.byType(TextField).last, 'one-time');
    await t.tap(find.text('连接'));
    await t.pumpAndSettle();
    await tap(t, find.text('文件'));
  }

  Future<(_Transport, ServerRepository)> open(WidgetTester t,
      {GlobalKey? screen, bool dark = false, String sample = _source}) async {
    copied.clear();
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add(call.arguments['text']);
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final repository = ServerRepository(prefs);
    await repository.save([
      ServerHost(id: 'a' * 32, name: '测试机', host: 'test.invalid', user: 'ops')
    ]);
    await repository.trust('test.invalid:22', 'verified');
    final transport = _Transport(sample);
    final store = DeckStore(prefs);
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

  String output(WidgetTester t) => t
      .widget<RichText>(find.descendant(
          of: button('output'), matching: find.byType(RichText)))
      .text
      .toPlainText();

  for (final phone in [false, true]) {
    final device = phone ? 'phone' : 'desktop';
    testWidgets('预览样图 $device 脱敏配置与匹配定位', (t) async {
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      const sample = '''
[service]
name = orders-api
environment = staging
port = 8080
health_path = /health

[database]
host = db.example.test
user = orders
password = synthetic-fixture-only
connect_timeout_ms = 3000
read_timeout_ms = 8000

[logging]
level = info
format = json''';
      final screen = GlobalKey();
      await open(t, screen: screen, dark: phone, sample: sample);
      await tap(t, entry());
      await t.enterText(button('search'), 'timeout_ms');
      await t.pumpAndSettle();
      await tap(t, button('next'));
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      expect(find.text('第 12 行'), findsOneWidget);
      expect(button('copy-line'), findsOneWidget);
      expect(output(t), contains('password = [REDACTED]'));
      expect(output(t), isNot(contains('synthetic-fixture-only')));
      expect(copied, isEmpty);
      if (render) await capture(t, screen, 'server-preview-$device');
      await t.pumpWidget(const SizedBox());
    });
  }

  for (final size in [const Size(340, 680), const Size(1300, 790)]) {
    testWidgets('$size 独立预览、检索和复制仅用脱敏文本，返回保留目录和筛选', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final (transport, repo) = await open(t);
      final session = transport.sessions.single;
      final filter = id('server.file-filter');
      await show(t, filter);
      await t.enterText(filter, 'ini');
      await t.pumpAndSettle();
      await tap(t, entry());
      expect(find.text('只读预览'), findsOneWidget);
      expect(find.text('/work/app.ini'), findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(ServerPreviewDialog),
              matching: find.text('${utf8.encode(_source).length} B')),
          findsOneWidget);
      expect(output(t), redactLog(_source));
      expect(output(t), isNot(contains('fixture-secret')));
      expect(copied, isEmpty);
      await t.enterText(button('search'), 'fixture-secret');
      await t.pumpAndSettle();
      expect(find.text('无匹配'), findsOneWidget);
      if (size.width < 400) {
        t.view.viewInsets = const FakeViewPadding(bottom: 290);
        addTearDown(t.view.resetViewInsets);
        await t.pumpAndSettle();
      }
      await t.enterText(button('search'), 'ALPHA');
      await t.pumpAndSettle();
      expect(find.text('1 / 2'), findsOneWidget);
      await tap(t, button('next'));
      expect(find.text('2 / 2'), findsOneWidget);
      await tap(t, button('previous'));
      expect(find.text('1 / 2'), findsOneWidget);
      expect(session.previews, 1);
      t.view.resetViewInsets();
      await t.pumpAndSettle();
      await tap(t, button('copy'));
      expect(copied, [redactLog(_source)]);
      expect(session.previews, 2);
      await tap(t, button('close'));
      expect(button('output'), findsNothing);
      expect(t.widget<TextField>(filter).controller!.text, 'ini');
      expect(session.lists, 1);
      expect(session.logs, 0);
      final prefs = repo.preferences;
      final persisted = prefs.getKeys().map(prefs.get).join();
      for (final forbidden in [
        'fixture-secret',
        'ALPHA',
        'Alpha=1',
        '/work/app.ini'
      ]) {
        expect(persisted, isNot(contains(forbidden)));
      }
      await tap(t, id('server.entry-menu./work/app.ini'));
      expect(find.text('按日志查看'), findsNothing);
      await tap(t, find.text('只读预览'));
      await tap(t, button('close'));
      expect(session.logs, 0);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('链接没有打开入口，过大或疑似密钥不读取，关闭后正常预览不复用失败内容', (t) async {
    final (transport, _) = await open(t);
    final session = transport.sessions.single;
    await show(t, entry('alias'));
    expect(t.widget<ListTile>(entry('alias')).onTap, isNull);
    for (final name in ['id_rsa', 'huge.txt']) {
      await tap(t, entry(name));
      expect(button('output'), findsNothing);
      expect(t.widget<IconButton>(button('copy')).onPressed, isNull);
      await tap(t, button('close'));
    }
    expect(session.previews, 0);
    await tap(t, id('server.entry-menu./work/id_rsa'));
    expect(find.text('按日志查看'), findsNothing);
    await tap(t, find.text('只读预览'));
    expect(session.logs, 0);
    expect(session.previews, 0);
    await tap(t, button('close'));
    await tap(t, id('server.entry-menu./work/app.ini'));
    await tap(t, find.text('只读预览'));
    expect(output(t), contains('[REDACTED]'));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pumpAndSettle();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(button('output'), findsNothing);
    expect(copied, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('内容变化、权限拒绝及旧信任都清空预览，不复制缓存或显示异常原文', (t) async {
    final (transport, repo) = await open(t);
    final session = transport.sessions.single;
    await tap(t, entry());
    session.value = 'different';
    await tap(t, button('copy'));
    expect(button('output'), findsNothing);
    expect(find.textContaining('文件内容已变化'), findsOneWidget);
    await tap(t, button('close'));
    await tap(t, entry());
    final pending = session.pending = Completer<String>();
    await tap(t, button('copy'));
    expect(button('output'), findsNothing);
    pending.completeError(Exception('secret-diagnostics'));
    await t.pumpAndSettle();
    expect(find.textContaining('secret-diagnostics'), findsNothing);
    expect(find.textContaining('读取权限'), findsOneWidget);
    await tap(t, button('close'));
    await tap(t, entry());
    final before = session.previews;
    final copy = t.widget<IconButton>(button('copy')).onPressed!;
    await repo.forget('test.invalid:22');
    expect(session.end.isCompleted, isTrue);
    copy();
    await t.pumpAndSettle();
    expect(session.previews, before);
    expect(find.byType(ServerPreviewDialog), findsNothing);
    expect(button('output'), findsNothing);
    expect(button('copy'), findsNothing);
    expect(find.textContaining('授权已变化'), findsOneWidget);
    expect(copied, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('目录输入未读取时禁止使用旧条目，重新核对后才进入预览', (t) async {
    final (transport, _) = await open(t);
    final session = transport.sessions.single;
    final path = id('server.path');
    await show(t, path);
    await t.enterText(path, '/other');
    await tap(t, entry());
    expect(button('output'), findsNothing);
    expect(session.previews, 0);
    await show(t, path, delta: -140);
    await t.enterText(path, '/work');
    await tap(t, entry());
    expect(session.previews, 1);
    expect(output(t), redactLog(_source));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('桌面快捷键逐条查找，仅主动复制当前脱敏行，清空查找保留正文', (t) async {
    const sample =
        'visible=yes\naccessToken=synthetic-extra; do-not-copy\nvisible=no\n';
    final (transport, _) = await open(t, sample: sample);
    await tap(t, entry());
    expect(output(t), isNot(contains('synthetic-extra')));
    expect(output(t), isNot(contains('do-not-copy')));
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyF);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(button('search')).focusNode!.hasFocus, isTrue);
    await t.enterText(button('search'), 'visible');
    await t.pumpAndSettle();
    expect(find.text('第 1 行'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.f3);
    await t.pumpAndSettle();
    expect(find.text('第 3 行'), findsOneWidget);
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.f3);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.pumpAndSettle();
    expect(find.text('第 1 行'), findsOneWidget);
    await t.enterText(button('search'), 'accessToken');
    await t.pumpAndSettle();
    expect(find.text('第 2 行'), findsOneWidget);
    expect(copied, isEmpty);
    await tap(t, button('copy-line'));
    expect(copied, ['accessToken=[REDACTED]']);
    expect(transport.sessions.single.previews, 2);
    await tap(t, button('clear'));
    expect(button('copy-line'), findsNothing);
    expect(button('count'), findsNothing);
    expect(output(t), contains('visible=yes'));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('预览期间撤销后重新信任同一密钥，自动清屏且不再发起远端请求', (t) async {
    final (transport, repo) = await open(t);
    await tap(t, entry());
    final session = transport.sessions.single;
    expect(output(t), contains('Alpha=1'));
    await t.enterText(button('search'), 'alpha');
    await t.pumpAndSettle();
    await repo.forget('test.invalid:22');
    expect(session.end.isCompleted, isTrue);
    await repo.trust('test.invalid:22', 'verified');
    await t.pump(const Duration(seconds: 3));
    await t.pumpAndSettle();
    expect(button('output'), findsNothing);
    expect(button('search'), findsNothing);
    expect(button('copy-line'), findsNothing);
    expect(button('copy'), findsNothing);
    expect(find.byType(ServerPreviewDialog), findsNothing);
    expect(entry(), findsNothing);
    expect(transport.sessions, hasLength(1));
    expect(find.textContaining('授权已变化'), findsOneWidget);
    expect(session.previews, 1);
    expect(copied, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('复制当前行的重读期间撤销账号，迟到的同文回包也不能复制', (t) async {
    final (transport, repo) = await open(t);
    await tap(t, entry());
    await t.enterText(button('search'), 'Alpha');
    await t.pumpAndSettle();
    final session = transport.sessions.single;
    final pending = session.pending = Completer<String>();
    await tap(t, button('copy-line'));
    expect(button('output'), findsNothing);
    await repo.save([
      ServerHost(
          id: 'a' * 32, name: '测试机', host: 'test.invalid', user: 'new_user')
    ]);
    pending.complete(redactLog(_source));
    await t.pumpAndSettle();
    expect(copied, isEmpty);
    expect(button('output'), findsNothing);
    expect(find.textContaining('授权已变化'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('遮盖回归 · 整文及当前行复制均不带嵌套凭据或 URL 用户信息', (t) async {
    const sample = '{"credentials":[[],\n"CANARY_A"]}\n'
        '{"password":"a","token":[\n"CANARY_B"]}\n'
        'url=postgres://db:CANARY_C&token=abc@host/db\nport=8080\n';
    final (transport, _) = await open(t, sample: sample);
    await tap(t, entry());
    final displayed = output(t);
    expect(copied, isEmpty);
    await tap(t, button('copy'));
    await t.enterText(button('search'), 'url=');
    await t.pumpAndSettle();
    await tap(t, button('copy-line'));
    expect(copied, hasLength(2));
    expect(copied.first, displayed);
    expect(copied.last, startsWith('url='));
    expect(transport.sessions.single.previews, 3);
    expect(copied.join('\n'), isNot(contains('CANARY')));
    expect(copied.last, 'url=postgres://[REDACTED]@host/db');
    await t.enterText(button('search'), 'CANARY');
    await t.pumpAndSettle();
    expect(find.text('无匹配'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('日志旁路 · 配置菜单、手输和增量都不能读配置；普通日志仍可读取和复制', (t) async {
    final (transport, repo) = await open(t);
    final session = transport.sessions.single;
    await tap(t, id('server.entry-menu./work/settings.conf'));
    expect(find.text('按日志查看'), findsNothing);
    await tap(t, find.text('只读预览'));
    await tap(t, button('close'));
    await tap(t, id('server.entry-menu./work/events.log'));
    await tap(t, find.text('按日志查看'));
    expect(session.logs, 1);
    await show(t, id('server.log-filter'));
    await t.enterText(id('server.log-filter'), 'password');
    await t.pumpAndSettle();
    await tap(t, id('server.log-copy'));
    expect(copied, ['password=[REDACTED]']);
    await show(t, id('server.log-path'), delta: -150);
    await t.enterText(id('server.log-path'), '/work/settings.conf');
    await t.pumpAndSettle();
    await tap(t, find.text('读取日志'));
    await tap(t, id('server.log-incremental'));
    expect(session.logs, 1);
    await t.enterText(id('server.log-path'), '/var/log/messages');
    await t.pumpAndSettle();
    await tap(t, find.text('读取日志'));
    expect(session.logs, 2);
    await show(t, id('server.log-filter'));
    await t.enterText(id('server.log-filter'), 'window');
    await t.pumpAndSettle();
    final copy = t.widget<IconButton>(id('server.log-copy')).onPressed!;
    final read = t
        .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '读取日志'))
        .onPressed!;
    final follow =
        t.widget<OutlinedButton>(id('server.log-incremental')).onPressed!;
    await repo.forget('test.invalid:22');
    expect(session.end.isCompleted, isTrue);
    // 旧控件尚未卸载时触发已排队的命令，也不能读取或复制日志。
    copy();
    read();
    follow();
    await t.pumpAndSettle();
    expect(copied, ['password=[REDACTED]']);
    expect(find.textContaining('log window', findRichText: true), findsNothing);
    expect(id('server.log-path'), findsNothing);
    expect(id('server.log-copy'), findsNothing);
    expect(id('server.log-incremental'), findsNothing);
    expect(find.textContaining('授权已变化'), findsOneWidget);
    expect(session.logs, 2);
    await t.pumpWidget(const SizedBox());
  });

  for (final keyboard in [false, true]) {
    testWidgets('日志选取后${keyboard ? '快捷键' : '菜单'}复制只用脱敏文本且即时复核信任', (t) async {
      final (transport, repo) = await open(t);
      await tap(t, id('server.entry-menu./work/events.log'));
      await tap(t, find.text('按日志查看'));
      final output = id('server.log-output');
      await show(t, output);
      Finder inside(Type type) =>
          find.descendant(of: output, matching: find.byType(type));
      final state = t.state<SelectableRegionState>(inside(SelectableRegion));
      Future<void> copy({bool revoke = false}) async {
        state.selectAll(SelectionChangedCause.keyboard);
        await t.pumpAndSettle();
        final VoidCallback dispatch;
        if (keyboard) {
          final context = t.element(inside(RichText).first);
          dispatch =
              () => Actions.invoke(context, CopySelectionTextIntent.copy);
        } else {
          final area = t.widget<SelectionArea>(inside(SelectionArea));
          final toolbar = area.contextMenuBuilder!(state.context, state)
              as AdaptiveTextSelectionToolbar;
          dispatch = toolbar.buttonItems!
              .singleWhere((item) => item.type == ContextMenuButtonType.copy)
              .onPressed!;
        }
        if (revoke) await repo.forget('test.invalid:22');
        dispatch();
        await t.pumpAndSettle();
      }

      await copy();
      expect(copied, hasLength(1));
      expect(copied.single, contains('log window'));
      expect(copied.single, contains('password=[REDACTED]'));
      expect(copied.single, isNot(contains('CANARY')));
      await copy(revoke: true);
      expect(transport.sessions.single.end.isCompleted, isTrue);
      expect(transport.sessions.single.logs, 1);
      expect(output, findsNothing);
      expect(copied, hasLength(1));
      expect(
          find.textContaining('log window', findRichText: true), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('断开时关闭预览，其他标签与重连后的同路径不接收旧回调', (t) async {
    final (transport, _) = await open(t);
    final first = transport.sessions.single;
    await tap(t, id('sessions.add'));
    await connect(t);
    final second = transport.sessions.last;
    final pending = second.pending = Completer<String>();
    await tap(t, entry());
    expect(find.text('正在读取…'), findsOneWidget);
    second.close();
    await t.pumpAndSettle();
    expect(button('close'), findsNothing);
    expect(find.text('重新连接'), findsOneWidget);
    await connect(t);
    transport.sessions.last.value = 'fresh';
    await tap(t, entry());
    pending.complete('stale-private-content');
    await t.pumpAndSettle();
    expect(output(t), 'fresh');
    transport.sessions.last.close();
    await t.pumpAndSettle();
    expect(button('output'), findsNothing);
    await tap(t, id('sessions.select.1'));
    expect(first.end.isCompleted, isFalse);
    expect(first.lists, 1);
    expect(first.previews, 0);
    expect(copied, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
}
