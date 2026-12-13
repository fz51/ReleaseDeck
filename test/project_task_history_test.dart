import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/project_task_history.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/server_bookmarks.dart';

import 'project_task_history_fixtures.dart';

class _CountingStore extends DeckStore {
  _CountingStore(HistoryFixture f) : super(f.preferences);
  int loads = 0;
  @override
  Deck load() {
    loads++;
    return super.load();
  }
}

void main() {
  late HistoryFixture f;
  setUp(() async {
    f = await HistoryFixture.create();
    addTearDown(f.link.dispose);
  });

  test('待核实批次不持久化预检快照，旧版残留的成功观察也不能出现在交接报告中', () async {
    await f.task('f' * 32,
        current: 'v9.7', states: [StepState.unknown, StepState.sending]);
    const key = ProjectTaskHistoryStore.key;
    final doc = jsonDecode(f.preferences.getString(key)!);
    final saved = (doc['rows'].single['items'] as Map).values;
    expect(saved, hasLength(2));
    for (final entry in saved) {
      expect(entry['healthy'], isFalse);
      expect(entry['version'], isNull);
      entry['healthy'] = true;
      entry['version'] = 'v9.7';
    }
    await f.preferences.setString(key, jsonEncode(doc));
    final view = await f.history.load(f.store, f.project, f.link);
    final task = view.entries.single;
    for (final item in task.instances) {
      expect(item.pending, isTrue);
      expect(item.healthy, isFalse);
      expect(item.version, isNull);
    }
    final handoff = projectTaskHandoff(
        [for (final item in task.instances) (task, item)],
        total: 2, now: DateTime.utc(2026));
    expect(handoff, isNot(contains('v9.7')));
  });

  test('跨批次渲染按快照核对，配置解析次数不随任务和实例数增长', () async {
    for (var i = 0; i < 12; i++) {
      await f.task(i.toRadixString(16).padLeft(32, '0'), stage: i % 2);
    }
    final store = _CountingStore(f);
    final view = await f.history.load(store, f.project, f.link);
    expect(view.entries, hasLength(12));
    final all = view.entries.expand((e) => e.instances).toList();
    expect(all, hasLength(18));
    expect(all.every((i) => i.trustKey != null && i.state == StepState.changed),
        isTrue);
    expect(store.loads, lessThanOrEqualTo(3));
    final pinKey = f.project.stages.first.services.first.pinKey;
    await f.preferences.setString(
        'releaseDeck.serverPins.v1', jsonEncode({pinKey: 'other-pin'}));
    final after = await f.history.load(store, f.project, f.link);
    final visible = after.entries
        .expand((e) => e.instances)
        .where((i) => i.trustKey != null)
        .toList();
    expect(visible, hasLength(6));
    expect(store.loads, lessThanOrEqualTo(6));
  });

  test('只记录白名单观察，跨批次失败/待核实可检索且不会持久化主机目录日志和恢复证明', () async {
    await f.task('a' * 32, states: [StepState.failed, StepState.unknown]);
    await f.task('b' * 32,
        version: 'v3', states: [StepState.changed, StepState.waiting]);
    final view = await f.history.load(f.store, f.project, f.link);
    expect(view.entries.length, 2);
    expect(view.entries.where((e) => e.failed).single.record.id, 'a' * 32);
    expect(view.entries.where((e) => e.pending).single.record.id, 'a' * 32);
    final raw = f.preferences.getString(ProjectTaskHistoryStore.key)!;
    for (final secret in [
      'PRIVATE-HOST',
      'PRIVATE-USER',
      'PRIVATE-ROOT',
      'PRIVATE-PIN',
      'PRIVATE-LOG',
      'PRIVATE-RECOVERY',
      'password',
      'API',
      '实例'
    ]) {
      expect(raw, isNot(contains(secret)));
    }
    final rows = [
      for (final entry in view.entries)
        for (final item in entry.instances) (entry, item)
    ];
    final report =
        projectTaskHandoff(rows, total: rows.length, now: DateTime.utc(2026));
    for (final secret in [
      'PRIVATE',
      '订单平台',
      '生产',
      '实例 A',
      'API',
      '~/',
      'password',
      'fixture-value'
    ]) {
      expect(report, isNot(contains(secret)));
    }
    expect(report, contains('上次失败'));
    expect(report, contains('上次待核实'));
    expect(report, contains('不授予发布、回退或续发权限'));
    expect(report, contains('仅文件核验'));
    expect(f.transport.calls, isEmpty);
  });

  test('任意版本与本机名称不能通过摘要泄露；编号不会随筛选重排', () async {
    await f.task('a' * 32, version: 'PRIVATE-TOKEN', current: 'vault.internal');
    final view = await f.history.load(f.store, f.project, f.link);
    final entry = view.entries.single;
    expect(entry.instances.every((item) => item.hidden && item.version == null),
        isTrue);
    final report = projectTaskHandoff([(entry, entry.instances.last)],
        total: 2, now: DateTime.utc(2026));
    expect(report, contains('实例 #02'));
    expect(report, contains('版本已隐藏'));
    expect(report, isNot(contains('PRIVATE-TOKEN')));
    expect(report, isNot(contains('vault.internal')));
    expect(historyVersion('v2\n'), isNull);
    expect(historyVersion('10.0.0.1'), isNull);
    expect(historyVersion('v2.1.0'), 'v2.1.0');
  });

  test('本批回执压过旧成功；其他批次回执不会误归属给本批', () async {
    final a = await f.task('a' * 32);
    await f.task('b' * 32, version: 'v3');
    final target = a.steps.first.target;
    await f.store.save(f.store
        .load()
        .withReceipt(target, a.requestFor(a.steps.first, 'deploy')));
    final view = await f.history.load(f.store, f.project, f.link);
    final first =
        view.entries.singleWhere((e) => e.record.id == a.id).instances.first;
    final other =
        view.entries.singleWhere((e) => e.record.id != a.id).instances.first;
    expect(first.ownPending, isTrue);
    expect(first.label, '本批待核对');
    expect(other.ownPending, isFalse);
    expect(other.otherPending, isTrue);
    expect(other.pending, isFalse);
    final report = projectTaskHandoff(
        [for (final e in view.entries) (e, e.instances.first)],
        total: 4, now: DateTime.utc(2026));
    expect(report, contains('其他任务待核对'));
    expect(report, isNot(contains(a.requestFor(a.steps.first, 'deploy'))));
  });

  test('撤销并重新信任同一指纹也不复用旧观察，不能按服务名绑定新目标', () async {
    await f.task('a' * 32, current: 'v9.9');
    final endpoint = f.project.stages.first.services.first.pinKey;
    await f.store.save(f.store.load().withPin(endpoint, null));
    await f.store.save(f.store.load().withPin(endpoint, 'PRIVATE-PIN'));
    final view = await f.history.load(f.store, f.project, f.link);
    expect(
        view.entries.single.instances
            .every((item) => item.state == null && item.version == null),
        isTrue);
    final report = projectTaskHandoff([
      for (final e in view.entries)
        for (final i in e.instances) (e, i)
    ], total: 2, now: DateTime.utc(2026));
    expect(report, isNot(contains('v9.9')));
    final original = f.project.stages.first;
    final s = original.services.first;
    final updated = f.project.withStages([
      original.withServices([
        Service(
            name: s.name,
            instanceName: s.instanceName,
            id: s.id,
            instanceId: s.instanceId,
            host: 'new-host.test',
            user: s.user,
            root: s.root),
        original.services.last,
      ]),
      f.project.stages.last
    ]);
    await f.store.save(f.store.load().withProjects([updated]));
    final changed =
        await f.history.load(f.store, f.store.load().projects.single, f.link);
    expect(changed.entries.single.compatible, isFalse);
    expect(changed.entries.single.instances, isEmpty);
  });

  test('损坏与重复任务不提供选择入口；清单或计划变化不串用旧结果', () async {
    await f.task('a' * 32);
    final record = f.store.projectRecords.single;
    await f.store.saveProjectRecords([record, record]);
    expect((await f.history.load(f.store, f.project, f.link)).entries, isEmpty);
    await f.store.saveProjectRecords([record]);
    final row = jsonDecode(record) as Map<String, dynamic>;
    row['plan'] = 'f' * 64;
    await f.store.saveProjectRecords([jsonEncode(row)]);
    final view = await f.history.load(f.store, f.project, f.link);
    expect(view.entries.single.compatible, isFalse);
    expect(view.entries.single.instances, isEmpty);
    await f.preferences
        .setString(ProjectTaskHistoryStore.key, '{"schema":1,"PRIVATE":"bad"}');
    final raw = f.preferences.getString(ProjectTaskHistoryStore.key);
    await expectLater(
        f.history.load(f.store, f.project, f.link), throwsFormatException);
    expect(f.preferences.getString(ProjectTaskHistoryStore.key), raw);
  });

  test('删除项目抹除观察并阻断同ID恢复的旧索引；原缓存与任务签名没有被改写', () async {
    await f.task('a' * 32, at: DateTime.utc(2020));
    final records = List<String>.of(f.store.projectRecords);
    await ProjectTaskHistoryStore.eraseProject(f.project.id, f.store);
    await f.store.save(const Deck());
    expect((await f.history.load(f.store, f.project, f.link)).entries, isEmpty);
    await f.store.save(Deck(projects: [
      f.project
    ], pins: {
      for (final s in f.project.stages.first.services) s.pinKey: 'PRIVATE-PIN'
    }));
    expect((await f.history.load(f.store, f.project, f.link)).entries, isEmpty);
    expect(records, isNotEmpty);
    expect(f.store.projectRecords, isEmpty);
  });

  test('只保留40个小快照，受损文档不被后续采集覆盖', () async {
    for (var i = 0; i < 43; i++) {
      await f.task(i.toRadixString(16).padLeft(32, '0'));
    }
    final doc =
        jsonDecode(f.preferences.getString(ProjectTaskHistoryStore.key)!)
            as Map;
    expect((doc['rows'] as List).length, 40);
    expect(
        utf8
            .encode(f.preferences.getString(ProjectTaskHistoryStore.key)!)
            .length,
        lessThanOrEqualTo(512 * 1024));
    await f.preferences
        .setString(ProjectTaskHistoryStore.key, 'BROKEN-PRIVATE');
    await expectLater(f.task('f' * 32), throwsFormatException);
    expect(
        f.preferences.getString(ProjectTaskHistoryStore.key), 'BROKEN-PRIVATE');
  });

  test('查询开始后撤销重信同指纹，旧授权收尾不得绑定新代际', () async {
    final run = await f.task('a' * 32, current: 'v9.9');
    final frozen = await f.history.begin(run, f.store);
    final endpoint = run.steps.first.target.service.pinKey;
    await f.store.save(f.store.load().withPin(endpoint, null));
    await f.store.save(f.store.load().withPin(endpoint, 'PRIVATE-PIN'));
    await f.history.capture(run, f.store, trustAtStart: frozen);
    final view = await f.history.load(f.store, f.project, f.link);
    expect(view.entries.single.instances.every((item) => item.state == null),
        isTrue);
  });

  test('收藏损坏或两种信任冲突时，当前Deck待核对回执仍明确展示', () async {
    final run = await f.task('a' * 32);
    final target = run.steps.first.target;
    await f.store.save(f.store
        .load()
        .withReceipt(target, run.requestFor(run.steps.first, 'deploy')));
    await f.preferences.setString(ServerBookmarkRepository.key, 'BROKEN');
    var view = await f.history.load(f.store, f.project, f.link);
    expect(view.entries.single.instances.first.ownPending, isTrue);
    expect(view.entries.single.instances.first.state, isNull);
    await f.preferences.remove(ServerBookmarkRepository.key);
    await f.preferences.setString('releaseDeck.serverPins.v1',
        jsonEncode({target.service.pinKey: 'other-pin'}));
    view = await f.history.load(f.store, f.project, f.link);
    expect(view.entries.single.instances.first.ownPending, isTrue);
    expect(view.entries.single.instances.first.trustKey, isNull);
    expect(
        projectTaskHandoff(
            [(view.entries.single, view.entries.single.instances.first)],
            total: 2, now: DateTime.utc(2026)),
        contains('信任状态未确认'));
  });

  test('40位合法项目范围可读取删除，未来时间的旧任务索引和proof被定向清理', () async {
    final other = await f.task('a' * 32);
    final p = Project('合法范围', id: 'b' * 40, stages: [
      Stage('测试', id: 'c' * 40, services: [
        const Service(
            name: 'API', host: 'legal.test', user: 'ops', root: '~/legal')
      ])
    ]);
    await f.store.save(Deck(
        projects: [f.project, p],
        pins: {...f.store.load().pins, 'legal.test:22': 'PRIVATE-PIN'}));
    final manifest = other.manifest;
    final plan = ReleaseManifest(
        project: p.name, projectId: p.id, version: 'v2', items: manifest.items);
    final run = ProjectRun(
        project: p,
        stage: p.stages.single,
        manifest: plan,
        files: const {},
        link: f.link,
        id: 'd' * 32);
    final future = ProjectRecord(
        run.id, run.stage.id, run.plan, plan, DateTime.utc(9999),
        recoveryProof: 'PRIVATE-FUTURE-PROOF');
    final otherRecord = f.store.projectRecords.single;
    await f.store.saveProjectRecords([future.encode(), otherRecord]);
    final view = await f.history.load(f.store, p, f.link);
    expect(view.entries.single.record.id, run.id);
    await ProjectTaskHistoryStore.eraseProject(p.id, f.store);
    expect(f.store.projectRecords, [otherRecord]);
    expect(f.history.allows(future), isFalse);
    await f.store.saveProjectRecords([future.encode(), otherRecord]);
    expect((await f.history.load(f.store, p, f.link)).entries, isEmpty);
  });
}
