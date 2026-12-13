import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/project_release.dart' as release;
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/release_library.dart';
import 'capture_helpers.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'widget_test.dart' show TestTransport;

const _project = Project('门店', stages: [
  Stage('灰度', services: [
    Service(name: 'web', host: 'canary.test', user: 'deploy', root: '~/canary'),
  ]),
  Stage('生产', services: [
    Service(name: 'web', host: 'prod.test', user: 'deploy', root: '~/prod'),
  ]),
]);

Finder _key(String name) => find.byKey(ValueKey('batch.$name'));

// 只替换 SSH 传输。实际读取临时制品、计算摘要、确认环境、保存回执并按编号核对。
class _Trial {
  final transport = TestTransport();
  final DeckStore store;
  final ReleaseBundle bundle;
  bool accepted = true;
  final deployed = <String, Json>{};

  _Trial(this.store, this.bundle) {
    transport.respond = _respond;
  }

  Json _respond(Json request) {
    final action = request['action'];
    if (action == 'deploy') {
      deployed[request['target']] = {
        'requestId': request['requestId'],
        'batch': request['batch'],
        'from': 'v1',
        'version': request['version'],
        'action': 'deploy',
        'verified': 'files',
        'sha256': bundle.manifest.items.single.sha256,
        'ok': true,
      };
    }
    final active = deployed[request['target']];
    return {
      'ok': true,
      'busy': false,
      'history': [
        if (active != null) active,
        {
          'requestId': '1' * 32,
          'action': 'deploy',
          'ok': true,
          'version': 'v1',
          'sha256': 'a' * 64
        }
      ],
      'runtime': 'files',
      'pending': false,
      'current': active?['version'] ?? 'v1',
      'revision': active?['requestId'] ?? '1' * 32,
      'sha256': active?['sha256'] ?? 'a' * 64,
      if (active != null) ...{
        'previous': 'v1',
        'previousSha256': 'a' * 64,
        if (request['verifyRollback'] == true)
          'rollbackReview': {
            'version': 'v1',
            'sha256': 'a' * 64,
            'revision': active['requestId']
          },
        if (request['lookupRequestId'] == active['requestId'])
          'queriedChange': active,
      },
      if (request['preflight'] == true)
        'preflight': {
          'ready': accepted,
          'checks': [
            {
              'label': '部署目录',
              'state': accepted ? 'ok' : 'fail',
              'detail': accepted ? '可写' : '目录权限不足'
            }
          ],
        },
      if (action == 'logs') 'logs': 'canary-only-record',
    };
  }
}

Future<_Trial> _mount(WidgetTester t, int index, Size size,
    {Project initial = _project, GlobalKey? screen}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetPhysicalSize);
  SharedPreferences.setMockInitialValues({});
  final store = DeckStore(await SharedPreferences.getInstance());
  await store.save(Deck(projects: [
    initial
  ], pins: {
    'canary.test:22': 'test-key',
    'prod.test:22': 'test-key',
  }));
  final project = store.load().projects.single;
  final bundle = (await t.runAsync(() async {
    final file = File('test/fixtures/site-v2.zip');
    final item = await ReleaseItem.fromFile('web', 'v2', file);
    final manifest = ReleaseManifest(
        project: project.name,
        projectId: project.id,
        version: 'release-2',
        items: [item]);
    return ReleaseBundle.fromFiles(manifest, {'web': file});
  }))!;
  final trial = _Trial(store, bundle);
  ThemeData? theme;
  if (screen != null) {
    await t.pumpWidget(ReleaseDeck(
        store: store, initial: store.load(), transport: trial.transport));
    await t.pumpAndSettle();
    final shell = t.widget<MaterialApp>(find.byType(MaterialApp));
    theme = size.width < 600 ? shell.darkTheme : shell.theme;
  }
  final app = MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      home: ProjectPage(
          project: project,
          stage: project.stages[index],
          store: store,
          transport: trial.transport,
          initialBundle: bundle));
  await t.pumpWidget(
      screen == null ? app : RepaintBoundary(key: screen, child: app));
  await t.pumpAndSettle();
  expect(trial.transport.calls, isEmpty);
  if (_key('deploy').evaluate().isEmpty) {
    await t.scrollUntilVisible(_key('deploy'), 180,
        scrollable: find.byType(Scrollable).first);
  }
  expect(t.widget<FilledButton>(_key('deploy')).onPressed, isNull);
  return trial;
}

