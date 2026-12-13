import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/service_form.dart';
import 'package:shared_preferences/shared_preferences.dart';

const service =
    Service(name: 'API', host: 'host.test', user: 'ops', root: '~/api');
const stage = Stage('开发', services: [service]);
const project = Project('订单', stages: [stage]);
const legacy = {
  'schema': 1,
  'projects': [
    {
      'name': '订单',
      'stages': [
        {
          'name': '开发',
          'protected': false,
          'services': [
            {
              'name': 'API',
              'host': 'host.test',
              'user': 'ops',
              'root': '~/api',
              'port': 22,
              'unit': '',
              'healthUrl': '',
              'logFile': ''
            }
          ]
        },
        {
          'name': '生产',
          'protected': true,
          'services': [
            {
              'name': 'API',
              'host': 'prod.test',
              'user': 'ops',
              'root': '~/api',
              'port': 22,
              'unit': '',
              'healthUrl': '',
              'logFile': ''
            }
          ]
        }
      ]
    }
  ],
  'pins': {'host.test:22': 'pin'}
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('const 兼容且同名跨环境逻辑 ID 一致，旧远端标识完全不变', () {
    const other =
        Service(name: 'API', host: 'other.test', user: 'ops', root: '~/other');
    expect(project.id, matches(RegExp(r'^[0-9a-f]{64}$')));
    expect(stage.id, matches(RegExp(r'^[0-9a-f]{64}$')));
    expect(service.id, other.id);
    expect(service.instanceId, isNot(other.instanceId));
    final expected =
        sha256.convert(utf8.encode(jsonEncode(['订单', '开发', 'API']))).toString();
    expect(const Target(project, stage, service).identity, expected);
    expect(service.instanceName, '');
    expect(service.template, 'static');
    expect(stage.site, '');
    expect(stage.siteId, '');
  });

  test('旧配置迁移持久化所有 ID、远端绑定与待核对编号，重启读取不变', () async {
    const target = Target(project, stage, service);
    final raw = {
      ...legacy,
      'receipts': {target.receiptKey('pin'): 'a' * 32}
    };
    SharedPreferences.setMockInitialValues({'releaseDeck.v1': jsonEncode(raw)});
    final store = DeckStore(await SharedPreferences.getInstance());
    final loaded = store.load();
    final before = loaded.targets.toList();
    expect(before.first.identity, target.identity);
    expect(loaded.receiptFor(before.first), 'a' * 32);
    expect(before.first.service.id, before.last.service.id);
    expect(
        before.first.service.instanceId, isNot(before.last.service.instanceId));
    await store.save(loaded);
    final saved = jsonDecode((await SharedPreferences.getInstance())
        .getString('releaseDeck.v1')!) as Json;
    final savedProject = saved['projects'][0] as Json;
    expect(savedProject['id'], loaded.projects.single.id);
    expect(savedProject['stages'][0]['id'], before.first.stage.id);
    expect(savedProject['stages'][0]['services'][0]['targetIdentity'],
        target.identity);
    final restarted = DeckStore(await SharedPreferences.getInstance()).load();
    expect(restarted.targets.map((t) => t.identity),
        before.map((t) => t.identity));
    expect(restarted.targets.map((t) => t.service.instanceId),
        before.map((t) => t.service.instanceId));
    expect(restarted.receiptFor(restarted.targets.first), 'a' * 32);
  });

  test('现场显示名修改保留 ID 与目标，清空现场时移除 siteId', () {
    final first = stage.withSite('客户甲');
    final renamed = first.withSite('客户甲新名称');
    expect(first.id, stage.id);
    expect(renamed.id, stage.id);
    expect(renamed.siteId, first.siteId);
    expect(Target(project, renamed, service).identity,
        const Target(project, stage, service).identity);
    expect(renamed.withSite('').siteId, '');
    expect(renamed.withServices([service]).siteId, first.siteId);
  });

  test('冻结后的项目/环境/实例改显示名不会串用其他远端绑定', () {
    final parsed = Deck.parse(jsonEncode(legacy));
    final old = parsed.targets.first;
    final renamedService = Service(
        name: 'API新名称',
        id: old.service.id,
        instanceId: old.service.instanceId,
        instanceName: '主节点',
        targetIdentity: old.service.targetIdentity,
        host: old.service.host,
        user: old.service.user,
        root: old.service.root);
    final renamedStage =
        Stage('新环境名', id: old.stage.id, services: [renamedService]);
    final renamedProject =
        Project('项目显示名', id: old.project.id, stages: [renamedStage]);
    final renamed = Target(renamedProject, renamedStage, renamedService);
    expect(renamed.identity, old.identity);
    expect(renamed.receiptKey('pin'), old.receiptKey('pin'));
    expect(
        Deck.parse(jsonEncode(Deck(projects: [renamedProject])))
            .targets
            .single
            .identity,
        old.identity);
  });

  test('同名具名实例目标独立，部署类型和自定义逻辑 ID 可读回', () {
    const added = Service(
        name: 'API',
        host: 'second.test',
        user: 'ops',
        root: '~/api',
        instanceName: '副节点',
        template: 'quarkus');
    final next = stage.withServices([service, added]);
    final nextProject = project.withStages([next]);
    final deck = Deck.parse(jsonEncode(Deck(projects: [nextProject])));
    final targets = deck.targets.toList();
    expect(targets.first.service.id, targets.last.service.id);
    expect(targets.first.identity, isNot(targets.last.identity));
    expect(targets.last.service.template, 'quarkus');
    expect(targets.last.caption, contains('副节点'));
    final custom = {...service.toJson(), 'id': 'c' * 32};
    final definition = {
      'name': '自定义',
      'stages': [
        {
          'name': '测试',
          'services': [custom]
        },
        {
          'name': '生产',
          'services': [
            {...service.toJson()..remove('id'), 'host': 'prod.test'}
          ]
        }
      ]
    };
    final migrated = Project.fromJson(definition);
    expect(migrated.stages.first.services.single.id, 'c' * 32);
    expect(migrated.stages.last.services.single.id, 'c' * 32);
    expect(() => Service.fromJson({...service.toJson(), 'id': 'bad'}),
        throwsFormatException);
    expect(
        () =>
            Service.fromJson({...service.toJson(), 'template': 'run-command'}),
        throwsFormatException);
  });

  Future<void> open(WidgetTester tester, ValueChanged<Service?> result,
      {Service? original}) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () async => result(await editService(
                        context, const Deck(projects: [project]), stage,
                        original: original,
                        template: original == null ? service : null)),
                    child: const Text('打开'))))));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester, String key, String value) async {
    final field = find.byKey(ValueKey('service.$key'));
    await tester.ensureVisible(field);
    await tester.enterText(field, value);
    await tester.pumpAndSettle();
  }

  testWidgets('同环境同名服务填写实例名后可添加，依旧拦截目录冲突', (tester) async {
    Service? saved;
    await open(tester, (value) => saved = value);
    await enter(tester, 'root', '~/second');
    await tester.tap(find.text('保存服务'));
    await tester.pumpAndSettle();
    expect(find.text('名称已存在'), findsOneWidget);
    await enter(tester, 'instanceName', '副节点');
    await enter(tester, 'root', '~/api/child');
    await tester.tap(find.text('保存服务'));
    await tester.pumpAndSettle();
    expect(find.textContaining('目录或服务单元'), findsOneWidget);
    await enter(tester, 'root', '~/second');
    await tester.tap(find.text('保存服务'));
    await tester.pumpAndSettle();
    expect(saved?.id, service.id);
    expect(saved?.instanceName, '副节点');
    expect(saved?.instanceId, isNot(service.instanceId));
  });

  testWidgets('编辑旧实例别名保留原目标及实例 ID', (tester) async {
    Service? saved;
    await open(tester, (value) => saved = value, original: service);
    await enter(tester, 'instanceName', '主节点');
    await tester.tap(find.text('保存服务'));
    await tester.pumpAndSettle();
    expect(saved?.id, service.id);
    expect(saved?.instanceId, service.instanceId);
    expect(Target(project, stage, saved!).identity,
        const Target(project, stage, service).identity);
  });
}
