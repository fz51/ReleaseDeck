import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'loopback.dart';

/// SSH、SFTP、执行器和 HTTP 均使用真实回环。夹具只对固定编号或 Web 自动恢复
/// 断线。为保留本批原请求号，在 SSH 成功返回与 ProjectLink 收到结果之间丢弃应答。
class _Trace extends SshTransport {
  final List<Json> calls = [];
  final Set<String> authorized = {};
  Future<void> Function()? loseReply;

  Iterable<String> get writes => calls
      .where((r) => r['action'] != 'status')
      .map((r) => r['requestId'] as String);
  Iterable<String> get preflights => calls
      .where((r) => r['action'] == 'status' && r['preflight'] == true)
      .map((r) => r['lookupRequestId'] as String);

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
    if (host != '127.0.0.1') fail('仅允许回环连接');
    calls.add(request);
    final result = await super.run(
      host: host,
      port: port,
      user: user,
      password: password,
      verify: verify,
      request: request,
      privateKey: privateKey,
      localPath: localPath,
      expectedSha256: expectedSha256,
      progress: progress,
      onDispatch: onDispatch,
    );
    final lose = loseReply;
    if (lose != null &&
        request['action'] == 'deploy' &&
        result['ok'] == true &&
        result['current'] == 'v2' &&
        result['revision'] == request['requestId'] &&
        result['replayed'] != true) {
      loseReply = null;
      await lose();
      throw const TransportFailure('模拟首台已提交但客户端未接收应答');
    }
    return result;
  }
}

