import 'dart:ui' show FontFeature;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'activity.dart';
import 'deck.dart';
import 'dialogs.dart';
import 'project_release.dart';
import 'release_manifest.dart';
import 'server_workspace.dart';

part 'overview_results.dart';

/// 只读视图。状态属于完整部署范围和实例，不能用同名服务的其他主机替代。
class ProjectOverview extends StatefulWidget {
  const ProjectOverview(
      {super.key,
      required this.project,
      required this.link,
      this.manifest,
      this.onRemote});
  final Project project;
  final VoidCallback? onRemote;
  final ProjectLink link;
  final ReleaseManifest? manifest;
  @override
  State<ProjectOverview> createState() => _OverviewState();
}

class _OverviewState extends State<ProjectOverview> {
  late final targets = [
    for (final stage in widget.project.stages)
      for (final service in stage.services)
        Target(widget.project, stage, service)
  ];
  final results = <Target, _Observation>{};
  // 只跟踪最近一次明确选择的查询及其补查。筛选、查看日志不会扩大这份清单。
  final _remaining = <Target>{};
  late final _environments = {
    for (final stage in widget.project.stages) stage.environmentId: stage.name
  };
  late final _sites = {
    for (final stage in widget.project.stages)
      stage.siteId: stage.site.isEmpty ? '未命名现场' : stage.site
  };
  final search = TextEditingController();
  _Filter filter = _Filter.all;
  String? _environmentId, _siteId;
  bool _confirming = false;
  bool onlyOffTarget = false, busy = false, stop = false;
  Target? active, details;
  int completed = 0, count = 0;
  String? note;
  String? sessionScope;

  @override
  void dispose() {
    search.dispose();
    widget.link.clear();
    super.dispose();
  }

  Future<void> _remote(Target target) async {
    if (busy || _confirming || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    widget.link.clear();
    sessionScope = null;
    widget.onRemote?.call();
    await Navigator.of(context).push<void>(MaterialPageRoute(
        builder: (_) =>
            ServerWorkspace(store: widget.link.store, source: target)));
    if (!mounted) return;
    // 工作区允许新开其他会话，不能只丢弃所选实例的旧健康结论。
    widget.link.clear();
    setState(() {
      results.clear();
      _remaining.clear();
      details = null;
      note = null;
      count = completed = 0;
      filter = _Filter.all;
      onlyOffTarget = false;
    });
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已退出远程排障，请重新查询实例状态。')));
  }

  Future<void> refresh(List<_Result> selected,
      {bool logs = false, bool retry = false}) async {
    if (busy || _confirming) return;
    // 点击时冻结顺序和交集。收到结果后，其他实例可能刚变成异常，不能顺带查询。
    final rows = selected
        .where((row) => !retry || _remaining.contains(row.target))
        .toList(growable: false);
    final items = rows.map((row) => row.target);
    if (items.isEmpty) return;
    if (retry || items.length > 1) {
      _confirming = true;
      try {
        final action = retry ? '补查' : '查询';
        final summary = retry ? '只补查当前筛选内上轮查询失败或未查询的实例。\n' : '';
        final list = rows.map((row) {
          final t = row.target;
          return '${row.number} ${t.stage.displayName} · ${t.service.displayName}\n${t.service.endpoint}';
        }).join('\n\n');
        if (!await confirm(
            context,
            '$action ${items.length} 个实例',
            '$summary'
                '将按顺序连接以下目标，读取版本与运行状态，不执行发布或回退。\n\n$list',
            '开始$action')) return;
      } finally {
        _confirming = false;
      }
    }
    if (!mounted || busy) return;
    setState(() {
      busy = true;
      stop = false;
      count = items.length;
      completed = 0;
      note = null;
      if (!logs) {
        if (!retry) _remaining.clear();
        _remaining.addAll(items);
        for (final t in items) {
          results.remove(t);
        }
      }
    });
    try {
      for (final t in items) {
        if (!mounted || stop) break;
        if (sessionScope != t.stage.id) {
          widget.link.clear();
          sessionScope = t.stage.id;
        }
        setState(() => active = t);
        try {
          final snap = await widget.link.send(
              t,
              t.command(logs ? 'logs' : 'status',
                  lookupRequestId: widget.link.pending(t)));
          if (!mounted) return;
          if (logs) {
            if (snap['ok'] != true ||
                snap['busy'] == true ||
                snap['pending'] == true) {
              // 远端可能已开始另一项操作而尚未推进修订号，旧健康结论立即失效。
              results[t] = _Observation({...snap}..remove('runtime'));
              note = '实例状态有变化，请重新查询并核对变更。';
            } else if (snap['logs'] is! String) {
              note = '无法读取 ${t.service.displayName} 的日志，请核对路径、单元和访问权限。';
            } else {
              // 日志响应不刷新上次运行探测，避免无探测数据看起来像实时状态。
              final previous = results[t];
              if (previous != null &&
                  previous.snapshot?['revision'] is String &&
                  previous.snapshot?['revision'] == snap['revision'] &&
                  previous.snapshot?['current'] == snap['current']) {
                results[t] = previous.withLogs(snap['logs'] as String);
              } else {
                results.remove(t);
                note = '目标修订已变化，请重新查询该实例后读取日志。';
              }
            }
          } else {
            results[t] = _Observation(snap);
          }
        } catch (e) {
          if (!mounted) return;
          final error = releaseFailure(e);
          if (logs) {
            note = '无法读取日志，请检查目标连接或访问权限。';
          } else {
            results[t] = _Observation(null);
          }
          if (error.contains('取消')) stop = true;
        }
        if (mounted) {
          setState(() {
            if (!logs && results[t]?.queryFailed == false) _remaining.remove(t);
            completed++;
          });
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          active = null;
          busy = false;
          if (stop && completed < count) {
            note = '已停止，已查询 $completed 个，剩余 ${count - completed} 个未查询。';
          }
        });
      }
    }
  }

