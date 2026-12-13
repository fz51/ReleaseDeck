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

Future<DeckStore> _device([Map<String, Object> saved = const {}]) async {
  SharedPreferences.setMockInitialValues(saved);
  return DeckStore(await SharedPreferences.getInstance());
}

Future<File> _package(Project project, String version) async {
  final zip = File('test/fixtures/site-$version.zip');
  final package = File('${(await newHome()).path}/$version.rdbundle');
  final manifest = ReleaseManifest(
      project: project.name,
      projectId: project.id,
      version: version,
      items: [await ReleaseItem.fromFile('website', version, zip)]);
  await ReleaseBundle.write(package, manifest, {'website': zip});
  return package;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('同名环境两现场独立预检和发布，重启后拒绝跨现场接力，仅逆序回退原现场', () async {
    final a = await startTrial(python!);
    final b = await startProjectNode(python, 'api', true);
    expect(a.home.path, isNot(b.site.home.path));
    expect(a.config['fingerprint'], isNot(b.ssh['fingerprint']));
    final servers = <int, Json>{
      a.config['port']: a.config,
      b.service.port: b.ssh
    };
    expect(servers, hasLength(2));

    // 旧目录迁到同一个逻辑服务下。保留三个原始绑定，SSH 夹具只接受原有目录、
    // 身份和 HTTP 端口。甲的两实例用于中途停止和接力，乙独立启用版本响应头。
    final oldB = Target(const Project('批次验收'), const Stage('测试'), b.service);
    Service instance(Target old, String alias) => Service.fromJson({
          ...old.service.toJson(),
          'id': a.development.service.id,
          'name': 'website',
          'instanceName': alias,
          'targetIdentity': old.identity,
        });
    final first = Stage('测试', site: '甲现场', services: [
      instance(a.development, '一号'),
      instance(a.testing, '二号'),
    ]);
    final scopes = Project('发布验收', id: requestId(), stages: [first])
        .withAdditionalSite(first, '乙现场');
    final added = scopes.stages.last;
    expect(added.services, isEmpty);
    // 新建实例默认按现场独立绑定；实际发布沿用上面的旧目录身份。
    final template = a.development.service;
    expect(Target(scopes, first, template).identity,
        isNot(Target(scopes, added, template).identity));
    final second = added.withServices([instance(oldB, '一号')]);
    final source = await _device();
    await source.save(Deck(projects: [
      scopes.withStages([first, second])
    ]));
    final project = source.load().projects.single;
    final alpha = project.stages.first, beta = project.stages.last;
    expect(alpha.environmentId, beta.environmentId);
    expect(alpha.name, beta.name);
    expect(alpha.id, isNot(beta.id));
    expect(alpha.siteId, isNot(beta.siteId));
    expect(source.load().targets.map((t) => t.identity).toSet(), hasLength(3));

    ProjectLink connect(DeckStore store, {bool useKey = false}) {
      final link = ProjectLink(
          store: store,
          transport: const SshTransport(),
          auth: (s) async {
            final server = servers[s.port];
            if (s.host != '127.0.0.1' || server == null) fail('不是本次回环目标');
            return useKey
                ? Auth('', privateKey: server['privateKey'])
                : Auth(server['password']);
          },
          confirm: (s, fp) async => servers[s.port]!['fingerprint'] == fp);
      addTearDown(link.dispose);
      return link;
    }

    final original = connect(source);
    final v1 = await ReleaseBundle.open(await _package(project, 'v1'));
    addTearDown(v1.close);
    final package = await _package(project, 'v2');
    final v2 = await ReleaseBundle.open(package);
    addTearDown(v2.close);
    ProjectRun plan(Stage stage, ReleaseBundle bundle, {bool pause = false}) {
      late ProjectRun run;
      run = ProjectRun(
          project: project,
          stage: stage,
          manifest: bundle.manifest,
          files: bundle.files,
          link: original,
          changed: () {
            if (pause && run.steps.first.state == StepState.changed) {
              pause = false;
              run.stopAfterCurrent();
            }
          });
      return run;
    }

    for (final stage in [alpha, beta]) {
      final base = plan(stage, v1);
      await base.preflight();
      expect(base.ready, isTrue);
      await base.deploy();
      expect(base.steps.every((s) => s.state == StepState.changed && s.healthy),
          isTrue);
      if (stage == alpha) {
        expect(source.load().pins.keys, [a.development.service.pinKey]);
        expect(await b.site.log.exists(), isFalse);
      }
    }
    final left = plan(alpha, v2, pause: true), right = plan(beta, v2);
    expect(left.plan, isNot(right.plan));
    // 乙的错误运行版本只阻断乙。修复并先发布乙，甲两实例都应仍在 v1。
    b.site.reportedVersion = 'old';
    await right.preflight();
    expect(right.ready, isFalse);
    expect(right.steps.single.runtime, 'version_mismatch');
    await left.preflight();
    expect(left.ready, isTrue);
    b.site.reportedVersion = null;
    await right.preflight();
    expect(right.ready, isTrue);
    await right.deploy();
    expect(right.steps.single.state, StepState.changed);
    expect(right.steps.single.runtime, 'version_ok');
    expect(await b.site.page(), contains('<h1>v2</h1>'));
    for (final site in [a.dev, a.stage]) {
      expect(await site.page(), contains('<h1>v1</h1>'));
    }
    final bTarget = right.steps.single.target;
    final before = await original.send(bTarget, bTarget.command('status'));
    expect(before['sha256'], v2.manifest.items.single.sha256);
    expect(before['history'], hasLength(2));
    expect(before['history'].first['batch']['id'], right.id);
    await left.deploy();
    expect(
        left.steps.map((s) => s.state), [StepState.changed, StepState.waiting]);
    final code = left.resumeCode!;
    await v2.close();
    original.dispose();

    // 从本机持久化数据重启，近期任务只能按现场范围读取。再换到无会话、
    // 无信任的客户端，独立验证主机并重开同一份离线包。
    final prefs = await SharedPreferences.getInstance();
    final reboot =
        await _device({for (final k in prefs.getKeys()) k: prefs.get(k)!});
    final saved = reboot.load().projects.single;
    final firstRecord =
        ProjectRecord.read(reboot, saved, saved.stages.first).first;
    final secondRecord =
        ProjectRecord.read(reboot, saved, saved.stages.last).first;
    expect(firstRecord.id, left.id);
    expect(secondRecord.id, right.id);
    expect(firstRecord.manifest.digest, secondRecord.manifest.digest);
    final device = await _device();
    await device.save(Deck(projects: [saved]));
    final local = device.load().projects.single;
    final link = connect(device, useKey: true);
    final unpacked = await ReleaseBundle.open(package);
    addTearDown(unpacked.close);
    expect(unpacked.manifest.digest, firstRecord.manifest.digest);
    ProjectRun lookup(Stage stage, String id, [String? plan]) => ProjectRun(
        project: local,
        stage: stage,
        manifest: unpacked.manifest,
        files: unpacked.files,
        link: link,
        id: id,
        expectedPlan: plan);
    final denied = throwsA(isA<TransportFailure>());
    expect(() => lookup(local.stages.last, firstRecord.id, firstRecord.plan),
        denied);
    final wrong = lookup(local.stages.last, firstRecord.id);
    await expectLater(wrong.preflightResume(code), denied);
    expect(device.load().pins, isEmpty);
    await wrong.reconcile();
    expect(wrong.steps.single.state, StepState.absent);
    expect(wrong.canResume, isFalse);
    expect(() => wrong.rollback(), denied);
    expect(device.projectRecords, isEmpty);
    expect(device.load().pins.keys, [b.service.pinKey]);

    final resume = lookup(local.stages.first, firstRecord.id, firstRecord.plan);
    await resume.reconcile();
    expect(resume.steps.map((s) => s.state),
        [StepState.changed, StepState.absent]);
    await resume.preflightResume(code);
    expect(resume.canResume, isTrue);
    await resume.resume();
    expect(resume.steps.every((s) => s.state == StepState.changed && s.healthy),
        isTrue);
    for (final site in [a.dev, a.stage]) {
      expect(await site.page(), contains('<h1>v2</h1>'));
    }
    await resume.rollback();
    await resume.reconcile();
    expect(
        resume.steps.map((s) => s.state), everyElement(StepState.rolledBack));
    final replay = <String, Json>{};
    void record(String role, Json state, String version, String runtime) {
      expect(state['current'], version);
      expect(state['runtime'], runtime);
      expect(state['sha256'], matches(RegExp(r'^[a-f0-9]{64}$')));
      replay[role] = {
        for (final key in ['current', 'runtime', 'sha256']) key: state[key],
      };
    }

    for (final step in resume.steps) {
      final state = await link.send(step.target, step.target.command('status'));
      expect(state['history'], hasLength(3));
      expect(state['history'][0]['batch']['id'], left.id);
      expect(
          state['history'][0]['requestId'], left.requestFor(step, 'rollback'));
      expect(state['history'][1]['requestId'], left.requestFor(step, 'deploy'));
      expect(state['sha256'], v1.manifest.items.single.sha256);
      // 实例执行顺序取决于随机回环端口生成的标识，回放角色按固定别名映射。
      final role =
          const {'一号': 'a1', '二号': 'a2'}[step.target.service.instanceName]!;
      record(role, state, 'v1', 'http_ok');
    }
    for (final site in [a.dev, a.stage]) {
      expect(await site.page(), contains('<h1>v1</h1>'));
    }
    final current =
        lookup(local.stages.last, secondRecord.id, secondRecord.plan);
    await current.reconcile();
    expect(current.steps.single.state, StepState.changed);
    final target = current.steps.single.target;
    final finalB = await link.send(target, target.command('status'));
    expect(finalB, before);
    record('b1', finalB, 'v2', 'version_ok');
    expect(await b.site.page(), contains('<h1>v2</h1>'));
    expect(device.load().receipts, isEmpty);
    if (Platform.environment['RELEASEDECK_PROJECT_CAPTURE'] == '1') {
      final out = File('build/review-next/sites.json');
      await out.parent.create(recursive: true);
      await out.writeAsString(jsonEncode({
        for (final role in ['a1', 'a2', 'b1']) role: replay[role]!,
      }));
    }
  },
      skip: python == null ? '需要 RELEASEDECK_SSH_TEST_PYTHON' : false,
      timeout: const Timeout(Duration(minutes: 2)));
}
