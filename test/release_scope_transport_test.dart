import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/release_scope.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'loopback.dart';

/// Observe real SSH/SFTP requests without replacing responses, authentication,
/// upload, health checks, recovery, or the remote release executor.
class _Trace extends SshTransport {
  _Trace(this.targets);
  final Map<String, int> targets;
  final calls = <(String, String)>[];
  final writes = <(String, String, Json)>[];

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
    final target = request['target'] as String;
    if (host != '127.0.0.1' || targets[target] != port) {
      fail('拆包任务只能触达本次选定的真实回环实例');
    }
    final action = request['action'] as String;
    calls.add((target, action));
    if (action == 'deploy' || action == 'rollback') {
      writes.add((target, action, Map<String, dynamic>.from(request['batch'])));
    }
    return super.run(
        host: host,
        port: port,
        user: user,
        password: password,
        privateKey: privateKey,
        verify: verify,
        request: request,
        localPath: localPath,
        expectedSha256: expectedSha256,
        progress: progress,
        onDispatch: onDispatch);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  for (final rejectSecond in [false, true]) {
    test(
        rejectSecond
            ? '按服务子包真实SSH：第二端恢复后仅回退实际改变项，完整包不能借用历史'
            : '按服务子包真实SSH：自动带依赖、不带独立项和下游，核对后逆序回退', () async {
      final api = await startProjectNode(python!, 'api', true);
      final web = await startProjectNode(python, 'web', true);
      final nodes = {'api': api, 'web': web};
      expect(api.service.port, isNot(web.service.port));
      expect(api.site.home.path, isNot(web.site.home.path));
      expect(api.ssh['fingerprint'], isNot(web.ssh['fingerprint']));
      final stage = Stage('测试', services: [
        api.service,
        web.service,
        // These are valid configured services, not missing-target shortcuts.
        // Any accidental inclusion is rejected before touching a real node.
        Service(
            name: 'worker',
            host: '127.0.0.1',
            user: 'release',
            port: api.service.port,
            root: '~/releasedeck-trial/unselected-worker'),
        Service(
            name: 'reports',
            host: '127.0.0.1',
            user: 'release',
            port: web.service.port,
            root: '~/releasedeck-trial/unselected-reports'),
      ]);
      final originalProject = Project('批次验收', stages: [stage]);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.save(Deck(projects: [originalProject]));
      final project = store.load().projects.single;
      final selectedStage = project.stages.single;
      final targets = {
        for (final name in nodes.keys)
          name: Target(project, selectedStage,
              selectedStage.services.singleWhere((s) => s.name == name))
      };
      final v1 = File('test/fixtures/site-v1.zip');
      final v2 = File('test/fixtures/site-v2.zip');
      final oldHash = (await sha256.bind(v1.openRead()).single).toString();
      final newHash = (await sha256.bind(v2.openRead()).single).toString();
      expect(oldHash, isNot(newHash));

      Future<Json> inspect(String name, {bool seed = false}) {
        final node = nodes[name]!;
        final service = node.service;
        return const SshTransport().run(
            host: service.host,
            port: service.port,
            user: service.user,
            password: node.ssh['password'],
            verify: (pin) async => pin == node.ssh['fingerprint'],
            request: seed
                ? targets[name]!.command('deploy',
                    version: 'v1', file: 'site-v1.zip', expectedRevision: '')
                : targets[name]!.command('status'),
            localPath: seed ? v1.path : null);
      }

      final baseline = <String, Json>{};
      for (final name in nodes.keys) {
        final result = await inspect(name, seed: true);
        expect(result['ok'], isTrue, reason: result['error']);
        expect(result['current'], 'v1');
        expect(result['sha256'], oldHash);
        // 变更回执不包含实时进程状态，独立发起 status 验证运行版本。
        final checked = await inspect(name);
        expect(checked['runtime'], 'version_ok');
        expect(checked['history'], result['history']);
        baseline[name] = checked;
      }

      final complete = ReleaseManifest(
          project: project.name,
          projectId: project.id,
          version: 'full-v2',
          // Deliberately different from dependency execution order.
          items: [
            await ReleaseItem.fromFile('web', 'v2', v2, dependsOn: ['api']),
            await ReleaseItem.fromFile('worker', 'v2', v2),
            await ReleaseItem.fromFile('reports', 'v2', v2, dependsOn: ['web']),
            await ReleaseItem.fromFile('api', 'v2', v2),
          ]);
      final source = await ReleaseBundle.fromFiles(complete, {
        'api': v2,
        'web': v2,
        'worker': v2,
        'reports': v2,
      });
      addTearDown(source.close);
      final scope = await ReleaseScope.load(source, project, selectedStage);
      final choice = scope.select({'web'});
      final bundle =
          await choice.create('subset-v2', acknowledgeDependents: true);
      addTearDown(bundle.close);
      expect(bundle.manifest.version, 'subset-v2');
      expect(bundle.manifest.items.map((item) => item.name),
          unorderedEquals(['api', 'web']));
      expect(bundle.manifest.ordered.map((item) => item.name), ['api', 'web']);
      expect(bundle.manifest.items.map((item) => item.version),
          everyElement('v2'));
      expect(bundle.files.keys, unorderedEquals(['api', 'web']));
      expect(bundle.manifest.digest, isNot(complete.digest));
      for (final name in bundle.files.keys) {
        expect(bundle.files[name]!.path, isNot(source.files[name]!.path));
        expect(await bundle.files[name]!.readAsBytes(), await v2.readAsBytes());
      }
      // The selected bundle owns its actual copies, not references into the
      // original full package's private workspace.
      await source.close();

      final trace = _Trace({
        for (final name in nodes.keys)
          targets[name]!.identity: nodes[name]!.service.port
      });
      final authenticated = <String>[];
      ProjectLink linkFor(DeckStore local) {
        final link = ProjectLink(
            store: local,
            transport: trace,
            auth: (service) async {
              final node = nodes[service.name];
              if (node == null || service.endpoint != node.service.endpoint) {
                fail('未选独立服务或下游不得申请凭据');
              }
              authenticated.add(service.name);
              return Auth(node.ssh['password']);
            },
            confirm: (service, pin) async =>
                pin == nodes[service.name]!.ssh['fingerprint']);
        addTearDown(link.dispose);
        return link;
      }

      final link = linkFor(store);
      final run = ProjectRun(
          project: project,
          stage: selectedStage,
          manifest: bundle.manifest,
          files: bundle.files,
          link: link);
      expect(run.steps.map((step) => step.item.name), ['api', 'web']);
      // The full manifest really is constructible; later rejection must come
      // from history/plan binding rather than an unrelated missing target.
      final full = ProjectRun(
          project: project,
          stage: selectedStage,
          manifest: complete,
          files: const {},
          link: link);
      expect(full.steps, hasLength(4));
      expect(full.plan, isNot(run.plan));
      expect(trace.calls, isEmpty);
      expect(authenticated, isEmpty);
      await run.preflight();
      expect(run.ready, isTrue,
          reason: run.steps.map((step) => step.detail).join(' / '));
      expect(run.filesVerified, isTrue);
      expect(authenticated, ['api', 'web']);
      expect(trace.writes, isEmpty);
      expect(store.projectRecords, isEmpty);
      for (final name in nodes.keys) {
        expect((await inspect(name))['history'], baseline[name]!['history']);
      }
      if (rejectSecond) web.site.rejectVersion = 'v2';
      await run.deploy();
      expect(trace.writes.map((call) => (call.$1, call.$2)), [
        (targets['api']!.identity, 'deploy'),
        (targets['web']!.identity, 'deploy'),
      ]);
      expect(run.steps.first.state, StepState.changed);
      expect(run.steps.last.state,
          rejectSecond ? StepState.unknown : StepState.changed);
      final deployed = <String, Json>{};
      for (final (index, name) in nodes.keys.indexed) {
        final result = await inspect(name);
        deployed[name] = result;
        expect(result['current'], rejectSecond && name == 'web' ? 'v1' : 'v2');
        expect(result['sha256'],
            rejectSecond && name == 'web' ? oldHash : newHash);
        expect(result['runtime'], 'version_ok');
        final Json event = result['history'][0];
        expect(event['batch'], {
          'id': run.id,
          'manifest': bundle.manifest.digest,
          'index': index,
        });
        expect(event['batch']['manifest'], isNot(complete.digest));
        expect(event['requestId'], run.requestFor(run.steps[index], 'deploy'));
        if (rejectSecond && name == 'web') {
          expect(event['ok'], isFalse);
          expect(event['restored'], isTrue);
        }
      }

      final record = ProjectRecord.read(store, project, selectedStage).single;
      expect(record.id, run.id);
      expect(record.plan, run.plan);
      expect(record.manifest.digest, bundle.manifest.digest);
      expect(record.manifest.ordered.map((item) => item.name), ['api', 'web']);
      final beforeWrong = List.of(trace.calls);
      expect(
          () => ProjectRun(
              project: project,
              stage: selectedStage,
              manifest: complete,
              files: const {},
              link: link,
              id: record.id,
              expectedPlan: record.plan),
          throwsA(isA<TransportFailure>()));
      expect(trace.calls, beforeWrong);

      // A new client has no in-memory per-host credentials or the original
      // task state. Reconcile the exact stored subset before authorizing undo.
      final preferences = await SharedPreferences.getInstance();
      final persisted = <String, Object>{
        for (final key in preferences.getKeys()) key: preferences.get(key)!
      };
      link.dispose();
      SharedPreferences.setMockInitialValues(persisted);
      final reopenedStore = DeckStore(await SharedPreferences.getInstance());
      final reopenedProject = reopenedStore.load().projects.single;
      final reopenedStage = reopenedProject.stages.single;
      final saved =
          ProjectRecord.read(reopenedStore, reopenedProject, reopenedStage)
              .single;
      final reopened = ProjectRun(
          project: reopenedProject,
          stage: reopenedStage,
          manifest: saved.manifest,
          files: const {},
          link: linkFor(reopenedStore),
          id: saved.id,
          expectedPlan: saved.plan);
      expect(reopened.steps.map((step) => step.item.name), ['api', 'web']);
      final writesBeforeReview = trace.writes.length;
      await reopened.reconcile();
      expect(trace.writes, hasLength(writesBeforeReview));
      expect(reopened.steps.first.state, StepState.changed);
      expect(reopened.steps.last.state,
          rejectSecond ? StepState.restored : StepState.changed);
      expect(reopened.canRollback, isTrue);
      expect(reopened.link.pending(reopened.steps.first.target), isNull);
      expect(reopened.link.pending(reopened.steps.last.target), isNull);
      expect(reopenedStore.load().receipts, isEmpty);

      await reopened.rollback();
      final undo = trace.writes.skip(writesBeforeReview).toList();
      expect(undo.map((call) => (call.$1, call.$2)), [
        if (!rejectSecond) (targets['web']!.identity, 'rollback'),
        (targets['api']!.identity, 'rollback'),
      ]);
      expect(reopened.steps.first.state, StepState.rolledBack);
      expect(reopened.steps.last.state,
          rejectSecond ? StepState.restored : StepState.rolledBack);
      expect(reopened.canRollback, isFalse);
      for (final (index, name) in nodes.keys.indexed) {
        final result = await inspect(name);
        expect(result['current'], 'v1');
        expect(result['sha256'], oldHash);
        expect(result['runtime'], 'version_ok');
        expect(await nodes[name]!.site.page(), contains('<h1>v1</h1>'));
        final history = (result['history'] as List).cast<Json>();
        if (rejectSecond && name == 'web') {
          expect(history, deployed[name]!['history'], reason: '自动恢复的第二端不能再被回退');
        } else {
          expect(history, hasLength(3));
          expect(history.first['action'], 'rollback');
          expect(history.first['batch'], {
            'id': run.id,
            'manifest': bundle.manifest.digest,
            'index': index,
          });
        }
        final inbox =
            Directory('${nodes[name]!.site.home.path}/.releasedeck-inbox');
        expect(await inbox.list().isEmpty, isTrue);
      }
      expect(authenticated.toSet(), {'api', 'web'});
      expect(reopenedStore.load().receipts, isEmpty);
      expect(
          await Directory(
                  '${api.site.home.path}/releasedeck-trial/unselected-worker')
              .exists(),
          isFalse);
      expect(
          await Directory(
                  '${web.site.home.path}/releasedeck-trial/unselected-reports')
              .exists(),
          isFalse);
    },
        skip: python == null ? '需要隔离回环 RELEASEDECK_SSH_TEST_PYTHON' : false,
        timeout: const Timeout(Duration(minutes: 3)));
  }
}
