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
  test('同环境新现场自动绑定新实例，首次 SSH 发布后重启复核，升级和回退仍指向原目录', () async {
    const original = Stage('测试', site: '甲现场');
    final scopes = Project('现场绑定验收', id: requestId(), stages: [original])
        .withAdditionalSite(original, '乙现场');
    final added = scopes.stages.last;
    expect(added.environmentId, original.environmentId);
    expect(added.id, isNot(original.id));
    expect(added.services, isEmpty);
    final site = await LoopbackSite.start(await newHome(), 'fresh');
    site.emitVersion = true;
    final ssh = await startNewSiteSsh(python!, site, added);
    final service = Service(
        name: 'website',
        instanceName: '一号',
        host: '127.0.0.1',
        user: 'release',
        port: ssh['port'],
        root: '~/releasedeck-trial/fresh',
        healthUrl: 'http://127.0.0.1:${site.port}/health',
        verifyVersion: true);
    expect(service.targetIdentity, isEmpty);
    final stage = added.withServices([service]);
    final project = scopes.withStages([original, stage]);
    final target = Target(project, stage, service);
    final wrong = Target(project, original, service);
    expect(target.identity, isNot(wrong.identity));

    ProjectLink connect(DeckStore store, {bool useKey = false}) {
      final link = ProjectLink(
          store: store,
          transport: const SshTransport(),
          auth: (s) async {
            if (s.endpoint != service.endpoint) fail('不是本次回环目标');
            return useKey
                ? Auth('', privateKey: ssh['privateKey'])
                : Auth(ssh['password']);
          },
          confirm: (s, fp) async => !useKey && fp == ssh['fingerprint']);
      addTearDown(link.dispose);
      return link;
    }

    Future<ProjectRun> deploy(
        ProjectLink link, Project p, String version) async {
      final file = File('test/fixtures/site-$version.zip');
      final item = await ReleaseItem.fromFile('website', version, file);
      final run = ProjectRun(
          project: p,
          stage: p.stages.last,
          manifest: ReleaseManifest(
              project: p.name,
              projectId: p.id,
              version: version,
              items: [item]),
          files: {'website': file},
          link: link);
      await run.preflight();
      expect(run.ready, isTrue, reason: run.steps.single.detail);
      await run.deploy();
      expect(run.steps.single.state, StepState.changed);
      expect(run.steps.single.runtime, 'version_ok');
      expect(await site.page(), contains('<h1>$version</h1>'));
      return run;
    }

    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final source = DeckStore(prefs);
    await source.save(Deck(projects: [project]));
    final first = connect(source);
    // 首次预检与提交都使用刚创建的实例，绑定由生产代码自行计算。
    final base = await deploy(first, project, 'v1');
    expect(base.steps.single.target.service.targetIdentity, isEmpty);
    first.dispose();

    SharedPreferences.setMockInitialValues(
        {for (final key in prefs.getKeys()) key: prefs.get(key)!});
    final reboot = DeckStore(await SharedPreferences.getInstance());
    final saved = reboot.load().projects.single;
    final scope = saved.stages.last;
    expect(scope.id, stage.id);
    expect(scope.services.single.instanceId, service.instanceId);
    expect(scope.services.single.targetIdentity, target.identity);
    expect(ProjectRecord.read(reboot, saved, saved.stages.first), isEmpty);
    final record = ProjectRecord.read(reboot, saved, scope).single;
    final next = connect(reboot, useKey: true);
    // 原范围使用同一地址和目录也不能通过新现场专用的身份白名单。
    await expectLater(next.send(wrong, wrong.command('status')),
        throwsA(isA<TransportFailure>()));
    final recovered = ProjectRun(
        project: saved,
        stage: scope,
        manifest: record.manifest,
        files: const {},
        link: next,
        id: record.id,
        expectedPlan: record.plan);
    await recovered.reconcile();
    expect(recovered.steps.single.state, StepState.changed);
    expect(recovered.steps.single.revision, base.steps.single.revision);
    final upgrade = await deploy(next, saved, 'v2');
    await upgrade.rollback();
    expect(upgrade.steps.single.state, StepState.rolledBack);
    final restored = upgrade.steps.single.target;
    final state = await next.send(restored, restored.command('status'));
    expect(state['current'], 'v1');
    expect(state['runtime'], 'version_ok');
    expect(state['sha256'], base.manifest.items.single.sha256);
    expect((state['history'] as List).map((row) => row['action']),
        ['rollback', 'deploy', 'deploy']);
    expect(await site.page(), contains('<h1>v1</h1>'));
    expect(reboot.load().receipts, isEmpty);
  },
      skip: python == null ? '需要 RELEASEDECK_SSH_TEST_PYTHON' : false,
      timeout: const Timeout(Duration(minutes: 2)));
}
