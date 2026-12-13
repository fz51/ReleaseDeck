import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'widget_test.dart' show TestTransport;

class _FakeHost {
  String version = 'v1', revision = '1' * 32, previous = '', sha = 'a' * 64;
  final history = <String, Json>{};
  bool fail = false, deny = false, forge = false, pending = false;
  String previousSha = '';
  Json run(Json request, String digest) {
    final key = request['requestId'] as String;
    final action = request['action'];
    if (action == 'deploy' || action == 'rollback') {
      expect(request['expected'], version);
      expect(request['expectedRevision'], revision);
      expect(history, keyNotPresent(key));
      final isUndo = action == 'rollback';
      final hash = isUndo ? previousSha : digest;
      history[key] = {
        'batch': request['batch'],
        'action': action,
        'version': request['version'],
        'ok': !fail,
        'from': version,
        'sha256': hash,
        'requestId': key,
        if (fail) 'restored': true else 'verified': 'files',
      };
      revision = key;
      if (!fail) {
        previous = version;
        version = request['version'];
        previousSha = sha;
        sha = hash;
      }
    }
    final record = history[request['lookupRequestId']];
    return {
      'ok': action == 'status' || !fail,
      'busy': false,
      'pending': pending,
      'history': [
        ...history.values.toList().reversed,
        {
          'requestId': '1' * 32,
          'action': 'deploy',
          'ok': true,
          'version': 'v1',
          'sha256': 'a' * 64,
        }
      ],
      'current': version,
      'previous': previous,
      'revision': revision,
      'sha256': sha,
      'previousSha256': previousSha,
      if (request['verifyRollback'] == true)
        'rollbackReview': {
          'version': previous,
          'sha256': previousSha,
          'revision': revision,
        },
      'runtime': 'files',
      if (record != null)
        'queriedChange': {
          ...record,
          if (forge) 'batch': {...record['batch'], 'index': 999}
        },
      if (request['preflight'] == true)
        'preflight': {
          'ready': !deny,
          'checks': [
            {'state': deny ? 'fail' : 'ok', 'detail': '目录检查'}
          ]
        },
    };
  }
}

class _ChangeDuringReceipt extends DeckStore {
  _ChangeDuringReceipt(super.prefs);

  @override
  Future<void> save(Deck deck) async {
    await super.save(deck);
    if (deck.receipts.isNotEmpty) {
      await savePreferences(const Preferences(storageReserveMiB: 1024));
    }
  }
}

class _ReadOnlyIndex extends DeckStore {
  _ReadOnlyIndex(super.prefs);
  @override
  Future<void> saveProjectRecords(List<String> rows) async {
    throw const FileSystemException('测试存储空间不足');
  }
}

