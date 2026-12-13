import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/transport.dart';
import 'package:releasedeck/workspace_exchange.dart';
import 'package:shared_preferences/shared_preferences.dart';

final first = Service(
    name: 'api',
    instanceName: 'A',
    host: 'east.example',
    user: 'deploy',
    root: '~/apps/api',
    id: '1' * 32,
    instanceId: '2' * 32,
    targetIdentity: '3' * 64,
    template: 'jar',
    port: 2222,
    unit: 'api.service',
    healthUrl: 'https://127.0.0.1:9090/check',
    verifyVersion: true,
    logFile: '/private/log/path');
final second = Service(
    name: 'api',
    instanceName: 'B',
    host: '2001:db8::2',
    user: 'deploy',
    root: '/opt/后端 A',
    id: '1' * 32,
    instanceId: '4' * 32,
    template: 'jar');
final project = Project('商品', id: 'a' * 32, stages: [
  Stage('生产',
      id: 'b' * 32, site: '东区', siteId: 'c' * 32, services: [second, first]),
  const Stage('开发'),
]);
String get exported =>
    WorkspaceExchange.export([project], includeConnections: true).text;

String edit(void Function(Json project, Json stage, Json a, Json b) change) {
  final Json raw = jsonDecode(exported);
  final Json p = raw['projects'][0];
  final Json stage = p['stages'][0];
  change(p, stage, stage['services'][1], stage['services'][0]);
  raw.remove('sha256');
  raw['sha256'] = sha256.convert(utf8.encode(jsonEncode(raw))).toString();
  return const JsonEncoder.withIndent('  ').convert(raw);
}

