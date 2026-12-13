part of 'project_overview.dart';

enum _Filter { all, attention, failed, pending }

class _Observation {
  final Json? snapshot;
  final DateTime at;
  _Observation(this.snapshot, [DateTime? when]) : at = when ?? DateTime.now();
  _Observation withLogs(String logs) =>
      _Observation({...?snapshot, 'logs': logs}, at);

  bool get pending => snapshot?['pending'] == true || snapshot?['busy'] == true;
  // 已查明的运行异常和待核对变更并非连接失败，不能自动加入补查范围。
  bool get queryFailed => !pending && current == null;
  String? get current {
    final value = snapshot?['current'];
    return snapshot?['ok'] == true &&
            value is String &&
            (value.isEmpty || versionError(value) == null)
        ? value
        : null;
  }

  String? get sha {
    final value = snapshot?['sha256'];
    return value is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(value)
        ? value
        : null;
  }

  String? get runtime {
    final value = snapshot?['runtime'];
    return value is String ? value : null;
  }
}

// 只在同一部署范围内查找实例间差异。不同现场可以有意使用不同版本。
Map<(String, String), String> _differences(
    Map<Target, _Observation> results, Deck deck) {
  final versions = <(String, String), Set<String>>{};
  final hashes = <(String, String), Set<String>>{};
  for (final e in results.entries) {
    final v = e.value.current;
    if (v == null || e.value.pending || deck.receiptFor(e.key) != null) {
      continue;
    }
    final key = (e.key.stage.id, e.key.service.id);
    (versions[key] ??= <String>{}).add(v);
    final h = e.value.sha;
    if (v.isNotEmpty && h != null) (hashes[key] ??= <String>{}).add(h);
  }
  return {
    for (final e in versions.entries)
      if (e.value.length > 1)
        e.key: '实例版本不同'
      else if ((hashes[e.key]?.length ?? 0) > 1)
        e.key: '同版摘要不同'
  };
}

// 编号来自完整项目顺序，不会随搜索和筛选重新编号。原始名称也可能包含地址或密钥。
class _Result {
  final Target target;
  final String number, scope;
  final int service;
  final _Observation? observation;
  final ReleaseItem? item;
  final bool pending;
  final String? difference;
  _Result(this.target, this.number, this.scope, this.service, this.observation,
      this.item, this.pending, this.difference);

  String? get current => pending ? null : observation?.current;
  bool get offTarget =>
      item != null && current != null && current != item!.version;
  bool get otherArtifact =>
      item != null &&
      current == item!.version &&
      observation?.sha != null &&
      observation!.sha != item!.sha256;

  bool get failed =>
      !pending &&
      observation != null &&
      (current == null ||
          difference != null ||
          otherArtifact ||
          const {'unhealthy', 'version_mismatch', 'version_required'}
              .contains(observation!.runtime) ||
          (current!.isNotEmpty && target.service.verifyVersion && !verified));
  bool get attention => pending || failed;
  bool get verified =>
      current?.isNotEmpty == true && observation?.runtime == 'version_ok';
  bool get ready =>
      !attention &&
      current?.isNotEmpty == true &&
      const {'http_ok', 'version_ok', 'systemd_active'}
          .contains(observation?.runtime);
  String get state {
    if (pending) return '待核对';
    if (observation == null) return '待查询';
    if (current == null) return '查询失败';
    if (current!.isEmpty) return '尚未发布';
    return runtimeLabel(observation!.runtime);
  }

  String get label => [
        if (difference != null) difference!,
        if (otherArtifact) '与目标摘要不同',
        state,
        if (target.service.verifyVersion &&
            current?.isNotEmpty == true &&
            observation?.runtime == 'http_ok')
          '运行版本未核实',
      ].join(' · ');

