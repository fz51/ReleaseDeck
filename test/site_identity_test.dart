import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _service = Service(
    name: 'api', host: 'first.example', user: 'deploy', root: '~/apps/api');
const _stage = Stage('生产', services: [_service]);
const _project = Project('订单', stages: [_stage]);

Deck _roundtrip(Project project) =>
    Deck.parse(jsonEncode(Deck(projects: [project])));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('旧环境与现场改名保持原目标、目录、范围和 schema1', () {
    final original = _roundtrip(_project).projects.single;
    final stage = original.stages.single;
    final old = Target(original, stage, stage.services.single);
    final expected =
        sha256.convert(utf8.encode(jsonEncode(['订单', '生产', 'api']))).toString();
    expect(stage.environmentId, stage.id);
    expect(stage.displayName, '生产');
    expect(old.identity, expected);
    final renamed = original.withSiteName(stage, '客户甲');
    final changed = renamed.stages.single;
    expect(changed.id, stage.id);
    expect(changed.environmentId, stage.id);
    expect(changed.siteId, isNotEmpty);
    expect(changed.displayName, '生产 · 客户甲');
    expect(identical(changed.services, stage.services), isTrue);
    expect(Target(renamed, changed, changed.services.single).identity,
        old.identity);
    expect(Target(renamed, changed, changed.services.single).caption,
        '订单 / 生产 · 客户甲 / api');
    expect(Deck(projects: [renamed]).toJson()['schema'], 1);
    final cleared = renamed.withSiteName(changed, '').stages.single;
    expect(cleared.id, stage.id);
    expect(cleared.siteId, '');
    expect(cleared.displayName, '生产');
    expect(cleared.services.single.root, _service.root);
  });

  test('同环境追加空现场使用独立随机范围并继承保护，不复制服务', () {
    final changed = _project.withAdditionalSite(_stage, '西区');
    final extra = changed.stages.last;
    expect(extra.name, _stage.name);
    expect(extra.environmentId, _stage.id);
    expect(extra.id, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(extra.id, isNot(_stage.id));
    expect(extra.siteId, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(extra.site, '西区');
    expect(extra.protected, isTrue);
    expect(extra.services, isEmpty);
    expect(changed.stages.first, same(_stage));
    final again = _project.withAdditionalSite(_stage, '西区');
    expect(again.stages.last.id, isNot(extra.id));
    expect(
        changed.stages.last.withServices([_service]).environmentId, _stage.id);
    expect(changed.stages.last.withSite('新名称').environmentId, _stage.id);
    // 来源对象不能降低项目内的保护配置。
    final source = Stage(_stage.name, id: _stage.id, protected: false);
    expect(
        changed.withAdditionalSite(source, '南区').stages.last.protected, isTrue);
  });

  test('新增范围首次目标独立，旧绑定和待核对记录不跨现场复用', () {
    final initial = _roundtrip(_project).projects.single;
    final old = initial.stages.single;
    var changed = initial.withAdditionalSite(old, '西区');
    const second = Service(
        name: 'api',
        host: 'second.example',
        user: 'deploy',
        root: '~/apps/api');
    final extra = changed.stages.last.withServices([second]);
    changed = changed.withStages([old, extra]);
    final targets = Deck(projects: [changed]).targets.toList();
    expect(targets.last.identity, isNot(targets.first.identity));
    final pinned = Deck(projects: [
      changed
    ], pins: {
      targets.first.service.pinKey: 'first-pin',
      targets.last.service.pinKey: 'second-pin'
    }).withReceipt(targets.first, 'a' * 32);
    expect(pinned.receiptFor(targets.last), isNull);
    final copy = Deck.parse(jsonEncode(pinned));
    expect(copy.targets.map((t) => t.identity), targets.map((t) => t.identity));
    expect(copy.receiptFor(copy.targets.first), 'a' * 32);
    expect(copy.receiptFor(copy.targets.last), isNull);
    expect(copy.toJson()['schema'], 2);
    expect(copy.projects.single.stages.last.environmentId, old.id);
    expect(copy.projects.single.stages.last.siteId, extra.siteId);
    final renamed = copy.projects.single
        .withSiteName(copy.projects.single.stages.last, '西区新名称');
    expect(
        Deck(projects: [renamed]).targets.last.identity, targets.last.identity);
  });

  test('同现场跨环境复用标识，统一改名且保留所有部署范围与服务', () {
    const initial = Project('客户项目', stages: [Stage('测试'), Stage('生产')]);
    var project = initial.withAdditionalSite(initial.stages.first, '西区');
    project = project.withAdditionalSite(project.stages[1], '西区');
    final sites = project.stages.where((s) => s.site == '西区').toList();
    expect(sites, hasLength(2));
    expect(sites.first.siteId, sites.last.siteId);
    expect(sites.first.environmentId, isNot(sites.last.environmentId));
    final before = project.stages.map((s) => s.id).toList();
    final renamed = project.withSiteName(sites.first, '西区客户');
    expect(renamed.stages.map((s) => s.id), before);
    expect(renamed.stages.where((s) => s.site == '西区客户'), hasLength(2));
    expect(renamed.stages.last.siteId, sites.first.siteId);
    expect(() => project.withSiteName(sites.first, ''), throwsFormatException);
    expect(() => project.withSiteName(sites.last, ''), throwsFormatException);
    expect(
        () => project.withSiteName(project.stages.last, '西区'), returnsNormally);
    expect(() => project.withAdditionalSite(sites.first, '西区'),
        throwsFormatException);
  });

  test('原始范围命名可关联另一个环境的现场，但共享后不能清空', () {
    const initial = Project('客户项目', stages: [Stage('测试'), Stage('生产')]);
    var project = initial.withSiteName(initial.stages.first, '东区');
    project = project.withSiteName(project.stages.last, '东区');
    expect(project.stages.first.siteId, project.stages.last.siteId);
    expect(Deck(projects: [project]).toJson()['schema'], 1);
    expect(() => project.withSiteName(project.stages.first, ''),
        throwsFormatException);
    final renamed = project.withSiteName(project.stages.last, '客户东区');
    expect(renamed.stages.every((s) => s.site == '客户东区'), isTrue);
  });

  test('拒绝重复、不安全、失效来源及冲突改名，不允许清空额外现场', () {
    var project = _project.withAdditionalSite(_stage, 'East');
    project = project.withAdditionalSite(_stage, 'West');
    for (final name in [
      '',
      'east',
      '../x',
      'a/b',
      'x\u202ey',
      'x\u0000y',
      'x\ny',
      '\u0085East',
      String.fromCharCode(0xd800),
      'token=secret',
      '.',
      '..'
    ]) {
      expect(
          () => project.withAdditionalSite(_stage, name), throwsFormatException,
          reason: name);
      expect(() => project.withSiteName(project.stages.last, name),
          throwsFormatException,
          reason: name);
    }
    expect(() => project.withAdditionalSite(const Stage('不存在'), '新现场'),
        throwsFormatException);
    expect(() => project.withSiteName(project.stages.last, ''),
        throwsFormatException);
    expect(() => project.withSiteName(project.stages.last, 'east'),
        throwsFormatException);
    expect(project.stages[1].site, 'East');
  });

  test('多现场需 schema2，拒绝降级、悬空分组、重复现场和保护变化', () {
    const first = Stage('验收', protected: true);
    final project =
        const Project('客户', stages: [first]).withAdditionalSite(first, '西区');
    final Json valid = jsonDecode(jsonEncode(Deck(projects: [project])));
    expect(valid['schema'], 2);
    for (final mutate in <void Function(Json)>[
      (j) => j['schema'] = 1,
      (j) => (j['projects'][0]['stages'] as List).removeAt(0),
      (j) => j['projects'][0]['stages'][1]['environmentId'] = 'e' * 32,
      (j) => j['projects'][0]['stages'][1]['protected'] = false,
      (j) => j['projects'][0]['stages'][1]['site'] = '',
      (j) => j['projects'][0]['stages'][1]['siteId'] = '',
      (j) => j['projects'][0]['stages'][1]['id'] = first.id,
      (j) => j['projects'][0]['stages'][1]['name'] = '另一个环境',
      (j) => j['projects'][0]['stages'][1].remove('environmentId'),
      (j) => (j['projects'][0]['stages'] as List)
          .add({...j['projects'][0]['stages'][1], 'id': 'f' * 32}),
    ]) {
      final Json changed = jsonDecode(jsonEncode(valid));
      mutate(changed);
      expect(() => Deck.parse(jsonEncode(changed)), throwsFormatException);
    }
    final Json old = jsonDecode(jsonEncode(const Deck(projects: [_project])));
    old['schema'] = 2;
    expect(() => Deck.parse(jsonEncode(old)), throwsFormatException);
  });

  test('保存前拒绝悬空环境与重复远端绑定，原配置不受影响', () async {
    SharedPreferences.setMockInitialValues({});
    final disk = await SharedPreferences.getInstance();
    final store = DeckStore(disk);
    await store.save(const Deck(projects: [_project]));
    final saved = disk.getString('releaseDeck.v1');
    final project = store.load().projects.single;
    final extra = project.withAdditionalSite(project.stages.single, '客户甲');
    await expectLater(
        store.save(Deck(projects: [
          extra.withStages([extra.stages.last])
        ])),
        throwsFormatException);
    final copiedBinding = extra.withStages([
      extra.stages.first,
      extra.stages.last.withServices(extra.stages.first.services),
    ]);
    await expectLater(
        store.save(Deck(projects: [copiedBinding])), throwsFormatException);
    expect(disk.getString('releaseDeck.v1'), saved);
    expect(store.load().projects.single.stages, hasLength(1));
  });
}
