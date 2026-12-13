import 'dart:convert';

import 'core_engine.dart';
import 'deck.dart';
import 'release_manifest.dart';

/// 从原包选服务。Go 对完整依赖图计算一次上游集合，复选框不启动进程或连接主机。
final class ReleaseScope {
  final ReleaseBundle _source;
  final Project project;
  final Stage stage;
  final String _snapshot;
  final CorePlan _plan;
  final Map<String, int> _indices;
  final Map<String, List<Service>> _targets = {};
  final Map<String, String> _issues = {};

  ReleaseManifest get original => _source.manifest;
  int count(String name) => _targets[name]?.length ?? 0;
  String? issue(String name) => _issues[name];

  ReleaseScope._(
      this._source, this.project, this.stage, this._snapshot, this._plan)
      : _indices = {
          for (final (index, item) in _source.manifest.items.indexed)
            item.name: index
        } {
    _checkTarget();
    for (final service in stage.services) {
      (_targets[service.name] ??= []).add(service);
    }
    for (final item in original.items) {
      final matches = _targets[item.name];
      if (matches == null) {
        _issues[item.name] = '当前现场没有对应实例';
      } else if (matches.any((s) => s.template != item.template)) {
        _issues[item.name] = '实例模板与原包不符';
      }
    }
    // 不能通过拆包消除重复部署目录、单元或身份的保护。即使另一项未选，
    // 同一目录上的写入也可能改到它。
    final identities = <String, Service>{}, instances = <String, Service>{};
    final hosts = <String, List<Service>>{};
    void conflict(Service s, Service other) {
      _issues[s.name] = _issues[other.name] = '实例标识、部署目录或服务单元冲突';
    }

    for (final s in stage.services) {
      final id = Target(project, stage, s).identity;
      final instance = s.instanceId;
      if (identities.containsKey(id)) conflict(s, identities[id]!);
      if (instances.containsKey(instance)) conflict(s, instances[instance]!);
      identities[id] = instances[instance] = s;
      final local = hosts[s.pinKey] ??= [];
      for (final other in local) {
        if (s.conflicts(other) || other.conflicts(s)) conflict(s, other);
      }
      local.add(s);
    }
  }

  static Future<ReleaseScope> load(
      ReleaseBundle source, Project project, Stage stage) async {
    if (source.manifest.projectId != project.id) {
      throw const FormatException('原包不属于当前项目。');
    }
    project.validateScopes();
    final snapshot = jsonEncode(stage);
    _match(project, stage, snapshot);
    return ReleaseScope._(source, project, stage, snapshot,
        await source.manifest.executionPlan());
  }

  static void _match(Project project, Stage stage, String snapshot) {
    final found = project.stages.where((s) => s.id == stage.id);
    if (found.length != 1 ||
        jsonEncode(found.single) != snapshot ||
        jsonEncode(stage) != snapshot) {
      throw const FormatException('环境、现场或实例已变化，请重新选择。');
    }
  }

  void _checkTarget() => _match(project, stage, _snapshot);

  ReleaseChoice select(Set<String> roots) {
    final frozen = Set<String>.unmodifiable(roots);
    final included = <int>{};
    for (final name in frozen) {
      final index = _indices[name];
      if (index == null) throw const FormatException('请选择原包内的服务。');
      included
        ..add(index)
        ..addAll(_plan.dependencies[index]);
    }
    final all = original.items;
    final items = [
      for (final (i, item) in all.indexed)
        if (included.contains(i)) item
    ];
    return ReleaseChoice._(
      this,
      frozen,
      List.unmodifiable(items),
      List.unmodifiable([
        for (final i in _plan.order)
          if (included.contains(i)) all[i]
      ]),
      List.unmodifiable([
        for (final (i, item) in all.indexed)
          if (!included.contains(i) &&
              _plan.dependencies[i].any(included.contains))
            item
      ]),
      List.unmodifiable([
        if (items.isEmpty) '请至少选择一项服务。',
        if (items.length == all.length) '补齐依赖后已包含整个项目，请直接使用原包。',
        for (final item in items)
          if (_issues.containsKey(item.name))
            '「${item.name}」${_issues[item.name]}',
      ]),
    );
  }
}

/// 选择与人工核对同一份快照。下游风险仅依据原包声明，无法推断现场的外部调用方。
final class ReleaseChoice {
  final ReleaseScope _scope;
  final Set<String> roots;
  final List<ReleaseItem> items, ordered, dependents;
  final List<String> problems;
  ReleaseChoice._(this._scope, this.roots, this.items, this.ordered,
      this.dependents, this.problems);
  int get instances =>
      items.fold(0, (sum, item) => sum + _scope.count(item.name));
  int get bytes => items.fold(0, (sum, item) => sum + item.size);

  ReleaseManifest manifest(String version) {
    if (problems.isNotEmpty) throw FormatException(problems.first);
    if (version == _scope.original.version) {
      throw const FormatException('请填写与原包不同的新项目版本。');
    }
    _scope._checkTarget();
    return ReleaseManifest(
        project: _scope.project.name,
        projectId: _scope.project.id,
        version: version,
        items: items);
  }

  Future<ReleaseBundle> create(String version,
      {bool acknowledgeDependents = false,
      Future<void>? cancel,
      void Function(int bytes)? onCopied}) async {
    final next = manifest(version);
    if (dependents.isNotEmpty && !acknowledgeDependents) {
      throw const FormatException('请先核对未随包发布的下游服务兼容性。');
    }
    final result = await ReleaseBundle.fromFiles(next,
        {for (final item in items) item.name: _scope._source.files[item.name]!},
        cancel: cancel, onCopied: onCopied);
    try {
      _scope._checkTarget();
      return result;
    } catch (_) {
      await result.close();
      rethrow;
    }
  }
}