Future<void> _dispose(WidgetTester t, _Trial trial) async {
  await t.runAsync(trial.bundle.close);
  await t.pumpWidget(const SizedBox.shrink());
}

// 预检和提交会异步从磁盘复核制品；不要用 pumpAndSettle 等待无限进度条。
Future<void> _wait(WidgetTester t, Finder target, {int count = 1}) async {
  final watch = Stopwatch()..start();
  while (target.evaluate().length < count) {
    if (watch.elapsed.inSeconds > 12) fail('页面没有出现 $target');
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await t.pump(const Duration(milliseconds: 40));
  }
  await t.pump(const Duration(milliseconds: 350));
}

Future<void> _tap(WidgetTester t, Finder target) async {
  await t.ensureVisible(target);
  await t.pump();
  await t.tap(target);
  await t.pump();
}

Future<void> _check(WidgetTester t, _Trial trial) async {
  await _tap(t, _key('check'));
  await _wait(t, find.text('连接服务器'));
  await t.enterText(find.byType(TextField), 'session-only');
  await _tap(t, find.text('连接'));
  await _wait(t, find.text(trial.accepted ? '待发布' : '失败'));
  await t.pumpAndSettle();
  final query = trial.transport.calls.single;
  expect(query['action'], 'status');
  expect(query['preflight'], true);
  expect(query['artifactSha256'], trial.bundle.manifest.items.single.sha256);
  expect(query['artifactBytes'], trial.bundle.files['web']!.lengthSync());
}

