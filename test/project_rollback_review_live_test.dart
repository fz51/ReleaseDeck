// Four independent temporary loopback accounts; no arbitrary shell or hosts.
import 'dart:async';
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

const _names = ['api', 'gateway', 'web', 'worker'];

/// Observe only safe protocol metadata, forwarding every operation unchanged.
class _ReviewTransport extends SshTransport {
  _ReviewTransport(this.indices);
  final Map<int, int> indices;
  final events = <Json>[];
  String phase = 'initial';

  @override
  Future<Json> run({
    required String host,
    required int port,
    required String user,
    required String password,
    required Future<bool> Function(String fingerprint) verify,
    required Json request,
    String? privateKey,
    String? localPath,
    String? expectedSha256,
    void Function(double)? progress,
    FutureOr<void> Function()? onDispatch,
  }) async {
    expect(host, '127.0.0.1');
    expect(indices.containsKey(port), isTrue);
    final event = <String, dynamic>{
      'phase': phase,
      'index': indices[port],
      'action': request['action'],
      if (request['verifyRollback'] == true) 'verifyRollback': true,
      'upload': localPath != null,
    };
    events.add(event);
    try {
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
      event['transport'] = 'returned';
      event['ok'] = result['ok'];
      return result;
    } on TransportFailure {
      event['transport'] = 'failed';
      rethrow;
    }
  }
}

void _evidence(String phase, Json evidence) =>
    stdout.writeln(jsonEncode({'rollbackReviewLive': phase, ...evidence}));

