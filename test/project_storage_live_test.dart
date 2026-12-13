// Only the isolated loopback fixture is used. No disk is filled to force a
// failure: unusually large CI disks receive a clearly recorded downward-only
// test cap on the real read-only preflight receipt.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart' hide StepState;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/project_plan_view.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'loopback.dart';

const _mib = 1024 * 1024, _largeMiB = 51200, _smallMiB = 256;
Json _copy(Json value) => jsonDecode(jsonEncode(value)) as Json;

class _Exchange {
  _Exchange(this.request, this.upload, this.original, this.returned);
  final Json request;
  final bool upload;
  final Json original, returned;
}

class _StorageTransport extends SshTransport {
  final exchanges = <_Exchange>[];
  final caps = <Json>[];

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
    expect(host, '127.0.0.1', reason: '仅允许本次独立临时账号的回环 SSH');
    final command = _copy(request);
    final response = await super.run(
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
    final original = _copy(response);
    // A normal CI machine may genuinely have more than 50 GiB available. Only
    // lower reported availability in that case; preserve real commands, runner
    // checks, identities, HTTP health, artifact metadata and all write results.
    if (command['action'] == 'status' &&
        command['preflight'] == true &&
        command['storageReserveBytes'] == _largeMiB * _mib) {
      final report = response['preflight'];
      final storage = report is Json ? report['storage'] : null;
      if (storage is Json) {
        for (final field in ['targetFree', 'inboxFree']) {
          final actual = storage[field];
          if (actual is int && actual >= _largeMiB * _mib) {
            storage[field] = 512 * _mib;
            caps.add({
              'field': field,
              'actualFreeBytes': actual,
              'testCapBytes': storage[field],
              'downwardOnly': true,
            });
          }
        }
      }
    }
    exchanges
        .add(_Exchange(command, localPath != null, original, _copy(response)));
    return response;
  }

  List<_Exchange> get preflights => [
        for (final call in exchanges)
          if (call.request['action'] == 'status' &&
              call.request['preflight'] == true)
            call
      ];
}

Finder _id(String key) => find.byKey(ValueKey(key));