void main() {
  final captureRun =
      Platform.environment['RELEASEDECK_CAPTURE_RECOVERY'] == '1';
  final renderReview =
      Platform.environment['RELEASEDECK_CAPTURE_ROLLBACK'] == '1';
  if (captureRun || renderReview) setUpAll(loadFonts);
  for (final small in [false, true]) {
    final device = small ? 'phone' : 'desktop';
    testWidgets('本机恢复 $device 重开近期任务，按摘要取包、生产确认且只提交剩余实例', (t) async {
      const project = Project('门店', stages: [
        Stage('生产', services: [
          Service(
              name: 'web',
              instanceName: 'A',
              host: 'prod.test',
              user: 'deploy',
              root: '~/prod-a'),
          Service(
              name: 'web',
              instanceName: 'B',
              host: 'prod.test',
              user: 'deploy',
              root: '~/prod-b')
        ])
      ]);
      final size = small ? const Size(390, 844) : const Size(1280, 720);
      final trial = await _mount(t, 0, size, initial: project);
      final source = release.ProjectLink(
          store: trial.store,
          transport: trial.transport,
          auth: (_) async => const Auth('test-only'),
          confirm: (_, __) async => true);
      final root = Directory.systemTemp.createTempSync('rd-restore-page-');
      addTearDown(() => root.deleteSync(recursive: true));
      final library = ReleaseLibrary(root: Directory('${root.path}/library'));
      final original = release.ProjectRun(
          project: project,
          stage: project.stages.single,
          link: source,
          manifest: trial.bundle.manifest,
          files: trial.bundle.files);
      final reply = trial.transport.respond!;
      trial.transport.respond = (request) {
        final result = reply(request);
        if (request['action'] == 'deploy') {
          throw const SocketException('测试丢失应答');
        }
        return result;
      };
      await t.runAsync(() async {
        await library.save(trial.bundle);
        await original.preflight();
        await original.deploy();
        source.dispose();
      });
      expect(trial.deployed, hasLength(1));
      expect(trial.store.load().receipts, hasLength(1));
      trial.transport
        ..calls.clear()
        ..respond = reply;
      await _dispose(t, trial);
      final saved = trial.store.load().projects.single;
      await t.pumpWidget(ReleaseDeck(
          store: trial.store,
          initial: trial.store.load(),
          transport: trial.transport));
      await t.pumpAndSettle();
      final app = t.widget<MaterialApp>(find.byType(MaterialApp));
      final boundary = GlobalKey();
      await t.pumpWidget(RepaintBoundary(
          key: boundary,
          child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: small ? app.darkTheme : app.theme,
              home: ProjectPage(
                  project: saved,
                  stage: saved.stages.single,
                  store: trial.store,
                  transport: trial.transport,
                  library: library))));
      await t.pumpAndSettle();
      Future<void> reveal(Finder f) async {
        if (f.evaluate().isEmpty) {
          await t.scrollUntilVisible(f, 140,
              scrollable: find.byType(Scrollable).first);
        }
        await t.ensureVisible(f);
        await t.pumpAndSettle();
      }

      Future<void> snap(String state) async {
        if (captureRun) await capture(t, boundary, 'recovery-$state-$device');
      }

      final entry = find.text(original.id);
      await reveal(entry);
      await _tap(t, entry);
      await _wait(t, find.text('连接服务器'));
      await t.enterText(find.byType(TextField), 'new-session');
      await _tap(t, find.text('连接'));
      await t.pumpAndSettle();
      expect(trial.store.load().receipts, isEmpty);
      await reveal(_key('checkRemaining'));
      await snap('partial');
      if (!small) {
        final path = '${root.path}/library';
        final moved = Directory(path).renameSync('${root.path}/aside');
        final queries = trial.transport.calls.length;
        await _tap(t, _key('checkRemaining'));
        await _wait(t, find.textContaining('本地版本库缺少原包'));
        await t.pumpAndSettle();
        expect(trial.transport.calls, hasLength(queries));
        expect(_key('recoverRemaining'), findsNothing);
        moved.renameSync(path);
        await reveal(_key('checkRemaining'));
      }
      await _tap(t, _key('checkRemaining'));
      await _wait(t, _key('recoverRemaining'));
      await reveal(_key('recoverRemaining'));
      expect(
          trial.transport.calls.every((r) => r['action'] == 'status'), isTrue);
      expect(find.text('接力发布'), findsNothing);
      await snap('verified');
      await _tap(t, _key('recoverRemaining'));
      await _wait(t, _key('guard'));
      expect(find.text('确认续发'), findsOneWidget);
      expect(find.textContaining('原请求编号'), findsOneWidget);
      await snap('confirm');
      await _tap(t, find.text('取消').last);
      await t.pumpAndSettle();
      expect(trial.deployed, hasLength(1));
      await _tap(t, _key('recoverRemaining'));
      await _wait(t, _key('guard'));
      await t.ensureVisible(_key('guard'));
      await t.enterText(_key('guard'), '测试');
      await _tap(t, _key('confirm'));
      expect(find.text('环境名不一致'), findsOneWidget);
      expect(
          trial.transport.calls.every((r) => r['action'] == 'status'), isTrue);
      await t.enterText(_key('guard'), '生产');
      await _tap(t, _key('confirm'));
      await _wait(t, find.text('已切换'), count: 2);
      await t.pumpAndSettle();
      final write =
          trial.transport.calls.where((r) => r['action'] == 'deploy').single;
      expect(write['requestId'],
          original.requestFor(original.steps.last, 'deploy'));
      expect(trial.store.load().receipts, isEmpty);
      expect(_key('recoverRemaining'), findsNothing);
      await snap('finished');
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    });
  }

  testWidgets('生产接力码只触发预检，必须再次确认环境，只补剩余的一个实例', (t) async {
    const initial = Project('门店', stages: [
      Stage('生产', services: [
        Service(
            name: 'web',
            instanceName: 'A',
            host: 'prod.test',
            user: 'deploy',
            root: '~/prod-a'),
        Service(
            name: 'web',
            instanceName: 'B',
            host: 'prod.test',
            user: 'deploy',
            root: '~/prod-b')
      ])
    ]);
    final trial = await _mount(t, 0, const Size(1280, 900), initial: initial);
    final source = release.ProjectLink(
        store: trial.store,
        transport: trial.transport,
        auth: (_) async => const Auth('test-only'),
        confirm: (_, __) async => true);
    late release.ProjectRun run;
    run = release.ProjectRun(
        project: initial,
        stage: initial.stages.single,
        manifest: trial.bundle.manifest,
        files: trial.bundle.files,
        link: source,
        changed: () {
          if (!run.stopping &&
              run.steps.first.state == release.StepState.changed) {
            run.stopAfterCurrent();
          }
        });
    await t.runAsync(() async {
      await run.preflight();
      await run.deploy();
      source.dispose();
    });
    expect(run.resumeCode, isNotNull);
    trial.transport.calls.clear();
    await _tap(t, _key('tools'));
    await t.pumpAndSettle();
    await _tap(t, find.text('跨设备核对'));
    await _wait(t, _key('code'));
    await t.enterText(_key('code'), run.resumeCode!);
    await _tap(t, find.text('核对'));
    await _wait(t, find.text('连接服务器'));
    await t.enterText(find.byType(TextField), 'new-session');
    await _tap(t, find.text('连接'));
    await _wait(t, _key('resume'));
    await t.pumpAndSettle();
    expect(
        trial.transport.calls.map((r) => r['action']), everyElement('status'));
    await _tap(t, _key('resume'));
    await _wait(t, _key('guard'));
    expect(find.text('确认接力'), findsOneWidget);
    expect(find.textContaining('只发布下列剩余实例'), findsOneWidget);
    await t.ensureVisible(_key('guard'));
    await t.enterText(_key('guard'), '灰度');
    await _tap(t, _key('confirm'));
    expect(find.text('环境名不一致'), findsOneWidget);
    expect(
        trial.transport.calls.map((r) => r['action']), everyElement('status'));
    await t.enterText(_key('guard'), '生产');
    await _tap(t, _key('confirm'));
    await _wait(t, find.text('已切换'), count: 2);
    await t.pumpAndSettle();
    final mutation =
        trial.transport.calls.where((r) => r['action'] == 'deploy').single;
    expect(mutation['requestId'], run.requestFor(run.steps.last, 'deploy'));
    expect(mutation['batch']['id'], run.id);
    expect(mutation['batch']['index'], 1);
    expect(_key('resume'), findsNothing);
    expect(t.takeException(), isNull);
    await _dispose(t, trial);
  });

  testWidgets('项目发版保护必须核对生产和现场全名，不能只输入生产或其他客户', (t) async {
    final initial = Project('门店', stages: [
      Stage('生产', site: '深圳', services: _project.stages.last.services)
    ]);
    final trial = await _mount(t, 0, const Size(1280, 720), initial: initial);
    await _check(t, trial);
    await _tap(t, _key('deploy'));
    await _wait(t, _key('guard'));
    await t.ensureVisible(_key('guard'));
    for (final wrong in ['生产', '生产 · 广州']) {
      await t.enterText(_key('guard'), wrong);
      await _tap(t, _key('confirm'));
      expect(find.text('环境或现场名不一致'), findsOneWidget);
      expect(trial.transport.calls, hasLength(1));
      expect(trial.store.projectRecords, isEmpty);
    }
    await t.enterText(_key('guard'), '生产 · 深圳');
    await _tap(t, _key('confirm'));
    await _wait(t, find.text('已切换'));
    await t.pumpAndSettle();
    expect(trial.transport.calls.map((r) => r['action']),
        ['status', 'deploy', 'status']);
    expect(trial.store.projectRecords, hasLength(1));
    await _dispose(t, trial);
  });

  for (final (index, size) in const [
    (0, Size(360, 760)),
    (1, Size(1280, 720))
  ]) {
    final stage = _project.stages[index];
    testWidgets('${stage.name}预检后确认环境名，错误输入不发请求，确认后只提交一次并核对结果', (t) async {
      final boundary = GlobalKey();
      final trial = await _mount(t, index, size, screen: boundary);
      await _check(t, trial);
      expect(t.widget<FilledButton>(_key('deploy')).onPressed, isNotNull);
      await _tap(t, _key('deploy'));
      await _wait(t, _key('guard'));
      await t.ensureVisible(_key('guard'));
      await t.enterText(_key('guard'), _project.stages[1 - index].name);
      await _tap(t, _key('confirm'));
      expect(find.text('环境名不一致'), findsOneWidget);
      expect(trial.transport.calls, hasLength(1));
      expect(trial.store.projectRecords, isEmpty);
      await t.enterText(_key('guard'), stage.name);
      await _tap(t, _key('confirm'));
      await _wait(t, find.text('已切换'));
      await t.pumpAndSettle();
      final calls = trial.transport.calls;
      expect(calls.map((r) => r['action']), ['status', 'deploy', 'status']);
      expect(calls[1]['root'], stage.services.single.root);
      expect(calls[1]['version'], 'v2');
      expect(calls[1]['expectedRevision'], '1' * 32);
      expect(calls[1]['batch']['manifest'], trial.bundle.manifest.digest);
      expect(calls.last['lookupRequestId'], calls[1]['requestId']);
      expect(trial.store.load().receipts, isEmpty);
      expect(trial.store.projectRecords, hasLength(1));
      final undo = find.text('回退已切换实例');
      await t.scrollUntilVisible(undo, 180,
          scrollable: find.byType(Scrollable).first);
      await _tap(t, undo);
      await _wait(t, _key('guard'));
      expect(_key('rollback.target.0'), findsOneWidget);
      expect(trial.transport.calls.last['action'], 'status');
      expect(trial.transport.calls.last['verifyRollback'], true);
      final reviewedCalls = trial.transport.calls.length;
      expect(reviewedCalls, 4);
      expect(find.text('v2 → v1'), findsOneWidget);
      expect(find.textContaining('旧版制品 SHA-256'), findsOneWidget);
      expect(find.textContaining('不撤销数据库变更'), findsOneWidget);
      if (renderReview) {
        await capture(
            t, boundary, 'rollback-guard-${index == 0 ? "phone" : "desktop"}');
      }
      await t.ensureVisible(_key('guard'));
      await t.enterText(_key('guard'), '开发');
      await _tap(t, _key('confirm'));
      expect(find.text('环境名不一致'), findsOneWidget);
      await _tap(t, find.text('取消'));
      await t.pumpAndSettle();
      expect(trial.transport.calls, hasLength(reviewedCalls));
      expect(trial.transport.calls.where((c) => c['action'] == 'rollback'),
          isEmpty);
      expect(t.takeException(), isNull);
      await _dispose(t, trial);
    });
  }

  testWidgets('提交后断线，界面不得将预检时的版本和健康当作现场结果', (t) async {
    final trial = await _mount(t, 0, const Size(1280, 720));
    await _check(t, trial);
    expect(find.textContaining('仅核实文件'), findsWidgets);
    trial.transport.respond = (request) {
      throw StateError('lost acknowledgement');
    };
    await _tap(t, _key('deploy'));
    await _wait(t, _key('guard'));
    await t.enterText(_key('guard'), '灰度');
    await _tap(t, _key('confirm'));
    await _wait(t, find.text('待核实'));
    await t.pumpAndSettle();
    expect(find.text('当前待核对  ·  计划 v2'), findsOneWidget);
    expect(find.textContaining('运行状态待核对'), findsOneWidget);
    expect(find.textContaining('当前 v1'), findsNothing);
    expect(find.textContaining('仅核实文件'), findsNothing);
    expect(trial.store.load().receipts, isNotEmpty);
    expect(trial.transport.calls.map((e) => e['action']), ['status', 'deploy']);
    await _dispose(t, trial);
  });

  testWidgets('预检有阻断项时禁止一键发布并可展开检查详情', (t) async {
    final trial = await _mount(t, 0, const Size(390, 844))
      ..accepted = false;
    await _check(t, trial);
    expect(t.widget<FilledButton>(_key('deploy')).onPressed, isNull);
    await _tap(t, find.text('1.  web'));
    await t.pumpAndSettle();
    expect(find.textContaining('失败  部署目录'), findsOneWidget);
    expect(trial.transport.calls, hasLength(1));
    await _dispose(t, trial);
  });

  testWidgets('读取实例日志后切换环境，清除日志和预检资格，不能自动提交', (t) async {
    final trial = await _mount(t, 0, const Size(1280, 800));
    await _check(t, trial);
    await _tap(t, find.text('1.  web'));
    await t.pumpAndSettle();
    await _tap(t, find.text('查看发布日志'));
    await t.pumpAndSettle();
    final line = find.textContaining('canary-only-record', findRichText: true);
    expect(line, findsOneWidget);
    // 展开日志后顶部的环境栏可能已被惰性列表回收。
    final production = find.widgetWithText(ChoiceChip, '生产  1');
    if (production.evaluate().isEmpty) {
      await t.scrollUntilVisible(production, -200,
          scrollable: find.byType(Scrollable).first);
    }
    await _tap(t, production);
    await t.pumpAndSettle();
    expect(line, findsNothing);
    expect(find.text('待发布'), findsNothing);
    expect(find.text('未执行'), findsOneWidget);
    expect(t.widget<FilledButton>(_key('deploy')).onPressed, isNull);
    expect(trial.transport.calls.map((r) => r['action']), ['status', 'logs']);
    expect(trial.transport.calls.every((r) => r['root'] == '~/canary'), isTrue);
    expect(t.takeException(), isNull);
    await _dispose(t, trial);
  });
}
