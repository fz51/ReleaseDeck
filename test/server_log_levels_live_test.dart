// Flutter against an actual SFTP-only server in a private loopback directory.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/private_workspace.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _hidden = 'fixture-value-not-for-display';
const _content = '''
14:06:00 INFO  orders-api  新版本 v2.4.1 正在接收流量
14:06:03 WARN  checkout    支付回调延迟  860 ms
14:06:04 ERROR checkout    上游响应超时  3000 ms
14:06:04 INFO  orders-api  已加入重试队列
14:06:05 ERROR stock       库存预留失败
14:06:07 INFO  checkout    发起第二次请求
14:06:09 WARN  checkout    连接池等待超过 1 秒
14:06:10 ERROR checkout    支付确认失败  token=$_hidden
14:06:11 INFO  checkout    尝试切换备用节点
14:06:12 INFO  checkout    已收到回执  HTTP 200
14:06:14 INFO  orders-api  no errors
''';
const _extra = '14:06:15 INFO  checkout    备用节点恢复正常\n';

Finder _id(String key) => find.byKey(ValueKey('server.$key'));

Future<void> _until(WidgetTester t, String step, bool Function() done) async {
  final clock = Stopwatch()..start();
  while (!done()) {
    if (clock.elapsed > const Duration(seconds: 35)) {
      fail('隔离 SFTP 日志等待$step超时');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await t.pump(const Duration(milliseconds: 20));
    expect(t.takeException(), isNull);
    expect(_id('error'), findsNothing, reason: step);
  }
}

Future<void> _tap(WidgetTester t, Finder finder) async {
  await Scrollable.ensureVisible(t.element(finder), alignment: .4);
  await t.pump();
  expect(finder.hitTestable(), findsOneWidget);
  await t.tap(finder);
  await t.pump();
  await t.pump(const Duration(milliseconds: 300));
}

Future<Json> _fixture(String python, Directory home) async {
  final process = await Process.start(python, [
    '-I',
    '-B',
    'test/server_capabilities_fixture.py',
    home.path,
    'log-levels'
  ]);
  final stderr = process.stderr.drain<void>();
  addTearDown(() async {
    await process.stdin.close();
    final code = await process.exitCode.timeout(const Duration(seconds: 8),
        onTimeout: () {
      process.kill();
      return -1;
    });
    await stderr;
    expect(code, 0, reason: '本机日志夹具未正常退出');
  });
  try {
    final result = jsonDecode(await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 12)));
    if (result is Json &&
        result['port'] is int &&
        result['port'] > 0 &&
        result['port'] <= 65535 &&
        result['password'] is String &&
        result['fingerprint'] is String) return result;
  } catch (_) {
    // 启动行里有一次性认证信息。
  }
  fail('本机日志夹具没有返回有效配置');
}

