// 手动评审用截图。不会被常规 flutter test 自动发现，也不会连接真实主机。
// 在 build/workbench-captures/ 放入 NotoSansSC-Regular.otf 和
// NotoSansSC-Bold.otf，执行 flutter test --no-pub test/render_workbench.dart。
// 若同目录已有 transport_test.dart 导出的 acceptance.json，会额外渲染
// acceptance-*.png。所有 .example.test 地址均为占位符。
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'widget_test.dart' show TestTransport;

final _project = Project('云栈商城', stages: [
  for (final (name, slug) in [
    ('开发', 'dev'),
    ('测试', 'test'),
    ('灰度', 'canary'),
    ('生产', 'prod')
  ])
    Stage(name, protected: name == '灰度' || name == '生产', services: [
      for (final code in ['orders-api', 'storefront', 'payments'])
        Service(
          name: code,
          host: '$slug.example.test',
          user: 'deploy',
          root: '~/apps/$code',
          unit: '$code.service',
          healthUrl: 'https://$code.$slug.example.test/health',
        )
    ])
]);

Json _status(Json request) {
  final rows = [
    ('2.8.4', '2.8.3', '12-11T16:22:08'),
    ('2.8.3', '2.8.2', '12-10T10:18:35'),
    ('2.8.2', '2.8.1', '12-09T14:05:12'),
    ('2.8.1', '', '12-08T09:00:26'),
  ];
  String digest(String value) => sha256.convert(value.codeUnits).toString();
  final history = <Json>[
    for (final (version, from, time) in rows)
      {
        'requestId': digest(time).substring(0, 32),
        'version': version,
        'from': from,
        'sha256': digest(version),
        'action': 'deploy',
        'ok': true,
        'verified': 'http',
        'at': '2026-$time',
      },
  ];
  return {
    'ok': true,
    'runtime': 'http_ok',
    'pending': false,
    'busy': false,
    'current': history.first['version'],
    'previous': history.first['from'],
    'revision': history.first['requestId'],
    'sha256': history.first['sha256'],
    'previousSha256': history[1]['sha256'],
    'history': history,
    if (request['action'] == 'logs')
      'logs': '16:22:08  orders-api  starting 2.8.4\n'
          '16:22:09  listening on :8080\n'
          '16:22:10  GET /health  200  8ms\n'
          '16:23:10  GET /health  200  6ms',
  };
}

const _desktop = Size(1440, 930);

Future<GlobalKey> _mount(
    WidgetTester tester, Size size, Deck deck, TestTransport ssh) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({});
  final store = DeckStore(await SharedPreferences.getInstance());
  final start = deck.targets.firstOrNull;
  await store.savePreferences(Preferences(
    autoCheck: false,
    project: start?.project.name ?? '',
    stage: start?.stage.name ?? '',
    service: start?.service.name ?? '',
  ));
  final key = GlobalKey();
  await tester.pumpWidget(RepaintBoundary(
    key: key,
    child: ReleaseDeck(store: store, initial: deck, transport: ssh),
  ));
  await tester.pumpAndSettle();
  if (start != null) {
    await _tap(tester, find.text('连接并查看'));
    await tester.enterText(find.byType(TextField), 'fixture');
    await _tap(tester, find.text('连接'));
    expect(find.text('发布新版本'), findsOneWidget);
  }
  return key;
}

Future<void> _tap(WidgetTester tester, Finder button) async {
  if (button.hitTestable().evaluate().isEmpty) {
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
  }
  await tester.tap(button);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadFonts);
  for (final (name, size) in [
    ('desktop', _desktop),
    ('phone', const Size(390, 844)),
  ]) {
    testWidgets('渲染工作台 $name', (tester) async {
      final ssh = TestTransport()..respond = _status;
      final deck = Deck(projects: [_project, const Project('数据看板')]).withPin(
          _project.stages.first.services.first.pinKey, ssh.fingerprint);
      final key = await _mount(tester, size, deck, ssh);
      await capture(tester, key, name);
      await _tap(tester, find.text('查看日志'));
      expect(ssh.calls.map((r) => r['action']), ['status', 'logs']);
      expect(find.textContaining('GET /health', findRichText: true),
          findsOneWidget);
      await capture(tester, key, '$name-logs');
      await _tap(tester, find.text('发布历史'));
      await _tap(tester, find.byTooltip('设置'));
      expect(find.text('保存设置'), findsOneWidget);
      await capture(tester, key, '$name-settings');
      if (name == 'desktop') {
        await tester.drag(find.text('登录会话'), const Offset(0, -520));
        await capture(tester, key, 'desktop-updates');
        await _tap(tester, find.widgetWithText(ChoiceChip, '深色'));
        await _tap(tester, find.text('保存设置'));
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(Theme.of(tester.element(find.text('发布新版本'))).brightness,
            Brightness.dark);
        await capture(tester, key, 'desktop-dark');
      }
    });
  }

  testWidgets('渲染首次启动', (tester) async {
    final key = await _mount(tester, _desktop, const Deck(), TestTransport());
    await capture(tester, key, 'desktop-empty');
  });

  // 可选地回放独立回环验收产生的响应。截图使用演示地址，不读取连接配置。
  final fixture = File('$captureDirectory/acceptance.json');
  if (fixture.existsSync()) {
    testWidgets('回放双环境验收结果', (tester) async {
      final Json data = jsonDecode(fixture.readAsStringSync());
      final project = Project(data['project'], stages: [
        for (final (stage, slug) in [
          (data['stage'] as String, 'dev'),
          ('测试', 'test')
        ])
          Stage(stage, services: [
            Service(
              name: data['service'],
              host: 'loopback.example.test',
              user: 'demo',
              root: '~/trial/$slug',
              healthUrl: 'https://$slug.example.test/health',
              logFile: '/var/log/$slug.log',
            )
          ]),
      ]);
      final ssh = TestTransport()..respond = (_) => data['success'];
      final deck = Deck(projects: [project])
          .withPin(project.stages.first.services.first.pinKey, ssh.fingerprint);
      final key = await _mount(tester, _desktop, deck, ssh);
      await capture(tester, key, 'acceptance-success');
      final latest = find.byIcon(Icons.expand_more).first;
      await _tap(tester, latest);
      expect(
          find.textContaining('SHA-256', findRichText: true), findsOneWidget);
      await capture(tester, key, 'acceptance-details');
      await _tap(tester, find.byIcon(Icons.expand_less));
      for (final (name, button) in [
        ('restored', find.byTooltip('刷新状态')),
        ('afterRestore', find.text('重新查询')),
        ('rollback', find.byTooltip('刷新状态')),
        ('logs', find.text('查看日志')),
      ]) {
        ssh.respond = (_) => data[name];
        await _tap(tester, button);
        if (name == 'logs') {
          // 只滚动外层页面，让日志控件底部最新请求完整可见。
          await tester.drag(find.text('刷新日志'), const Offset(0, -300));
        }
        await capture(tester, key, 'acceptance-$name');
      }
      await tester.enterText(find.byType(TextField), '/index.html');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      expect(find.textContaining('GET /index.html', findRichText: true),
          findsOneWidget);
      expect(
          find.textContaining('GET /health', findRichText: true), findsNothing);
      await capture(tester, key, 'acceptance-filtered');
      await _tap(tester, find.text('测试'));
      ssh.respond = (_) => data['testing'];
      await _tap(tester, find.text('连接并查看'));
      expect(ssh.calls.last['root'], '~/trial/test');
      await capture(tester, key, 'acceptance-testing');
    });
  }
}
