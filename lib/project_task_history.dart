import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'deck.dart';
import 'project_release.dart';
import 'release_manifest.dart';
import 'server_bookmarks.dart';

String _hash(Object? value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();
final _hex = RegExp(r'^[a-f0-9]{32,64}$');
final _sha = RegExp(r'^[a-f0-9]{64}$');
final _task = RegExp(r'^[a-f0-9]{32}$');
final _version = RegExp(
    r'^(?:[vV][0-9]{1,4}(?:\.[0-9]{1,4}){0,2}|[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4})$');
String? historyVersion(String value) =>
    _version.firstMatch(value)?.group(0) == value ? value : null;
String projectTaskKey(ProjectRecord row) => _hash([
      row.manifest.projectId,
      row.stageId,
      row.id,
      row.plan,
      row.manifest.digest
    ]);

String projectTaskTargetKey(Target target) =>
    _hash([target.identity, target.service.endpoint, target.service.root]);

/// 本机检索缓存，不参与核对、回退、续发或接力授权。状态和版本均来自白名单。
class ProjectTaskHistoryStore {
  ProjectTaskHistoryStore(this.preferences);
  final SharedPreferences preferences;
  static const key = 'releaseDeck.projectTaskObservations.v1';
  static Future<void>? _tail;
  static Future<ProjectTaskHistoryStore> open() async =>
      ProjectTaskHistoryStore(await SharedPreferences.getInstance());
  static Future<T> _locked<T>(Future<T> Function() body) {
    final result = (_tail ?? Future<void>.value()).then((_) => body());
    late final Future<void> pending;
    void release() {
      if (identical(_tail, pending)) _tail = null;
    }

    pending = result.then<void>((_) => release(),
        onError: (Object _, StackTrace __) => release());
    _tail = pending;
    return result;
  }

  Map<String, dynamic> _read() {
    final raw = preferences.getString(key);
    if (raw == null) {
      return {'schema': 1, 'reset': <String, dynamic>{}, 'rows': <dynamic>[]};
    }
    if (utf8.encode(raw).length > 512 * 1024) {
      throw const FormatException('本机观察记录过大，已停止读取。');
    }
    try {
      final value = jsonDecode(raw) as Map<String, dynamic>;
      if (value.length != 3 ||
          value['schema'] != 1 ||
          value['rows'] is! List ||
          value['reset'] is! Map<String, dynamic> ||
          value['rows'].length > 40 ||
          value['reset'].length > 2048) throw const FormatException();
      for (final entry in (value['reset'] as Map<String, dynamic>).entries) {
        if (!_hex.hasMatch(entry.key) ||
            entry.value is! List ||
            entry.value.length > 2048 ||
            entry.value.any((value) =>
                value is! String ||
                value.length != 64 ||
                !_sha.hasMatch(value))) {
          throw const FormatException();
        }
      }
      final ids = <String>{};
      for (final raw in value['rows']) {
        final row = raw as Map<String, dynamic>;
        if (row.length != 7 ||
            !_hex.hasMatch(row['project'] as String) ||
            !_hex.hasMatch(row['stage'] as String) ||
            !_task.hasMatch(row['task'] as String) ||
            !_sha.hasMatch(row['plan'] as String) ||
            !_sha.hasMatch(row['manifest'] as String) ||
            row['at'] is! int ||
            row['at'] < 0 ||
            row['items'] is! Map ||
            row['items'].length > 2000 ||
            !ids.add(_hash([
              row['project'],
              row['stage'],
              row['task'],
              row['plan'],
              row['manifest']
            ]))) throw const FormatException();
        for (final entry in (row['items'] as Map).entries) {
          final item = entry.value as Map;
          if (!_sha.hasMatch(entry.key as String) ||
              item.length != 5 ||
              item['state'] is! String ||
              !StepState.values.any((s) => s.name == item['state']) ||
              item['healthy'] is! bool ||
              item['hidden'] is! bool ||
              !const {'version', 'http', 'process', 'files'}
                  .contains(item['mode']) ||
              item['version'] != null &&
                  (item['version'] is! String ||
                      historyVersion(item['version']) == null)) {
            throw const FormatException();
          }
        }
      }
      return value;
    } catch (_) {
      throw const FormatException('本机观察记录损坏，已保留原数据；请用原任务核对码重新核实。');
    }
  }

  bool allows(ProjectRecord record) => _allowed(record, _read());

  bool _allowed(ProjectRecord record, Map<String, dynamic> doc) {
    final retired = doc['reset'][record.manifest.projectId] as List?;
    return retired == null || !retired.contains(projectTaskKey(record));
  }

  Future<void> _write(Map<String, dynamic> value) async {
    final rows = value['rows'] as List;
    while (rows.length > 40 ||
        utf8.encode(jsonEncode(value)).length > 512 * 1024) {
      if (rows.isEmpty) throw const FormatException('本机观察记录已满，未保存新结果。');
      rows.removeLast();
    }
    if (!await preferences.setString(key, jsonEncode(value))) {
      await preferences.reload();
      throw const FormatException('本机观察记录未保存；实际操作结果请按原任务核对。');
    }
  }

  /// 所有确认和配置删除成功后调用。按稳定任务元组键清理本机索引与观察，
  /// 不撤销远端历史或授予/回收远端执行权限。
  static Future<void> eraseProject(String projectId, DeckStore tasks) async {
    if (!_hex.hasMatch(projectId)) throw const FormatException('项目标识无效。');
    final store = await open();
    await _locked(() async {
      await store.preferences.reload();
      final doc = store._read();
      final reset = doc['reset'] as Map<String, dynamic>;
      if (!reset.containsKey(projectId) && reset.length >= 2048) {
        throw const FormatException('本机历史清理记录已满。');
      }
      final retired = <String>{...?(reset[projectId] as List?)?.cast<String>()};
      final kept = <String>[];
      for (final raw in tasks.projectRecords) {
        try {
          final row = ProjectRecord.decode(raw);
          if (row.manifest.projectId == projectId) {
            retired.add(projectTaskKey(row));
            continue;
          }
        } catch (_) {/* 不可确认归属的原记录保留。 */}
        kept.add(raw);
      }
      if (retired.length > 2048) {
        throw const FormatException('该项目已清理的任务过多，未修改本机记录。');
      }
      reset[projectId] = retired.toList();
      (doc['rows'] as List).removeWhere((row) => row['project'] == projectId);
      // 配置已成功移除后才执行；只清该项目本机索引/旧proof，其他项目和远端不动。
      await tasks.saveProjectRecords(kept);
      await store._write(doc);
    });
  }

  // 批量读取的授权修订只影响历史展示。每次开始、收尾、打开页面和
  // 交接前都重新取一次，避免按实例和历史批次数量反复重读整份偏好设置。
  Future<Map<String, (String, int, int)>> _snapshot() async {
    try {
      return await ServerBookmarkRepository(preferences).projectObservations();
    } on ServerBookmarkFailure {
      return const {};
    }
  }

  String? _targetKey(
      Target target, Deck deck, Map<String, (String, int, int)> trust) {
    final key = target.service.pinKey;
    final entry = trust[key];
    if (entry == null || deck.pins[key] != entry.$1) return null;
    return _hash([target.receiptKey(entry.$1), entry.$2, entry.$3]);
  }

  Future<Map<String, String?>> begin(ProjectRun run, DeckStore store) async {
    final trust = await _snapshot();
    _read();
    final deck = store.load();
    return Map.unmodifiable({
      for (final step in run.steps)
        projectTaskTargetKey(step.target): _targetKey(step.target, deck, trust)
    });
  }

  Future<void> capture(ProjectRun run, DeckStore store,
          {required Map<String, String?> trustAtStart}) =>
      _locked(() async {
        if (!run.started || run.active || run.steps.length > 2000) return;
        final trust = await _snapshot();
        final deck = store.load();
        final doc = _read();
        final live = liveProjectTask(store, run.project, run.id, run.stage.id,
            run.plan, run.manifest.digest);
        if (live == null || !_allowed(live, doc)) return;
        final items = <String, dynamic>{};
        for (final step in run.steps) {
          if (step.pinned == null ||
              step.pinned != deck.pins[step.target.service.pinKey]) {
            continue;
          }
          final key = _targetKey(step.target, deck, trust);
          if (key == null ||
              trustAtStart[projectTaskTargetKey(step.target)] != key) continue;
          final pending = step.state.awaitingVerification;
          final version = pending ? null : historyVersion(step.current);
          items[key] = {
            'state': step.state.name,
            'healthy': !pending && step.healthy,
            'version': version,
            'hidden': !pending && step.current.isNotEmpty && version == null,
            'mode': step.target.service.verifyVersion
                ? 'version'
                : step.target.service.healthUrl.isNotEmpty
                    ? 'http'
                    : step.target.service.unit.isNotEmpty
                        ? 'process'
                        : 'files',
          };
        }
        if (liveProjectTask(store, run.project, run.id, run.stage.id, run.plan,
                run.manifest.digest) ==
            null) return;
        final rows = doc['rows'] as List;
        rows.removeWhere(
            (row) => row['task'] == run.id && row['project'] == run.project.id);
        rows.insert(0, {
          'project': run.project.id,
          'stage': run.stage.id,
          'task': run.id,
          'plan': run.plan,
          'manifest': run.manifest.digest,
          'at': DateTime.now().toUtc().millisecondsSinceEpoch,
          'items': items
        });
        await _write(doc);
      });

  Future<ProjectTaskHistoryView> load(
      DeckStore store, Project project, ProjectLink link) async {
    final trust = await _snapshot();
    final deck = store.load();
    final doc = _read();
    if (!_currentProject(store, project)) {
      return const ProjectTaskHistoryView([], '项目配置已变化，请返回工作台重新打开。');
    }
    final records = _records(store, project)
        .where((row) => _allowed(row, doc))
        .toList()
      ..sort((a, b) => b.at.compareTo(a.at));
    final numbers = <String, int>{};
    final serviceNumbers = <String, int>{};
    for (final stage in project.stages) {
      for (final service in stage.services) {
        final target = Target(project, stage, service);
        numbers[projectTaskTargetKey(target)] = numbers.length + 1;
        serviceNumbers.putIfAbsent(service.id, () => serviceNumbers.length + 1);
      }
    }
    final keys = <String, String?>{};
    final rows = <ProjectTaskHistoryEntry>[];
    for (final record in records) {
      final stage =
          project.stages.where((s) => s.id == record.stageId).firstOrNull;
      if (stage == null) continue;
      ProjectRun? run;
      try {
        run = ProjectRun(
            project: project,
            stage: stage,
            manifest: record.manifest,
            files: const {},
            link: link,
            id: record.id,
            expectedPlan: record.plan);
      } catch (_) {/* Read-only index. */}
      final raw = (doc['rows'] as List)
          .where((r) =>
              r['project'] == project.id &&
              r['stage'] == record.stageId &&
              r['task'] == record.id &&
              r['plan'] == record.plan &&
              r['manifest'] == record.manifest.digest)
          .firstOrNull;
      final instances = <ProjectTaskHistoryInstance>[];
      if (run != null) {
        for (final step in run.steps) {
          final target = step.target;
          final targetKey = projectTaskTargetKey(target);
          final key = keys.putIfAbsent(
              targetKey, () => _targetKey(target, deck, trust));
          final saved = key == null ? null : raw?['items'][key] as Map?;
          final pending = deck.receiptFor(target);
          final ownPending = pending != null &&
              (pending == run.requestFor(step, 'deploy') ||
                  pending == run.requestFor(step, 'rollback'));
          final state = saved == null
              ? null
              : StepState.values.singleWhere((s) => s.name == saved['state']);
          // 兼容旧观察文件，历史中残留的预检结果同样不能用来推断本批写入结果。
          final unresolved = ownPending || state?.awaitingVerification == true;
          instances.add(ProjectTaskHistoryInstance(target, step.item,
              numbers[targetKey]!, serviceNumbers[target.service.id]!,
              state: state,
              healthy: !unresolved && saved?['healthy'] == true,
              version: unresolved ? null : saved?['version'],
              hidden: !unresolved && saved?['hidden'] == true,
              mode: saved?['mode'],
              at: saved == null
                  ? null
                  : DateTime.fromMillisecondsSinceEpoch(raw['at'], isUtc: true),
              ownPending: ownPending,
              otherPending: pending != null &&
                  pending != run.requestFor(step, 'deploy') &&
                  pending != run.requestFor(step, 'rollback'),
              trustKey: key));
        }
      }
      rows.add(ProjectTaskHistoryEntry(record, stage, rows.length + 1,
          List.unmodifiable(instances), run != null));
    }
    if (!_currentProject(store, project)) {
      return const ProjectTaskHistoryView([], '项目配置已变化，请返回工作台重新打开。');
    }
    return ProjectTaskHistoryView(List.unmodifiable(rows), null);
  }
}

Object? _canonical(Object? value) {
  if (value is List) return [for (final item in value) _canonical(item)];
  if (value is Map<String, dynamic>) {
    final keys = value.keys.toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  return value;
}

bool _currentProject(DeckStore store, Project project) {
  final current =
      store.load().projects.where((p) => p.id == project.id).toList();
  return current.length == 1 &&
      _hash(_canonical(jsonDecode(jsonEncode(current.single)))) ==
          _hash(_canonical(jsonDecode(jsonEncode(project))));
}

List<ProjectRecord> _records(DeckStore store, Project project) {
  final rows = <ProjectRecord>[];
  for (final text in store.projectRecords.take(40)) {
    try {
      final row = ProjectRecord.decode(text);
      if (row.manifest.projectId == project.id &&
          row.id.length == 32 &&
          _task.hasMatch(row.id) &&
          _sha.hasMatch(row.plan) &&
          _hex.hasMatch(row.stageId)) rows.add(row);
    } catch (_) {/* Damaged records never become selectors. */}
  }
  final counts = <String, int>{};
  for (final row in rows) {
    counts[row.id] = (counts[row.id] ?? 0) + 1;
  }
  return rows.where((row) => counts[row.id] == 1).toList();
}

ProjectRecord? liveProjectTask(DeckStore store, Project project, String id,
    String stageId, String plan, String manifest) {
  if (!_currentProject(store, project)) return null;
  return _records(store, project)
      .where((r) =>
          r.id == id &&
          r.stageId == stageId &&
          r.plan == plan &&
          r.manifest.digest == manifest)
      .firstOrNull;
}

class ProjectTaskHistoryView {
  const ProjectTaskHistoryView(this.entries, this.warning);
  final List<ProjectTaskHistoryEntry> entries;
  final String? warning;
}

class ProjectTaskHistoryEntry {
  const ProjectTaskHistoryEntry(
      this.record, this.stage, this.number, this.instances, this.compatible);
  final ProjectRecord record;
  final Stage stage;
  final int number;
  final List<ProjectTaskHistoryInstance> instances;
  final bool compatible;
  bool get failed => instances.any((i) => i.failed);
  bool get pending => instances.any((i) => i.pending);
}

class ProjectTaskHistoryInstance {
  const ProjectTaskHistoryInstance(
      this.target, this.item, this.number, this.serviceNumber,
      {this.state,
      this.healthy = false,
      this.version,
      this.hidden = false,
      this.mode,
      this.at,
      this.ownPending = false,
      this.otherPending = false,
      this.trustKey});
  final Target target;
  final ReleaseItem item;
  final int number, serviceNumber;
  final StepState? state;
  final bool healthy, hidden, ownPending, otherPending;
  final String? version, mode, trustKey;
  final DateTime? at;
  bool get failed =>
      state == StepState.failed ||
      state == StepState.restored ||
      state == StepState.changed && !healthy;
  bool get pending =>
      ownPending ||
      state == StepState.unknown ||
      state == StepState.sending ||
      state == StepState.checking;
  String get verificationLabel => switch (mode) {
        'version' => '运行版本核验',
        'http' => '仅 HTTP 就绪',
        'process' => '仅进程检查',
        'files' => '仅文件核验',
        _ => '核验方式未记录',
      };
  String get label => ownPending
      ? '本批待核对'
      : state == null
          ? '无本机观察'
          : switch (state!) {
              StepState.changed => healthy ? '上次已切换' : '上次切换后运行异常',
              StepState.failed => '上次失败',
              StepState.restored => '上次失败，已恢复',
              StepState.unknown ||
              StepState.sending ||
              StepState.checking =>
                '上次待核实',
              StepState.rolledBack => '上次已回退',
              StepState.absent => '上次无本批记录',
              StepState.superseded => '上次已有后续操作',
              StepState.waiting => '上次未执行',
              StepState.ready => '上次待发布',
              StepState.skipped => '上次内容一致',
            };
}

/// 白名单文本。名称、错误、主机、目录、日志及恢复证明从未进入构造路径。
String projectTaskHandoff(
    List<(ProjectTaskHistoryEntry, ProjectTaskHistoryInstance)> rows,
    {required int total,
    required DateTime now}) {
  if (rows.length > 2000) throw const FormatException('摘要条目过多，请缩小筛选范围。');
  final lines = [
    '项目任务交接 · ${now.toLocal().toString().substring(0, 19)}（本机时间）',
    '当前筛选 ${rows.length} / $total 条实例观察 · 仅含本机快照'
  ];
  final seen = <String>{};
  for (final (entry, item) in rows) {
    if (seen.add(entry.record.id)) {
      lines.add(
          '\n任务 #${entry.number} · ${_task.hasMatch(entry.record.id) ? entry.record.id : '标识已隐藏'}');
      lines.add(
          '清单 ${_sha.hasMatch(entry.record.manifest.digest) ? entry.record.manifest.digest : '标识已隐藏'}');
      lines.add(
          '项目版本 ${historyVersion(entry.record.manifest.version) ?? '版本已隐藏'}');
    }
    lines.add(
        '范围 ${entry.stage.id.substring(0, 8)}${entry.stage.protected ? ' · 受保护' : ''} · '
        '实例 #${item.number.toString().padLeft(2, '0')} · 服务 ${item.serviceNumber} · '
        '目标 ${historyVersion(item.item.version) ?? '版本已隐藏'} · ${item.label} · ${item.verificationLabel}'
        '${item.version == null ? '' : ' · 上次记录 ${historyVersion(item.version!) ?? '版本已隐藏'}'}'
        '${item.otherPending ? ' · 其他任务待核对' : ''}${item.trustKey == null ? ' · 信任状态未确认' : ''}'
        '${item.at == null ? '' : ' · 观察 ${item.at!.toLocal().toString().substring(0, 19)}'}');
  }
  lines.add('\n本机观察不是当前远端运行事实；失败或待核实请按原任务重新核对，勿重复提交。');
  lines.add('摘要不含认证、核对码、接力码或恢复证明，不授予发布、回退或续发权限。');
  return lines.join('\n');
}

String projectTaskViewStamp(
        List<(ProjectTaskHistoryEntry, ProjectTaskHistoryInstance)> rows) =>
    _hash([
      for (final (entry, item) in rows)
        [
          projectTaskKey(entry.record),
          entry.record.at.toUtc().toIso8601String(),
          entry.number,
          entry.stage.id,
          entry.stage.protected,
          item.number,
          item.serviceNumber,
          item.trustKey,
          item.state?.name,
          item.healthy,
          item.version,
          item.hidden,
          item.mode,
          item.ownPending,
          item.otherPending,
          item.at?.toUtc().toIso8601String()
        ]
    ]);
