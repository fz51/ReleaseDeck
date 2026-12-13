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
  _projectCase('同环境两台 SSH 项目发布，第二台恢复后断线，跨端核对并仅回退第一台', false);
  _projectCase('第二台 HTTP 200 但运行版本错误，自动恢复后跨端核对，第一台严格核验回退版本', true);
  _projectCase('两台 SSH 安全停止后，另一设备验包接力原批次并精确回退', true, resume: true);
}

void _projectCase(String title, bool strict, {bool resume = false}) {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  const transport = SshTransport();

  test(title, () async {
    final api = await startProjectNode(python!, 'api', strict);
    final web = await startProjectNode(python, 'web', strict);
    final verified = strict ? 'http_version' : 'http';
    if (!resume && strict) {
      // 页面确已切到 v2，模拟业务进程仍在运行 v1。HTTP 本身始终成功。
      web.site.reportedVersion = 'v1';
    } else if (!resume) {
      web.site.rejectVersion = 'v2';
    }
    expect(api.site.home.path, isNot(web.site.home.path));
    expect(api.service.port, isNot(web.service.port));
    expect(api.ssh['fingerprint'], isNot(web.ssh['fingerprint']));
    expect(api.site.port, isNot(web.site.port));
    final nodes = {'api': api, 'web': web};
    final stage = Stage('测试', services: [api.service, web.service]);
    final project = Project('批次验收', stages: [stage]);

    // 先按单服务方式发布 v1，之后仍通过独立 SSH 连接查验原始状态与历史。
    Future<Json> send(ProjectNode node, {File? initial, String? lookup}) {
      final service = node.service;
      final target = Target(project, stage, service);
      return transport.run(
        host: service.host,
        port: service.port,
        user: service.user,
        password: node.ssh['password'],
        verify: (key) async => key == node.ssh['fingerprint'],
        request: initial == null
            ? target.command('status', lookupRequestId: lookup)
            : target.command('deploy',
                version: 'v1', file: 'site-v1.zip', expectedRevision: ''),
        localPath: initial?.path,
      );
    }

    final v1 = File('test/fixtures/site-v1.zip');
    final v2 = File('test/fixtures/site-v2.zip');
    final baseline = <String, Json>{};
    for (final node in nodes.values) {
      final first = await send(node, initial: v1);
      expect(first['ok'], isTrue, reason: first['error']);
      expect(first['current'], 'v1');
      expect(first['history'].single['verified'], verified);
      expect(await node.site.page(), contains('<h1>v1</h1>'));
      baseline[node.service.name] = first;
    }

    final manifest = ReleaseManifest(
        project: project.name,
        projectId: project.id,
        version: 'v2',
        items: [
          await ReleaseItem.fromFile('api', 'v2', v2),
          await ReleaseItem.fromFile('web', 'v2', v2, dependsOn: const ['api']),
        ]);

    // 每次创建全新本地配置，第二台设备没有第一台的回执、缓存凭据或上传文件。
    var changeApiDuringUpload = false;
    Future<ProjectRun> client({String? batchId, ReleaseBundle? bundle}) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      await store.save(Deck(projects: [project]));
      final saved = store.load().projects.single;
      final link = ProjectLink(
        store: store,
        transport: transport,
        auth: (service) async {
          final config = nodes[service.name]!.ssh;
          return batchId == null
              ? Auth(config['password'])
              : Auth('', privateKey: config['privateKey']);
        },
        confirm: (service, key) async =>
            key == nodes[service.name]!.ssh['fingerprint'],
      );
      addTearDown(link.dispose);
      late ProjectRun task;
      var stopRequested = false;
      task = ProjectRun(
          project: saved,
          stage: saved.stages.single,
          manifest: bundle?.manifest ??
              ReleaseManifest.fromJson(jsonDecode(jsonEncode(manifest))),
          files:
              bundle?.files ?? (batchId == null ? {'api': v2, 'web': v2} : {}),
          link: link,
          changed: !resume
              ? null
              : () {
                  if (batchId == null &&
                      !stopRequested &&
                      task.steps.first.state == StepState.changed) {
                    stopRequested = true;
                    task.stopAfterCurrent();
                  }
                  if (changeApiDuringUpload &&
                      task.steps.last.progress != null) {
                    api.site.reportedVersion = 'v1';
                    changeApiDuringUpload = false;
                  }
                },
          id: batchId);
      return task;
    }

    final run = await client();
    if (strict) {
      final legacy = stage.withServices([
        for (final service in stage.services)
          Service.fromJson(service.toJson()..remove('verifyVersion')),
      ]);
      expect(
          () => ProjectRun(
              project: project.withStages([legacy]),
              stage: legacy,
              manifest: manifest,
              files: const {},
              link: run.link,
              id: run.id,
              expectedPlan: run.plan),
          throwsA(isA<TransportFailure>()));
      api.site.reportedVersion = 'v0';
      await run.preflight();
      expect(run.ready, isFalse);
      expect(run.steps.first.runtime, 'version_mismatch');
      api.site.reportedVersion = null;
    }
    await run.preflight();
    expect(run.ready, isTrue,
        reason: run.steps.map((s) => s.detail).join(' / '));
    expect(run.steps.map((step) => step.state), everyElement(StepState.ready));
    final capture =
        !strict && Platform.environment['RELEASEDECK_PROJECT_CAPTURE'] == '1';
    final checks = <String, Json>{
      if (capture)
        for (final step in run.steps) step.item.name: _preflight(step),
    };
    for (final node in nodes.values) {
      final before = baseline[node.service.name]!;
      expect((await send(node))['history'], before['history']);
    }

    await run.deploy();
    expect(run.steps.first.state, StepState.changed,
        reason: run.steps.first.detail);
    if (resume) {
      expect(run.steps.last.state, StepState.waiting);
      expect((await send(web))['history'], baseline['web']!['history']);
      final prefix = (await send(api))['history'];
      expect(prefix, hasLength(2));
      final code = run.resumeCode!;
      final file = File('${api.site.home.path}/transfer.rdbundle');
      await ReleaseBundle.write(file, manifest, {'api': v2, 'web': v2});
      final bundle = await ReleaseBundle.open(file);
      addTearDown(bundle.close);
      final other = await client(batchId: run.id, bundle: bundle);
      expect(other.link.store.projectRecords, isEmpty);
      await other.preflightResume(code);
      expect(other.canResume, isTrue);
      expect((await send(web))['history'], baseline['web']!['history']);
      // 确认后的第二次签名复验已通过，Web 上传期间 API 才开始报告旧版本。
      changeApiDuringUpload = true;
      await other.resume();
      expect(changeApiDuringUpload, isFalse);
      expect((await send(api))['runtime'], 'version_mismatch');
      expect((await send(web))['history'], baseline['web']!['history']);
      expect(other.steps.last.state, StepState.failed);
      expect(other.steps.first.runtime, 'version_mismatch');
      expect(other.link.store.load().receipts, isEmpty);
      expect(
          File('${web.site.home.path}/.releasedeck-inbox/${other.requestFor(other.steps.last, 'deploy')}.part')
              .existsSync(),
          isFalse,
          reason: '未提交的 SFTP 暂存文件必须清理，才能安全重做接力预检');
      api.site.reportedVersion = null;
      await other.preflightResume(code);
      await other.resume();
      expect(other.steps.last.state, StepState.changed,
          reason: other.steps.last.detail);
      expect(other.canResume, isFalse);
      expect(other.canRollback, isTrue);
      expect((await send(api))['history'], prefix);
      final suffix = await send(web);
      expect(suffix['history'], hasLength(2));
      expect(suffix['history'][0]['requestId'],
          run.requestFor(run.steps.last, 'deploy'));
      expect(suffix['history'][0]['batch'],
          {'id': run.id, 'manifest': manifest.digest, 'index': 1});
      expect(other.link.store.load().receipts, isEmpty);
      // 原设备仍只显示 API 已切换。不能按旧范围撤销 API，也不能静默加入 Web。
      await expectLater(run.rollback(), throwsA(isA<TransportFailure>()));
      expect((await send(api))['history'], prefix);
      expect((await send(web))['history'], suffix['history']);
      await other.rollback();
      for (final node in nodes.values) {
        final result = await send(node);
        expect(result['history'], hasLength(3));
        expect(result['history'][0]['action'], 'rollback');
        expect(result['history'][0]['batch'], result['history'][1]['batch']);
        expect(result['current'], 'v1');
        expect(result['sha256'], baseline[node.service.name]!['sha256']);
      }
      return;
    }
    expect(run.steps.last.state, StepState.unknown,
        reason: run.steps.last.detail);
    expect(run.canRollback, isFalse);
    expect(run.link.pending(run.steps.first.target), isNull);
    expect(run.link.pending(run.steps.last.target),
        run.requestFor(run.steps.last, 'deploy'));
    final attempts = await web.site.log.readAsLines();
    expect(attempts,
        contains(contains('web GET /health ${strict ? 200 : 503} v2')));
    if (strict) expect(attempts.join(), isNot(contains('503')));
    expect(attempts.last, contains('web GET /health 200 v1'));
    expect(await api.site.page(), contains('<h1>v2</h1>'));
    expect(await web.site.page(), contains('<h1>v1</h1>'));

    final other = await client(batchId: run.id);
    expect(other.link.store.load().receipts, isEmpty);
    expect(other.link.store.projectRecords, isEmpty);
    await other.reconcile();
    expect(other.steps.first.state, StepState.changed);
    expect(other.steps.last.state, StepState.restored);
    expect(other.canRollback, isTrue);
    expect(other.steps.first.canRollback, isTrue);
    expect(other.steps.last.canRollback, isFalse);

    final changed = await send(api);
    final restored = await send(web);
    for (final (index, status) in [changed, restored].indexed) {
      expect(status['history'], hasLength(2));
      expect(status['runtime'], strict ? 'version_ok' : 'http_ok');
      expect(status['pending'], isFalse);
      final item = status['history'].first;
      expect(item['batch'],
          {'id': run.id, 'manifest': manifest.digest, 'index': index});
      expect(item['requestId'], status['revision']);
      expect(item['action'], 'deploy');
      expect(item['from'], 'v1');
      expect(item['version'], 'v2');
      expect(item['sha256'], manifest.ordered[index].sha256);
    }
    expect(changed['current'], 'v2');
    expect(changed['sha256'], manifest.items.first.sha256);
    expect(changed['history'].first['verified'], verified);
    expect(restored['current'], 'v1');
    expect(restored['sha256'], baseline['web']!['sha256']);
    expect(restored['history'].first['ok'], isFalse);
    expect(restored['history'].first['restored'], isTrue);
    if (strict) {
      expect(restored['history'].first['error'], contains('X-Release-Version'));
      expect(restored['versionBound'], isTrue);
    }
    expect((await send(api, lookup: restored['revision']))['queriedChange'],
        isNull);

    await other.rollback();
    expect(other.steps.first.state, StepState.rolledBack);
    expect(other.steps.last.state, StepState.restored);
    expect(other.canRollback, isFalse);
    final rolled = await send(api, lookup: changed['revision']);
    expect(rolled['current'], 'v1');
    expect(rolled['sha256'], baseline['api']!['sha256']);
    expect(rolled['history'], hasLength(3));
    expect(rolled['history'].first['action'], 'rollback');
    expect(rolled['history'].first['batch'], changed['history'].first['batch']);
    expect(rolled['history'].first['verified'], verified);
    expect(rolled['queriedChange']['version'], 'v2');
    expect(rolled['queriedChange']['sha256'], changed['sha256']);
    expect((await send(web))['history'], restored['history']);
    await other.reconcile();
    expect(other.steps.first.state, StepState.rolledBack);
    expect(other.steps.last.state, StepState.restored);
    expect(other.link.store.load().receipts, isEmpty);
    for (final node in nodes.values) {
      expect(await node.site.page(), contains('<h1>v1</h1>'));
      final inbox = Directory('${node.site.home.path}/.releasedeck-inbox');
      expect(await inbox.list().toList(), isEmpty);
    }
    if (capture) {
      final data = {
        'manifest': manifest.digest,
        'preflight': checks,
        'reconciled': {'api': _snapshot(changed), 'web': _snapshot(restored)},
        'rollback': {'api': _snapshot(rolled), 'web': _snapshot(restored)},
      };
      final file = File('build/review-next/project.json');
      await file.parent.create(recursive: true);
      await file
          .writeAsString(const JsonEncoder.withIndent('  ').convert(data));
    }
  },
      skip: python == null ? '需要 RELEASEDECK_SSH_TEST_PYTHON' : false,
      timeout: const Timeout(Duration(minutes: 3)));
}

