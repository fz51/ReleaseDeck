import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/offline_plan.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'loopback.dart';

typedef _Export = ({ProjectRun run, OfflinePlan plan, File json, File bundle});

// 此测试不用 SSH。仅替换传输通道，每次查证都让独立 Python 进程读取真实目录，
// 不把 CLI 输出伪装成执行器响应，也不替客户端构造任何请求号或历史记录。
class _LocalStatus extends SshTransport {
  final Map<String, String> environment;
  final Stage stage;
  const _LocalStatus(this.environment, this.stage);

  @override
  Future<Json> run({
    required String host,
    required int port,
    required String user,
    required String password,
    required Future<bool> Function(String) verify,
    required Json request,
    String? privateKey,
    String? localPath,
    String? expectedSha256,
    void Function(double)? progress,
    FutureOr<void> Function()? onDispatch,
  }) async {
    final service =
        stage.services.singleWhere((s) => s.root == request['root']);
    expect(host, '127.0.0.1');
    expect(user, service.user);
    expect(request['action'], 'status');
    expect(request['healthUrl'], service.healthUrl);
    expect(request['unit'], isEmpty);
    expect(request['verifyVersion'], isTrue);
    expect(onDispatch, isNull);
    expect(await verify('local-test-only'), isTrue);
    final child = await Process.start('python3', ['-I', 'assets/runner.py'],
        environment: environment, includeParentEnvironment: false);
    final out = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    child.stdin.writeln(jsonEncode(request));
    await child.stdin.close();
    expect(await child.exitCode, 0, reason: await errors);
    return jsonDecode(await out) as Json;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Flutter 离线包和执行计划在 Linux 实装，查证第二项失败恢复并只撤回第一项', () async {
    final account = await Process.run('id', ['-un']);
    expect(account.exitCode, 0);
    final user = (account.stdout as String).trim();
    if ((await Process.run('id', ['-u'])).stdout.toString().trim() == '0') {
      markTestSkipped('离线安装只能在普通用户下执行');
      return;
    }
    final home = await newHome();
    final env = {
      'HOME': home.path,
      'TMPDIR': home.path,
      'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
      'LANG': 'C.UTF-8',
    };
    Future<ProcessResult> python(List<String> args) =>
        Process.run('python3', ['-I', ...args],
            environment: env, includeParentEnvironment: false);
    final tool = '${home.path}/rd-offline.pyz';
    final build = await python(['tools/offline/build.py', tool]);
    expect(build.exitCode, 0, reason: '${build.stdout} ${build.stderr}');

    final api = await LoopbackSite.start(home, 'api')
      ..emitVersion = true;
    final web = await LoopbackSite.start(home, 'web')
      ..emitVersion = true;
    // 故意反排实例和包内制品，计划与批次索引必须按依赖 api → web。
    final stage = Stage('测试', site: '东区', services: [
      for (final site in [web, api])
        Service(
            name: site.name,
            host: '127.0.0.1',
            user: user,
            root: '~/releasedeck-trial/${site.name}',
            healthUrl: 'http://127.0.0.1:${site.port}/health',
            verifyVersion: true),
    ]);
    final project = Project('离线联调', stages: [stage]);
    Future<ProjectLink> freshClient() async {
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.save(Deck(projects: [project]));
      final client = ProjectLink(
          store: store,
          transport: _LocalStatus(env, stage),
          auth: (_) async => const Auth(''),
          confirm: (_, fp) async => fp == 'local-test-only');
      addTearDown(client.dispose);
      return client;
    }

    Future<File> package(String version) async {
      final apiZip = File('test/fixtures/site-$version.zip');
      final webZip = File('${home.path}/web-$version.zip');
      final html = await File('${home.path}/index.html')
          .writeAsString('<h1>web $version</h1>');
      final label =
          await File('${home.path}/version.txt').writeAsString(version);
      final zipped = await python(
          ['-m', 'zipfile', '-c', webZip.path, html.path, label.path]);
      expect(zipped.exitCode, 0, reason: zipped.stderr.toString());
      final manifest = ReleaseManifest(
          project: project.name,
          projectId: project.id,
          version: version,
          items: [
            await ReleaseItem.fromFile('web', version, webZip,
                allowedFrom: version == 'v2' ? const ['v1'] : const [],
                dependsOn: const ['api']),
            await ReleaseItem.fromFile('api', version, apiZip),
          ]);
      final bundle = File('${home.path}/$version.rdbundle');
      await ReleaseBundle.write(
          bundle, manifest, {'api': apiZip, 'web': webZip});
      return bundle;
    }

    Future<_Export> export(File bundle) async {
      final opened = await ReleaseBundle.open(bundle);
      try {
        final run = ProjectRun(
            project: project,
            stage: stage,
            manifest: opened.manifest,
            files: opened.files,
            link: await freshClient());
        expect(run.steps.map((s) => s.item.name), ['api', 'web']);
        final plan = await OfflinePlan.fromRun(run);
        // 离线计划须使用全新的任务号，不能挪用在线操作或接力授权。
        expect(plan.id, isNot(run.id));
        final offline = ProjectRun(
            project: project,
            stage: stage,
            manifest: run.manifest,
            files: const {},
            link: run.link,
            id: plan.id,
            expectedPlan: run.plan);
        final json = File('${home.path}/${plan.id}.json');
        await plan.save(json);
        expect(await json.readAsString(), plan.text);
        expect(
            sha256.convert(await json.readAsBytes()).toString(), plan.sha256);
        return (run: offline, plan: plan, json: json, bundle: bundle);
      } finally {
        await opened.close();
      }
    }

    Future<Json> invoke(_Export batch, String action,
        {String? review,
        String? confirm,
        bool ok = true,
        File? bundle,
        String? digest}) async {
      final result = await python([
        tool,
        action,
        '--plan',
        batch.json.path,
        '--sha256',
        digest ?? batch.plan.sha256,
        '--bundle',
        (bundle ?? batch.bundle).path,
        if (review != null) ...[
          '--review',
          review,
          '--confirm',
          confirm ?? stage.displayName
        ],
      ]);
      final diagnostic = '$action ${result.stdout} ${result.stderr}';
      expect(result.exitCode, ok ? equals(0) : isNot(0), reason: diagnostic);
      final data = jsonDecode(result.stdout as String) as Json;
      expect(data['ok'], ok, reason: diagnostic);
      if (ok) {
        expect(data['action'], action);
        expect(data['id'], batch.run.id);
        expect(data['scope'], stage.displayName);
        expect(data['manifest'], batch.run.manifest.digest);
        expect(data['bundleSha256'],
            sha256.convert(await batch.bundle.readAsBytes()).toString());
      }
      return data;
    }

    Future<String> preview(_Export batch, String action) async {
      final data = await invoke(batch, action);
      final steps = batch.run.steps;
      expect(data['order'], [
        steps.first.target.identity,
        if (action == 'preflight') steps.last.target.identity,
      ]);
      expect(data['review'], matches(RegExp(r'^[0-9a-f]{64}$')));
      return data['review'] as String;
    }

    Future<void> verify(_Export batch, List<String> current,
        List<String> states, List<StepState> expected) async {
      final status = await invoke(batch, 'status');
      final rows = (status['steps'] as List).cast<Json>();
      expect(rows.map((s) => s['state']), states, reason: '$status');
      expect(rows.map((s) => s['current']), current);
      final original = batch.run;
      for (final step in original.steps) {
        final row = rows[step.index];
        expect(row['name'], step.item.name);
        expect(row['target'], step.target.identity);
        expect(row['requestId'], original.requestFor(step, 'deploy'));
        expect(row['rollbackRequestId'], original.requestFor(step, 'rollback'));
        expect(row['artifactSha256'], step.item.sha256);
        expect(row['runtime'], 'version_ok');
      }
      // 用空白客户端，仅凭原任务编号、清单与部署范围独立核对，不能依靠已导出的文件路径。
      final lookup = ProjectRun(
          project: project,
          stage: stage,
          manifest: original.manifest,
          files: const {},
          link: await freshClient(),
          id: original.id,
          expectedPlan: original.plan);
      await lookup.reconcile();
      expect(lookup.steps.map((s) => s.state), expected,
          reason: lookup.steps.map((s) => s.detail).join(' / '));
      expect(lookup.steps.map((s) => s.current), current);
      expect(lookup.steps.every((s) => s.healthy), isTrue);
      expect(lookup.canRollback,
          states.contains('restored') && states.contains('changed'));
      final record =
          ProjectRecord.read(lookup.link.store, project, stage).single;
      expect(record.id, original.id);
      expect(record.plan, original.plan);
      expect(record.manifest.digest, original.manifest.digest);
    }

    List<String> markers() => [
          for (final site in [api, web])
            File('${home.path}/releasedeck-trial/${site.name}/.releasedeck.json')
                .readAsStringSync()
        ];

    final base = await export(await package('v1'));
    final first = await preview(base, 'preflight');
    await invoke(base, 'deploy', review: first, confirm: stage.name, ok: false);
    expect(Directory('${home.path}/releasedeck-trial').existsSync(), isFalse);
    await invoke(base, 'deploy', review: first);
    await verify(base, ['v1', 'v1'], ['changed', 'changed'],
        [StepState.changed, StepState.changed]);

    final update = await export(await package('v2'));
    final other = await export(update.bundle);
    expect(other.run.plan, update.run.plan);
    expect(other.run.id, isNot(update.run.id));
    final previous = markers();
    await invoke(update, 'preflight', digest: base.plan.sha256, ok: false);
    await invoke(update, 'preflight', bundle: base.bundle, ok: false);
    final review = await invoke(update, 'preflight');
    expect((review['steps'] as List).last['allowedFrom'], ['v1']);
    final next = await preview(update, 'preflight');
    final wrong = await preview(other, 'preflight');
    expect(next, isNot(wrong));
    await invoke(update, 'deploy', review: wrong, ok: false);
    expect(markers(), previous);

    web.rejectVersion = 'v2';
    final failed = await invoke(update, 'deploy', review: next, ok: false);
    expect((failed['steps'] as List).map((s) => s['state']),
        ['changed', 'restored']);
    expect(web.unhealthy.isCompleted, isTrue);
    expect(await api.page(), contains('<h1>v2</h1>'));
    expect(await web.page(), '<h1>web v1</h1>');
    await verify(update, ['v2', 'v1'], ['changed', 'restored'],
        [StepState.changed, StepState.restored]);

    final partial = markers();
    await invoke(update, 'deploy', review: next, ok: false);
    final rollback = await preview(update, 'rollback-preview');
    await invoke(update, 'rollback', review: next, ok: false);
    await invoke(update, 'rollback',
        review: rollback, confirm: stage.name, ok: false);
    expect(markers(), partial);
    await invoke(update, 'rollback', review: rollback);
    await verify(update, ['v1', 'v1'], ['rolled_back', 'restored'],
        [StepState.rolledBack, StepState.restored]);
    expect(await api.page(), contains('<h1>v1</h1>'));
    expect(await web.page(), '<h1>web v1</h1>');

    final finalState = markers();
    expect(finalState.last, partial.last);
    await invoke(update, 'rollback', review: rollback, ok: false);
    expect(markers(), finalState);
    for (final step in update.run.steps) {
      final state = jsonDecode(finalState[step.index]) as Json;
      expect(state['target'], step.target.identity);
      expect(state['current'], 'v1');
      expect(state['pending'], isNull);
      final history = (state['history'] as List).cast<Json>();
      expect(history.map((r) => r['requestId']), [
        if (step.index == 0) update.run.requestFor(step, 'rollback'),
        update.run.requestFor(step, 'deploy'),
        base.run.requestFor(base.run.steps[step.index], 'deploy'),
      ]);
      final deployed = history[history.length - 2];
      expect(deployed['sha256'], step.item.sha256);
      expect(deployed['ok'], step.index == 0);
      expect(deployed['batch'], {
        'id': update.run.id,
        'manifest': update.run.manifest.digest,
        'index': step.index,
      });
      if (step.index == 1) expect(deployed['restored'], isTrue);
    }
  },
      skip: Platform.isLinux ? false : '离线执行器仅支持 Linux',
      timeout: const Timeout(Duration(minutes: 3)));
}