String _window(WidgetTester t) => t
    .widget<RichText>(
      find
          .descendant(of: _id('log-output'), matching: find.byType(RichText))
          .first,
    )
    .text
    .toPlainText();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final render = Platform.environment['RELEASEDECK_CAPTURE_LOG_LEVELS'] == '1';
  if (render) {
    setUpAll(() async {
      await loadFonts();
      final windows = FontLoader('Segoe UI');
      for (final weight in ['Regular', 'Bold']) {
        final font = File('$captureDirectory/NotoSansSC-$weight.otf');
        windows.addFont(font.readAsBytes().then(ByteData.sublistView));
      }
      await windows.load();
    });
  }

  testWidgets('日志等级真实 SFTP 回环 · 仅本机筛选，脱敏定位，恢复跟随从原偏移追加', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1440, 900);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final root = privateWorkspace(Directory.systemTemp, 'rd-log-live-');
    addTearDown(() => root.delete(recursive: true));
    final log = File.fromUri(root.uri.resolve('orders.log'))
      ..writeAsStringSync(_content, flush: true);
    final initialBytes = log.lengthSync();
    final events = File.fromUri(root.uri.resolve('events'));
    final config = (await t.runAsync(() => _fixture(python!, root)))!;
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = DeckStore(prefs);
    await store.savePreferences(const Preferences(
      theme: ThemeMode.light,
      sessionMinutes: 0,
      autoCheck: false,
    ));
    final host = ServerHost(
        id: 'd' * 32,
        name: '订单服务 · 隔离验证',
        host: '127.0.0.1',
        port: config['port'],
        user: 'test');
    final repo = ServerRepository(prefs);
    await repo.save([host]);
    await repo.trust(host.service.pinKey, config['fingerprint']);
    final screen = GlobalKey();
    await t.pumpWidget(RepaintBoundary(
        key: screen, child: ReleaseDeck(store: store, initial: store.load())));
    await t.pumpAndSettle();
    await _tap(t, find.text('远程连接'));
    await t.pumpAndSettle();
    await _tap(t, _id('connect'));
    await t.enterText(find.byKey(const ValueKey(false)), config['password']);
    await _tap(t, find.text('连接'));
    await _until(t, 'SFTP 连接', () => _id('path').evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(find.text('仅 SFTP'), findsOneWidget);
    await _tap(t, find.text('日志'));
    await t.enterText(_id('log-path'), '/orders.log');
    await t.pump();
    await _tap(t, _id('log-incremental'));
    await _until(t, '首次读取', () => _id('log-offset').evaluate().isNotEmpty);
    await t.pumpAndSettle();
    final initial = events.readAsLinesSync();
    expect(initial.take(3), ['connect', 'password', 'sftp']);
    expect(initial.where((event) => event == 'log-open'), hasLength(1));
    expect(initial, contains('log-read 0'));
    expect(_window(t).contains(_hidden), isFalse);
    expect(_window(t).contains('token=[REDACTED]'), isTrue);

    // 在跟随开启后选择等级，追加一行并跨过两个轮询周期。切换等级、输入
    // 私有关键词或查看上下文，不应导致路径解析、打开或读取请求。
    await _tap(t, _id('follow'));
    expect(find.text('停止跟随'), findsOneWidget);
    await _tap(t, _id('log-level.warning'));
    expect(find.text('恢复跟随'), findsOneWidget);
    expect(_window(t).split('\n'), hasLength(2));
    expect(_window(t).contains('支付回调延迟'), isTrue);
    log.writeAsStringSync(_extra, mode: FileMode.append, flush: true);
    await t.pump(const Duration(seconds: 11));
    await _tap(t, _id('log-level.error'));
    expect(_window(t).split('\n'), hasLength(3));
    await t.enterText(_id('log-filter'), _hidden);
    await t.pumpAndSettle();
    expect(find.text('0 条匹配'), findsOneWidget);
    await t.enterText(_id('log-filter'), 'checkout');
    FocusManager.instance.primaryFocus?.unfocus();
    await t.pumpAndSettle();
    expect(_window(t).split('\n'), hasLength(2));
    expect(_window(t).contains('库存预留失败'), isFalse);
    await _tap(t, _id('log-context'));
    expect(find.text('2 / 2 条 · 窗口第 8 行'), findsOneWidget);
    expect(_window(t).contains('连接池等待超过'), isTrue);
    expect(_window(t).contains('token=[REDACTED]'), isTrue);
    expect(_window(t).contains('已收到回执'), isTrue);
    final snapshot = _window(t);
    await _tap(t, find.byKey(const ValueKey('work.direct')));
    await t.pumpAndSettle();
    expect(_id('log-output'), findsNothing);
    await _tap(t, find.byKey(const ValueKey('work.dashboard')));
    await t.pumpAndSettle();
    await _tap(t, find.byKey(const ValueKey('work.remote')));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(_id('log-filter')).controller!.text, 'checkout');
    expect(_window(t), snapshot);
    expect(events.readAsLinesSync(), initial);
    if (render) {
      await Scrollable.ensureVisible(t.element(_id('log-output')),
          alignment: 1);
      await t.pumpAndSettle();
      final visible = [
        for (final w in t.widgetList<RichText>(find.byType(RichText)))
          w.text.toPlainText(),
        for (final w in t.widgetList<EditableText>(find.byType(EditableText)))
          w.controller.text,
      ].join('\n');
      for (final forbidden in [
        _hidden,
        config['password'] as String,
        root.path
      ]) {
        expect(visible.contains(forbidden), isFalse, reason: '截图不得包含明文或本地临时目录');
      }
      expect(_id('log-level.error').hitTestable(), findsOneWidget);
      expect(_id('log-output').hitTestable(), findsOneWidget);
      await capture(t, screen, 'sftp-log-levels-desktop');
    }

    await _tap(t, _id('follow'));
    expect(t.widget<ChoiceChip>(_id('log-level.all')).selected, isTrue);
    expect(t.widget<TextField>(_id('log-filter')).controller!.text, isEmpty);
    expect(_window(t).contains('备用节点恢复正常'), isFalse);
    await t.pump(const Duration(seconds: 5));
    await _until(t, '原偏移处追加', () => _window(t).endsWith(_extra));
    await _tap(t, _id('follow'));
    await t.pumpAndSettle();
    expect(_window(t).startsWith('14:06:00 INFO'), isTrue);
    expect(_window(t).contains(_hidden), isFalse);
    final after = events.readAsLinesSync();
    expect(after.where((e) => e == 'connect'), hasLength(1));
    expect(after.where((e) => e == 'log-open'), hasLength(2));
    expect(after.skip(initial.length), contains('log-read $initialBytes'));
    expect(
        after.any((e) => e.startsWith('unexpected') || e == 'shell'), isFalse);
    expect(log.readAsStringSync() == _content + _extra, isTrue);
    await prefs.reload();
    final persisted = prefs.getKeys().map(prefs.get).join('\n');
    for (final forbidden in [
      _hidden,
      'checkout',
      '/orders.log',
      config['password'] as String,
      root.path
    ]) {
      expect(persisted.contains(forbidden), isFalse,
          reason: '认证、日志与筛选内容不能写入偏好');
    }
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    stdout.writeln(jsonEncode({
      'acceptance': 'sftp-log-levels-live-v1',
      'localFilterRequests': 0,
      'readOnlyOpens': 2,
      'matchCount': 2,
      'redacted': true,
      'resumedAtInitialEnd': true,
    }));
  },
      skip: python == null || python.isEmpty,
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      timeout: const Timeout(Duration(minutes: 3)));
}