// 仅允许测试 ZIP 的版本和摘要、预先限定的状态与检查说明。连接配置、日志、
// 请求号、任务号、签名、指纹和临时路径不参与导出。空间检查移除机器容量。
Json _preflight(ProjectStep step) {
  const known = {
    '目标目录': '已核对目标绑定',
    '写入权限': '目录权限检查通过，未试写文件',
    '可用空间': '内容峰值 1,320 字节（暂存阶段），已计入 ZIP 解压 619 字节',
    '当前文件': '与发布记录一致',
    '版本号': '未发现同名版本',
    'systemd': '未配置单元，不会重启服务',
    'HTTP 就绪检查': '当前实例返回 HTTP 2xx',
  };
  final checks = <Json>[];
  for (final row in step.checks) {
    final label = row['label'] as String;
    final detail = (row['detail'] as String)
        .replaceFirst(RegExp(r'^部署磁盘可用 [\d,]+ 字节，'), '');
    if (label == 'Python') {
      expect(detail, matches(RegExp(r'^Python 3\.\d{1,2}$')));
    } else {
      expect(detail, known[label]);
    }
    expect(row['state'], isIn(['ok', 'warn']));
    checks.add({'label': label, 'state': row['state'], 'detail': detail});
  }
  expect(step.before, 'v1');
  expect(step.runtime, 'http_ok');
  return {
    'current': step.before,
    'sha256': _digest(step.beforeSha),
    'runtime': step.runtime,
    'preflight': {'ready': step.state == StepState.ready, 'checks': checks},
  };
}