Future<DeckStore> store([Map<String, Object> initial = const {}]) async {
  SharedPreferences.setMockInitialValues(initial);
  return DeckStore(await SharedPreferences.getInstance());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DeckStore destination;
  setUp(() async {
    destination = await store();
  });

  test('默认仅供脱敏审阅，迁移仅包含允许的连接配置', () {
    final review = WorkspaceExchange.export([project]);
    expect(review.text, contains('东区'));
    for (final value in [
      'east.example',
      'deploy',
      '"port"',
      '~/apps',
      'api.service',
      '127.0.0.1',
      '2001:db8',
      'logFile',
      '/private'
    ]) {
      expect(review.text, isNot(contains(value)));
    }
    expect(() => WorkspaceExchange.preview(review.text, destination),
        throwsFormatException);
    for (final value in [
      'logFile',
      '/private',
      'pins',
      'receipts',
      'password',
      'privateKey',
      'session',
      'artifact'
    ]) {
      expect(exported, isNot(contains(value)));
    }
    expect(exported, contains('east.example'));
  });

  test('迁移保留受保护环境、现场、实例、旧目录绑定，原计划和任务请求编号保持一致', () async {
    final from = await store();
    final saved = Deck(
            projects: [project], pins: {first.pinKey: 'trusted-only-here'})
        .withReceipt(Target(project, project.stages.first, first), '7' * 32);
    await from.save(saved);
    final original = from.load().projects.single;
    final outgoing =
        WorkspaceExchange.export([original], includeConnections: true);
    expect(outgoing.text, isNot(contains('trusted-only-here')));
    expect(outgoing.text, isNot(contains('7' * 32)));
    final value = WorkspaceExchange.preview(
        outgoing.text.replaceAll('\n', '\r\n'), destination);
    expect(value.code, outgoing.code);
    expect(destination.load().projects, isEmpty);
    await value.apply(destination);
    final received = destination.load();
    expect(received.pins, isEmpty);
    expect(received.receipts, isEmpty);
    final copy = received.projects.single;
    expect(copy.id, original.id);
    expect(copy.stages.first.id, original.stages.first.id);
    expect(copy.stages.first.protected, isTrue);
    expect(copy.stages.first.siteId, original.stages.first.siteId);
    expect(copy.stages.first.services.last.verifyVersion, isTrue);
    expect(copy.stages.first.services.last.logFile, isEmpty);
    expect(
        copy.stages.first.services.last.targetIdentity, first.targetIdentity);
    final plan = ReleaseManifest(
        project: project.name,
        projectId: project.id,
        version: 'r7',
        items: [
          ReleaseItem(
              name: 'api',
              template: 'jar',
              fileName: 'api.jar',
              size: 12,
              sha256: 'e' * 64,
              version: 'v3')
        ]);
    ProjectRun run(Project p, DeckStore deck, {String? expected}) {
      final link = ProjectLink(
          store: deck,
          transport: const SshTransport(),
          auth: (_) async => throw StateError('unexpected connection'),
          confirm: (_, __) async => throw StateError('unexpected trust'));
      addTearDown(link.dispose);
      return ProjectRun(
          project: p,
          stage: p.stages.first,
          manifest: plan,
          files: const {},
          link: link,
          id: '8' * 32,
          expectedPlan: expected);
    }

    final before = run(original, from);
    final after = run(copy, destination, expected: before.plan);
    expect(after.plan, before.plan);
    expect(after.steps.map((s) => after.requestFor(s, 'deploy')),
        before.steps.map((s) => before.requestFor(s, 'deploy')));
    expect(after.steps.every((s) => after.link.pin(s.target) == null), isTrue);
  });

  test('拒绝原文修改、重复键、错误类型、伪造凭据及已重算摘要的恶意参数', () {
    for (final text in [
      exported.replaceFirst('east.example', 'evil.example'),
      exported.replaceFirst('{', '{"mode":"transfer",'),
      '[]',
      '{bad JSON',
      'x' * (1024 * 1024 + 1),
      for (final patch in <Json>[
        {'root': '../../etc'},
        {'root': '~/x/../y'},
        {'root': '/'},
        {'root': '/tmp;id'},
        {'root': '/var/%2e%2e/test'},
        {'root': '/a\\b'},
        {'root': '/home/deploy'},
        {'unit': '--force'},
        {'unit': 'api && id'},
        {'host': 'host:8888'},
        {'host': '127.0.0.999'},
        {'host': 'a b'},
        {'user': 'x@y'},
        {'port': 0},
        {'port': 65536},
        {'port': '22'},
        {'port': null},
        {'name': 'x\u202ey'},
        {'healthUrl': 'http://user:password@server/x'},
        {'healthUrl': 'http://server/../x'},
        {'healthUrl': 'http://server/x?token=secret'},
        {'healthUrl': 'file:///etc'},
        {'healthUrl': 'http://host:65536/path'},
        {'healthUrl': ''},
        {'verifyVersion': 'true'},
        {'privateKey': 'private'},
        {'password': 'secret'},
        {'logFile': '/etc/passwd'},
        {'targetIdentity': 'broken'},
        {'id': '../bad'},
        {'template': 'exec'},
        {'instanceId': ''},
      ])
        edit((p, s, a, b) => a.addAll(patch)),
      edit((p, s, a, b) => s['protected'] = false),
      edit((p, s, a, b) => p['pins'] = {'east.example': 'pin'}),
    ]) {
      expect(() => WorkspaceExchange.preview(text, destination),
          throwsFormatException);
    }
    expect(destination.load().projects, isEmpty);
  });

  test('名称、标识、系统服务和目录冲突均阻止整份导入', () {
    for (final text in [
      edit((p, s, a, b) => b['targetIdentity'] = a['targetIdentity']),
      edit((p, s, a, b) => b['instanceId'] = a['instanceId']),
      edit((p, s, a, b) => b['instanceName'] = 'a'),
      edit((p, s, a, b) => b['id'] = 'c' * 32),
      edit((p, s, a, b) => b['name'] = 'worker'),
      edit((p, s, a, b) => p['stages'][1]['id'] = s['id']),
      edit((p, s, a, b) =>
          p['stages'][1].addAll({'site': '另一个现场', 'siteId': s['siteId']})),
      edit((p, s, a, b) => b.addAll({
            'host': 'EAST.example',
            'port': 2222,
            'root': '/home/deploy/apps/api/child'
          })),
      edit((p, s, a, b) =>
          b.addAll({'host': 'east.example', 'port': 2222, 'unit': 'api'})),
    ]) {
      expect(() => WorkspaceExchange.preview(text, destination),
          throwsFormatException);
    }
  });

  test('提交前重核最新存储，保留既有本机信任和待核对记录，拒绝复用指纹', () async {
    final preview = WorkspaceExchange.preview(exported, destination);
    await destination.save(Deck(projects: [Project('同一项目', id: project.id)]));
    await expectLater(preview.apply(destination), throwsFormatException);
    expect(destination.load().projects.single.name, '同一项目');
    await destination.save(const Deck(projects: [Project('商品')]));
    await expectLater(preview.apply(destination), throwsFormatException);
    await destination.save(Deck(pins: {first.pinKey: 'alreadyTrusted'}));
    await expectLater(preview.apply(destination), throwsFormatException);
    // 同一台设备上清除项目指纹，再由独立连接信任。第二次 setMockInitialValues
    // 会替换全局存储，导致后续 reload 从另一台模拟设备取到错误的指纹。
    await destination.save(const Deck());
    final preferences = await SharedPreferences.getInstance();
    final servers = ServerRepository(preferences);
    await servers.trust(first.pinKey, 'pin');
    expect(() => WorkspaceExchange.preview(exported, destination),
        throwsFormatException);
    const existing = Project('已有项目', stages: [
      Stage('验收', services: [
        Service(
            name: 'site',
            host: 'other.example',
            user: 'guest',
            root: '/srv/site')
      ])
    ]);
    const old = Deck(projects: [existing], pins: {'other.example:22': 'local'});
    final withPending = old.withReceipt(old.targets.single, '3' * 32);
    await destination.save(withPending);
    await preferences.reload();
    await expectLater(preview.apply(destination), throwsFormatException);
    expect(destination.load().receipts, withPending.receipts);
    expect(destination.load().pins, withPending.pins);
    await servers.forget(first.pinKey);
    await preferences.reload();
    await preview.apply(destination);
    final combined = destination.load();
    expect(combined.projects.map((p) => p.name), ['已有项目', '商品']);
    expect(combined.pins, withPending.pins);
    expect(combined.receipts, withPending.receipts);
    await expectLater(preview.apply(destination), throwsFormatException);
  });

  test('选择清单文件时拒绝超限、空文件和目录', () async {
    final dir = await Directory.systemTemp.createTemp('workspace-');
    addTearDown(() => dir.delete(recursive: true));
    final file = await File('${dir.path}/config.json').create();
    await expectLater(WorkspaceExchange.read(file), throwsFormatException);
    await expectLater(
        WorkspaceExchange.read(File(dir.path)), throwsFormatException);
    await file.writeAsString('x' * (1024 * 1024 + 1));
    await expectLater(WorkspaceExchange.read(file), throwsFormatException);
    await file.writeAsString(exported);
    expect(await WorkspaceExchange.read(file), exported);
  });
}