Json _statusEvidence(Json status) => {
      'current': status['current'],
      'runtime': status['runtime'],
      'sha256': status['sha256'],
      'history': [
        for (final row in status['history'])
          {
            for (final key in [
              'action',
              'version',
              'from',
              'ok',
              'restored',
              'verified',
              'sha256'
            ])
              if (row.containsKey(key)) key: row[key],
            if (row['batch'] is Json) 'index': row['batch']['index'],
          }
      ]
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('四节点回退复核真实回环 · 旧文件损坏先拒整批，修复后只逆序回退实际切换项', () async {
    final nodes = <String, ProjectNode>{
      for (final name in _names)
        name: await startProjectNode(python!, name, true)
    };
    expect(nodes.values.map((n) => n.site.home.path).toSet(), hasLength(4));
    expect(nodes.values.map((n) => n.service.port).toSet(), hasLength(4));
    expect(nodes.values.map((n) => n.site.port).toSet(), hasLength(4));
    expect(nodes.values.map((n) => n.ssh['fingerprint']).toSet(), hasLength(4));
    final stage =
        Stage('测试', services: [for (final n in nodes.values) n.service]);
    final project = Project('批次验收', stages: [stage]);
    final indices = {
      for (final (i, name) in _names.indexed) nodes[name]!.service.port: i
    };
    final v1 = File('test/fixtures/site-v1.zip');
    final v2 = File('test/fixtures/site-v2.zip');

    Future<Json> inspect(String name, {bool seed = false}) {
      final node = nodes[name]!, service = node.service;
      expect(service.host, '127.0.0.1');
      final target = Target(project, stage, service);
      return const SshTransport().run(
          host: service.host,
          port: service.port,
          user: service.user,
          password: node.ssh['password'],
          verify: (fp) async => fp == node.ssh['fingerprint'],
          request: seed
              ? target.command('deploy',
                  version: 'v1', file: 'site-v1.zip', expectedRevision: '')
              : target.command('status'),
          localPath: seed ? v1.path : null);
    }

    final baseline = <String, Json>{};
    for (final name in _names) {
      final seeded = await inspect(name, seed: true);
      expect(seeded['ok'], isTrue, reason: seeded['error']);
      expect(seeded['current'], 'v1');
      expect(seeded['history'], hasLength(1));
      expect(seeded['history'][0]['verified'], 'http_version');
      final status = await inspect(name);
      expect(status['ok'], isTrue, reason: status['error']);
      expect(status['current'], 'v1');
      expect(status['runtime'], 'version_ok');
      expect(status['history'], seeded['history']);
      expect(await nodes[name]!.site.page(), contains('<h1>v1</h1>'));
      baseline[name] = status;
    }
    final manifest = ReleaseManifest(
        project: project.name,
        projectId: project.id,
        version: 'v2',
        items: [
          for (final (i, name) in _names.indexed)
            await ReleaseItem.fromFile(name, 'v2', v2,
                dependsOn: i == 0 ? const [] : [_names[i - 1]])
        ]);

    Future<(ProjectRun, _ReviewTransport)> client(
        {String? id, String? expectedPlan}) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.save(Deck(projects: [project]));
      final saved = store.load().projects.single;
      final transport = _ReviewTransport(indices);
      final link = ProjectLink(
          store: store,
          transport: transport,
          auth: (service) async {
            final ssh = nodes[service.name]!.ssh;
            // The rebuilt client owns no first-client password/session cache.
            return id == null
                ? Auth(ssh['password'])
                : Auth('', privateKey: ssh['privateKey']);
          },
          confirm: (service, fp) async =>
              fp == nodes[service.name]!.ssh['fingerprint']);
      addTearDown(link.dispose);
      return (
        ProjectRun(
            project: saved,
            stage: saved.stages.single,
            manifest: ReleaseManifest.fromJson(
                jsonDecode(jsonEncode(manifest)) as Json),
            files: id == null ? {for (final name in _names) name: v2} : {},
            link: link,
            id: id,
            expectedPlan: expectedPlan),
        transport
      );
    }

    final (original, firstTransport) = await client();
    await original.preflight();
    expect(original.ready, isTrue,
        reason: original.steps.map((s) => s.detail).join(' / '));
    expect(original.steps.map((s) => s.item.name), _names);
    // Third node returns HTTP 200 with the wrong version only after switching
    // to v2. The unchanged fixture loses the response after restoring v1.
    nodes['web']!.site.reportedVersion = 'v1';
    await original.deploy();
    expect(original.steps.map((s) => s.state), [
      StepState.changed,
      StepState.changed,
      StepState.unknown,
      StepState.waiting
    ]);
    expect(original.link.pending(original.steps[2].target),
        original.requestFor(original.steps[2], 'deploy'));
    expect(
        firstTransport.events
            .where((e) => e['action'] == 'deploy')
            .map((e) => e['index']),
        [0, 1, 2]);
    expect(
        firstTransport.events
            .where((e) => e['action'] == 'deploy' && e['index'] == 2)
            .single['transport'],
        'failed');
    expect(original.canRollback, isFalse);
    final webLog = await nodes['web']!.site.log.readAsString();
    expect(webLog, contains('web GET /health 200 v2'));
    expect(webLog, contains('web GET /health 200 v1'));
    expect(webLog, isNot(contains('503')));

    original.link.dispose();
    final (rebuilt, audit) =
        await client(id: original.id, expectedPlan: original.plan);
    expect(rebuilt.id, original.id);
    expect(rebuilt.plan, original.plan);
    expect(rebuilt.link.store.load().receipts, isEmpty);
    expect(rebuilt.link.store.projectRecords, isEmpty);
    expect(rebuilt.files, isEmpty);
    audit.phase = 'reconcile';
    await rebuilt.reconcile();
    void reconciled() {
      expect(rebuilt.steps.map((s) => s.state), [
        StepState.changed,
        StepState.changed,
        StepState.restored,
        StepState.absent
      ]);
      expect(rebuilt.steps.where((s) => s.canRollback).map((s) => s.index),
          [0, 1]);
      expect(rebuilt.canRollback, isTrue);
    }

    reconciled();

    final before = <String, Json>{};
    for (final (i, name) in _names.indexed) {
      final status = await inspect(name);
      expect(status['current'], i < 2 ? 'v2' : 'v1');
      expect(status['runtime'], 'version_ok');
      expect(status['sha256'],
          i < 2 ? manifest.ordered[i].sha256 : baseline[name]!['sha256']);
      expect(status['history'], hasLength(i < 3 ? 2 : 1));
      if (i < 3) {
        expect(status['history'][0]['batch'],
            {'id': original.id, 'manifest': manifest.digest, 'index': i});
        expect(status['history'][0]['ok'], i < 2);
      }
      if (name == 'web') {
        expect(status['history'][0]['restored'], isTrue);
        expect(status['history'][0]['error'], contains('X-Release-Version'));
      }
      if (name == 'worker') {
        expect(status['history'], baseline[name]!['history']);
      }
      expect(await nodes[name]!.site.page(),
          contains('<h1>${i < 2 ? 'v2' : 'v1'}</h1>'));
      before[name] = status;
    }

    // Corrupt exactly the first node's old release, not current or metadata.
    // Reverse writes would otherwise roll gateway back before api is rejected.
    final old = File(
        '${nodes['api']!.site.home.path}/releasedeck-trial/api/releases/v1/index.html');
    final bytes = await old.readAsBytes();
    expect(bytes, isNotEmpty);
    final oldStat = await old.stat();
    final damaged = List<int>.of(bytes);
    damaged[0] = damaged[0] ^ 1;
    await old.writeAsBytes(damaged, flush: true);
    await old.setLastModified(oldStat.modified);
    expect(await old.length(), bytes.length);
    audit.phase = 'damaged-old-release';
    TransportFailure? rejected;
    try {
      await rebuilt.rollback();
    } on TransportFailure catch (error) {
      rejected = error;
    }
    final blockedEvents = [
      for (final event in audit.events)
        if (event['phase'] == 'damaged-old-release') event
    ];
    final blocked = <String, Json>{
      for (final name in _names) name: await inspect(name)
    };
    _evidence('damaged-old-release', {
      'rejected': rejected != null,
      'states': rebuilt.steps.map((s) => s.state.name).toList(),
      'events': blockedEvents,
      'nodes': {
        for (final entry in blocked.entries)
          entry.key: _statusEvidence(entry.value)
      }
    });
    expect(blockedEvents.where((e) => e['action'] == 'rollback'), isEmpty,
        reason: '必须先完整复核全部回退目标；不能先把第二台回退再发现第一台旧版损坏。');
    expect(
        rejected != null ||
            rebuilt.steps.any((s) => s.state == StepState.unknown),
        isTrue);
    expect(
        blockedEvents.where((e) =>
            e['action'] == 'status' &&
            e['verifyRollback'] == true &&
            e['index'] == 0),
        isNotEmpty);
    for (final (i, name) in _names.indexed) {
      final status = blocked[name]!;
      expect(status['history'], before[name]!['history']);
      expect(status['current'], before[name]!['current']);
      expect(status['sha256'], before[name]!['sha256']);
      expect(status['runtime'], 'version_ok');
      expect(await nodes[name]!.site.page(),
          contains('<h1>${i < 2 ? 'v2' : 'v1'}</h1>'));
    }
    expect(rebuilt.link.store.load().receipts, isEmpty);

    await old.writeAsBytes(bytes, flush: true);
    await old.setLastModified(oldStat.modified);
    expect(await old.readAsBytes(), bytes);
    audit.phase = 'reconcile-repaired';
    await rebuilt.reconcile();
    reconciled();
    audit.phase = 'rollback-repaired';
    await rebuilt.rollback();
    expect(rebuilt.steps.map((s) => s.state), [
      StepState.rolledBack,
      StepState.rolledBack,
      StepState.restored,
      StepState.absent
    ]);
    final repairedEvents = [
      for (final event in audit.events)
        if (event['phase'] == 'rollback-repaired') event
    ];
    final rollbackEvents =
        repairedEvents.where((e) => e['action'] == 'rollback').toList();
    expect(rollbackEvents.map((e) => e['index']), [1, 0]);
    expect(rollbackEvents.map((e) => e['ok']), everyElement(isTrue));
    final firstWrite =
        repairedEvents.indexWhere((e) => e['action'] == 'rollback');
    expect(firstWrite, greaterThanOrEqualTo(2));
    expect(
        repairedEvents
            .take(firstWrite)
            .where((e) => e['verifyRollback'] == true)
            .map((e) => e['index'])
            .toSet(),
        {0, 1});
    expect(repairedEvents.where((e) => e['upload'] == true), isEmpty);
    final after = <String, Json>{};
    for (final (i, name) in _names.indexed) {
      final status = await inspect(name);
      expect(status['current'], 'v1');
      expect(status['sha256'], baseline[name]!['sha256']);
      expect(status['runtime'], 'version_ok');
      expect(
          status['history'],
          hasLength(i < 2
              ? 3
              : i == 2
                  ? 2
                  : 1));
      if (i < 2) {
        expect(status['history'][0]['action'], 'rollback');
        expect(status['history'][0]['verified'], 'http_version');
        expect(status['history'][0]['batch'],
            {'id': original.id, 'manifest': manifest.digest, 'index': i});
        expect(status['history'][0]['ok'], isTrue);
      } else {
        expect(status['history'], before[name]!['history']);
      }
      expect(await nodes[name]!.site.page(), contains('<h1>v1</h1>'));
      final inbox =
          Directory('${nodes[name]!.site.home.path}/.releasedeck-inbox');
      expect(await inbox.list().toList(), isEmpty);
      after[name] = status;
    }
    expect(rebuilt.canRollback, isFalse);
    expect(rebuilt.link.store.load().receipts, isEmpty);
    _evidence('repaired-and-rolled-back', {
      'twoIndependentClients': true,
      'rollbackOrder': rollbackEvents.map((e) => e['index']).toList(),
      'events': repairedEvents,
      'nodes': {
        for (final entry in after.entries)
          entry.key: _statusEvidence(entry.value)
      }
    });
  },
      skip: python == null ? '需要 RELEASEDECK_SSH_TEST_PYTHON' : false,
      timeout: const Timeout(Duration(minutes: 5)));
}
