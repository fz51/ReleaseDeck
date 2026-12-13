import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_library.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/release_revision.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'loopback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('双端严格验收 · 从本地库派生，跳过已验证的 API，另一客户端核实并仅回退 web', () async {
    final api = await startProjectNode(python!, 'api', true);
    final web = await startProjectNode(python, 'web', true);
    final nodes = {'api': api, 'web': web};
    final stage = Stage('测试', services: [web.service, api.service]);
    final project = Project('批次验收', stages: [stage]);
    final dir = Directory('${(await newHome()).path}/versions');
    final v1 = File('test/fixtures/site-v1.zip');
    final v2 = File('test/fixtures/site-v2.zip');
    const transport = SshTransport();
    Future<Json> read(ProjectNode node) => transport.run(
          host: node.service.host,
          port: node.service.port,
          user: node.service.user,
          password: node.ssh['password'],
          verify: (key) async => key == node.ssh['fingerprint'],
          request: Target(project, stage, node.service).command('status'),
        );

    Future<ProjectRun> client(ReleaseBundle bundle, {String? original}) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.save(Deck(projects: [project]));
      final saved = store.load().projects.single;
      final link = ProjectLink(
          store: store,
          transport: transport,
          auth: (s) async => original == null
              ? Auth(nodes[s.name]!.ssh['password'])
              : Auth('', privateKey: nodes[s.name]!.ssh['privateKey']),
          confirm: (s, key) async => key == nodes[s.name]!.ssh['fingerprint']);
      addTearDown(link.dispose);
      return ProjectRun(
          project: saved,
          stage: saved.stages.single,
          manifest: bundle.manifest,
          files: original == null ? bundle.files : const {},
          link: link,
          id: original);
    }

    final first = await ReleaseBundle.fromFiles(
        ReleaseManifest(
            project: project.name,
            projectId: project.id,
            version: 'v1',
            items: [
              await ReleaseItem.fromFile('api', 'v1', v1),
              await ReleaseItem.fromFile('web', 'v1', v1, dependsOn: ['api'])
            ]),
        {'api': v1, 'web': v1});
    addTearDown(first.close);
    final initial = await client(first);
    await initial.preflight();
    expect(initial.ready, isTrue);
    await initial.deploy();
    expect(
        initial.steps.every((s) => s.state == StepState.changed && s.healthy),
        isTrue);
    final before = await read(api);
    expect(before['history'], hasLength(1));
    await ReleaseLibrary(root: dir).save(first);
    await first.close();
    initial.link.clear();

    final library = ReleaseLibrary(root: dir);
    final source = await library.open((await library.entries(project)).single);
    addTearDown(source.close);
    final revision = ReleaseRevision(source, project, stage);
    final kept = await ReleaseItem.fromFile('api', 'v1', source.files['api']!);
    final replaced = await ReleaseItem.fromFile('web', 'v2', v2,
        dependsOn: revision.items['web']!.dependsOn);
    revision.check(kept, reuse: true);
    revision.check(replaced, reuse: false);
    final second = await ReleaseBundle.fromFiles(
        ReleaseManifest(
            project: project.name,
            projectId: project.id,
            version: 'v2',
            items: [kept, replaced]),
        {'api': source.files['api']!, 'web': v2});
    addTearDown(second.close);
    await source.close();
    final patch = await client(second);
    expect(patch.id, isNot(initial.id));
    await patch.preflight();
    expect(
        patch.steps.map((s) => s.state), [StepState.skipped, StepState.ready]);
    await patch.deploy();
    expect(patch.steps.map((s) => s.state),
        [StepState.skipped, StepState.changed]);
    expect(await api.site.page(), contains('<h1>v1</h1>'));
    expect(await web.site.page(), contains('<h1>v2</h1>'));
    expect((await read(api))['history'], before['history']);
    final after = await read(web);
    expect(after['history'], hasLength(2));
    expect(after['history'].first['verified'], 'http_version');
    patch.link.clear();

    final other = await client(second, original: patch.id);
    await other.reconcile();
    // 未写入 API 就没有该批回执，不能推断跨客户端成功。
    expect(
        other.steps.map((s) => s.state), [StepState.absent, StepState.changed]);
    expect(other.canRollback, isTrue);
    await other.rollback();
    expect(other.steps.map((s) => s.state),
        [StepState.absent, StepState.rolledBack]);
    expect((await read(api))['history'], before['history']);
    final restored = await read(web);
    expect(restored['history'], hasLength(3));
    expect(restored['history'].first['verified'], 'http_version');
    expect(restored['current'], 'v1');
    expect(await web.site.page(), contains('<h1>v1</h1>'));
    expect(other.link.store.load().receipts, isEmpty);
    expect((await library.entries(project)).single.manifest.digest,
        first.manifest.digest);
  },
      skip: python == null ? '需要隔离 SSH/SFTP 回环环境' : false,
      timeout: const Timeout(Duration(minutes: 3)));
}
