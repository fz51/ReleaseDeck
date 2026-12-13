import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_library.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:releasedeck/workspace_exchange.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'loopback.dart';

Future<DeckStore> _blankDevice() async {
  SharedPreferences.setMockInitialValues({});
  final store = DeckStore(await SharedPreferences.getInstance());
  expect(store.load().projects, isEmpty);
  expect(store.load().pins, isEmpty);
  expect(store.load().receipts, isEmpty);
  expect(store.projectRecords, isEmpty);
  return store;
}

Future<String> _digest(File file) async =>
    (await sha256.bind(file.openRead()).single).toString();

// 每份文件单独配对。不使用发现广播，收方确认来源、文件名、长度和原始摘要后才接收。
Future<File> _transfer(File file, Directory destination) async {
  final tx = DirectTransfer(), rx = DirectTransfer();
  addTearDown(tx.cancel);
  addTearDown(rx.cancel);
  final hash = await _digest(file);
  final size = await file.length();
  final code =
      await rx.listen(InternetAddress.loopbackIPv4, accept: (offer) async {
    if (offer.peer != '127.0.0.1' ||
        offer.name != file.uri.pathSegments.last ||
        offer.size != size ||
        offer.sha256 != hash) return null;
    return destination;
  });
  expect(code.startsWith('RD1-'), isTrue);
  await tx.send(code, file);
  final copy = await rx.received;
  expect(copy.parent.path, destination.path);
  expect(await _digest(copy), hash);
  return copy;
}

Future<ReleaseBundle> _release(Project project, String version) async {
  final file = File('test/fixtures/site-$version.zip');
  final manifest = ReleaseManifest(
    project: project.name,
    projectId: project.id,
    version: version,
    items: [
      await ReleaseItem.fromFile('api', version, file),
      await ReleaseItem.fromFile('web', version, file,
          dependsOn: const ['api']),
    ],
  );
  final bundle =
      await ReleaseBundle.fromFiles(manifest, {'api': file, 'web': file});
  addTearDown(bundle.close);
  return bundle;
}