  bool matches(List<String> terms, _Filter filter, bool onlyOffTarget,
      {String? environmentId, String? siteId}) {
    if (environmentId != null && target.stage.environmentId != environmentId ||
        siteId != null && target.stage.siteId != siteId) return false;
    if (onlyOffTarget && !offTarget) return false;
    if (filter == _Filter.attention && !attention ||
        filter == _Filter.failed && !failed ||
        filter == _Filter.pending && !pending) return false;
    if (terms.isEmpty) return true;
    final local = [
      target.caption,
      target.service.endpoint,
      target.service.root,
      current,
      observation?.sha
    ].whereType<String>().join(' ').toLowerCase();
    return terms.every(
        (term) => term.startsWith('#') ? number == term : local.contains(term));
  }
}

List<_Result> _results(List<Target> targets, Deck deck,
    Map<Target, _Observation> observations, ReleaseManifest? manifest) {
  final changes = _differences(observations, deck);
  final environments = <String, int>{},
      sites = <String, int>{},
      services = <String, int>{};
  int index(Map<String, int> map, String key) =>
      map.putIfAbsent(key, () => map.length + 1);
  final items = {
    for (final item in manifest?.items ?? <ReleaseItem>[])
      (item.name, item.template): item
  };
  return targets.indexed.map((pair) {
    final (i, t) = pair;
    final stage = t.stage, service = t.service;
    final environment = index(environments, stage.environmentId);
    final site =
        stage.siteId.isEmpty ? '未命名现场' : '现场 ${index(sites, stage.siteId)}';
    final observation = observations[t];
    final pending = deck.receiptFor(t) != null || observation?.pending == true;
    return _Result(
        t,
        '#${(i + 1).toString().padLeft(2, '0')}',
        '环境 $environment · $site',
        index(services, service.id),
        observation,
        manifest?.projectId == t.project.id
            ? items[(service.name, service.template)]
            : null,
        pending,
        pending || observation?.current == null
            ? null
            : changes[(stage.id, service.id)]);
  }).toList();
}

// 报告为白名单文本。只接受常见短数字版本，避免内部域名、IP、任务号或令牌
// 混入版本字段。状态词由本机固定映射产生，绝不拼接响应、搜索文本或异常。
String _versionForReport(String version) =>
    RegExp(r'^(?:[vV][0-9]{1,4}(?:\.[0-9]{1,4}){0,2}|[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4})$')
            .hasMatch(version)
        ? version
        : '版本已隐藏';

String _report(List<_Result> rows, int total, DateTime now) {
  int count(bool Function(_Result) test) => rows.where(test).length;
  final lines = [
    '值班交接 · ${now.toString().substring(0, 19)}（本机时间）',
    '当前范围 ${rows.length} / $total 个实例 · 已查询 ${count((r) => r.observation != null)}',
    '异常 ${count((r) => r.failed)} · 待核对 ${count((r) => r.pending)} · 运行版本匹配 ${count((r) => r.verified)}',
    if (rows.any((r) => r.item != null))
      '已对比目标 ${count((r) => r.item != null && r.current != null)} · 部署版本不同 ${count((r) => r.offTarget)}',
  ];
  String? last;
  for (final row in rows) {
    if (last != row.scope) {
      lines.add('\n${row.scope}${row.target.stage.protected ? " · 受保护" : ""}');
      last = row.scope;
    }
    final v = row.current;
    final at = row.observation?.at;
    lines.add([
      '${row.number} 服务 ${row.service}',
      if (v != null && v.isNotEmpty) '记录 ${_versionForReport(v)}',
      if (row.item != null && v != null)
        '目标 ${_versionForReport(row.item!.version)}${row.offTarget ? "（不同）" : ""}',
      row.label,
      if (at != null) at.toString().substring(11, 19),
    ].join(' · '));
  }
  lines.add('\n运行版本匹配仅指与部署记录一致。HTTP 正常和进程运行均不能证明版本。');
  if (rows.any((r) => r.pending)) lines.add('待核对请求请回工作台或原批次核实，勿重复提交。');
  return lines.join('\n');
}