Future<void> _until(WidgetTester t, String step, bool Function() ready) async {
  final clock = Stopwatch()..start();
  while (!ready()) {
    if (clock.elapsed > const Duration(seconds: 85)) {
      fail('空间预检真实回环等待$step超时；请核对隔离工作目录容量和本机核心。');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await t.pump(const Duration(milliseconds: 50));
    expect(t.takeException(), isNull);
  }
  await t.pump(const Duration(milliseconds: 180));
}

Future<void> _tap(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder);
  await t.pump(const Duration(milliseconds: 80));
  await t.tap(finder);
  await t.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final render = Platform.environment['RELEASEDECK_CAPTURE_STORAGE'] == '1';
  if (render) setUpAll(loadFonts);
  test('实际上传连接的只读复核拒绝过期修订和超过实盘余量的请求，未创建收件箱', () async {
    final node = await startProjectNode(python!, 'api', true);
    final service = node.service;
    expect(service.host, '127.0.0.1');
    final stage = Stage('测试', services: [service]);
    final target = Target(Project('批次验收', stages: [stage]), stage, service);
    final inbox = Directory('${node.site.home.path}/.releasedeck-inbox');
    expect(inbox.existsSync(), isFalse);
    final file = File('test/fixtures/site-v1.zip');
    final item = await ReleaseItem.fromFile('api', 'v1', file);
    var dispatched = false, uploading = false;
    Future<Json> send(Json req, {bool write = false}) =>
        const SshTransport().run(
            host: service.host,
            port: service.port,
            user: service.user,
            password: node.ssh['password'],
            verify: (fp) async => fp == node.ssh['fingerprint'],
            request: req,
            localPath: write ? file.path : null,
            expectedSha256: write ? item.sha256 : null,
            progress: (_) => uploading = true,
            onDispatch: write
                ? () {
                    dispatched = true;
                    throw const TransportFailure('不允许实际派发');
                  }
                : null);
    final status = await send(target.command('status', version: 'v1')
      ..addAll({
        'preflight': true,
        'artifactKind': 'zip',
        'artifactBytes': item.size,
        'expandedBytes': 619,
        'artifactSha256': item.sha256
      }));
    expect(status['ok'], isTrue);
    expect(status['preflight']['ready'], isTrue);
    expect(status['current'], '');
    final free = status['preflight']['storage']['targetFree'] as int;
    const highest = 1 << 40;
    for (final stale in [true, if (free < highest ~/ 2) false]) {
      final req = target.command('deploy',
          version: 'v1',
          file: item.fileName,
          expectedRevision: stale ? 'b' * 32 : status['revision'])
        ..['batch'] = {'id': 'a' * 32, 'manifest': 'f' * 64, 'index': 0}
        ..['storageReserveBytes'] = stale ? 1 : highest
        ..['artifactBytes'] = item.size
        ..['expandedBytes'] = 619;
      await expectLater(
          send(req, write: true),
          throwsA(isA<TransportFailure>().having((e) => e.message, '原因',
              contains(stale ? '上传前目标状态' : '上传前复核未通过'))));
      expect(dispatched, isFalse);
      expect(uploading, isFalse);
      expect(inbox.existsSync(), isFalse);
      final after = await send(target.command('status'));
      expect(after['current'], '');
      expect(after['history'], isEmpty);
      expect(after['revision'], status['revision']);
      stdout.writeln(jsonEncode({
        'uploadGuard': stale ? 'revision' : 'reserve',
        'availableBytes': free,
        'progress': uploading,
        'dispatch': dispatched,
        'inboxCreated': inbox.existsSync()
      }));
    }
  }, skip: python == null, timeout: const Timeout(Duration(minutes: 2)));
  testWidgets('空间预检真实回环 · 双节点余量阻断、重新预检、发布及高门槛回退', (t) async {
    t.view.physicalSize = const Size(1440, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final transport = _StorageTransport();
    late final Map<String, ProjectNode> nodes;
    late final Project project;
    late final ReleaseBundle bundle;
    final baseline = <String, Json>{};

    Future<Json> inspect(ProjectNode node, {bool seed = false}) {
      final service = node.service;
      expect(service.host, '127.0.0.1');
      final target = Target(project, project.stages.single, service);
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
          localPath: seed ? 'test/fixtures/site-v1.zip' : null);
    }

    await t.runAsync(() async {
      nodes = {
        for (final name in ['api', 'web'])
          name: await startProjectNode(python!, name, true)
      };
      expect(nodes['api']!.site.home.path, isNot(nodes['web']!.site.home.path));
      expect(nodes['api']!.ssh['fingerprint'],
          isNot(nodes['web']!.ssh['fingerprint']));
      project = Project('批次验收', stages: [
        Stage('测试', services: [for (final node in nodes.values) node.service])
      ]);
      for (final entry in nodes.entries) {
        final seed = await inspect(entry.value, seed: true);
        expect(seed['ok'], isTrue, reason: seed['error']);
        final status = await inspect(entry.value);
        expect(status['ok'], isTrue, reason: status['error']);
        expect(status['current'], 'v1');
        expect(status['runtime'], 'version_ok');
        expect(status['history'], hasLength(1));
        expect(await entry.value.site.page(), contains('<h1>v1</h1>'));
        baseline[entry.key] = _copy(status);
      }
      final file = File('test/fixtures/site-v2.zip');
      final manifest = ReleaseManifest(
          project: project.name,
          projectId: project.id,
          version: 'v2',
          items: [
            await ReleaseItem.fromFile('api', 'v2', file),
            await ReleaseItem.fromFile('web', 'v2', file,
                dependsOn: const ['api'])
          ]);
      bundle =
          await ReleaseBundle.fromFiles(manifest, {'api': file, 'web': file});
    });
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await store.save(Deck(projects: [
      project
    ], pins: {
      for (final node in nodes.values)
        node.service.pinKey: node.ssh['fingerprint']
    }));
    Future<void> reserve(int mib) => store.savePreferences(Preferences(
        autoCheck: false, theme: ThemeMode.light, storageReserveMiB: mib));
    await reserve(_largeMiB);
    final saved = store.load();
    final selected = saved.projects.single;
    final screen = GlobalKey();
    await t.pumpWidget(RepaintBoundary(
        key: screen,
        child:
            ReleaseDeck(store: store, initial: saved, transport: transport)));
    await t.pumpAndSettle();
    Navigator.of(t.element(find.byType(Dashboard))).push(
        MaterialPageRoute<void>(
            builder: (_) => ProjectPage(
                project: selected,
                stage: selected.stages.single,
                store: store,
                transport: transport,
                initialBundle: bundle)));
    await t.pumpAndSettle();
    final task = t.widget<ProjectActionBar>(find.byType(ProjectActionBar)).run;
    ProjectRun run() => task;
    bool deployEnabled() =>
        t.widget<FilledButton>(_id('batch.deploy')).onPressed != null;
    expect(transport.exchanges, isEmpty);
    expect(deployEnabled(), isFalse);

    await _tap(t, _id('batch.check'));
    for (final node in nodes.values) {
      final dialog = find.ancestor(
          of: find.text(node.service.endpoint),
          matching: find.byType(AlertDialog));
      final password = find.descendant(
          of: dialog,
          matching:
              find.byWidgetPredicate((w) => w is TextField && w.obscureText));
      await _until(t, '独立账号主动认证', () => password.evaluate().isNotEmpty);
      await t.enterText(password, node.ssh['password']);
      await _tap(t, find.descendant(of: dialog, matching: find.text('连接')));
    }
    await _until(
        t,
        '50 GiB 门槛阻断',
        () =>
            transport.preflights.length == 2 &&
            !run().active &&
            run().preflightElapsed != null);
    await t.pumpAndSettle();
    final blocked = transport.preflights.toList();
    expect(run().filesVerified, isTrue);
    expect(run().ready, isFalse, reason: '50 GiB 门槛必须真正阻断；不能把通过的检查当成失败截图。');
    expect(run().steps.map((s) => s.state), everyElement(StepState.failed));
    expect(deployEnabled(), isFalse);
    expect(run().steps.map((s) => s.detail).join(' '), contains('缺口'));
    expect(_id('batch.storageSummary'), findsOneWidget);
    expect(
        find.descendant(
            of: _id('batch.storageSummary'),
            matching: find.textContaining('缺口'),
            matchRoot: true),
        findsWidgets);
    final available = <int>[];
    for (final call in blocked) {
      expect(call.request['storageReserveBytes'], _largeMiB * _mib);
      expect(call.upload, isFalse);
      final original = call.original['preflight'] as Json;
      final returned = call.returned['preflight'] as Json;
      expect(original['ready'], isTrue, reason: '真实远端基础容量与其他检查应通过；只有本机批次余量阻断。');
      expect(original['storageReserveBytes'], _largeMiB * _mib);
      expect(returned['storageReserveBytes'], _largeMiB * _mib);
      final raw = original['storage'];
      expect(raw, isA<Json>(), reason: '隔离目录基础容量/权限不足，未取得真实磁盘报告；请腾出空间后再验收。');
      final disk = raw as Json;
      for (final key in ['targetFree', 'inboxFree']) {
        expect(disk[key], isA<int>());
        available.add(disk[key] as int);
        expect(
            (returned['storage'] as Json)[key], lessThanOrEqualTo(disk[key]));
        expect((returned['storage'] as Json)[key], lessThan(_largeMiB * _mib),
            reason: '实际可用量或明确向下测试上限必须确实低于门槛。');
      }
    }
    expect(transport.exchanges.where((c) => c.upload), isEmpty);
    expect(store.projectRecords, isEmpty);
    expect(store.load().receipts, isEmpty);
    await t.runAsync(() async {
      for (final entry in nodes.entries) {
        final status = await inspect(entry.value);
        expect(status['history'], baseline[entry.key]!['history']);
        expect(status['current'], 'v1');
        expect(status['runtime'], 'version_ok');
        expect(await entry.value.site.page(), contains('<h1>v1</h1>'));
        final inbox =
            Directory('${entry.value.site.home.path}/.releasedeck-inbox');
        expect(
            inbox.listSync().where((f) => f.path.endsWith('.part')), isEmpty);
      }
    });
    stdout.writeln(jsonEncode({
      'storageLive': 'blocked',
      'actualMinimumFreeBytes': available.reduce(min),
      'reserveMiB': _largeMiB,
      'capacityClamp': transport.caps,
      'uploaded': false
    }));
    await t.ensureVisible(_id('batch.storageSummary'));
    await t.pumpAndSettle();
    if (render) await capture(t, screen, 'storage-live-blocked');

    // Do not invent capacity on a nearly full runner. The normal 256 MiB path
    // is preferred; if it cannot fit the real ZIP staging peak, use default 0
    // and explicitly report that this host did not validate a 256 MiB margin.
    final peak = run()
        .steps
        .map(
            (s) => max(s.item.size * 2, s.item.size + s.archive!.expandedBytes))
        .reduce(max);
    final minimum = available.reduce(min);
    final small = minimum >= _smallMiB * _mib + peak + _mib ? _smallMiB : 0;
    stdout.writeln(jsonEncode({
      'storageLive': 'ready-policy',
      'actualMinimumFreeBytes': minimum,
      'reserveMiB': small,
      'defaultZeroFallback': small == 0,
      if (small == 0) 'reason': '实际容量不足以承诺 256 MiB 加制品峰值，使用默认门槛；未提高报告容量。'
    }));
    await reserve(small);
    await _tap(t, _id('batch.check'));
    await _until(
        t,
        '降低门槛后真实双节点预检',
        () =>
            transport.preflights.length == 4 &&
            !run().active &&
            run().preflightElapsed != null);
    await t.pumpAndSettle();
    expect(run().ready, isTrue,
        reason: '实际隔离目录基础容量不足或余量变化：'
            '${run().steps.map((s) => s.detail).join(' / ')}');
    expect(run().steps.map((s) => s.state), everyElement(StepState.ready));
    expect(deployEnabled(), isTrue);
    expect(_id('batch.storageSummary'), findsOneWidget);
    for (final call in transport.preflights.skip(2)) {
      expect((call.original['preflight'] as Json)['ready'], isTrue);
      expect(call.returned, call.original, reason: '小额或默认门槛必须使用未经修改的真实回执。');
      if (small == 0) {
        expect(call.request.containsKey('storageReserveBytes'), isFalse);
      } else {
        expect(call.request['storageReserveBytes'], small * _mib);
        expect((call.original['preflight'] as Json)['storageReserveBytes'],
            small * _mib);
      }
      expect(call.upload, isFalse);
    }
    expect(transport.exchanges.where((c) => c.upload), isEmpty);
    await t.ensureVisible(_id('batch.storageSummary'));
    await t.pumpAndSettle();
    if (render) await capture(t, screen, 'storage-live-ready');

    await _tap(t, _id('batch.storageDetails'));
    await t.pumpAndSettle();
    expect(find.text('逐项核对磁盘余量'), findsOneWidget);
    expect(find.textContaining('峰值时预计剩余'), findsNWidgets(2));
    if (render) await capture(t, screen, 'storage-live-details');
    await _tap(t, find.widgetWithText(TextButton, '关闭'));
    await t.pumpAndSettle();
    await _tap(t, _id('batch.deploy'));
    await _until(t, '明确发布确认', () => _id('batch.confirm').evaluate().isNotEmpty);
    if (small != 0) expect(find.textContaining('每卷最低余量'), findsOneWidget);
    await _tap(t, _id('batch.confirm'));
    await _until(
        t,
        '两节点 v2 真实写入与 HTTP 版本核验',
        () =>
            !run().active &&
            run().steps.every((s) => s.state == StepState.changed));
    await t.pumpAndSettle();
    final deploys = transport.exchanges
        .where((c) => c.request['action'] == 'deploy')
        .toList();
    expect(deploys, hasLength(2));
    for (final call in deploys) {
      expect(call.upload, isTrue);
      expect(call.returned['ok'], isTrue);
      expect(call.request['batch'], isA<Json>());
      if (small == 0) {
        expect(call.request.containsKey('storageReserveBytes'), isFalse);
      } else {
        expect(call.request['storageReserveBytes'], small * _mib);
      }
    }
    await t.runAsync(() async {
      for (final node in nodes.values) {
        final status = await inspect(node);
        expect(status['current'], 'v2');
        expect(status['runtime'], 'version_ok');
        expect(status['history'], hasLength(2));
        expect(
            status['history'][0]['batch']['manifest'], bundle.manifest.digest);
        expect(await node.site.page(), contains('<h1>v2</h1>'));
      }
    });

    // Recovery must remain available even if a user raises the extra safety
    // margin after deploying. Rollback still performs its original safeguards.
    await reserve(_largeMiB);
    expect(run().canRollback, isTrue);
    await _tap(t, find.text('回退已切换实例'));
    await _until(t, '明确回退确认', () => _id('batch.confirm').evaluate().isNotEmpty);
    expect(
        transport.exchanges.where((c) => c.request['verifyRollback'] == true),
        hasLength(2));
    expect(transport.exchanges.where((c) => c.request['action'] == 'rollback'),
        isEmpty);
    expect(t.getTopLeft(_id('batch.rollback.target.1')).dy,
        lessThan(t.getTopLeft(_id('batch.rollback.target.0')).dy));
    if (render) await capture(t, screen, 'rollback-live-order');
    await _tap(t, _id('batch.confirm'));
    await _until(
        t,
        '高门槛下仍可回退两节点',
        () =>
            !run().active &&
            run().steps.every((s) => s.state == StepState.rolledBack));
    await t.pumpAndSettle();
    final rollbacks = transport.exchanges
        .where((c) => c.request['action'] == 'rollback')
        .toList();
    expect(rollbacks, hasLength(2));
    final reviews = transport.exchanges
        .takeWhile((c) => c.request['action'] != 'rollback')
        .where((c) => c.request['verifyRollback'] == true);
    expect(reviews, hasLength(4));
    for (final c in reviews) {
      expect(c.request['action'], 'status');
      expect(c.original['rollbackReview']['version'], 'v1');
      expect(c.original['rollbackReview']['revision'], c.original['revision']);
      expect(
          c.original['rollbackReview']['sha256'], c.original['previousSha256']);
    }
    for (final call in rollbacks) {
      expect(call.upload, isFalse);
      expect(call.returned['ok'], isTrue);
      expect(call.request.containsKey('storageReserveBytes'), isFalse);
    }
    expect(rollbacks.map((e) => e.request['batch']['index']), [1, 0]);
    expect(store.preferences().storageReserveMiB, _largeMiB);
    expect(store.load().receipts, isEmpty);
    await t.runAsync(() async {
      for (final entry in nodes.entries) {
        final status = await inspect(entry.value);
        expect(status['current'], 'v1');
        expect(status['runtime'], 'version_ok');
        expect(status['sha256'], baseline[entry.key]!['sha256']);
        expect(status['history'], hasLength(3));
        expect(status['history'][0]['action'], 'rollback');
        expect(
            status['history'][0]['batch']['manifest'], bundle.manifest.digest);
        expect(await entry.value.site.page(), contains('<h1>v1</h1>'));
      }
    });
    expect(t.takeException(), isNull);
    stdout.writeln(jsonEncode({
      'storageLive': 'restored',
      'deployReserveMiB': small,
      'deployed': deploys.length,
      'rollbackReserveMiB': _largeMiB,
      'rollbackOrder':
          rollbacks.map((e) => e.request['batch']['index']).toList(),
      'runtime': 'version_ok',
      'restoredSha256': true,
      'manifest': bundle.manifest.digest
    }));
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: python == null, timeout: const Timeout(Duration(minutes: 5)));
}
