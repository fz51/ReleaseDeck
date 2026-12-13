import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'loopback.dart';

// 仅统计传输层调用。连接、主机验证、上传和执行器响应均经过真实回环。
class _ArchiveTrace extends SshTransport {
  _ArchiveTrace(this.ports);
  final Set<int> ports;
  final calls = <(int, String)>[];
  final preflights = <(int, Json)>[];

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
    if (host != '127.0.0.1' || !ports.contains(port)) fail('仅限本次回环目标');
    calls.add((port, request['action'] as String));
    if (request['preflight'] == true) preflights.add((port, request));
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
        onDispatch: onDispatch);
    if (request['preflight'] == true &&
        result['current'] != request['version']) {
      final Json volumes = result['preflight']['storage'];
      expect(volumes.keys,
          unorderedEquals(['target', 'inbox', 'targetFree', 'inboxFree']));
      expect(volumes['target'], isA<int>());
      expect(volumes['target'], volumes['inbox']);
      expect(volumes['targetFree'], greaterThanOrEqualTo(1320));
      expect(volumes['targetFree'], volumes['inboxFree']);
    }
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('双目标 ZIP 预检计入解压量，坏包或预检后同长替换在 SSH 前整批阻断，原任务仍可核对', () async {
    final api = await startProjectNode(python!, 'api', true);
    final web = await startProjectNode(python, 'web', true);
    final nodes = [api, web];
    final ports = [for (final node in nodes) node.service.port];
    expect(ports.toSet(), hasLength(2));
    expect(api.site.home.path, isNot(web.site.home.path));
    expect(api.ssh['fingerprint'], isNot(web.ssh['fingerprint']));
    final stage = Stage('测试', services: [api.service, web.service]);
    final project = Project('批次验收', stages: [stage]);
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await store.save(Deck(projects: [project]));
    final trace = _ArchiveTrace(ports.toSet());
    final prompts = <int>[];
    ProjectNode nodeFor(Service s) =>
        nodes.singleWhere((n) => n.service.endpoint == s.endpoint);
    final link = ProjectLink(
        store: store,
        transport: trace,
        auth: (s) async {
          prompts.add(s.port);
          return Auth(nodeFor(s).ssh['password']);
        },
        confirm: (s, key) async => key == nodeFor(s).ssh['fingerprint']);
    addTearDown(link.dispose);

    final home = await newHome();
    final v1 = File('test/fixtures/site-v1.zip');
    final v2 = File('test/fixtures/site-v2.zip');
    expect(await v2.length(), await v1.length());
    Future<ProjectRun> imported(
        String name, String version, File first, File second) async {
      final manifest = ReleaseManifest(
          project: project.name,
          projectId: project.id,
          version: version,
          items: [
            await ReleaseItem.fromFile('api', version, first),
            await ReleaseItem.fromFile('web', version, second,
                dependsOn: const ['api']),
          ]);
      final package = File('${home.path}/$name.rdbundle');
      await ReleaseBundle.write(
          package, manifest, {'api': first, 'web': second});
      final bundle = await ReleaseBundle.open(package);
      addTearDown(bundle.close);
      return ProjectRun(
          project: project,
          stage: stage,
          manifest: bundle.manifest,
          files: bundle.files,
          link: link);
    }

    Future<void> validPreflight(ProjectRun run) async {
      trace.calls.clear();
      trace.preflights.clear();
      await run.preflight();
      expect(run.ready, isTrue,
          reason: run.steps.map((s) => s.detail).join(' / '));
      expect(run.filesVerified, isTrue);
      expect(trace.calls, [for (final port in ports) (port, 'status')]);
      expect(trace.preflights.map((entry) => entry.$1), ports);
      for (final (i, step) in run.steps.indexed) {
        // 两个站点夹具均为 index.html (616 B) 和 version.txt (3 B)。
        final request = trace.preflights[i].$2;
        expect(request['artifactBytes'], step.item.size);
        expect(request['artifactKind'], 'zip');
        expect(request['expandedBytes'], isA<int>());
        expect(request['expandedBytes'], 619);
        // 两台回环主机恰好使用同一底层文件系统，不能因设备号相同合并预算。
        expect(step.checks.any((c) => c['label'] == '批次空间'), isFalse);
        final disk = step.checks.singleWhere((c) => c['label'] == '可用空间');
        expect(disk['state'], 'ok');
        expect(disk['detail'], contains('峰值'));
        expect(disk['detail'], contains('已计入 ZIP 解压 619 字节'));
      }
    }

    // 先实际发布旧版，保留两台的版本、请求修订和本机原任务记录。
    final original = await imported('original', 'v1', v1, v1);
    await validPreflight(original);
    expect(prompts, ports);
    await original.deploy();
    expect(original.steps.map((s) => s.state), everyElement(StepState.changed));
    expect(original.steps.every((s) => s.healthy), isTrue);
    final saved = List<String>.of(store.projectRecords);
    final record = ProjectRecord.decode(saved.single);
    expect(record.id, original.id);
    expect(record.recoveryProof, isNotNull);
    final next = await imported('candidate', 'v2', v2, v2);
    await validPreflight(next);
    for (final (i, step) in next.steps.indexed) {
      expect(step.before, 'v1');
      expect(step.runtime, 'version_ok');
      expect(step.revision, original.requestFor(original.steps[i], 'deploy'));
    }

    // 不依赖客户端的密码缓存或请求计数单独判断。两台夹具也不能新增认证或 HTTP 访问。
    Future<List<String>> activity() async => [
          for (final node in nodes) ...[
            await File('${node.site.home.path}/auth').readAsString(),
            await node.site.log.readAsString(),
          ]
        ];

    Future<void> rejected(
        ProjectRun run, Future<void> Function() action, String reason) async {
      link.clear();
      prompts.clear();
      trace.calls.clear();
      final before = await activity();
      await expectLater(
          Future.sync(action),
          throwsA(isA<TransportFailure>()
              .having((e) => e.message, '拒绝原因', contains(reason))));
      expect(run.ready, isFalse);
      expect(run.started, isFalse);
      expect(run.filesVerified, isFalse);
      final failed = run.steps.where((s) => s.state == StepState.failed);
      expect(failed.map((s) => s.item.name), ['web']);
      expect(prompts, isEmpty);
      expect(trace.calls, isEmpty);
      expect(await activity(), before);
      expect(store.load().receipts, isEmpty);
      expect(store.projectRecords, saved);
    }

    // 先破坏 ZIP 目录结束标记，再按坏包当前字节制作合法的 RDB1 包。
    final bytes = await v2.readAsBytes();
    final end = bytes.length - 22;
    expect(bytes.sublist(end, end + 4), [0x50, 0x4b, 0x05, 0x06]);
    bytes[end] ^= 1;
    final damaged = await File('${home.path}/site-v2.zip').writeAsBytes(bytes);
    final bad = await imported('damaged', 'v2', v2, damaged);
    expect(bad.steps.last.item.sha256, sha256.convert(bytes).toString());
    expect(await bad.files['web']!.readAsBytes(), bytes);
    await rejected(bad, bad.preflight, 'ZIP');
    expect(bad.steps.first.state, StepState.waiting);
    expect(bad.steps.last.detail, contains('ZIP'));

    // 已通过预检的副本换成同长度、同时间戳、结构合法的另一个 ZIP。
    final changed = next.files['web']!;
    final stamp = await changed.lastModified();
    await changed.writeAsBytes(await v1.readAsBytes(), flush: true);
    await changed.setLastModified(stamp);
    expect(await changed.length(), next.steps.last.item.size);
    expect((await changed.lastModified()).millisecondsSinceEpoch,
        stamp.millisecondsSinceEpoch);
    expect(sha256.convert(await changed.readAsBytes()).toString(),
        isNot(next.steps.last.item.sha256));
    await rejected(next, next.deploy, '摘要');

    final restored = ProjectRun(
        project: project,
        stage: stage,
        manifest: record.manifest,
        files: const {},
        link: link,
        id: record.id,
        expectedPlan: record.plan);
    await restored.reconcile();
    for (final (i, step) in restored.steps.indexed) {
      expect(step.state, StepState.changed, reason: step.detail);
      expect(step.current, 'v1');
      expect(step.runtime, 'version_ok');
      expect(step.revision, original.requestFor(original.steps[i], 'deploy'));
      expect(await nodes[i].site.page(), contains('<h1>v1</h1>'));
    }
    expect(store.load().receipts, isEmpty);
    expect(ProjectRecord.decode(store.projectRecords.single).recoveryProof,
        record.recoveryProof);
  },
      skip: python == null ? '需要 RELEASEDECK_SSH_TEST_PYTHON' : false,
      timeout: const Timeout(Duration(minutes: 3)));
}