  Future<void> showReport(List<_Result> visible) async {
    if (busy || visible.isEmpty) return;
    final report = _report(visible, targets.length, DateTime.now());
    final copy = await showDialog<bool>(
        context: context,
        // 交接预览也可用于屏幕共享，遮住下面的登录端点与本机名称。
        barrierColor: Theme.of(context).scaffoldBackgroundColor.withAlpha(255),
        builder: (ctx) => AlertDialog(
                title: const Text('预览交接报告'),
                scrollable: true,
                insetPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
                content: SizedBox(
                    width: 620,
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('只含当前筛选结果。按当前项目顺序编号，可在总览搜索 #01 等编号定位实例。',
                              style: Theme.of(ctx).textTheme.bodySmall),
                          const Divider(height: 24),
                          Text(report,
                              key: const ValueKey('overview.report.text'),
                              style: const TextStyle(
                                  height: 1.55,
                                  fontFeatures: [
                                    FontFeature.tabularFigures()
                                  ])),
                        ])),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消')),
                  FilledButton.icon(
                      key: const ValueKey('overview.report.copy'),
                      icon: const Icon(Icons.copy_outlined, size: 18),
                      onPressed: () => Navigator.pop(ctx, true),
                      label: const Text('复制报告')),
                ]));
    if (!mounted || copy != true) return;
    String message;
    try {
      await Clipboard.setData(ClipboardData(text: report));
      message = '已复制脱敏交接报告';
    } catch (_) {
      message = '无法写入剪贴板，请重试';
    }
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Widget _scopePicker(String key, String title, Map<String, String> choices,
      String? selected, ValueChanged<String?> select) {
    // 默认现场的标识是空字符串，与未筛选的 null 分开处理。
    const all = '*';
    // 名称可以恰好等于“全部现场”或“未命名现场”。保留每一项的独立显示和值。
    final labels = <String, String>{
      all: '全部$title',
      for (final entry in choices.entries)
        entry.key: entry.key.isNotEmpty &&
                (entry.value == '全部$title' ||
                    title == '现场' && entry.value == '未命名现场')
            ? '$title「${entry.value}」'
            : entry.value
    };
    return SizedBox(
        width: ((MediaQuery.sizeOf(context).width - 36) / 2)
            .clamp(126.0, 164.0)
            .toDouble(),
        child: DropdownButton<String>(
            key: ValueKey('overview.$key'),
            value: selected ?? all,
            isExpanded: true,
            itemHeight: null,
            borderRadius: BorderRadius.circular(10),
            selectedItemBuilder: (_) => [
                  for (final label in labels.values)
                    SizedBox(
                        height: kMinInteractiveDimension,
                        child: Align(
                            alignment: Alignment.centerLeft,
                            child: Tooltip(
                                message: '$title · $label',
                                child: Text(label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis))))
                ],
            items: [
              for (final entry in labels.entries)
                DropdownMenuItem(
                    value: entry.key,
                    child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Text(entry.value))),
            ],
            onChanged: busy
                ? null
                : (id) => setState(() => select(id == all ? null : id))));
  }

  Widget _retryControls(List<_Result> visible) {
    final failed =
        _remaining.where((t) => results[t]?.queryFailed == true).length;
    final retry = visible.where((r) => _remaining.contains(r.target)).toList();
    return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Wrap(
            spacing: 12,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('上轮查询失败 $failed 个，未查询 ${_remaining.length - failed} 个。',
                  style: Theme.of(context).textTheme.bodySmall),
              OutlinedButton.icon(
                  key: const ValueKey('overview.retry'),
                  icon: const Icon(Icons.replay, size: 18),
                  onPressed:
                      retry.isEmpty ? null : () => refresh(retry, retry: true),
                  label: Text('补查 ${retry.length} 个实例')),
              if (retry.length < _remaining.length)
                Text('筛选范围外的 ${_remaining.length - retry.length} 个实例不会连接。',
                    style: Theme.of(context).textTheme.bodySmall),
            ]));
  }

  Widget controls(bool wide, List<_Result> visible, bool compare) {
    final narrow = MediaQuery.sizeOf(context).width;
    return Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (_environments.length > 1)
            _scopePicker('environment', '环境', _environments, _environmentId,
                (id) => _environmentId = id),
          if (_sites.length > 1)
            _scopePicker('site', '现场', _sites, _siteId, (id) => _siteId = id),
          SizedBox(
              width: wide
                  ? 300
                  : narrow >= 360 && narrow < 500
                      ? narrow - 185
                      : 300,
              child: TextField(
                  controller: search,
                  enabled: !busy,
                  key: const ValueKey('overview.filter'),
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                      isDense: true,
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: search.text.isEmpty
                          ? null
                          : IconButton(
                              tooltip: '清空搜索',
                              icon: const Icon(Icons.close, size: 18),
                              onPressed:
                                  busy ? null : () => setState(search.clear)),
                      hintText: wide ? '现场、服务、主机或版本' : '名称、主机、版本'))),
          if (!busy)
            FilledButton.icon(
                key: const ValueKey('overview.refresh'),
                onPressed: visible.isEmpty ? null : () => refresh(visible),
                icon: const Icon(Icons.refresh, size: 18),
                label: Text('查询 ${visible.length} 个实例'))
          else
            TextButton(
                key: const ValueKey('overview.stop'),
                onPressed: stop ? null : () => setState(() => stop = true),
                child: Text(stop ? '正在停止…' : '本次查询后停止')),
          for (final (kind, label) in const [
            (_Filter.attention, '异常与待核对'),
            (_Filter.failed, '仅异常'),
            (_Filter.pending, '仅待核对'),
          ])
            FilterChip(
                label: Text(label),
                selected: filter == kind,
                onSelected: busy
                    ? null
                    : (value) =>
                        setState(() => filter = value ? kind : _Filter.all)),
          if (compare)
            FilterChip(
                key: const ValueKey('overview.off-target'),
                label: const Text('与目标版本不一致'),
                selected: onlyOffTarget,
                onSelected: busy
                    ? null
                    : (value) => setState(() => onlyOffTarget = value)),
        ]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = theme.colorScheme;
    final wide = MediaQuery.sizeOf(context).width >= 900 &&
        MediaQuery.textScalerOf(context).scale(14) <= 18;
    final rows =
        _results(targets, widget.link.store.load(), results, widget.manifest);
    final compare = rows.any((r) => r.item != null);
    final terms = search.text
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty)
        .toList();
    final visible = rows
        .where((r) => r.matches(terms, filter, compare && onlyOffTarget,
            environmentId: _environmentId, siteId: _siteId))
        .toList();
    final queried = visible.where((r) => r.observation != null).length;
    final alerts = visible.where((r) => r.attention).length;
    final healthy = visible.where((r) => r.ready).length;
    final verified = visible.where((r) => r.verified).length;
    final grouped = <Stage, List<_Result>>{};
    for (final row in visible) {
      (grouped[row.target.stage] ??= []).add(row);
    }
    return PopScope(
        canPop: !busy,
        child: Scaffold(
            appBar: AppBar(
                title: Text('项目总览  /  ${widget.project.name}'),
                actions: [
                  TextButton.icon(
                      key: const ValueKey('overview.report'),
                      onPressed: busy || visible.isEmpty
                          ? null
                          : () => showReport(visible),
                      icon: const Icon(Icons.assignment_outlined, size: 18),
                      label: const Text('交接报告')),
                  const SizedBox(width: 8),
                ]),
            body: SafeArea(
                child: Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 1200),
                        child: ListView(
                            padding: EdgeInsets.all(wide ? 28 : 14),
                            children: [
                              Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Text(
                                        '${_environments.length} 个环境 · ${_sites.length} 个现场 · ${targets.length} 个实例',
                                        style: theme.textTheme.headlineSmall
                                            ?.copyWith(
                                                fontWeight: FontWeight.w600)),
                                    const SizedBox(height: 8),
                                    Text(
                                        '${visible.length == targets.length ? "" : "当前范围 ${visible.length} / ${targets.length}  ·  "}已查询 $queried  ·  就绪 $healthy  ·  运行版本匹配 $verified  ·  异常或待核对 $alerts',
                                        style: theme.textTheme.bodyMedium
                                            ?.copyWith(
                                                color: c.onSurfaceVariant)),
                                    const SizedBox(height: 14),
                                    controls(wide, visible, compare),
                                    if (!busy && _remaining.isNotEmpty)
                                      _retryControls(visible),
                                  ]),
                              if (compare)
                                Padding(
                                    padding: const EdgeInsets.only(top: 8),
                                    child: Text(
                                        '对照项目包 ${widget.manifest!.version} 各服务的目标版本。只比较已查明的部署记录，未发布计入差异，待核对或未查询不计。运行版本需单独核验。',
                                        style: theme.textTheme.bodySmall)),
                              const SizedBox(height: 10),
                              if (busy) ...[
                                LinearProgressIndicator(
                                    value:
                                        count > 0 ? completed / count : null),
                                const SizedBox(height: 6),
                                Text(
                                    '$completed / $count　${active?.caption ?? ""}'),
                              ],
                              if (note != null)
                                Text(note!, style: TextStyle(color: c.error)),
                              if (visible.isEmpty)
                                Padding(
                                    padding: const EdgeInsets.symmetric(
                                        vertical: 36),
                                    child: Text(targets.isEmpty
                                        ? '项目尚未配置实例。请在环境下添加服务。'
                                        : '没有匹配的实例。清除筛选后可查询尚未核实的目标。')),
                              for (final stage in grouped.keys) ...[
                                Padding(
                                    padding: const EdgeInsets.only(
                                        top: 12, bottom: 6),
                                    child: Wrap(
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        spacing: 10,
                                        children: [
                                          if (stage.protected)
                                            Icon(Icons.shield_outlined,
                                                size: 18, color: c.error),
                                          Text(stage.displayName,
                                              style: theme.textTheme.titleMedium
                                                  ?.copyWith(
                                                      fontWeight:
                                                          FontWeight.w600)),
                                          TextButton(
                                              onPressed: busy
                                                  ? null
                                                  : () => Navigator.pop(
                                                      context, stage),
                                              child: const Text('进入此目标')),
                                        ])),
                                Material(
                                    color: c.surface,
                                    borderRadius: BorderRadius.circular(10),
                                    child: Column(children: [
                                      for (final row in grouped[stage]!)
                                        _row(row, wide),
                                    ])),
                              ],
                              const SizedBox(height: 20),
                              Text('每个实例保留本页最近一次查询结果。待核对请求请返回工作台或原批次处理。',
                                  style: theme.textTheme.bodySmall)
                            ]))))));
  }

  Widget _row(_Result row, bool wide) {
    final t = row.target;
    final theme = Theme.of(context);
    final c = theme.colorScheme;
    final observation = row.observation;
    final state = observation?.snapshot;
    final version = row.current ?? '';
    final status = Text(active == t ? '查询中…' : row.label,
        style: TextStyle(
            fontWeight: FontWeight.w600,
            color: row.pending || row.difference != null
                ? (theme.brightness == Brightness.dark
                    ? const Color(0xffffcc80)
                    : const Color(0xff885400))
                : row.failed
                    ? c.error
                    : row.ready
                        ? (theme.brightness == Brightness.dark
                            ? const Color(0xff6dd2ac)
                            : const Color(0xff087457))
                        : c.onSurfaceVariant));
    final service =
        Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(row.number,
                style: theme.textTheme.labelMedium?.copyWith(color: c.primary)),
            Text(t.service.displayName,
                style: theme.textTheme.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w600)),
          ]),
      const SizedBox(height: 4),
      Text(t.service.endpoint, style: theme.textTheme.bodySmall),
    ]);
    final metadata =
        Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Tooltip(
          message: observation?.sha != null && !row.pending
              ? "SHA-256  ${observation!.sha}"
              : '暂无制品摘要',
          child: Text(version.isEmpty ? '—' : version,
              style: theme.textTheme.titleMedium?.copyWith(
                  fontFeatures: [const FontFeature.tabularFigures()]))),
      if (row.item != null)
        Text('目标 ${row.item!.version}${row.offTarget ? " · 版本不同" : ""}',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: row.offTarget ? c.error : null)),
      if (observation != null)
        Text('查询于 ${observation.at.toString().substring(11, 19)}',
            style: theme.textTheme.bodySmall),
    ]);
    final actions =
        Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
      IconButton(
          tooltip: '查询 ${t.service.displayName}',
          onPressed: busy ? null : () => refresh([row]),
          icon: const Icon(Icons.refresh, size: 19)),
      IconButton(
          key:
              ValueKey('overview.remote.${t.stage.id}.${t.service.instanceId}'),
          tooltip: '远程排障 · ${t.service.displayName}',
          onPressed: busy || _confirming ? null : () => _remote(t),
          icon: const Icon(Icons.terminal_rounded, size: 19)),
      TextButton(
          onPressed: state == null || busy
              ? null
              : () => setState(() => details = details == t ? null : t),
          child: Text(details == t ? '收起' : '记录与日志')),
    ]);
    return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        key: ValueKey('scope.${t.stage.id}.${t.service.instanceId}'),
        children: [
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: wide
                  ? Row(children: [
                      Expanded(flex: 4, child: service),
                      Expanded(flex: 2, child: metadata),
                      Expanded(flex: 3, child: status),
                      actions,
                    ])
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                          service,
                          const SizedBox(height: 8),
                          Wrap(
                              spacing: 16,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [metadata, status]),
                          actions,
                        ])),
          if (details == t && state != null)
            Padding(
                padding: const EdgeInsets.all(10),
                child: Activity(
                    status: state,
                    service: t.service,
                    onLogs: busy ? null : () => refresh([row], logs: true))),
          const Divider(height: 1),
        ]);
  }
}