Future<DeckStore> _device([Map<String, Object> persisted = const {}]) async {
  SharedPreferences.setMockInitialValues(persisted);
  return DeckStore(await SharedPreferences.getInstance());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('首台已提交但应答丢失，本机重启核对后仅补发第二台，逆序精确回退', () async {
    final api = await startProjectNode(python!, 'api', true);
    final web = await startProjectNode(python, 'web', true);
    expect(api.site.home.path, isNot(web.site.home.path));
    expect(api.service.port, isNot(web.service.port));
    expect(api.ssh['fingerprint'], isNot(web.ssh['fingerprint']));
    final nodes = {'api': api, 'web': web};
    final stage = Stage('测试', services: [api.service, web.service]);
    final project = Project('批次验收', stages: [stage]);

    // 使用独立连接种入 v1 并查验实际远端状态，不使用待恢复任务的凭据缓存。
    Future<Json> inspect(ProjectNode node,
        {bool seed = false, String? lookup}) {
      final s = node.service;
      final t = Target(project, stage, s);
      return const SshTransport().run(
        host: s.host,
        port: s.port,
        user: s.user,
        password: node.ssh['password'],
        verify: (fp) async => fp == node.ssh['fingerprint'],
        request: seed
            ? t.command('deploy',
                version: 'v1', file: 'site-v1.zip', expectedRevision: '')
            : t.command('status', lookupRequestId: lookup),
        localPath: seed ? 'test/fixtures/site-v1.zip' : null,
      );
    }

    final initial = <Json>[];
    for (final node in nodes.values) {
      final status = await inspect(node, seed: true);
      expect(status['ok'], isTrue, reason: status['error']);
      expect(status['history'].single['verified'], 'http_version');
      initial.add(status);
    }

    final zip = File('test/fixtures/site-v2.zip');
    final package = File('${(await newHome()).path}/project.rdbundle');
    await ReleaseBundle.write(
        package,
        ReleaseManifest(
            project: project.name,
            projectId: project.id,
            version: 'v2',
            items: [
              await ReleaseItem.fromFile('api', 'v2', zip),
              await ReleaseItem.fromFile('web', 'v2', zip,
                  dependsOn: const ['api']),
            ]),
        {'api': zip, 'web': zip});
    final bundle = await ReleaseBundle.open(package);
    addTearDown(bundle.close);

    ProjectLink connect(DeckStore store, _Trace trace,
        {bool password = false}) {
      final link = ProjectLink(
        store: store,
        transport: trace,
        auth: (s) async {
          final node = nodes[s.name];
          if (node == null || s.endpoint != node.service.endpoint) {
            fail('非本次回环目标');
          }
          trace.authorized.add(s.name);
          return password
              ? Auth(node.ssh['password'])
              : Auth('', privateKey: node.ssh['privateKey']);
        },
        confirm: (s, fp) async => nodes[s.name]!.ssh['fingerprint'] == fp,
      );
      addTearDown(link.dispose);
      return link;
    }

    final original = await _device();
    await original.save(Deck(projects: [project]));
    final first = _Trace();
    final run = ProjectRun(
        project: project,
        stage: stage,
        manifest: bundle.manifest,
        files: bundle.files,
        link: connect(original, first, password: true));
    await run.preflight();
    expect(run.ready, isTrue);
    final deploy = run.steps.map((s) => run.requestFor(s, 'deploy')).toList();
    final undo = run.steps.map((s) => run.requestFor(s, 'rollback')).toList();

    // 在应用处理错误之前冻结重启数据。不得依赖随后的异常清理写入本地的状态。
    late Map<String, Object> persisted;
    first.loseReply = () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      persisted = {for (final k in prefs.getKeys()) k: prefs.get(k)!};
    };
    await run.deploy();
    expect(first.loseReply, isNull);
    expect(first.writes, [deploy.first]);
    expect(
        run.steps.map((s) => s.state), [StepState.unknown, StepState.waiting]);
    expect(run.resumeCode, isNull);
    expect(run.canRollback, isFalse);
    expect(original.load().receipts.values, [deploy.first]);
    run.link.dispose();
    await bundle.close();
    final prefix = await inspect(api, lookup: deploy.first);
    expect(prefix['queriedChange']['ok'], isTrue);
    expect(prefix['revision'], deploy.first);
    expect(prefix['history'], hasLength(2));
    expect((await inspect(web, lookup: deploy.last))['queriedChange'], isNull);
    expect(await api.site.page(), contains('<h1>v2</h1>'));
    expect(await web.site.page(), contains('<h1>v1</h1>'));

    final reopened = await ReleaseBundle.open(package);
    addTearDown(reopened.close);
    ProjectRun load(DeckStore store, _Trace trace, String id, String plan) {
      final p = store.load().projects.single;
      return ProjectRun(
          project: p,
          stage: p.stages.single,
          manifest: reopened.manifest,
          files: reopened.files,
          link: connect(store, trace),
          id: id,
          expectedPlan: plan);
    }

    // 即使另一台设备拥有完整项目包、编号、计划和独立 SSH 授权，
    // 通过核对刚生成的近期任务索引也不构成原机恢复依据。
    final foreign = await _device();
    await foreign.save(Deck(projects: [project]));
    final otherTrace = _Trace();
    final other = load(foreign, otherTrace, run.id, run.plan);
    await other.reconcile();
    expect(
        other.steps.map((s) => s.state), [StepState.changed, StepState.absent]);
    expect(otherTrace.authorized, {'api', 'web'});
    expect(other.mayRecover, isFalse);
    expect(other.canRecover, isFalse);
    final denied = throwsA(isA<TransportFailure>());
    await expectLater(Future.sync(other.preflightRecovery), denied);
    await expectLater(Future.sync(other.recoverRemaining), denied);
    expect(otherTrace.writes, isEmpty);
    other.link.dispose();

    final reboot = await _device(persisted);
    final saved = reboot.load().projects.single;
    final record =
        ProjectRecord.read(reboot, saved, saved.stages.single).single;
    expect(record.id, run.id);
    expect(record.plan, run.plan);
    expect(record.manifest.digest, reopened.manifest.digest);
    expect(record.recoveryProof, isNotNull);
    final trace = _Trace();
    final local = load(reboot, trace, record.id, record.plan);
    expect(trace.calls, isEmpty);
    expect(local.link.pending(local.steps.first.target), deploy.first);
    expect(local.link.pending(local.steps.last.target), isNull);
    await local.reconcile();
    expect(trace.authorized, {'api', 'web'});
    expect(
        local.steps.map((s) => s.state), [StepState.changed, StepState.absent]);
    expect(reboot.load().receipts, isEmpty);
    expect(local.mayRecover, isTrue);
    expect(local.canRecover, isFalse);
    expect(local.resumeCode, isNull);
    await expectLater(Future.sync(local.recoverRemaining), denied);
    await local.preflightRecovery();
    expect(local.canRecover, isTrue);
    expect(local.canResume, isFalse);
    expect(trace.preflights, deploy);
    expect(trace.writes, isEmpty);
    expect((await inspect(api))['history'], prefix['history']);
    expect((await inspect(web))['history'], initial.last['history']);

    // 确认后依赖返回 HTTP 200 但版本不对，执行前必须重新查验并停止。
    api.site.reportedVersion = 'v1';
    await expectLater(Future.sync(local.recoverRemaining), denied);
    expect(local.canRecover, isFalse);
    expect(trace.writes, isEmpty);
    expect((await inspect(web))['history'], initial.last['history']);
    api.site.reportedVersion = null;
    await local.reconcile();
    await local.preflightRecovery();
    expect(local.canRecover, isTrue);
    final checked = trace.preflights.length;
    await local.recoverRemaining();
    expect(trace.preflights.skip(checked), deploy);
    expect(trace.writes, [deploy.last]);
    expect(local.canRecover, isFalse);
    expect(local.canRollback, isTrue);
    expect(local.steps.every((s) => s.state == StepState.changed && s.healthy),
        isTrue);
    expect(reboot.load().receipts, isEmpty);
    final after = [await inspect(api), await inspect(web)];
    expect(after.first['history'], prefix['history']);
    for (final (i, state) in after.indexed) {
      expect(state['current'], 'v2');
      expect(state['revision'], deploy[i]);
      expect(state['runtime'], 'version_ok');
      expect(state['sha256'], record.manifest.ordered[i].sha256);
      expect(state['history'], hasLength(2));
      expect(state['history'].first['batch'],
          {'id': record.id, 'manifest': record.manifest.digest, 'index': i});
      expect(state['history'].first['verified'], 'http_version');
      expect(state['history'].last, initial[i]['history'].single);
    }

    await local.rollback();
    expect(trace.writes, [deploy.last, undo.last, undo.first]);
    await local.reconcile();
    expect(local.steps.map((s) => s.state), everyElement(StepState.rolledBack));
    expect(local.canRecover, isFalse);
    expect(local.canRollback, isFalse);
    expect(reboot.load().receipts, isEmpty);
    for (final (i, node) in nodes.values.indexed) {
      final status = await inspect(node, lookup: undo[i]);
      expect(status['current'], 'v1');
      expect(status['revision'], undo[i]);
      expect(status['runtime'], 'version_ok');
      expect(status['sha256'], initial[i]['sha256']);
      expect(status['queriedChange']['action'], 'rollback');
      expect(
          status['queriedChange']['batch'], after[i]['history'].first['batch']);
      expect(status['history'], hasLength(3));
      expect(status['history'].skip(1), after[i]['history']);
      expect(await node.site.page(), contains('<h1>v1</h1>'));
      expect(
          await Directory('${node.site.home.path}/.releasedeck-inbox')
              .list()
              .toList(),
          isEmpty);
    }
  },
      skip: python == null ? '需要 RELEASEDECK_SSH_TEST_PYTHON' : false,
      timeout: const Timeout(Duration(minutes: 3)));
}
