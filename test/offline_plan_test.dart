import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/offline_plan.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'widget_test.dart' show TestTransport;

class _SavePicker extends FilePicker {
  final File output;
  _SavePicker(this.output);
  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    bool lockParentWindow = false,
  }) async {
    expect(fileName, endsWith('.json'));
    return output.path;
  }
}

const _host = '2001:db8::1';
const _url = 'http://127.0.0.1:8100/live';
const _api = Service(
    name: 'api',
    user: 'release',
    host: _host,
    root: '~/应用/订单 接口',
    unit: 'api.service',
    healthUrl: _url,
    verifyVersion: true,
    template: 'jar',
    logFile: '/tmp/not-in-plan.log');
Service _web(
        {String host = _host,
        int port = 22,
        String user = 'release',
        String root = '~/应用/web',
        String url = '',
        bool strict = false,
        String unit = '',
        String alias = '',
        String template = 'static'}) =>
    Service(
        name: 'web',
        user: user,
        host: host,
        port: port,
        root: root,
        healthUrl: url,
        verifyVersion: strict,
        unit: unit,
        instanceName: alias,
        template: template);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DeckStore store;
  late Directory root;
  late File file;
  late TestTransport transport;
  late ProjectLink link;
  late ReleaseManifest manifest;
  late Project scopes;
  ProjectRun run(
      {Service? web,
      String? id,
      ReleaseManifest? release,
      Map<String, File>? files,
      List<Service>? services}) {
    final stage =
        scopes.stages.last.withServices(services ?? [_api, web ?? _web()]);
    return ProjectRun(
        project: scopes.withStages([scopes.stages.first, stage]),
        stage: stage,
        manifest: release ?? manifest,
        files: files ?? {'api': file, 'web': file},
        link: link,
        id: id);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('offline-plan-');
    file = await File('${root.path}/app.jar').writeAsString('fixture');
    SharedPreferences.setMockInitialValues({});
    store = DeckStore(await SharedPreferences.getInstance());
    transport = TestTransport();
    link = ProjectLink(
        store: store,
        transport: transport,
        auth: (_) async => fail('生成安装单不应请求凭据'),
        confirm: (_, __) async => fail('生成安装单不应申请主机信任'));
    const first = Stage('生产', site: '甲现场');
    scopes =
        const Project('订单系统', stages: [first]).withAdditionalSite(first, '乙现场');
    manifest = ReleaseManifest(
        project: scopes.name,
        projectId: scopes.id,
        version: 'r2',
        items: [
          await ReleaseItem.fromFile('web', 'v2', file,
              dependsOn: const ['api']),
          await ReleaseItem.fromFile('api', 'v3', file,
              template: 'jar', compatibility: '需要 JDK 17'),
        ]);
  });
  tearDown(() async {
    expect(transport.calls, isEmpty);
    link.dispose();
    await root.delete(recursive: true);
  });
  final invalid = throwsA(isA<FormatException>());
  test('同端点按依赖与实例顺序导出白名单，另存字节可核验，任务独立且不覆盖文件', () async {
    final task = run(services: [
      _web(alias: 'A'),
      _api,
      _web(alias: 'B', root: '~/应用/web-2')
    ]);
    await store.save(Deck(
        projects: [task.project], pins: {_api.pinKey: 'local-fingerprint'}));
    final plan = await OfflinePlan.fromRun(task);
    expect(plan.id, matches(RegExp(r'^[a-f0-9]{32}$')));
    expect(plan.id, isNot(task.id));
    expect((await OfflinePlan.fromRun(task)).id, isNot(plan.id));
    expect(plan.text, isNot(contains('local-fingerprint')));
    expect(plan.text, isNot(contains(_api.logFile)));
    expect(plan.text, isNot(contains(file.path)));
    expect(plan.text, isNot(contains(task.id)));
    expect(plan.text, isNot(contains('JDK')));
    final Json body = jsonDecode(plan.text);
    expect(body.keys, [
      'schema',
      'id',
      'project',
      'projectId',
      'stage',
      'stageId',
      'site',
      'siteId',
      'protected',
      'user',
      'address',
      'manifest',
      'plan',
      'steps'
    ]);
    expect(body['schema'], 'ReleaseDeck.offline.v1');
    expect(body['user'], 'release');
    expect(body['address'], '[2001:db8::1]:22');
    expect(body['site'], '乙现场');
    expect(body['stageId'], task.stage.id);
    expect(body['siteId'], task.stage.siteId);
    expect(body['protected'], true);
    expect(body['plan'], task.plan);
    expect(body['manifest'], task.manifest.digest);
    final steps = (body['steps'] as List).cast<Json>();
    expect(steps.map((s) => s['name']), ['api', 'web', 'web']);
    expect(steps.map((s) => s['target']),
        task.steps.map((s) => s.target.identity));
    expect(steps.first.keys, [
      'name',
      'instance',
      'instanceId',
      'target',
      'template',
      'root',
      'unit',
      'healthUrl',
      'verifyVersion'
    ]);
    expect(steps.first['verifyVersion'], true);
    expect(steps.last['verifyVersion'], false);
    expect(task.started, isFalse);
    expect(store.projectRecords, isEmpty);
    final output = File('${root.path}/安装单.json');
    await plan.save(output);
    final bytes = await output.readAsBytes();
    if (Platform.isLinux) expect((await output.stat()).mode & 0x1ff, 0x180);
    expect(bytes, utf8.encode(jsonEncode(body)));
    expect(sha256.convert(bytes).toString(), plan.sha256);
    await output.writeAsString('保留');
    await expectLater(plan.save(output), throwsA(isA<FileSystemException>()));
    expect(await output.readAsString(), '保留');
    if (!Platform.isWindows) {
      final alias = Link('${root.path}/alias.json');
      await alias.create(output.path);
      await expectLater(
          plan.save(File(alias.path)), throwsA(isA<FileSystemException>()));
      expect(await output.readAsString(), '保留');
      expect(await alias.exists(), isTrue);
    }
  });

  test('拒绝跨端点、危险目录和非本机健康检查，单元和目录不能冲突', () async {
    for (final web in [
      _web(host: 'b.test'),
      _web(port: 2222),
      _web(user: 'other'),
      _web(unit: '--bad'),
      _web(strict: true),
      _web(alias: 'secret=sample'),
      for (final path in [
        '/tmp/web',
        '~/web/',
        '~/x//a',
        '~/../app',
        '~/app/.',
        '~/ app',
        '~/app ',
        '~/a\nb',
        '~/a;echo',
        '~/a\u200bb',
        '~/.releasedeck-inbox/app',
        '~/a/.releasedeck-offline',
        '~/app\$x'
      ])
        _web(root: path),
      for (final url in [
        'https://127.0.0.1:8100',
        'http://localhost:1234',
        'http://root@127.0.0.1:8100',
        'http://127.0.0.1:0',
        'http://127.0.0.1:65536',
        '$_url/../x',
        '$_url/.',
        '$_url?token=a',
        '$_url#x',
        '$_url/%2F'
      ])
        _web(url: url),
    ]) {
      await expectLater(OfflinePlan.fromRun(run(web: web)), invalid,
          reason: web.toJson().toString());
    }
    for (final web in [
      _web(unit: 'api'),
      _web(root: '~/应用'),
      _web(root: '~/')
    ]) {
      expect(() => run(web: web), throwsA(isA<TransportFailure>()));
    }
    expect(
        (await OfflinePlan.fromRun(
                run(web: _web(url: 'http://127.0.0.1:65535'))))
            .id,
        isNotEmpty);
  });

  test('拒绝旧任务、名称不匹配、未知模板、超量实例与待核对目标', () async {
    await expectLater(OfflinePlan.fromRun(run(id: requestId())), invalid);
    final wrong = ReleaseManifest(
        project: '另一个项目',
        projectId: scopes.id,
        version: 'r2',
        items: manifest.items);
    await expectLater(OfflinePlan.fromRun(run(release: wrong)), invalid);
    final unsupported = ReleaseManifest(
        project: scopes.name,
        projectId: scopes.id,
        version: 'r2',
        items: [
          await ReleaseItem.fromFile('web', 'v2', file,
              template: 'unsupported'),
          manifest.items.last
        ]);
    await expectLater(
        OfflinePlan.fromRun(
            run(web: _web(template: 'unsupported'), release: unsupported)),
        invalid);
    final large = run(services: [
      _api,
      for (var i = 0; i < 128; i++) _web(alias: 'i$i', root: '~/i$i')
    ]);
    await expectLater(OfflinePlan.fromRun(large), invalid);
    final nested = [...List.filled(15, 'a' * 255), 'z' * 150].join('/');
    final oversized = run(services: [
      _api,
      for (var i = 0; i < 127; i++) _web(alias: 'i$i', root: '~/i$i/$nested')
    ]);
    await expectLater(
        OfflinePlan.fromRun(oversized),
        throwsA(isA<FormatException>()
            .having((e) => e.message, '大小限制', contains('512 KiB'))));
    final task = run();
    final plan = await OfflinePlan.fromRun(task);
    await store.save(Deck(projects: [task.project], pins: {_api.pinKey: 'pin'})
        .withReceipt(task.steps.last.target, requestId()));
    await expectLater(OfflinePlan.fromRun(task), invalid);
    await expectLater(plan.verify(task), invalid);
  });

  test('拒绝缺失、替换、符号链接制品，交付前重新计算 SHA-256', () async {
    await expectLater(OfflinePlan.fromRun(run(files: {'web': file})), invalid);
    final task = run();
    final plan = await OfflinePlan.fromRun(task);
    await file.writeAsString('changed');
    await expectLater(plan.verify(task), invalid);
    await expectLater(OfflinePlan.fromRun(task), invalid);
    await file.delete();
    await expectLater(OfflinePlan.fromRun(task), invalid);
    if (!Platform.isWindows) {
      final other =
          await File('${root.path}/other.jar').writeAsString('fixture');
      await Link(file.path).create(other.path);
      await expectLater(OfflinePlan.fromRun(task), invalid);
    }
  });

  test('打开安装单后即使目标仍同名，改账号、换目录或删除范围都必须重新确认', () async {
    final task = run();
    final project = task.project;
    await store.save(Deck(projects: [project]));
    final plan = await OfflinePlan.fromRun(task);
    for (final changed in [
      run(web: _web(user: 'other')).project,
      run(web: _web(root: '~/另一目录')).project,
      project.withStages([project.stages.first]),
    ]) {
      await store.save(Deck(projects: [changed]));
      await expectLater(plan.verify(task), invalid);
      await expectLater(OfflinePlan.fromRun(task), invalid);
    }
    await store.save(const Deck());
    await expectLater(plan.verify(task), invalid);
  });

  for (final save in [false, true]) {
    testWidgets(save ? '桌面另存 JSON 不覆盖原文件' : '窄屏核对完整现场和风险后才可复制安装单，不发 SSH',
        (t) async {
      final task = run();
      final bundle = (await t
          .runAsync(() => ReleaseBundle.fromFiles(manifest, task.files)))!;
      addTearDown(bundle.close);
      final output = File('${root.path}/export.json');
      final picker = FilePicker.platform;
      FilePicker.platform = _SavePicker(output);
      addTearDown(() => FilePicker.platform = picker);
      String? copied;
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
        return null;
      });
      addTearDown(() =>
          messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = save ? const Size(1280, 720) : const Size(390, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await store.save(Deck(projects: [task.project]));
      await t.pumpWidget(MaterialApp(
          home: ProjectPage(
              project: task.project,
              stage: task.stage,
              store: store,
              transport: transport,
              initialBundle: bundle)));
      await t.pumpAndSettle();
      Future<void> until(bool Function() ready) async {
        final clock = Stopwatch()..start();
        while (!ready()) {
          if (clock.elapsed.inSeconds > 12) fail('安装单操作超时');
          await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)));
          await t.pump(const Duration(milliseconds: 30));
        }
        await t.pump(const Duration(milliseconds: 400));
      }

      Future<void> open() async {
        final button = find.byKey(const ValueKey('batch.offline'));
        if (button.evaluate().isEmpty) {
          await t.tap(find.byKey(const ValueKey('batch.tools')));
          await t.pumpAndSettle();
        }
        await t.ensureVisible(button);
        await t.tap(button);
        await until(() => find.text('核对离线安装单').evaluate().isNotEmpty);
      }

      await open();
      for (final text in [
        '生产 · 乙现场',
        '部署账号  release',
        'Linux 单机',
        '订单 接口',
        'api.service',
        '需要 JDK 17',
        'X-Release-Version',
        '项目清单 SHA-256',
        '安装单 SHA-256',
        '独立离线任务号',
        'rollback-preview',
        'preflight',
        '.rdbundle'
      ]) {
        expect(find.textContaining(text, findRichText: true), findsWidgets);
      }
      expect(copied, isNull);
      expect(output.existsSync(), isFalse);
      final choice =
          find.byKey(ValueKey(save ? 'offline.save' : 'offline.copy'));
      if (!save) {
        // 用户核对期间本机配置改址，本次选择不能泄漏旧端点或沿用原确认。
        await store
            .save(Deck(projects: [run(web: _web(root: '~/新目录')).project]));
        await t.tap(choice);
        await until(() => find.textContaining('服务配置已变化').evaluate().isNotEmpty);
        expect(copied, isNull);
        await store.save(Deck(projects: [task.project]));
        await open();
      }
      await t.tap(choice);
      await t.pump();
      await until(
          () => find.byType(LinearProgressIndicator).evaluate().isEmpty);
      final result = save ? output.readAsStringSync() : copied!;
      expect(jsonDecode(result)['manifest'], manifest.digest);
      if (save) {
        expect(copied, isNull);
        await open();
        await t.tap(choice);
        await until(() => find.textContaining('原文件未覆盖').evaluate().isNotEmpty);
        expect(output.readAsStringSync(), result);
      }
      expect(store.projectRecords, isEmpty);
      expect(t.takeException(), isNull);
      await t.runAsync(bundle.close);
      await t.pumpWidget(const SizedBox.shrink());
    }, skip: save && !Platform.isWindows && !Platform.isLinux);
  }

  testWidgets('无包和已提交原任务均隐藏离线安装单', (t) async {
    final task = run();
    await store.save(Deck(projects: [task.project]));
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 920);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    Future<void> mount(ReleaseBundle? bundle) async {
      await t.pumpWidget(MaterialApp(
          home: ProjectPage(
              key: ValueKey(bundle),
              project: task.project,
              stage: task.stage,
              store: store,
              transport: transport,
              initialBundle: bundle)));
      await t.pumpAndSettle();
    }

    await mount(null);
    final button = find.byKey(const ValueKey('batch.offline'));
    expect(button, findsNothing);
    final bundle = (await t
        .runAsync(() => ReleaseBundle.fromFiles(manifest, task.files)))!;
    addTearDown(bundle.close);
    final record = ProjectRecord(
        task.id, task.stage.id, task.plan, manifest, DateTime.now());
    await store.saveProjectRecords([record.encode()]);
    await mount(bundle);
    await t.tap(find.byKey(const ValueKey('batch.tools')));
    await t.pumpAndSettle();
    expect(button, findsOneWidget);
    await t.ensureVisible(find.text(task.id));
    await t.tap(find.text(task.id));
    for (final _ in task.steps) {
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.text('连接服务器'), findsOneWidget);
      await t.tap(find.text('取消'));
    }
    await t.pumpAndSettle();
    expect(find.text('新建 r2 任务'), findsOneWidget);
    expect(button, findsNothing);
    await t.runAsync(bundle.close);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
