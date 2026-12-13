import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'loopback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];

  test('升级起点 · 第二台不符阻断全批，另一端验包发布，重复导入跳过，按原任务回退', () async {
    const transport = SshTransport();
    final nodes = {
      'api': await startProjectNode(python!, 'api', true),
      'web': await startProjectNode(python, 'web', true),
    };
    final stage =
        Stage('测试', services: [for (final n in nodes.values) n.service]);
    final project = Project('批次验收', stages: [stage]);
    final v1 = File('test/fixtures/site-v1.zip');
    final v2 = File('test/fixtures/site-v2.zip');
    final output = await newHome();

    // 独立的 SSH 请求建立和检查基线，避免用客户端自己的预检缓存作证。
    Future<Json> read(ProjectNode node, {bool seed = false}) async {
      final service = node.service;
      final target = Target(project, stage, service);
      final result = await transport.run(
        host: service.host,
        port: service.port,
        user: service.user,
        password: node.ssh['password'],
        verify: (key) async => key == node.ssh['fingerprint'],
        request: seed
            ? target.command('deploy',
                version: 'v1', file: 'site-v1.zip', expectedRevision: '')
            : target.command('status'),
        localPath: seed ? v1.path : null,
      );
      expect(result['ok'], isTrue, reason: result['error']);
      expect(result['pending'], isFalse);
      if (seed) {
        expect(result['history'].single['verified'], 'http_version');
      } else {
        expect(result['runtime'], 'version_ok');
      }
      return result;
    }

    final baseline = {
      for (final row in nodes.entries)
        row.key: await read(row.value, seed: true),
    };
    for (final state in baseline.values) {
      expect(state['current'], 'v1');
      expect(state['history'], hasLength(1));
    }

    // 两份包的项目、目标版本、制品和依赖完全相同，仅 web 的升级起点不同。
    Future<File> writePackage(String webFrom) async {
      final manifest = ReleaseManifest(
        project: project.name,
        projectId: project.id,
        version: 'v2',
        items: [
          await ReleaseItem.fromFile('api', 'v2', v2,
              allowedFrom: const ['v1']),
          await ReleaseItem.fromFile('web', 'v2', v2,
              dependsOn: const ['api'], allowedFrom: [webFrom]),
        ],
      );
      final file = File('${output.path}/from-$webFrom.rdbundle');
      await ReleaseBundle.write(file, manifest, {'api': v2, 'web': v2});
      return file;
    }

    Future<ProjectRun> client(File package, {ProjectRun? original}) async {
      final bundle = await ReleaseBundle.open(package);
      addTearDown(bundle.close);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.save(Deck(projects: [project]));
      final saved = store.load().projects.single;
      expect(store.projectRecords, isEmpty);
      final link = ProjectLink(
        store: store,
        transport: transport,
        auth: (s) async =>
            Auth('', privateKey: nodes[s.name]!.ssh['privateKey']),
        confirm: (s, key) async => key == nodes[s.name]!.ssh['fingerprint'],
      );
      addTearDown(link.dispose);
      return ProjectRun(
        project: saved,
        stage: saved.stages.single,
        manifest: bundle.manifest,
        files: bundle.files,
        link: link,
        id: original?.id,
        expectedPlan: original?.plan,
      );
    }

    final restricted = await writePackage('v0');
    final blocked = await client(restricted);
    await blocked.preflight();
    expect(blocked.steps.first.state, StepState.ready);
    final web = blocked.steps.last;
    expect(web.label, 'web');
    expect(web.current, 'v1');
    expect(web.item.allowedFrom, ['v0']);
    expect(web.state, StepState.failed);
    expect(web.detail, contains('升级起点'));
    expect(blocked.ready, isFalse);
    expect(() => blocked.deploy(), throwsA(isA<TransportFailure>()));
    expect(blocked.link.store.projectRecords, isEmpty);
    expect(blocked.link.store.load().receipts, isEmpty);
    for (final row in nodes.entries) {
      final state = await read(row.value);
      final before = baseline[row.key]!;
      expect(state['revision'], before['revision']);
      expect(state['history'], before['history']);
      expect(state['sha256'], before['sha256']);
      expect(await row.value.site.page(), contains('<h1>v1</h1>'));
      final inbox = Directory('${row.value.site.home.path}/.releasedeck-inbox');
      expect(await inbox.list().isEmpty, isTrue);
    }

    final compatible = await writePackage('v1');
    final run = await client(compatible);
    expect(run.manifest.digest, isNot(blocked.manifest.digest));
    expect(run.plan, isNot(blocked.plan));
    await run.preflight();
    expect(run.ready, isTrue,
        reason: run.steps.map((s) => s.detail).join(' / '));
    await run.deploy();
    for (final step in run.steps) {
      expect(step.state, StepState.changed, reason: step.detail);
      expect(step.runtime, 'version_ok');
      expect(step.before, 'v1');
      expect(step.current, 'v2');
    }

    final record = ProjectRecord.decode(run.link.store.projectRecords.single);
    expect(record.manifest.digest, run.manifest.digest);
    expect(record.manifest.items.last.allowedFrom, ['v1']);

    // v2 不在升级起点内。已达到目标且摘要和运行版本正确时无须重复部署。
    final duplicate = await client(compatible);
    await duplicate.preflight();
    expect(duplicate.ready, isFalse);
    expect(
        duplicate.steps.map((s) => s.state), everyElement(StepState.skipped));
    for (final step in run.steps) {
      final state = await read(nodes[step.item.name]!);
      expect(state['current'], 'v2');
      expect(state['revision'], run.requestFor(step, 'deploy'));
      expect(state['sha256'], step.item.sha256);
      expect(state['history'], hasLength(2));
      expect(state['history'].first['batch']['manifest'], run.manifest.digest);
    }

    // 换包不能沿用原批次。原包在另一份本机存储中重新核实后仍允许恢复 v1。
    await expectLater(
        client(restricted, original: run), throwsA(isA<TransportFailure>()));
    final other = await client(compatible, original: run);
    await other.reconcile();
    expect(other.canRollback, isTrue);
    await other.rollback();
    for (final step in other.steps) {
      expect(step.state, StepState.rolledBack, reason: step.detail);
      final node = nodes[step.item.name]!;
      final state = await read(node);
      expect(state['current'], 'v1');
      expect(state['sha256'], baseline[step.item.name]!['sha256']);
      expect(state['history'], hasLength(3));
      expect(state['history'].first['action'], 'rollback');
      expect(state['history'].first['batch'], state['history'][1]['batch']);
      expect(await node.site.page(), contains('<h1>v1</h1>'));
    }
    stdout.writeln(jsonEncode({
      'allowedFromLoopback': true,
      'blockedAt': web.label,
      'blockedStates': blocked.steps.map((s) => s.state.name).toList(),
      'deployed': run.steps.map((s) => s.current).toList(),
      'reopened': duplicate.steps.map((s) => s.state.name).toList(),
      'recovered': other.steps.map((s) => s.current).toList(),
    }));
  },
      skip: python == null ? '需要 RELEASEDECK_SSH_TEST_PYTHON' : false,
      timeout: const Timeout(Duration(minutes: 5)));
}