Matcher keyNotPresent(String key) => isNot(contains(key));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProjectRun run;
  late Project p;
  late Stage stage;
  late DeckStore store;
  late TestTransport transport;
  late Map<String, _FakeHost> hosts;
  late List<_FakeHost> ordered;
  late Directory root;
  late File package;
  late ReleaseManifest manifest;
  late ProjectLink link;
  List<String> actions(String type) => transport.calls
      .where((r) => r['action'] == type)
      .map((r) => r['target'] as String)
      .toList();
  Future<void> Function(Service)? authPrompt;
  setUp(() async {
    authPrompt = null;
    root = await Directory.systemTemp.createTemp('batch-safety-');
    package =
        await File('test/fixtures/site-v2.zip').copy('${root.path}/v2.zip');
    stage = Stage('测试', services: [
      for (final alias in ['A', 'B', 'C', 'D'])
        Service(
            name: 'web',
            instanceName: alias,
            host: '$alias.test',
            user: 'user',
            root: '~/web')
    ]);
    p = Project('四机测试', stages: [stage]);
    final deck = Deck(projects: [p]);
    SharedPreferences.setMockInitialValues({});
    store = DeckStore(await SharedPreferences.getInstance());
    await store.save(deck);
    hosts = {for (final t in deck.targets) t.identity: _FakeHost()};
    transport = TestTransport();
    link = ProjectLink(
        store: store,
        transport: transport,
        auth: (s) async {
          await authPrompt?.call(s);
          return const Auth('private-test-only');
        },
        confirm: (s, f) async => true);
    manifest = ReleaseManifest(
        project: p.name,
        projectId: p.id,
        version: '2.0',
        items: [await ReleaseItem.fromFile('web', 'v2', package)]);
    transport.respond = (command) =>
        hosts[command['target']]!.run(command, manifest.items.single.sha256);
    run = ProjectRun(
        project: p,
        stage: stage,
        manifest: manifest,
        files: {'web': package},
        link: link);
    ordered = run.steps.map((s) => hosts[s.target.identity]!).toList();
  });
  tearDown(() async {
    link.dispose();
    await root.delete(recursive: true);
  });

  Future<String> stopAtTwo() async {
    await run.preflight();
    final respond = transport.respond!;
    transport.respond = (req) {
      if (req['action'] == 'deploy' && req['batch']['index'] == 1) {
        run.stopAfterCurrent();
      }
      return respond(req);
    };
    await run.deploy();
    transport.respond = respond;
    expect(actions('deploy'), hasLength(2));
    expect(run.canResume, isFalse);
    expect(run.resumeCode, isNotNull);
    expect(store.projectRecords.single, isNot(contains(run.resumeCode!)));
    return run.resumeCode!;
  }

  Future<ProjectRun> other({bool withFiles = true}) async {
    SharedPreferences.setMockInitialValues({});
    final second = DeckStore(await SharedPreferences.getInstance());
    await second.save(Deck(projects: [p]));
    final saved = second.load().projects.single;
    final connection = ProjectLink(
        store: second,
        transport: transport,
        auth: (_) async => const Auth('new-client'),
        confirm: (_, __) async => true);
    addTearDown(connection.dispose);
    return ProjectRun(
        project: saved,
        stage: saved.stages.single,
        manifest: ReleaseManifest.fromJson(jsonDecode(jsonEncode(manifest))),
        files: withFiles ? {'web': package} : {},
        link: connection,
        id: run.id,
        expectedPlan: run.plan);
  }

  final denied = throwsA(isA<TransportFailure>());
  ProjectRun local() => ProjectRun(
      project: p,
      stage: stage,
      manifest: manifest,
      files: {'web': package},
      id: run.id,
      expectedPlan: run.plan,
      link: link);

  Future<void> restricted() async {
    manifest = ReleaseManifest(
        project: p.name,
        projectId: p.id,
        version: '2.0',
        items: [
          await ReleaseItem.fromFile('web', 'v2', package,
              allowedFrom: ['v1', 'hotfix'])
        ]);
    run = ProjectRun(
        project: p,
        stage: stage,
        manifest: manifest,
        files: {'web': package},
        link: link);
  }

  test('首台等待写入授权期间，末台的升级起点变化，整批零上传', () async {
    await store.savePreferences(const Preferences(sessionMinutes: 0));
    await restricted();
    await run.preflight();
    expect(run.ready, isTrue);
    var prompted = false;
    authPrompt = (service) async {
      if (!prompted &&
          run.originProgress == null &&
          service == run.steps.first.target.service) {
        prompted = true;
        ordered.last.version = 'v0';
      }
    };
    await expectLater(run.deploy(), denied);
    expect(prompted, isTrue);
    expect(run.started, isFalse);
    expect(run.ready, isFalse);
    expect(store.projectRecords, isEmpty);
    expect(run.steps.last.state, StepState.failed);
    expect(run.steps.last.detail, contains('升级起点'));
    expect(actions('deploy'), isEmpty);
  });

  test('复核最后一台时首台新增未决回执，立即撤销通过标记并保留该回执', () async {
    await restricted();
    await run.preflight();
    final prefs = await SharedPreferences.getInstance();
    final first = run.steps.first;
    final after = store.load().withReceipt(first.target, 'b' * 32);
    final status = transport.respond!;
    Future<bool>? saved;
    transport.respond = (r) {
      final answer = status(r);
      if (r['action'] == 'status' &&
          r['target'] == run.steps.last.target.identity) {
        saved ??= prefs.setString('releaseDeck.v1', jsonEncode(after));
      }
      return answer;
    };
    await expectLater(run.deploy(), denied);
    expect(await saved!, isTrue);
    expect(first.state, StepState.failed);
    expect(first.checks, isEmpty);
    expect(run.ready, isFalse);
    expect(run.started, isFalse);
    expect(actions('deploy'), isEmpty);
    expect(store.projectRecords, isEmpty);
    expect(link.pending(first.target), 'b' * 32);
  });

  test('只读复核可停止，手续未完成时不得留下变更回执', () async {
    await restricted();
    await run.preflight();
    final status = transport.respond!;
    final progress = <String>[];
    transport.respond = (request) {
      if (run.originProgress != null) {
        progress.add(run.originProgress!);
        if (progress.length == 2) run.stopAfterCurrent();
      }
      return status(request);
    };
    await expectLater(run.deploy(), denied);
    expect(progress, hasLength(2));
    expect(progress.last, contains('2/4'));
    expect(run.originProgress, isNull);
    expect(run.ready, isFalse);
    expect(actions('deploy'), isEmpty);
    expect(store.projectRecords, isEmpty);
    expect(store.load().receipts, isEmpty);
  });

  test('升级起点按实例精确核验，不允许空实例或近似匹配，保留每台详情', () async {
    await restricted();
    ordered[1].version = 'V1';
    ordered[2].version = '';
    ordered[3].version = 'hotfix';
    await run.preflight();
    expect(run.ready, isFalse);
    expect(run.steps.map((s) => s.state),
        [StepState.ready, StepState.failed, StepState.failed, StepState.ready]);
    expect(run.steps.map((s) => s.checks.last['state']),
        ['ok', 'fail', 'fail', 'ok']);
    expect(run.steps[1].detail, contains('V1'));
    expect(run.steps[2].detail, contains('首次部署'));
    expect(run.deploy, denied);
    expect(actions('deploy'), isEmpty);
    expect(store.load().receipts, isEmpty);
  });

  for (final drift in ['disallowed', 'allowed', 'revision', 'skipped']) {
    test('确认期间最后一台的升级依据变化 $drift，首台也不上传，不写回执或伪造历史', () async {
      await restricted();
      final last = ordered.last;
      if (drift == 'skipped') {
        last.version = 'v2';
        last.sha = manifest.items.single.sha256;
      }
      await run.preflight();
      expect(run.ready, isTrue);
      final current = last.version;
      if (drift == 'disallowed') last.version = 'v0';
      if (drift == 'allowed') last.version = 'hotfix';
      if (drift == 'revision') last.revision = '2' * 32;
      if (drift == 'skipped') last.sha = 'd' * 64;
      await expectLater(run.deploy(), denied);
      expect(actions('deploy'), isEmpty);
      expect(run.steps.last.state, StepState.failed);
      expect(run.steps.last.detail, contains('升级起点'));
      expect(run.steps.last.checks, isEmpty);
      expect(run.steps.last.current, isEmpty);
      expect(run.originProgress, isNull);
      expect(run.ready, isFalse);
      expect(run.started, isFalse);
      expect(store.load().receipts, isEmpty);
      expect(store.projectRecords, isEmpty);
      last.version = current;
      last.revision = '1' * 32;
      if (drift == 'skipped') last.sha = manifest.items.single.sha256;
      await run.preflight();
      expect(run.ready, isTrue);
    });
  }

  for (final remote in [false, true]) {
    test('升级起点只约束未完成的实例，${remote ? "异机接力" : "本机恢复"}重新核实后仅续发后两台', () async {
      await restricted();
      final proof = await stopAtTwo();
      final next = remote ? await other() : local();
      Future<void> verify() =>
          remote ? next.preflightResume(proof) : next.preflightRecovery();
      await verify();
      expect(remote ? next.canResume : next.canRecover, isTrue);
      ordered.last.version = 'V1';
      await expectLater(
          remote ? next.resume() : next.recoverRemaining(), denied);
      expect(actions('deploy'), hasLength(2));
      ordered.last.version = 'v1';
      await verify();
      if (remote) {
        await next.resume();
      } else {
        await next.recoverRemaining();
      }
      expect(actions('deploy'), run.steps.map((s) => s.target.identity));
      expect(next.steps.map((s) => s.state), everyElement(StepState.changed));
    });
  }

  void independentlyDeploy(ProjectStep step) {
    ordered[step.index].run({
      'requestId': run.requestFor(step, 'deploy'),
      'action': 'deploy',
      'batch': {'id': run.id, 'index': step.index, 'manifest': manifest.digest},
      'expected': step.before,
      'expectedRevision': step.revision,
      'version': step.item.version
    }, step.item.sha256);
  }

  void storageReports({int freeMiB = 512}) {
    final respond = transport.respond!;
    transport.respond = (req) {
      final data = respond(req);
      if (req['preflight'] == true) {
        if (req.containsKey('storageReserveBytes')) {
          data['preflight']['storageReserveBytes'] = req['storageReserveBytes'];
        }
        if (data['current'] != req['version']) {
          data['preflight']['storage'] = {
            'target': 1,
            'inbox': 1,
            'targetFree': freeMiB << 20,
            'inboxFree': freeMiB << 20
          };
        }
      }
      return data;
    };
  }

  test('保存本机回执期间提高最低余量，不派发已经过期的确认', () async {
    final trialLink = ProjectLink(
        store: _ChangeDuringReceipt(await SharedPreferences.getInstance()),
        transport: transport,
        auth: (_) async => const Auth('test-only'),
        confirm: (_, __) async => true);
    addTearDown(trialLink.dispose);
    final trial = ProjectRun(
        project: p,
        stage: stage,
        manifest: manifest,
        files: run.files,
        link: trialLink);
    await trial.preflight();
    expect(trial.ready, isTrue);
    await trial.deploy();
    expect(store.preferences().storageReserveMiB, 1024);
    expect(actions('deploy'), isEmpty);
    expect(trial.steps.first.detail, contains('余量'));
    expect(trial.steps.first.state, StepState.unknown);
    expect(trialLink.pending(trial.steps.first.target),
        trial.requestFor(trial.steps.first, 'deploy'));
    expect(ordered.every((s) => s.history.isEmpty), isTrue);
  });

  test('旧执行器没有回显最低余量时停止，关闭额外门槛后仍需重新预检', () async {
    await store.savePreferences(const Preferences(storageReserveMiB: 256));
    await run.preflight();
    expect(run.ready, isFalse);
    expect(run.steps.every((s) => s.detail.contains('余量')), isTrue);
    await store.savePreferences(const Preferences());
    expect(run.ready, isFalse);
    await run.preflight();
    expect(run.ready, isTrue);
    expect(actions('deploy'), isEmpty);
  });

  test('预检后调整余量撤销提交资格，缺少卷信息不能授权', () async {
    await run.preflight();
    expect(run.ready, isTrue);
    await store.savePreferences(const Preferences(storageReserveMiB: 256));
    expect(run.ready, isFalse);
    expect(() => run.deploy(), denied);
    final respond = transport.respond!;
    transport.respond = (req) {
      final report = respond(req);
      report['preflight']['storageReserveBytes'] = req['storageReserveBytes'];
      return report;
    };
    await run.preflight();
    expect(run.ready, isFalse);
    expect(run.steps.every((s) => s.detail.contains('未取得卷容量')), isTrue);
    expect(actions('deploy'), isEmpty);
  });
  test('损坏的空间偏好阻断本机预检，不向目标请求认证', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        'releaseDeck.preferences.v1', '{"storageReserveMiB":true}');
    await expectLater(run.preflight(), denied);
    expect(run.ready, isFalse);
    expect(transport.calls, isEmpty);
  });
  for (final remote in [false, true]) {
    test('${remote ? "换机接力" : "本机续发"}在接手的设备重新核对最低余量，逐台写入只覆盖未完成的部分', () async {
      final code = await stopAtTwo();
      storageReports();
      final next = remote ? await other() : local();
      final device = next.link.store;
      Future<void> verify() =>
          remote ? next.preflightResume(code) : next.preflightRecovery();
      Future<void> write() => remote ? next.resume() : next.recoverRemaining();
      await device.savePreferences(const Preferences(storageReserveMiB: 1024));
      await expectLater(verify(), denied);
      expect(actions('deploy'), hasLength(2));
      await device.savePreferences(const Preferences(storageReserveMiB: 256));
      await verify();
      expect(remote ? next.canResume : next.canRecover, isTrue);
      expect(next.steps.take(2).every((s) => s.volumes.isEmpty), isTrue);
      expect(
          next.steps
              .skip(2)
              .every((s) => s.volumes.single.reserve == 256 << 20),
          isTrue);
      await device.savePreferences(const Preferences(storageReserveMiB: 512));
      expect(write, denied);
      await device.savePreferences(const Preferences(storageReserveMiB: 256));
      await verify();
      await write();
      expect(actions('deploy'), hasLength(4));
      expect(next.steps.every((s) => s.state == StepState.changed), isTrue);
      final writes =
          transport.calls.where((e) => e['action'] == 'deploy').toList();
      expect(writes.map((e) => e['storageReserveBytes']),
          [null, null, 256 << 20, 256 << 20]);
    });
  }

  test('本机原始计划必须在首次提交前保存，写入失败不派发', () async {
    final restricted = ProjectLink(
        store: _ReadOnlyIndex(await SharedPreferences.getInstance()),
        transport: transport,
        auth: (_) async => const Auth('test-only'),
        confirm: (_, __) async => true);
    addTearDown(restricted.dispose);
    final trial = ProjectRun(
        project: p,
        stage: stage,
        manifest: manifest,
        files: run.files,
        link: restricted);
    await trial.preflight();
    await expectLater(trial.deploy(), throwsA(isA<FileSystemException>()));
    expect(actions('deploy'), isEmpty);
    expect(store.load().receipts, isEmpty);
    expect(trial.started, isFalse);
  });

  test('本机核对保留签名，重启后可分次续发，已完成后禁止再用', () async {
    final portable = await stopAtTwo();
    final proof =
        ProjectRecord.decode(store.projectRecords.single).recoveryProof!;
    final restored = local();
    await restored.reconcile();
    expect(restored.mayRecover, isTrue);
    expect(
        ProjectRecord.decode(store.projectRecords.single).recoveryProof, proof);
    await expectLater(
        restored.preflightResume(
            portable.replaceAll(portable.split('.').last, proof)),
        denied);
    await restored.preflightRecovery();
    expect(restored.resumeCode, isNull);
    expect(restored.canRecover, isTrue);
    expect(actions('deploy'), hasLength(2));
    final handler = transport.respond!;
    transport.respond = (req) {
      if (req['action'] == 'deploy') restored.stopAfterCurrent();
      return handler(req);
    };
    await restored.recoverRemaining();
    expect(actions('deploy'), hasLength(3));
    expect(restored.canRecover, isFalse);
    transport.respond = handler;
    final reopened = local();
    await reopened.reconcile();
    expect(reopened.mayRecover, isTrue);
    await reopened.preflightRecovery();
    await reopened.recoverRemaining();
    expect(actions('deploy'), run.steps.map((s) => s.target.identity));
    await expectLater(local().preflightRecovery(), denied);
    await reopened.rollback();
    expect(
        actions('rollback'), run.steps.reversed.map((s) => s.target.identity));
    await expectLater(local().preflightRecovery(), denied);
  });

  test('本机恢复拒绝旧索引、损坏签名、跨端接力签名及签名存储被替换', () async {
    final portable = await stopAtTwo();
    final original = store.projectRecords.single;
    final row = jsonDecode(original) as Json;
    final valid = row['recoveryV1'] as String;
    for (final value in [
      null,
      123,
      'x',
      'A' * 128,
      portable.split('.').last,
      valid.substring(0, 100) +
          (valid[100] == 'b' ? 'c' : 'b') +
          valid.substring(101)
    ]) {
      final bad = Map<String, dynamic>.of(row)..remove('recoveryV1');
      if (value != null) bad['recoveryV1'] = value;
      await store.saveProjectRecords([jsonEncode(bad)]);
      final restored = local();
      await expectLater(restored.preflightRecovery(), denied);
      expect(restored.canRecover, isFalse);
      expect(() => restored.recoverRemaining(), denied);
    }
    await store.saveProjectRecords([original]);
    final trial = local();
    await trial.preflightRecovery();
    await store.saveProjectRecords([original, original]);
    await expectLater(trial.recoverRemaining(), denied);
    expect(trial.canRecover, isFalse);
    expect(actions('deploy'), hasLength(2));
  });

  test('本机恢复拒绝已签名版本的缺失、伪造、错序或重复修订', () async {
    await stopAtTwo();
    final handler = transport.respond!;
    for (final change in <void Function(List)>[
      (rows) => rows.removeLast(),
      (rows) => rows[1] = {'requestId': 'f' * 32},
      (rows) => rows[1] = {'requestId': 13},
      (rows) => rows[1] = {},
      (rows) => rows.add(rows[1]),
      (rows) => rows.insert(0, rows.removeLast()),
    ]) {
      transport.respond = (cmd) {
        final result = handler(cmd);
        if (cmd['target'] == run.steps.first.target.identity) {
          final rows = List<dynamic>.of(result['history']);
          change(rows);
          result['history'] = rows;
        }
        return result;
      };
      await expectLater(local().preflightRecovery(), denied);
    }
    expect(actions('deploy'), hasLength(2));
  });

  test('已有签名但没有远端成功锚点或出现跳号时禁止续发', () async {
    await stopAtTwo();
    ordered[0] = _FakeHost();
    hosts[run.steps.first.target.identity] = ordered[0];
    await expectLater(local().preflightRecovery(), denied);
    hosts[run.steps[1].target.identity] = _FakeHost();
    await expectLater(local().preflightRecovery(), denied);
    expect(actions('deploy'), hasLength(2));
  });

  test('不能凭已失败恢复、内容跳过的实例推断可以续发', () async {
    ordered[1].fail = true;
    await run.preflight();
    await run.deploy();
    expect(run.steps[1].state, StepState.restored);
    await expectLater(local().preflightRecovery(), denied);
    final another = ProjectRun(
        project: p,
        stage: stage,
        manifest: manifest,
        files: run.files,
        link: link);
    await another.preflight();
    expect(another.steps.first.state, StepState.skipped);
    await another.deploy();
    expect(
        ProjectRecord.decode(store.projectRecords.first).recoveryProof, isNull);
    expect(actions('deploy'), hasLength(3));
  });

  test('首次部署能还原空修订，仍不能把首次发布当作有旧版可退', () async {
    ordered.first
      ..version = ''
      ..revision = ''
      ..sha = '';
    final handler = transport.respond!;
    transport.respond = (req) {
      final result = handler(req);
      if (req['target'] == run.steps.first.target.identity) {
        (result['history'] as List).removeLast();
      }
      return result;
    };
    await stopAtTwo();
    final restored = local();
    await restored.preflightRecovery();
    await restored.recoverRemaining();
    expect(actions('deploy'), hasLength(4));
    expect(restored.canRollback, isFalse);
  });

  test('授权后另一客户端已推进一台，不允许改变本次确认范围', () async {
    await stopAtTwo();
    final restored = local();
    await restored.preflightRecovery();
    independentlyDeploy(run.steps[2]);
    await expectLater(restored.recoverRemaining(), denied);
    expect(actions('deploy'), hasLength(2));
    expect(ordered.last.history, isEmpty);
    expect(restored.canRecover, isFalse);
    expect(restored.canRollback, isFalse);
    await restored.reconcile();
    expect(restored.mayRecover, isTrue);
  });

  test('上传期间无直接依赖的已完成实例改变，阻断派发及后续实例', () async {
    await stopAtTwo();
    final restored = local();
    await restored.preflightRecovery();
    final handler = transport.respond!;
    transport.respond = (req) {
      final result = handler(req);
      if (req['target'] == run.steps.last.target.identity &&
          req['lookupRequestId'] ==
              run.requestFor(run.steps.last, 'rollback')) {
        ordered.first.revision = 'f' * 32;
      }
      return result;
    };
    await restored.recoverRemaining();
    expect(restored.steps.first.state, StepState.unknown);
    expect(actions('deploy'), hasLength(2));
    expect(store.load().receipts, isEmpty);
    expect(restored.canRecover, isFalse);
  });

  test('确认后原包变化、待核对请求或主机信任改变，禁止本机续发', () async {
    await stopAtTwo();
    final original = store.load();
    final restored = local();
    await restored.preflightRecovery();
    await store.save(original.withReceipt(run.steps.last.target, 'c' * 32));
    await expectLater(restored.recoverRemaining(), denied);
    await store.save(original);
    await restored.preflightRecovery();
    transport.fingerprint = 'replacement';
    var replacement = original;
    for (final t in original.targets) {
      replacement =
          replacement.withPin(t.service.pinKey, transport.fingerprint);
    }
    await store.save(replacement);
    await expectLater(local().preflightRecovery(), denied);
    await store.save(original);
    transport.fingerprint = 'test-key';
    await restored.preflightRecovery();
    final files = await package.readAsBytes();
    files[0] ^= 1;
    await package.writeAsBytes(files);
    await expectLater(restored.recoverRemaining(), denied);
    expect(actions('deploy'), hasLength(2));
  });

  test('接力完成后拒绝原端和旁观端的旧回退范围，重新核对后才可整批逆序回退', () async {
    final code = await stopAtTwo();
    final observer = await other(withFiles: false);
    await observer.reconcile();
    expect(observer.steps.last.state, StepState.absent);
    final device = await other();
    await device.preflightResume(code);
    await device.resume();
    expect(ordered.map((h) => h.version), everyElement('v2'));
    for (final stale in [run, observer]) {
      expect(stale.canRollback, isTrue);
      await expectLater(stale.rollback(), denied);
      expect(stale.canRollback, isFalse);
      expect(actions('rollback'), isEmpty);
      expect(stale.link.store.load().receipts, isEmpty);
    }
    await observer.reconcile();
    expect(observer.steps.every((s) => s.canRollback), isTrue);
    await observer.rollback();
    expect(actions('rollback'),
        observer.steps.reversed.map((s) => s.target.identity));
    expect(ordered.map((h) => h.version), everyElement('v1'));
  });
  test('回退审核只读，旧版发生变化时拒绝旧确认，不派发任何回退', () async {
    final code = await stopAtTwo();
    final start = transport.calls.length;
    final review = (await run.reviewRollback())!;
    expect(run.resumeCode, code);
    expect(run.rollbackProgress, isNull);
    expect(review.targets.map((s) => s.index), [1, 0]);
    expect(() => review.targets.clear(), throwsUnsupportedError);
    final calls = transport.calls.skip(start).toList();
    expect(calls.map((c) => c['action']), everyElement('status'));
    expect(calls, hasLength(4));
    expect(calls.where((c) => c['verifyRollback'] == true), hasLength(2));
    final respond = transport.respond!;
    transport.respond = (req) {
      final reply = respond(req);
      if (req['verifyRollback'] == true &&
          req['target'] == run.steps.first.target.identity) {
        reply['ok'] = false;
        reply['error'] = '回退版本文件不完整或已变动';
      }
      return reply;
    };
    await expectLater(run.rollback(approved: review), denied);
    expect(actions('rollback'), isEmpty);
    expect(run.steps.first.state, StepState.unknown);
    expect(run.steps.first.detail, contains('回退版本'));
    expect(run.rollbackProgress, isNull);
    expect(store.load().receipts, isEmpty);
  });
  test('回退审核只属于当前任务对象且重新核对后必须重新确认', () async {
    await stopAtTwo();
    final review = (await run.reviewRollback())!;
    final reopened = local();
    await reopened.reconcile();
    expect(reopened.canRollback, isTrue);
    expect(() => reopened.rollback(approved: review), denied);
    await run.reconcile();
    expect(run.canRollback, isTrue);
    expect(() => run.rollback(approved: review), denied);
    expect(actions('rollback'), isEmpty);
    final fresh = (await run.reviewRollback())!;
    await run.rollback(approved: fresh);
    expect(actions('rollback'),
        run.steps.take(2).map((s) => s.target.identity).toList().reversed);
  });
  test('首次回退等待输入凭据时另一端已接力，认证后必须重查全批', () async {
    await store.savePreferences(const Preferences(sessionMinutes: 0));
    final code = await stopAtTwo();
    final device = await other();
    await device.preflightResume(code);
    final refreshed = (await run.reviewRollback())!;
    final firstUndo = refreshed.targets.first.target.service;
    var resumed = false;
    authPrompt = (s) async {
      if (!resumed &&
          s == firstUndo &&
          transport.calls.last['target'] == run.steps.last.target.identity) {
        resumed = true;
        await device.resume();
      }
    };
    await expectLater(run.rollback(approved: refreshed), denied);
    expect(resumed, isTrue);
    expect(actions('rollback'), isEmpty);
    expect(store.load().receipts, isEmpty);
    expect(ordered.map((h) => h.version), everyElement('v2'));
  });

  test('回退审核后清除授权须重新确认，即使主机指纹不变', () async {
    await stopAtTwo();
    final review = (await run.reviewRollback())!;
    link.clear();
    await expectLater(run.rollback(approved: review), denied);
    expect(actions('rollback'), isEmpty);
    expect(store.load().receipts, isEmpty);
  });
  test('回退审核中请求停止不返回部分清单，保留接力信息', () async {
    final code = await stopAtTwo();
    final respond = transport.respond!;
    transport.respond = (req) {
      if (req['verifyRollback'] == true) run.stopAfterCurrent();
      return respond(req);
    };
    expect(await run.reviewRollback(), isNull);
    expect(run.stopping, isTrue);
    expect(run.rollbackProgress, isNull);
    expect(run.resumeCode, code);
    expect(actions('rollback'), isEmpty);
    expect(store.load().receipts, isEmpty);
  });
  for (final issue in [
    '缺少复核结果',
    '结果类型错误',
    '字段缺失',
    '额外字段',
    '字段类型错误',
    '旧版冲突',
    '旧版摘要冲突',
    '修订过期',
    '旧版文件已变动',
  ]) {
    test('整批回退复核 · $issue 时保留现场，禁止先回退其他实例', () async {
      await stopAtTwo();
      final blocked = run.steps.first;
      final respond = transport.respond!;
      var reviewed = false;
      transport.respond = (req) {
        final data = respond(req);
        if (req['target'] != blocked.target.identity ||
            req['verifyRollback'] != true) return data;
        reviewed = true;
        final proof = Json.of(data['rollbackReview'] as Json);
        data['rollbackReview'] = proof;
        switch (issue) {
          case '缺少复核结果':
            data.remove('rollbackReview');
          case '结果类型错误':
            data['rollbackReview'] = true;
          case '字段缺失':
            proof.remove('sha256');
          case '额外字段':
            proof['extra'] = true;
          case '字段类型错误':
            proof['version'] = 1;
          case '旧版冲突':
            proof['version'] = 'v0';
          case '旧版摘要冲突':
            proof['sha256'] = 'b' * 64;
          case '修订过期':
            proof['revision'] = '1' * 32;
          case '旧版文件已变动':
            data['ok'] = false;
            data['error'] = '旧版文件已变动';
        }
        return data;
      };
      expect(run.canRollback, isTrue);
      await expectLater(run.rollback(), denied);
      expect(reviewed, isTrue);
      expect(actions('rollback'), isEmpty);
      expect(store.load().receipts, isEmpty);
      expect(ordered.map((h) => h.version), ['v2', 'v2', 'v1', 'v1']);
      expect(blocked.state, StepState.unknown);
      expect(run.canRollback, isFalse);
    });
  }

  test('整批回退复核 · 首次写入前读完全部实例，只复核并逆序回退已切换项', () async {
    ordered.first
      ..version = 'v2'
      ..sha = manifest.items.single.sha256;
    ordered.last.fail = true;
    await run.preflight();
    await run.deploy();
    expect(run.steps.map((s) => s.state), [
      StepState.skipped,
      StepState.changed,
      StepState.changed,
      StepState.restored,
    ]);
    final ids = run.steps.map((s) => s.target.identity).toList();
    final changed = [ids[1], ids[2]];
    final start = transport.calls.length;
    await run.rollback();
    final calls = transport.calls.skip(start);
    final reads = calls.takeWhile((r) => r['action'] == 'status').toList();
    expect(reads.map((r) => r['target']).toSet(), ids.toSet());
    expect(
        reads
            .where((r) => r['verifyRollback'] == true)
            .map((r) => r['target'])
            .toSet(),
        changed.toSet());
    for (final request in calls.where((r) => r['verifyRollback'] == true)) {
      expect(request['action'], 'status');
      expect(changed, contains(request['target']));
    }
    expect(actions('rollback'), changed.reversed);
    expect(ordered.map((h) => h.version), ['v2', 'v1', 'v1', 'v1']);
    expect(store.load().receipts, isEmpty);
  });

  for (final changePin in [false, true]) {
    test('整批回退复核 · 末项读取期间首项${changePin ? "指纹改变" : "出现待核对请求"}，整批停写', () async {
      await stopAtTwo();
      final prefs = await SharedPreferences.getInstance();
      final first = run.steps.first;
      final last = run.steps.last;
      final before = store.load();
      final updated = changePin
          ? before.withPin(first.target.service.pinKey, 'replacement')
          : before.withReceipt(first.target, 'c' * 32);
      final respond = transport.respond!;
      var firstRead = false;
      Future<bool>? saved;
      transport.respond = (req) {
        final data = respond(req);
        if (req['action'] == 'status') {
          if (req['target'] == first.target.identity) firstRead = true;
          if (req['target'] == last.target.identity && firstRead) {
            // TestTransport 的回调同步返回。SharedPreferences 先更新本地缓存，
            // 确保末项响应交给调用方之前，先前读过的首项已不再满足原确认。
            saved ??= prefs.setString('releaseDeck.v1', jsonEncode(updated));
          }
        }
        return data;
      };
      await expectLater(run.rollback(), denied);
      expect(saved, isNotNull);
      expect(await saved!, isTrue);
      expect(actions('rollback'), isEmpty);
      expect(ordered.map((h) => h.version), ['v2', 'v2', 'v1', 'v1']);
      expect(first.state, StepState.unknown);
      expect(run.canRollback, isFalse);
      expect(store.load().receipts, updated.receipts);
      expect(link.pin(first.target), updated.pins[first.target.service.pinKey]);
    });
  }

  test('回退前核对全批，未切换实例处于待定状态也不允许回退前缀', () async {
    await stopAtTwo();
    ordered.last.pending = true;
    await expectLater(run.rollback(), denied);
    expect(actions('rollback'), isEmpty);
    expect(run.canRollback, isFalse);
    ordered.last.pending = false;
    await run.reconcile();
    await run.rollback();
    expect(actions('rollback'),
        run.steps.take(2).toList().reversed.map((s) => s.target.identity));
  });
  test('接力只写未动后缀，原批次四实例逆序回退，已用接力码不可重放', () async {
    final code = await stopAtTwo();
    final device = await other();
    await device.preflightResume(code);
    expect(device.canResume, isTrue);
    expect(device.steps.map((s) => s.state), [
      StepState.changed,
      StepState.changed,
      StepState.ready,
      StepState.ready,
    ]);
    expect(actions('deploy'), hasLength(2));
    expect(() => device.deploy(), denied);
    expect(device.link.store.projectRecords, isEmpty);
    await device.resume();
    expect(device.canResume, isFalse);
    expect(() => device.resume(), denied);
    final ids = run.steps.map((s) => s.target.identity);
    expect(actions('deploy'), ids);
    expect(ProjectRecord.read(device.link.store, p, stage).single.id, run.id);
    final replay = await other();
    await expectLater(replay.preflightResume(code), denied);
    expect(replay.canResume, isFalse);
    await device.rollback();
    expect(actions('rollback'), ids.toList().reversed);
    expect(ordered.map((h) => h.version), everyElement('v1'));
    await expectLater(replay.preflightResume(code), denied);
    expect(actions('deploy'), hasLength(4));
  });
  test('普通编号、伪造断点、签名篡改或缺文件均无接力权限', () async {
    final code = await stopAtTwo();
    final device = await other();
    await device.reconcile();
    expect(() => device.resume(), denied);
    final bytes = base64Url.decode(code.split('.').last)..[40] ^= 1;
    for (final invalid in [
      '${run.id}.${run.plan}',
      code.replaceFirst('.2.', '.1.'),
      code.replaceFirst('.2.', '.3.'),
      '${run.id}.${run.plan}.2.${base64Url.encode(bytes)}',
    ]) {
      await expectLater(device.preflightResume(invalid), denied);
      expect(device.canResume, isFalse);
    }
    final missing = await other(withFiles: false);
    await expectLater(missing.preflightResume(code), denied);
    expect(actions('deploy'), hasLength(2));
  });
  test('接力确认后再验文件，即使前缀与后缀共用同一制品也不能被替换', () async {
    final code = await stopAtTwo();
    final device = await other();
    await device.preflightResume(code);
    final bytes = await package.readAsBytes()
      ..[3] ^= 1;
    await package.writeAsBytes(bytes, flush: true);
    await expectLater(device.resume(), denied);
    expect(device.canResume, isFalse);
    expect(actions('deploy'), hasLength(2));
  });
  test('新客户端独立信任的主机指纹不同，仍无法接力原任务', () async {
    final code = await stopAtTwo();
    transport.fingerprint = 'other-key';
    final device = await other();
    await expectLater(device.preflightResume(code), denied);
    expect(device.canResume, isFalse);
    expect(actions('deploy'), hasLength(2));
  });
  test('停止前已有失败或异常恢复时不签发接力码', () async {
    ordered[1].fail = true;
    await run.preflight();
    final respond = transport.respond!;
    transport.respond = (req) {
      if (req['action'] == 'deploy' && req['batch']['index'] == 1) {
        run.stopAfterCurrent();
      }
      return respond(req);
    };
    await run.deploy();
    expect(run.steps[1].state, StepState.restored);
    expect(run.resumeCode, isNull);
    expect(actions('deploy'), hasLength(2));
  });
  test('接力预检后出现待定、预检阻断、历史矛盾、旧版绕回均整批阻断', () async {
    final code = await stopAtTwo();
    final device = await other();
    Future<void> rejectChange(void Function() mutate) async {
      await device.preflightResume(code);
      mutate();
      await expectLater(device.resume(), denied);
      expect(device.canResume, isFalse);
      expect(actions('deploy'), hasLength(2));
    }

    await rejectChange(() => ordered.last.pending = true);
    ordered.last.pending = false;
    await rejectChange(() => ordered.last.deny = true);
    ordered.last.deny = false;
    await rejectChange(() => ordered.first.forge = true);
    ordered.first.forge = false;
    await rejectChange(() {
      final last = ordered.last;
      last.revision = '9' * 32;
      last.history[last.revision] = {
        'action': 'rollback',
        'ok': true,
        'requestId': last.revision,
        'from': 'v3',
        'version': 'v1',
        'sha256': last.sha,
      };
    });
  });
  test('后缀出现原任务失败记录后，旧接力码和新设备都不能重试', () async {
    final code = await stopAtTwo();
    final device = await other();
    await device.preflightResume(code);
    ordered[2].fail = true;
    await device.resume();
    expect(device.steps[2].state, StepState.restored);
    expect(device.resumeCode, isNull);
    final third = await other();
    await expectLater(third.preflightResume(code), denied);
    expect(actions('deploy'), hasLength(3));
  });

  test('并发接力时如执行器返回原请求重放，保留回执并停止后续步骤', () async {
    final code = await stopAtTwo();
    final device = await other();
    await device.preflightResume(code);
    final respond = transport.respond!;
    transport.respond = (request) => {
          ...respond(request),
          if (request['action'] == 'deploy') 'replayed': true,
        };
    await device.resume();
    expect(device.steps[2].state, StepState.unknown);
    expect(device.steps.last.state, StepState.waiting);
    expect(actions('deploy'), hasLength(3));
    expect(device.link.store.load().receipts, hasLength(1));
    await device.reconcile();
    expect(device.steps[2].state, StepState.changed);
    expect(device.link.store.load().receipts, isEmpty);
    expect(device.canResume, isFalse);
  });

  test('四实例依次执行，第三个恢复后停止，重启从本地清单核对并逆序回退前两个', () async {
    ordered[2].fail = true;
    await run.preflight();
    expect(run.ready, isTrue);
    await run.deploy();
    expect(run.steps.map((s) => s.state), [
      StepState.changed,
      StepState.changed,
      StepState.restored,
      StepState.waiting
    ]);
    expect(actions('deploy'), run.steps.take(3).map((s) => s.target.identity));
    final row = ProjectRecord.read(store, p, stage).single;
    expect(row.id, run.id);
    for (final value in [
      root.path,
      'private-test-only',
      'A.test',
      'test-key'
    ]) {
      expect(store.projectRecords.single, isNot(contains(value)));
    }
    final saved = store.load().projects.single;
    final recovered = ProjectRun(
        project: saved,
        stage: saved.stages.single,
        manifest: row.manifest,
        files: const {},
        id: row.id,
        expectedPlan: row.plan,
        link: link);
    expect(() => recovered.deploy(), throwsA(isA<TransportFailure>()));
    await recovered.reconcile();
    expect(recovered.canRollback, isTrue);
    await recovered.rollback();
    expect(actions('rollback'),
        run.steps.take(2).toList().reversed.map((s) => s.target.identity));
    expect(ordered.map((h) => h.version), everyElement('v1'));
    expect(store.load().receipts, isEmpty);
    expect(() => recovered.rollback(), throwsA(isA<TransportFailure>()));
  });
  test('任何一台预检失败，整批零提交', () async {
    ordered.last.deny = true;
    await run.preflight();
    expect(run.ready, isFalse);
    expect(() => run.deploy(), throwsA(isA<TransportFailure>()));
    expect(actions('deploy'), isEmpty);
    expect(store.projectRecords, isEmpty);
  });
  test('预检后替换本地文件，重新核验摘要时阻断整批发布', () async {
    await run.preflight();
    final bytes = await package.readAsBytes();
    bytes[1] ^= 1;
    await package.writeAsBytes(bytes, flush: true);
    await expectLater(run.deploy(), throwsA(isA<TransportFailure>()));
    expect(actions('deploy'), isEmpty);
  });
  test('同版本同摘要只跳过，依赖在预检后变化则停止后续操作', () async {
    ordered.first
      ..version = 'v2'
      ..sha = manifest.items.single.sha256;
    await run.preflight();
    expect(run.steps.first.state, StepState.skipped);
    ordered.first.revision = 'b' * 32;
    await run.deploy();
    expect(actions('deploy'), isEmpty);
    expect(run.steps.first.state, StepState.failed);
  });
  test('普通发布在提交前复验间接依赖，已跳过的实例修订变化也会阻断下游', () async {
    final services = [
      ...stage.services.take(2),
      for (final name in ['proxy', 'app'])
        Service(name: name, host: '$name.test', user: 'user', root: '~/$name')
    ];
    final chain = stage.withServices(services);
    final project = p.withStages([chain]);
    final plan = ReleaseManifest(
        project: p.name,
        projectId: p.id,
        version: '2.0',
        items: [
          manifest.items.single,
          await ReleaseItem.fromFile('proxy', 'v2', package,
              dependsOn: const ['web']),
          await ReleaseItem.fromFile('app', 'v2', package,
              dependsOn: const ['proxy']),
        ]);
    final task = ProjectRun(
        project: project,
        stage: chain,
        manifest: plan,
        files: {for (final item in plan.items) item.name: package},
        link: link);
    final deck = Deck(projects: [project]);
    await store.save(deck);
    hosts = {for (final t in deck.targets) t.identity: _FakeHost()};
    final skipped = hosts[task.steps[1].target.identity]!
      ..version = 'v2'
      ..sha = manifest.items.single.sha256;
    final respond = transport.respond!;
    transport.respond = (req) {
      final result = respond(req);
      if (req['action'] == 'deploy' && req['batch']['index'] == 2) {
        skipped.revision = 'f' * 32;
      }
      return result;
    };
    await task.preflight();
    expect(task.steps[1].state, StepState.skipped);
    await task.deploy();
    expect(actions('deploy'), [
      task.steps[0].target.identity,
      task.steps[2].target.identity,
    ]);
    expect(task.steps[1].state, StepState.unknown);
    expect(task.steps.last.state, StepState.failed);
    expect(task.canRollback, isFalse);
    expect(store.load().receipts, isEmpty);
  });
  test('同一地址两入口指纹冲突时不允许发布', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('releaseDeck.serverPins.v1',
        jsonEncode({run.steps.first.target.service.pinKey: 'different'}));
    await run.preflight();
    expect(run.ready, isFalse);
    expect(run.steps.first.state, StepState.failed);
    expect(actions('deploy'), isEmpty);
  });
  test('批次序号伪造或当前修订已改变均不能回退', () async {
    await run.preflight();
    await run.deploy();
    ordered.first.forge = true;
    await run.reconcile();
    expect(run.steps.first.state, StepState.unknown);
    expect(run.canRollback, isFalse);
    ordered.first
      ..forge = false
      ..revision = 'f' * 32;
    await run.reconcile();
    expect(run.steps.first.state, StepState.superseded);
    expect(run.canRollback, isFalse);
    expect(actions('rollback'), isEmpty);
  });
  test('提交后验收方式与发布配置不符，保留回执并停止，核实原记录后才可回退', () async {
    await run.preflight();
    final respond = transport.respond!;
    transport.respond = (request) {
      final data = respond(request);
      final proof = data['queriedChange'];
      if (proof != null) proof['verified'] = 'http';
      return data;
    };
    await run.deploy();
    expect(run.steps.first.state, StepState.unknown);
    expect(actions('deploy'), hasLength(1));
    expect(store.load().receipts, hasLength(1));
    expect(run.canRollback, isFalse);
    transport.respond = respond;
    await run.reconcile();
    expect(store.load().receipts, isEmpty);
    expect(run.canRollback, isTrue);
    await run.rollback();
    expect(actions('rollback'), [run.steps.first.target.identity]);
  });
  test('回退后旧版本摘要冲突，禁止清除回执和继续回退', () async {
    await run.preflight();
    await run.deploy();
    final respond = transport.respond!;
    transport.respond = (request) {
      final data = respond(request);
      if (data['queriedChange']?['action'] == 'rollback') {
        data['sha256'] = '0' * 64;
      }
      return data;
    };
    await run.rollback();
    expect(run.steps.last.state, StepState.unknown);
    expect(actions('rollback'), hasLength(1));
    expect(store.load().receipts, hasLength(1));
    expect(run.canRollback, isFalse);
    transport.respond = respond;
    await run.reconcile();
    expect(run.steps.last.state, StepState.rolledBack);
    expect(store.load().receipts, isEmpty);
    await run.rollback();
    expect(actions('rollback'), hasLength(4));
  });
  test('接力码中的计划摘要绑定现场、根目录和有序实例集合', () async {
    final other = stage.withSite('异地现场');
    expect(
        () => ProjectRun(
            project: p.withStages([other]),
            stage: other,
            manifest: manifest,
            files: const {},
            id: run.id,
            expectedPlan: run.plan,
            link: link),
        throwsA(isA<TransportFailure>()));
    expect(transport.calls, isEmpty);
  });
}
