// Run from test/ in an isolated checkout. Uses only the existing loopback
// fixtures and the real Flutter, Go, SSH, SFTP, HTTP and Python code paths.
import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/project_release.dart' show ProjectRecord;
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'capture_helpers.dart';
import 'loopback.dart';

Finder id(String key) => find.byKey(ValueKey(key));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final captureEnabled =
      Platform.environment['RELEASEDECK_CAPTURE_SCOPE_LIVE'] == '1';
  if (captureEnabled) setUpAll(loadFonts);
  testWidgets('项目页按服务拆包 · 两台真实回环节点 · 失败核对及选择性回退', (t) async {
    t.view.physicalSize = const Size(1440, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final screen = GlobalKey();
    late final Map<String, ProjectNode> nodes;
    late final Project p;
    late final ReleaseBundle original;
    late final String expected;

    Future<Json> inspect(String name, {bool seed = false}) async {
      final node = nodes[name]!;
      final service = node.service;
      expect(service.host, '127.0.0.1');
      final target = Target(p, p.stages.single, service);
      return const SshTransport().run(
          host: service.host,
          port: service.port,
          user: service.user,
          password: node.ssh['password'],
          verify: (fp) async => fp == node.ssh['fingerprint'],
          request: seed
              ? target.command('deploy',
                  version: 'v1', file: 'site-v1.zip', expectedRevision: '')
              : target.command('status'),
          localPath: seed ? 'test/fixtures/site-v1.zip' : null);
    }

    await t.runAsync(() async {
      nodes = {
        for (final name in ['api', 'web'])
          name: await startProjectNode(python!, name, true)
      };
      final stage = Stage('测试', services: [
        for (final node in nodes.values) node.service,
        Service(
            name: 'worker',
            host: '127.0.0.1',
            port: nodes['api']!.service.port,
            user: 'release',
            root: '~/releasedeck-trial/worker'),
      ]);
      p = Project('批次验收', stages: [stage]);
      for (final name in nodes.keys) {
        final result = await inspect(name, seed: true);
        expect(result['ok'], true);
        expect((await inspect(name))['runtime'], 'version_ok');
      }
      final v2 = File('test/fixtures/site-v2.zip');
      final web =
          await ReleaseItem.fromFile('web', 'v2', v2, dependsOn: ['api']);
      final api = await ReleaseItem.fromFile('api', 'v2', v2);
      final worker = await ReleaseItem.fromFile('worker', 'v2', v2);
      ReleaseManifest plan(String version, List<ReleaseItem> items) =>
          ReleaseManifest(
              project: p.name, projectId: p.id, version: version, items: items);
      original = await ReleaseBundle.fromFiles(
          plan('full-v2', [web, worker, api]),
          {'web': v2, 'worker': v2, 'api': v2});
      expected = plan('web-patch-2', [web, api]).digest;
    });
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await store.save(Deck(projects: [
      p
    ], pins: {
      for (final node in nodes.values)
        node.service.pinKey: node.ssh['fingerprint']
    }));
    await store.savePreferences(
        const Preferences(autoCheck: false, theme: ThemeMode.light));
    final saved = store.load();
    final target = saved.projects.single;
    await t.pumpWidget(RepaintBoundary(
        key: screen,
        child: ReleaseDeck(
            store: store, initial: saved, transport: const SshTransport())));
    await t.pumpAndSettle();
    Navigator.of(t.element(find.byType(Dashboard))).push(
        MaterialPageRoute<void>(
            builder: (_) => ProjectPage(
                project: target,
                stage: target.stages.single,
                store: store,
                transport: const SshTransport(),
                initialBundle: original)));
    await t.pumpAndSettle();
    Future<void> tap(Finder control) async {
      await t.ensureVisible(control);
      await t.pump(const Duration(milliseconds: 120));
      await t.tap(control);
      await t.pump();
    }

    Future<void> until(Finder control, {int count = 1}) async {
      final time = Stopwatch()..start();
      while (control.evaluate().length < count) {
        if (time.elapsed.inSeconds > 75) fail('等待超时 $control');
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 45)));
        await t.pump(const Duration(milliseconds: 50));
      }
      await t.pump(const Duration(milliseconds: 400));
    }

    Future<void> snap(String text) async {
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(t.takeException(), isNull);
      if (captureEnabled) await capture(t, screen, 'scope-live-$text');
    }

    await tap(id('batch.split'));
    await until(id('split.pick.web'));
    await tap(id('split.pick.web'));
    expect(t.widget<CheckboxListTile>(id('split.pick.api')).value, isNull);
    await t.enterText(id('split.version'), 'web-patch-2');
    await t.pumpAndSettle();
    await tap(id('split.create'));
    await until(id('batch.restoreSource'));
    await t.pumpAndSettle();
    expect(find.textContaining('2 项服务  ·  2 个实例'), findsOneWidget);
    expect(t.widget<FilledButton>(id('batch.deploy')).onPressed, isNull);
    Future<void> grant(ProjectNode node) async {
      await until(find.text(node.service.endpoint));
      final field =
          find.byWidgetPredicate((w) => w is TextField && w.obscureText);
      await t.enterText(field, node.ssh['password']);
      await tap(find.text('连接'));
    }

    await tap(id('batch.check'));
    for (final node in nodes.values) {
      await grant(node);
    }
    await until(find.text('待发布'), count: 2);
    // Each instance can be ready while the real Go process is still checking
    // shared volumes. Only the enabled action means the batch is ready.
    await until(find.byWidgetPredicate(
        (w) =>
            w is FilledButton &&
            w.key == const ValueKey('batch.deploy') &&
            w.onPressed != null,
        description: '完整预检通过，允许批次发布'));
    expect(id('batch.storageSummary'), findsOneWidget);
    expect(store.projectRecords, isEmpty);
    await snap('ready');
    nodes['web']!.site.rejectVersion = 'v2';
    await tap(id('batch.deploy'));
    await until(id('batch.confirm'));
    await tap(id('batch.confirm'));
    await until(find.text('待核实'));
    expect(find.textContaining('当前待核对'), findsOneWidget);
    expect(find.textContaining('运行状态待核对'), findsOneWidget);
    expect(find.textContaining('运行版本匹配'), findsOneWidget);
    await snap('unknown');
    expect(find.text('已切换'), findsOneWidget);
    expect(id('batch.split'), findsNothing);
    expect(id('batch.restoreSource'), findsNothing);
    final record =
        ProjectRecord.read(store, target, target.stages.single).single;
    expect(record.manifest.digest, expected);
    expect(record.manifest.digest, isNot(original.manifest.digest));
    await tap(find.text('重新核对'));
    // The disconnected web session must authenticate anew, independently
    // from the still-authorized API account.
    await grant(nodes['web']!);
    await until(find.text('失败，已恢复'));
    await t.pumpAndSettle();
    expect(find.text('已切换'), findsOneWidget);
    expect(find.textContaining('运行版本匹配'), findsNWidgets(2));
    await snap('reconciled');
    await tap(find.text('回退已切换实例'));
    await until(id('batch.confirm'));
    expect(id('batch.rollback.target.0'), findsOneWidget);
    expect(id('batch.rollback.excluded.1'), findsOneWidget);
    expect(find.textContaining('发布失败后已恢复'), findsOneWidget);
    if (captureEnabled) await capture(t, screen, 'rollback-live-excluded');
    await tap(id('batch.confirm'));
    await until(find.text('已回退'));
    await snap('rolled');
    expect(find.text('失败，已恢复'), findsOneWidget);
    final rows = <String, Object>{};
    await t.runAsync(() async {
      for (final name in nodes.keys) {
        final status = await inspect(name);
        expect(status['current'], 'v1');
        expect(status['runtime'], 'version_ok');
        final history = (status['history'] as List).cast<Json>();
        expect(history.first['batch']['manifest'], expected);
        expect(history.first['action'], name == 'api' ? 'rollback' : 'deploy');
        expect(history.length, name == 'api' ? 3 : 2);
        if (name == 'web') expect(history.first['restored'], true);
        expect(await nodes[name]!.site.page(), contains('<h1>v1</h1>'));
        rows[name] = {
          'runtime': status['runtime'],
          'final': status['current'],
          'changes': [
            for (final event in history.reversed)
              {
                for (final key in [
                  'action',
                  'version',
                  'ok',
                  'verified',
                  'restored'
                ])
                  if (event.containsKey(key)) key: event[key]
              }
          ]
        };
      }
      expect(
          await Directory(
                  '${nodes['api']!.site.home.path}/releasedeck-trial/worker')
              .exists(),
          false);
    });
    expect(store.load().receipts, isEmpty);
    if (captureEnabled) {
      stdout.writeln(jsonEncode({
        'webReauthenticated': true,
        'scopeUiRoundtrip': true,
        'source': original.manifest.digest,
        'selection': expected,
        'unselectedRootAbsent': true,
        'instances': rows
      }));
    }
    // 销毁后测试宿主自动检查是否还有活动计时器。不要快进时间掩盖遗留的请求超时。
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: python == null, timeout: const Timeout(Duration(minutes: 4)));
}
