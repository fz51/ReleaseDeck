import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'loopback.dart';

// 保留完整 SSH、SFTP、主机指纹校验和回执写入。只观察在途请求与提交顺序。
class _Trace extends SshTransport {
  final checks = <int>[];
  final handshakes = <int>[];
  final writes = <(String, int, String)>[];
  final arrived = <int>{};
  Completer<void>? barrier;
  int checking = 0, peak = 0;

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
    if (host != '127.0.0.1') fail('只允许回环连接');
    final action = request['action'] as String;
    final checkingNow = action == 'status' && request['preflight'] == true;
    final writing = action == 'deploy' || action == 'rollback';
    if (checkingNow) {
      checks.add(port);
      checking++;
      if (checking > peak) peak = checking;
    }
    if (writing) writes.add((action, port, 'start'));
    try {
      return await super.run(
        host: host,
        port: port,
        user: user,
        password: password,
        privateKey: privateKey,
        request: request,
        localPath: localPath,
        expectedSha256: expectedSha256,
        progress: progress,
        verify: (fingerprint) async {
          final accepted = await verify(fingerprint);
          if (checkingNow && accepted) handshakes.add(port);
          return accepted;
        },
        onDispatch: () async {
          await onDispatch?.call();
          if (writing) writes.add((action, port, 'dispatch'));
          final gate = barrier;
          if (checkingNow && gate != null) {
            // SSH 已认证、通道已建立。须两个不同端口都到达才允许送出预检参数。
            arrived.add(port);
            if (arrived.length == 2 && !gate.isCompleted) gate.complete();
            await gate.future.timeout(const Duration(seconds: 15));
          }
        },
      );
    } finally {
      if (checkingNow) checking--;
      if (writing) writes.add((action, port, 'end'));
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('双目标冷授权顺序预检，热授权并发预检，SSH 发布与逆序回退仍严格串行', () async {
    final api = await startProjectNode(python!, 'api', true);
    final web = await startProjectNode(python, 'web', true);
    final nodes = [api, web];
    final ports = nodes.map((node) => node.service.port).toList();
    expect(api.service.host, web.service.host);
    expect(api.service.pinKey, isNot(web.service.pinKey));
    expect(api.ssh['fingerprint'], isNot(web.ssh['fingerprint']));
    expect(api.site.home.path, isNot(web.site.home.path));
    final stage = Stage('测试', services: [api.service, web.service]);
    final project = Project('批次验收', stages: [stage]);
    final v1 = File('test/fixtures/site-v1.zip');
    final v2 = File('test/fixtures/site-v2.zip');
    final oldHash = (await sha256.bind(v1.openRead()).single).toString();
    final newHash = (await sha256.bind(v2.openRead()).single).toString();
    expect(oldHash, isNot(newHash));

    // 单独连接初始化、查验历史，不给被测客户端预热信任或授权。
    Future<Json> inspect(ProjectNode node, {bool seed = false}) {
      final s = node.service;
      final target = Target(project, stage, s);
      return const SshTransport().run(
          host: s.host,
          port: s.port,
          user: s.user,
          password: node.ssh['password'],
          verify: (key) async => key == node.ssh['fingerprint'],
          request: seed
              ? target.command('deploy',
                  version: 'v1', file: 'site-v1.zip', expectedRevision: '')
              : target.command('status'),
          localPath: seed ? v1.path : null);
    }

    final initial = <Json>[];
    for (final node in nodes) {
      final status = await inspect(node, seed: true);
      expect(status['ok'], isTrue, reason: status['error']);
      expect(status['current'], 'v1');
      expect(status['sha256'], oldHash);
      initial.add(status);
    }

    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await store.save(Deck(projects: [project]));
    await store.savePreferences(
        const Preferences(sessionMinutes: 10, preflightParallelism: 2));
    expect(store.preferences().preflightParallelism, 2);
    final trace = _Trace();
    final prompts = <int>[], trust = <int>[];
    ProjectNode nodeFor(Service service) =>
        nodes.singleWhere((n) => n.service.endpoint == service.endpoint);
    final link = ProjectLink(
        store: store,
        transport: trace,
        auth: (s) async {
          prompts.add(s.port);
          return Auth(nodeFor(s).ssh['password']);
        },
        confirm: (s, key) async {
          trust.add(s.port);
          return nodeFor(s).ssh['fingerprint'] == key;
        });
    addTearDown(link.dispose);
    final manifest = ReleaseManifest(
        project: project.name,
        projectId: project.id,
        version: 'v2',
        items: [
          await ReleaseItem.fromFile('api', 'v2', v2),
          await ReleaseItem.fromFile('web', 'v2', v2, dependsOn: const ['api']),
        ]);
    final task = ProjectRun(
        project: project,
        stage: stage,
        manifest: manifest,
        files: {'api': v2, 'web': v2},
        link: link);
    void checkReadOnly(int peak) {
      expect(task.ready, isTrue,
          reason: task.steps.map((s) => s.detail).join(' / '));
      expect(trace.checking, 0);
      expect(trace.peak, peak);
      expect(task.filesVerified, isTrue);
      expect(task.preflightPeak, trace.peak);
      expect(task.preflightElapsed, isNotNull);
      expect(trace.checks, unorderedEquals(ports));
      expect(trace.handshakes, unorderedEquals(ports));
      expect(prompts, ports);
      expect(trust, ports);
      expect(trace.writes, isEmpty);
      expect(store.load().receipts, isEmpty);
      expect(store.projectRecords, isEmpty);
      for (final (i, step) in task.steps.indexed) {
        expect(step.state, StepState.ready);
        expect(step.before, 'v1');
        expect(step.beforeSha, oldHash);
        expect(step.runtime, 'version_ok');
        expect(step.revision, initial[i]['revision']);
        expect(step.pinned, nodes[i].ssh['fingerprint']);
      }
    }

    await task.preflight();
    checkReadOnly(1);
    expect(trace.checks, ports);
    trace.checks.clear();
    trace.handshakes.clear();
    trace.peak = 0;
    trace.barrier = Completer<void>();
    await task.preflight();
    checkReadOnly(2);
    expect(trace.arrived, unorderedEquals(ports));
    trace.barrier = null;
    for (final (i, node) in nodes.indexed) {
      expect((await inspect(node))['history'], initial[i]['history']);
    }

    List<(String, int, String)> order(String action, Iterable<int> sequence) =>
        [
          for (final port in sequence)
            for (final phase in ['start', 'dispatch', 'end'])
              (action, port, phase),
        ];
    await task.deploy();
    expect(trace.writes, order('deploy', ports));
    expect(task.canRollback, isTrue);
    for (final (i, node) in nodes.indexed) {
      final status = await inspect(node);
      expect(status['current'], 'v2');
      expect(status['sha256'], newHash);
      expect(status['runtime'], 'version_ok');
      expect(status['revision'], task.requestFor(task.steps[i], 'deploy'));
      expect(status['history'], hasLength(2));
      expect(await node.site.page(), contains('<h1>v2</h1>'));
    }
    await task.rollback();
    expect(trace.writes, [
      ...order('deploy', ports),
      ...order('rollback', ports.reversed),
    ]);
    expect(task.steps.map((s) => s.state), everyElement(StepState.rolledBack));
    expect(task.canRollback, isFalse);
    expect(prompts, ports);
    expect(trust, ports);
    expect(store.load().receipts, isEmpty);
    for (final (i, node) in nodes.indexed) {
      final status = await inspect(node);
      expect(status['current'], 'v1');
      expect(status['sha256'], oldHash);
      expect(status['runtime'], 'version_ok');
      expect(status['revision'], task.requestFor(task.steps[i], 'rollback'));
      final history = (status['history'] as List).cast<Json>();
      expect(history, hasLength(3));
      expect(history.last, initial[i]['history'].single);
      expect(history.first['action'], 'rollback');
      expect(history[1]['action'], 'deploy');
      expect(history.first['batch'], history[1]['batch']);
      expect(history.first['batch'],
          {'id': task.id, 'manifest': manifest.digest, 'index': i});
      expect(await node.site.page(), contains('<h1>v1</h1>'));
    }
  },
      skip: python == null ? '需要 RELEASEDECK_SSH_TEST_PYTHON' : false,
      timeout: const Timeout(Duration(minutes: 3)));
}
