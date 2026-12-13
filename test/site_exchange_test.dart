import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/workspace_exchange.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _first = Service(
    name: 'api',
    host: 'east.example',
    user: 'deploy',
    root: '~/apps/api',
    targetIdentity:
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
const _second = Service(
    name: 'api', host: 'west.example', user: 'deploy', root: '~/apps/api');

Project _project() {
  const first = Stage('验收', site: '东区', protected: true, services: [_first]);
  var project = const Project('客户', stages: [first, Stage('生产')])
      .withAdditionalSite(first, '西区');
  project = project.withStages([
    project.stages[0],
    project.stages[1],
    project.stages[2].withServices([_second])
  ]);
  return project.withAdditionalSite(project.stages[1], '西区');
}

String _edit(String source, void Function(Json, List) change) {
  final Json raw = jsonDecode(source);
  change(raw, raw['projects'][0]['stages']);
  raw.remove('sha256');
  raw['sha256'] = sha256.convert(utf8.encode(jsonEncode(raw))).toString();
  return const JsonEncoder.withIndent('  ').convert(raw);
}

Future<DeckStore> _store() async {
  SharedPreferences.setMockInitialValues({});
  return DeckStore(await SharedPreferences.getInstance());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DeckStore destination;
  setUp(() async => destination = await _store());

  test('旧单范围清单保持 v1 且省略新字段，仍能完整迁移', () async {
    const project = Project('旧客户', stages: [
      Stage('生产', services: [_first])
    ]);
    final outgoing =
        WorkspaceExchange.export([project], includeConnections: true);
    expect(jsonDecode(outgoing.text)['format'], 'ReleaseDeck.workspace.v1');
    expect(outgoing.text, isNot(contains('environmentId')));
    final preview = WorkspaceExchange.preview(outgoing.text, destination);
    await preview.apply(destination);
    final loaded = destination.load();
    expect(loaded.toJson()['schema'], 1);
    expect(loaded.targets.single.identity, _first.targetIdentity);
    expect(loaded.projects.single.stages.single.protected, isTrue);
  });

  test('多现场 v2 迁移保留分组、范围、服务身份和保护，不含本机信任', () async {
    final project = _project();
    final before = Deck(projects: [project]);
    final outgoing =
        WorkspaceExchange.export([project], includeConnections: true);
    expect(jsonDecode(outgoing.text)['format'], 'ReleaseDeck.workspace.v2');
    expect(outgoing.text, contains('environmentId'));
    final preview = WorkspaceExchange.preview(outgoing.text, destination);
    await preview.apply(destination);
    final after = destination.load();
    expect(after.toJson()['schema'], 2);
    expect(after.pins, isEmpty);
    expect(after.receipts, isEmpty);
    final stages = after.projects.single.stages;
    expect(stages.map((s) => s.id), project.stages.map((s) => s.id));
    expect(stages.map((s) => s.environmentId),
        project.stages.map((s) => s.environmentId));
    expect(stages.map((s) => s.siteId), project.stages.map((s) => s.siteId));
    expect(stages.every((s) => s.protected), isTrue);
    expect(after.targets.map((t) => t.identity),
        before.targets.map((t) => t.identity));
    expect(after.targets.first.identity, _first.targetIdentity);
    expect(after.targets.last.identity, isNot(_first.targetIdentity));
    final restarted =
        WorkspaceExchange.export(after.projects, includeConnections: true);
    expect(restarted.text, outgoing.text);
    expect(stages.last.services, isEmpty);
  });

  test('审阅清单仍脱敏且携带现场关系，不能作为迁移导入', () {
    final review = WorkspaceExchange.export([_project()]);
    expect(jsonDecode(review.text)['format'], 'ReleaseDeck.workspace.v2');
    expect(review.text, contains('environmentId'));
    expect(review.text, contains('西区'));
    expect(review.text, isNot(contains('west.example')));
    expect(() => WorkspaceExchange.preview(review.text, destination),
        throwsFormatException);
  });

  test('重算摘要也无法降版本、复制现场、复用目标或降低保护', () {
    final source =
        WorkspaceExchange.export([_project()], includeConnections: true).text;
    for (final mutate in <void Function(Json, List)>[
      (j, s) => j['format'] = 'ReleaseDeck.workspace.v1',
      (j, s) => s[2].remove('environmentId'),
      (j, s) => s[2]['environmentId'] = s[1]['id'],
      (j, s) => s[2]['environmentId'] = 'e' * 32,
      (j, s) => s[2]['site'] = s[0]['site'],
      (j, s) => s[2]['siteId'] = s[0]['siteId'],
      (j, s) => s[3]['siteId'] = 'e' * 32,
      (j, s) => s[2]['protected'] = false,
      (j, s) => s[3]['protected'] = false,
      (j, s) => s[2]['services'][0]['targetIdentity'] =
          s[0]['services'][0]['targetIdentity'],
      (j, s) =>
          s[2]['services'][0]['instanceId'] = s[0]['services'][0]['instanceId'],
      (j, s) => s.removeAt(0),
      (j, s) => s.add({...s[2], 'id': 'f' * 32, 'services': []}),
    ]) {
      expect(
          () => WorkspaceExchange.preview(_edit(source, mutate), destination),
          throwsFormatException);
    }
    expect(destination.load().projects, isEmpty);
  });

  test('迁移前再次核对配置，不能覆盖同项目或共享远端目标', () async {
    final project = _project();
    final outgoing =
        WorkspaceExchange.export([project], includeConnections: true);
    final preview = WorkspaceExchange.preview(outgoing.text, destination);
    await destination.save(const Deck(projects: [
      Project('本机已有', stages: [
        Stage('测试', services: [_first])
      ])
    ]));
    await expectLater(preview.apply(destination), throwsFormatException);
    expect(destination.load().projects.single.name, '本机已有');
  });
}