Future<ReleaseBundle> _reopen(Directory root, Project project) async {
  final library = ReleaseLibrary(root: root);
  final entry = (await library.entries(project)).single;
  expect(entry.missing, isFalse);
  final bundle = await library.open(entry);
  addTearDown(bundle.close);
  return bundle;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('空白设备迁移双机配置，经私密 RD1 收包并从独立版本库接力、核实、逆序回退', () async {
    final nodes = {
      'api': await startProjectNode(python!, 'api', true),
      'web': await startProjectNode(python, 'web', true),
    };
    final source = await _blankDevice();
    final stage = Stage('测试', site: '回环现场', services: [
      for (final node in nodes.values) node.service,
    ]);
    final project = Project('批次验收', stages: [stage]);
    await source.save(Deck(projects: [project]));

    ProjectLink connect(DeckStore store, Set<String> trusted,
        {required bool useKey}) {
      final link = ProjectLink(
        store: store,
        transport: const SshTransport(),
        auth: (s) async {
          final node = nodes[s.name]!;
          // 即使导入的数据意外改变，也绝不访问本测试之外的地址。
          if (s.host != '127.0.0.1' || s.port != node.service.port) {
            fail('迁移端点不属于本次回环试验');
          }
          return useKey
              ? Auth('', privateKey: node.ssh['privateKey'])
              : Auth(node.ssh['password']);
        },
        confirm: (s, fp) async {
          if (fp != nodes[s.name]!.ssh['fingerprint']) return false;
          trusted.add(s.name);
          return true;
        },
      );
      addTearDown(link.dispose);
      return link;
    }

    final originalTrust = <String>{};
    final original = connect(source, originalTrust, useKey: false);
    final v1 = await _release(project, 'v1');
    final first = ProjectRun(
        project: project,
        stage: stage,
        manifest: v1.manifest,
        files: v1.files,
        link: original);
    await first.preflight();
    expect(first.ready, isTrue);
    await first.deploy();
    expect(first.steps.every((s) => s.state == StepState.changed && s.healthy),
        isTrue);
    expect(originalTrust, {'api', 'web'});

    final sourceLibrary = Directory('${(await newHome()).path}/versions');
    final v2 = await _release(project, 'v2');
    await ReleaseLibrary(root: sourceLibrary).save(v2);
    await v2.close();
    final saved = await _reopen(sourceLibrary, project);
    final outbox = await newHome();
    final package = File('${outbox.path}/v2.rdbundle');
    await ReleaseBundle.write(package, saved.manifest, saved.files);
    late ProjectRun start;
    start = ProjectRun(
        project: project,
        stage: stage,
        manifest: saved.manifest,
        files: saved.files,
        link: original,
        changed: () {
          if (!start.stopping && start.steps.first.state == StepState.changed) {
            start.stopAfterCurrent();
          }
        });
    await start.preflight();
    expect(start.ready, isTrue);
    await start.deploy();
    expect(start.steps.map((s) => s.state),
        [StepState.changed, StepState.waiting]);
    final handoff = start.resumeCode!;
    await saved.close();
    original.dispose();

    // 原端已存在信任和任务记录，迁移时仅显式授权连接字段。接力码经独立渠道交接。
    final exchange = WorkspaceExchange.export(source.load().projects,
        includeConnections: true);
    for (final node in nodes.values) {
      for (final secret in [
        node.ssh['password'],
        node.ssh['fingerprint'],
        'PRIVATE KEY',
        node.service.logFile,
        handoff,
        start.id
      ]) {
        expect(exchange.text.contains(secret), isFalse);
      }
    }
    final config = File('${outbox.path}/workspace.json');
    await config.writeAsString(exchange.text);
    final recipient = await _blankDevice();
    final inbox = await newHome();
    final receivedConfig = await _transfer(config, inbox);
    final preview = WorkspaceExchange.preview(
        await WorkspaceExchange.read(receivedConfig), recipient);
    expect(preview.code, exchange.code);
    expect(recipient.load().projects, isEmpty);
    await preview.apply(recipient);
    final imported = recipient.load().projects.single;
    expect(imported.id, project.id);
    expect(imported.stages.single.site, stage.site);
    expect(
        imported.stages.single.services
            .every((s) => s.logFile.isEmpty && s.verifyVersion),
        isTrue);
    expect(recipient.load().pins, isEmpty);
    expect(recipient.projectRecords, isEmpty);

    final received = await _transfer(package, inbox);
    final importedBundle = await ReleaseBundle.open(received);
    addTearDown(importedBundle.close);
    expect(importedBundle.manifest.digest, v2.manifest.digest);
    final localLibrary = Directory('${(await newHome()).path}/versions');
    await ReleaseLibrary(root: localLibrary).save(importedBundle);
    await importedBundle.close();
    await received.delete();
    final local = await _reopen(localLibrary, imported);
    expect(local.manifest.digest, v2.manifest.digest);
    for (final item in v2.manifest.items) {
      expect(await _digest(local.files[item.name]!), item.sha256);
    }

    final newTrust = <String>{};
    final parts = handoff.split('.');
    final next = ProjectRun(
      project: imported,
      stage: imported.stages.single,
      manifest: local.manifest,
      files: local.files,
      link: connect(recipient, newTrust, useKey: true),
      id: parts[0],
      expectedPlan: parts[1],
    );
    await next.reconcile();
    expect(
        next.steps.map((s) => s.state), [StepState.changed, StepState.absent]);
    expect(newTrust, {'api', 'web'});
    expect(next.canResume, isFalse);
    await next.preflightResume(handoff);
    expect(next.canResume, isTrue);
    await next.resume();
    await next.reconcile();
    expect(next.steps.every((s) => s.state == StepState.changed && s.healthy),
        isTrue);
    expect(next.canRollback, isTrue);
    await next.rollback();
    await next.reconcile();
    expect(next.steps.map((s) => s.state), everyElement(StepState.rolledBack));
    expect(recipient.load().receipts, isEmpty);
    for (final step in next.steps) {
      final state =
          await next.link.send(step.target, step.target.command('status'));
      final history = state['history'] as List;
      expect(history, hasLength(3));
      expect(history[1]['requestId'],
          start.requestFor(start.steps[step.index], 'deploy'));
      expect(history[0]['requestId'], next.requestFor(step, 'rollback'));
      expect(history[0]['batch'], history[1]['batch']);
      expect(history[0]['verified'], 'http_version');
      expect(state['runtime'], 'version_ok');
      expect(state['sha256'], v1.manifest.ordered[step.index].sha256);
      expect(state['previousSha256'], step.item.sha256);
      expect(await nodes[step.item.name]!.site.page(), contains('<h1>v1</h1>'));
    }
  },
      skip: python == null ? '需要 RELEASEDECK_SSH_TEST_PYTHON' : false,
      timeout: const Timeout(Duration(minutes: 2)));
}