String _digest(String value) {
  expect(value, matches(RegExp(r'^[a-f0-9]{64}$')));
  return value;
}

Json _snapshot(Json state) {
  final Json entry = state['history'].first;
  expect(entry['action'], isIn(['deploy', 'rollback']));
  expect(entry['from'], isIn(['v1', 'v2']));
  expect(entry['version'], isIn(['v1', 'v2']));
  expect(entry['ok'], isA<bool>());
  if (entry['ok']) {
    expect(entry['verified'], 'http');
  } else {
    expect(entry['restored'], isTrue);
    expect(entry['error'], '服务未通过就绪检查，已恢复至 v1');
  }
  expect(state['current'], isIn(['v1', 'v2']));
  expect(state['previous'], isIn(['', 'v1', 'v2']));
  expect(state['runtime'], 'http_ok');
  return {
    'current': state['current'],
    'previous': state['previous'],
    'sha256': _digest(state['sha256']),
    'previousSha256':
        state['previous'] == '' ? '' : _digest(state['previousSha256']),
    'runtime': state['runtime'],
    'change': {
      for (final key in ['action', 'from', 'version', 'ok']) key: entry[key],
      'sha256': _digest(entry['sha256']),
      if (entry['ok'])
        'verified': entry['verified']
      else ...{'restored': entry['restored'], 'error': entry['error']},
    },
  };
}
