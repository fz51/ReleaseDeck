// 手动截图。先设 RELEASEDECK_PROJECT_CAPTURE=1 运行 project_sites_loopback_test.dart，
// 再运行 flutter test --no-pub test/render_sites.dart。只在本机回放，不打开网络连接。
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_overview.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'widget_test.dart' show TestTransport;

const roles = ['a1', 'a2', 'b1'];

Service _service(String role) {
  final host = 'site-${role[0]}.example.test';
  return Service(
      name: '示例站点',
      instanceName: role.endsWith('1') ? '一号' : '二号',
      host: host,
      user: 'demo',
      root: '~/demo/$role',
      healthUrl: 'https://$host/$role/health',
      verifyVersion: role == 'b1');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Json data;
  setUpAll(() async {
    await loadFonts();
    final loader = FontLoader('Segoe UI');
    for (final weight in ['Regular', 'Bold']) {
      final bytes =
          await File('$captureDirectory/NotoSansSC-$weight.otf').readAsBytes();
      loader.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
    data =
        jsonDecode(await File('build/review-next/sites.json').readAsString());
    expect(data.keys, unorderedEquals(roles));
    for (final role in roles) {
      final version = role == 'b1' ? 'v2' : 'v1';
      final file = File('test/fixtures/site-$version.zip');
      expect(data[role], {
        'current': version,
        'runtime': role == 'b1' ? 'version_ok' : 'http_ok',
        'sha256': (await sha256.bind(file.openRead()).single).toString(),
      });
    }
  });

  for (final phone in [false, true]) {
    final platform = phone ? 'phone' : 'desktop';
    testWidgets('两个现场的发布结果回放 $platform', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.savePreferences(Preferences(
          theme: phone ? ThemeMode.dark : ThemeMode.light,
          // 窄屏用应用内置的小号字体，使第三个实例下方的说明也完整入镜。
          textPercent: phone ? 90 : 100,
          autoCheck: false));
      final first = Stage('测试', site: '甲现场', services: [
        _service('a1'),
        _service('a2'),
      ]);
      final scopes = Project('示例商城 · 回放', stages: [first])
          .withAdditionalSite(first, '乙现场');
      final project = scopes.withStages([
        first,
        scopes.stages.last.withServices([_service('b1')])
      ]);
      final transport = TestTransport();
      final deck = Deck(projects: [
        project
      ], pins: {
        for (final stage in project.stages)
          for (final service in stage.services)
            service.pinKey: transport.fingerprint
      });
      await store.save(deck);
      final mapping = {
        for (final (i, target) in deck.targets.indexed)
          target.identity: roles[i],
      };
      transport.respond = (request) {
        expect(request['action'], 'status');
        final role = mapping[request['target']]!;
        final Json snapshot = data[role];
        return {'ok': true, ...snapshot};
      };
      final key = GlobalKey();
      await t.pumpWidget(RepaintBoundary(
          key: key,
          child:
              ReleaseDeck(store: store, initial: deck, transport: transport)));
      await t.pumpAndSettle();
      Future<void> press(Finder f) async {
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pumpAndSettle();
      }

      await press(find.byKey(const ValueKey('project.open')));
      await press(find.byKey(const ValueKey('batch.overview')));
      expect(find.byType(ProjectOverview), findsOneWidget);
      expect(transport.calls, isEmpty);
      await press(find.byKey(const ValueKey('overview.refresh')));
      await press(find.text('开始查询'));
      for (final site in ['a', 'b']) {
        expect(find.text('demo@site-$site.example.test:22'), findsWidgets);
        await t.enterText(find.byKey(const ValueKey(false)), 'replay-only');
        await press(find.text('连接'));
      }
      expect(transport.calls.map((r) => mapping[r['target']]), roles);
      expect(find.text('测试 · 甲现场').hitTestable(), findsOneWidget);
      expect(find.text('测试 · 乙现场').hitTestable(), findsOneWidget);
      expect(find.text('v1').hitTestable(), findsNWidgets(2));
      expect(find.text('v2').hitTestable(), findsOneWidget);
      expect(find.text('HTTP 正常').hitTestable(), findsNWidgets(2));
      expect(find.text('运行版本匹配').hitTestable(), findsOneWidget);
      await capture(t, key, 'tools-sites-$platform');
      await press(find.byKey(const ValueKey('overview.report')));
      final report = t
          .widget<Text>(find.byKey(const ValueKey('overview.report.text')))
          .data!;
      expect(report, contains('运行版本匹配 1'));
      expect(report, contains('环境 1 · 现场 2'));
      expect(report, contains('#01 服务 1 · 记录 v1 · HTTP 正常'));
      expect(report, contains('#03 服务 1 · 记录 v2 · 运行版本匹配'));
      expect(report, isNot(contains('example.test')));
      expect(find.text('复制报告').hitTestable(), findsOneWidget);
      await capture(t, key, 'tools-handover-$platform');
      await press(find.text('取消'));
      expect(transport.calls, hasLength(3));
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }
}
