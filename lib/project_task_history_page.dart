import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart' hide StepState;
import 'package:flutter/services.dart';

import 'deck.dart';
import 'project_release.dart';
import 'project_task_history.dart';

class ProjectTaskHistorySelection {
  const ProjectTaskHistorySelection(this.record, this.stage,
      {this.reopen = false});
  final ProjectRecord record;
  final Stage stage;
  final bool reopen;
}

Future<ProjectTaskHistorySelection?> showProjectTaskHistory(
    BuildContext context,
    {required Project project,
    required DeckStore store,
    required ProjectLink link}) async {
  final history = await ProjectTaskHistoryStore.open();
  if (!context.mounted) return null;
  return Navigator.of(context).push<ProjectTaskHistorySelection>(
      MaterialPageRoute(
          builder: (_) => ProjectTaskHistoryPage(
              project: project, store: store, link: link, history: history)));
}

class ProjectTaskHistoryPage extends StatefulWidget {
  const ProjectTaskHistoryPage(
      {super.key,
      required this.project,
      required this.store,
      required this.link,
      required this.history});
  final Project project;
  final DeckStore store;
  final ProjectLink link;
  final ProjectTaskHistoryStore history;
  @override
  State<ProjectTaskHistoryPage> createState() => _TaskHistoryState();
}

enum _Filter { all, failed, pending }

class _TaskHistoryState extends State<ProjectTaskHistoryPage>
    with WidgetsBindingObserver {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _scroll = ScrollController();
  ProjectTaskHistoryView _view = const ProjectTaskHistoryView([], null);
  bool _busy = false, _byInstance = false;
  _Filter _filter = _Filter.all;
  String? _scope, _error;
  int? _instance;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _search.dispose();
    _searchFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_busy) _load();
  }

  void _replaceView(ProjectTaskHistoryView view) {
    _view = view;
    if (_instance != null &&
        !view.entries
            .any((e) => e.instances.any((i) => i.number == _instance))) {
      _instance = null;
    }
    if (_scope != null && !widget.project.stages.any((s) => s.id == _scope)) {
      _scope = null;
    }
  }

  Future<void> _load() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final view =
          await widget.history.load(widget.store, widget.project, widget.link);
      if (mounted) setState(() => _replaceView(view));
    } catch (_) {
      if (mounted) {
        setState(() {
          _replaceView(const ProjectTaskHistoryView([], null));
          _error = '本机观察记录不可读取，已保留原数据。请用原核对码核实任务。';
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  List<(ProjectTaskHistoryEntry, ProjectTaskHistoryInstance)> _filtered(
      ProjectTaskHistoryView view) {
    final terms = _search.text
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    return [
      for (final entry in view.entries)
        for (final item in entry.instances)
          if ((_scope == null || entry.stage.id == _scope) &&
              (_instance == null || item.number == _instance) &&
              (_filter != _Filter.failed || item.failed) &&
              (_filter != _Filter.pending || item.pending) &&
              terms.every((term) => term.startsWith('#')
                  ? '#${item.number.toString().padLeft(2, '0')}' == term
                  : '${entry.record.id} ${entry.record.manifest.version} ${entry.stage.displayName} ${item.target.service.name} ${item.target.service.instanceName} ${item.item.version} ${item.label}'
                      .toLowerCase()
                      .contains(term)))
            (entry, item)
    ];
  }

  Future<void> _choose(ProjectTaskHistoryEntry entry, bool reopen) async {
    if (_busy ||
        !entry.compatible ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    setState(() => _busy = true);
    try {
      final view =
          await widget.history.load(widget.store, widget.project, widget.link);
      if (mounted) setState(() => _replaceView(view));
      final latest = view.entries
          .where(
              (e) => projectTaskKey(e.record) == projectTaskKey(entry.record))
          .toList();
      if (latest.length != 1 ||
          !latest.single.compatible ||
          latest.single.record.encode() != entry.record.encode()) {
        throw const FormatException('原任务或配置已变化，请刷新后重试。');
      }
      if (mounted) {
        Navigator.pop(
            context,
            ProjectTaskHistorySelection(
                latest.single.record, latest.single.stage,
                reopen: reopen));
      }
    } catch (_) {
      if (mounted) setState(() => _error = '原任务、范围或配置已变化，请刷新后重新选择。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handoff() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final fresh =
          await widget.history.load(widget.store, widget.project, widget.link);
      if (!mounted) return;
      setState(() => _replaceView(fresh));
      final rows = _filtered(fresh);
      if (rows.isEmpty) return;
      final now = DateTime.now();
      final report = projectTaskHandoff(rows,
          total: fresh.entries.fold(0, (sum, e) => sum + e.instances.length),
          now: now);
      final stamp = projectTaskViewStamp(rows);
      setState(() => _busy = false);
      final copy = await showDialog<bool>(
          context: context,
          barrierColor:
              Theme.of(context).scaffoldBackgroundColor.withAlpha(255),
          builder: (c) => AlertDialog(
                  title: const Text('预览脱敏交接摘要'),
                  scrollable: true,
                  content: SizedBox(
                      width: 620,
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                                '仅含当前筛选的匿名实例、必要任务标识与上次本机观察。不会包含本机名称、主机、目录、日志或恢复证明。'),
                            const Divider(height: 24),
                            SelectionContainer.disabled(
                                child: Text(report,
                                    key: const ValueKey(
                                        'task-history.report.text'))),
                          ])),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(c, false),
                        child: const Text('取消')),
                    FilledButton.icon(
                        key: const ValueKey('task-history.report.copy'),
                        onPressed: () => Navigator.pop(c, true),
                        icon: const Icon(Icons.copy_outlined),
                        label: const Text('复制摘要')),
                  ]));
      if (!mounted || copy != true) return;
      setState(() => _busy = true);
      final latest =
          await widget.history.load(widget.store, widget.project, widget.link);
      final latestRows = _filtered(latest);
      final latestReport = projectTaskHandoff(latestRows,
          total: latest.entries.fold(0, (sum, e) => sum + e.instances.length),
          now: now);
      if (projectTaskViewStamp(latestRows) != stamp || latestReport != report) {
        if (mounted) {
          setState(() {
            _replaceView(latest);
            _error = '记录或授权已变化，请重新生成交接摘要。';
          });
        }
        return;
      }
      if (!mounted) return;
      await Clipboard.setData(ClipboardData(text: report));
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已复制脱敏交接摘要')));
      }
    } catch (_) {
      if (mounted) setState(() => _error = '无法生成或复制摘要，请刷新并核对本机记录。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  bool get _hasFilters =>
      _search.text.isNotEmpty ||
      _scope != null ||
      _instance != null ||
      _filter != _Filter.all;
  void _focusSearch() {
    if (_busy) return;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_busy) _searchFocus.requestFocus();
    });
  }

  void _clearSearch() {
    if (_busy) return;
    setState(_search.clear);
    _focusSearch();
  }

  void _resetFilters() {
    if (_busy) return;
    setState(() {
      _search.clear();
      _scope = null;
      _instance = null;
      _filter = _Filter.all;
    });
    _focusSearch();
  }

  String _time(DateTime? value) =>
      value == null ? '暂无可信观察' : value.toLocal().toString().split('.').first;
  Widget _cell(String text, int flex, {TextStyle? style}) => Expanded(
      flex: flex,
      child: Padding(
          padding: const EdgeInsets.only(right: 12),
          child: Text(text,
              style: style, maxLines: 2, overflow: TextOverflow.ellipsis)));
  Widget _instanceRow(ProjectTaskHistoryInstance item, {bool wide = false}) {
    final theme = Theme.of(context);
    final color = item.failed
        ? theme.colorScheme.error
        : item.pending
            ? (theme.brightness == Brightness.dark
                ? Colors.amber.shade300
                : Colors.brown.shade700)
            : theme.colorScheme.onSurfaceVariant;
    final label = '${item.label}${item.otherPending ? ' · 其他任务待核对' : ''}'
        '${item.trustKey == null ? ' · 信任状态未确认' : ''}';
    final key = ValueKey(
        'task-history.instance.${item.number}.${item.at?.millisecondsSinceEpoch}.${item.label}');
    final name =
        '#${item.number.toString().padLeft(2, '0')} ${item.target.service.displayName}';
    final text = theme.textTheme.bodySmall!
        .copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    if (wide) {
      return Container(
          key: key,
          constraints: const BoxConstraints(minHeight: 42),
          padding: const EdgeInsets.symmetric(vertical: 6),
          decoration: BoxDecoration(
              border: Border(
                  bottom: BorderSide(
                      color:
                          theme.colorScheme.outlineVariant.withOpacity(.5)))),
          child: Row(children: [
            _cell(name, 4, style: theme.textTheme.bodyMedium),
            _cell(label, 3, style: text.copyWith(color: color)),
            _cell(item.item.version, 2, style: text),
            _cell(item.version ?? '—', 2, style: text),
            _cell(_time(item.at), 4, style: text),
          ]));
    }
    return Padding(
        key: key,
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(name, style: theme.textTheme.titleSmall),
          const SizedBox(height: 3),
          Text(label, style: text.copyWith(color: color)),
          Text('目标 ${item.item.version} · 上次记录 ${item.version ?? '—'}',
              style: text),
          Text(
              item.at == null ? '没有可信的本机观察；须按原任务核对' : '本机观察于 ${_time(item.at)}',
              style: text),
        ]));
  }

  Widget _record(ProjectTaskHistoryEntry entry,
      List<ProjectTaskHistoryInstance> items, bool wide) {
    final theme = Theme.of(context);
    final actions = [
      OutlinedButton(
          key: ValueKey('task-history.reconcile.${entry.record.id}'),
          style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              minimumSize: const Size(0, 32)),
          onPressed:
              _busy || !entry.compatible ? null : () => _choose(entry, false),
          child: const Text('核对原任务')),
      TextButton(
          key: ValueKey('task-history.reopen.${entry.record.id}'),
          style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              minimumSize: const Size(0, 32)),
          onPressed:
              _busy || !entry.compatible ? null : () => _choose(entry, true),
          child: const Text('重新打开原包并核对')),
    ];
    final heading = theme.textTheme.labelSmall!
        .copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Card(
        elevation: 0,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
        child: ListTileTheme(
            data: const ListTileThemeData(
                dense: true, visualDensity: VisualDensity.compact),
            child: ExpansionTile(
                key: ValueKey('task-history.record.${entry.record.id}'),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                initiallyExpanded: wide ? entry.number <= 2 : entry.number == 1,
                tilePadding: const EdgeInsets.symmetric(horizontal: 12),
                childrenPadding: const EdgeInsets.symmetric(horizontal: 12),
                shape: const Border(),
                collapsedShape: const Border(),
                title: Text(
                    '${entry.record.manifest.version} · ${entry.stage.displayName}',
                    style: theme.textTheme.titleSmall),
                subtitle: Text(
                    '任务 #${entry.number} · ${_time(entry.record.at)}'
                    '${wide ? '   ' : '\n'}上次失败 ${items.where((i) => i.failed).length}'
                    ' · 待核实 ${items.where((i) => i.pending).length} · ${items.length} 个实例',
                    style: theme.textTheme.bodySmall),
                children: [
                  if (!entry.compatible)
                    const Padding(
                        padding: EdgeInsets.symmetric(vertical: 8),
                        child: Text('当前实例配置与原计划不匹配，不能从此记录发起核对或恢复。')),
                  if (wide && items.isNotEmpty)
                    Padding(
                        padding: const EdgeInsets.only(top: 4, bottom: 4),
                        child: Row(children: [
                          _cell('实例 / 服务', 4, style: heading),
                          _cell('上次本机结果', 3, style: heading),
                          _cell('目标版本', 2, style: heading),
                          _cell('上次记录', 2, style: heading),
                          _cell('本机观察时间', 4, style: heading),
                        ])),
                  for (final item in items) _instanceRow(item, wide: wide),
                  Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: wide
                          ? Row(children: [
                              Expanded(
                                  child: SelectableText('任务 ${entry.record.id}',
                                      style: heading)),
                              ...actions,
                            ])
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                  SelectableText('任务 ${entry.record.id}',
                                      style: heading),
                                  const SizedBox(height: 6),
                                  Wrap(
                                      spacing: 8,
                                      runSpacing: 4,
                                      children: actions),
                                ])),
                ])));
  }

  Widget _queries(bool wide, int instancesCount, int tasksCount,
      Map<int, ProjectTaskHistoryInstance> instances) {
    final theme = Theme.of(context);
    final search = TextField(
        key: const ValueKey('task-history.search'),
        controller: _search,
        focusNode: _searchFocus,
        enabled: !_busy,
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
            isDense: true,
            labelText: '搜索版本、服务、实例、任务号或 #01',
            prefixIcon: const Icon(Icons.search, size: 20),
            suffixIcon: _search.text.isEmpty
                ? null
                : IconButton(
                    key: const ValueKey('task-history.search.clear'),
                    tooltip: '清空搜索（Esc）',
                    onPressed: _busy ? null : _clearSearch,
                    icon: const Icon(Icons.close, size: 18))));
    final scope = DropdownButtonFormField<String>(
        key: const ValueKey('task-history.scope'),
        value: _scope,
        decoration: const InputDecoration(isDense: true, labelText: '环境与现场'),
        isExpanded: true,
        items: [
          const DropdownMenuItem<String>(value: null, child: Text('全部范围')),
          for (final s in widget.project.stages)
            DropdownMenuItem(
                value: s.id,
                child: Text(s.displayName, overflow: TextOverflow.ellipsis)),
        ],
        onChanged: _busy ? null : (value) => setState(() => _scope = value));
    final instance = DropdownButtonFormField<int>(
        key: const ValueKey('task-history.instance-filter'),
        value: _instance,
        decoration: const InputDecoration(isDense: true, labelText: '按实例查看'),
        isExpanded: true,
        items: [
          const DropdownMenuItem<int>(value: null, child: Text('全部实例')),
          for (final item in instances.values)
            DropdownMenuItem(
                value: item.number,
                child: Text(
                    '#${item.number.toString().padLeft(2, '0')} ${item.target.service.displayName}',
                    overflow: TextOverflow.ellipsis)),
        ],
        onChanged: _busy ? null : (value) => setState(() => _instance = value));
    return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Wrap(
              spacing: 12,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(widget.project.name, style: theme.textTheme.titleMedium),
                Text('上次本机观察 · 非远端实时状态 · 此页不会连接主机',
                    style: theme.textTheme.bodySmall),
              ]),
          const SizedBox(height: 10),
          if (wide)
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(flex: 5, child: search),
              const SizedBox(width: 12),
              Expanded(flex: 3, child: scope),
              const SizedBox(width: 12),
              Expanded(flex: 3, child: instance),
            ])
          else ...[
            search,
            const SizedBox(height: 10),
            LayoutBuilder(
                builder: (context, box) =>
                    Wrap(spacing: 12, runSpacing: 10, children: [
                      SizedBox(
                          width: box.maxWidth < 520
                              ? box.maxWidth
                              : (box.maxWidth - 12) / 2,
                          child: scope),
                      SizedBox(
                          width: box.maxWidth < 520
                              ? box.maxWidth
                              : (box.maxWidth - 12) / 2,
                          child: instance),
                    ])),
          ],
          const SizedBox(height: 6),
          Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final f in _Filter.values)
                  ChoiceChip(
                      key: ValueKey('task-history.filter.${f.name}'),
                      visualDensity: VisualDensity.compact,
                      label: Text(switch (f) {
                        _Filter.all => '全部',
                        _Filter.failed => '上次失败',
                        _Filter.pending => '待核实'
                      }),
                      selected: _filter == f,
                      onSelected:
                          _busy ? null : (_) => setState(() => _filter = f)),
                FilterChip(
                    key: const ValueKey('task-history.by-instance'),
                    visualDensity: VisualDensity.compact,
                    label: const Text('按实例分组'),
                    selected: _byInstance,
                    onSelected: _busy
                        ? null
                        : (value) => setState(() => _byInstance = value)),
                OutlinedButton.icon(
                    key: const ValueKey('task-history.report'),
                    style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact),
                    onPressed: _busy || instancesCount == 0 ? null : _handoff,
                    icon: const Icon(Icons.ios_share_outlined, size: 16),
                    label: const Text('生成交接摘要')),
                if (_hasFilters)
                  TextButton(
                      key: const ValueKey('task-history.reset'),
                      onPressed: _busy ? null : _resetFilters,
                      child: const Text('清空筛选')),
              ]),
          Text(
              '显示 $tasksCount / ${_view.entries.length} 个任务 · $instancesCount 条实例观察',
              style: theme.textTheme.bodySmall),
          if (_error != null || _view.warning != null)
            Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(_error ?? _view.warning!,
                    style: TextStyle(color: theme.colorScheme.error))),
        ]));
  }

  @override
  Widget build(BuildContext context) {
    final rows = _filtered(_view);
    final visible =
        <ProjectTaskHistoryEntry, List<ProjectTaskHistoryInstance>>{};
    final grouped =
        <int, List<(ProjectTaskHistoryEntry, ProjectTaskHistoryInstance)>>{};
    for (final row in rows) {
      (visible[row.$1] ??= []).add(row.$2);
      if (_byInstance) (grouped[row.$2.number] ??= []).add(row);
    }
    final instances = <int, ProjectTaskHistoryInstance>{
      for (final entry in _view.entries)
        for (final item in entry.instances) item.number: item
    };
    final entries = _view.entries
        .where((entry) =>
            visible.containsKey(entry) ||
            !entry.compatible &&
                _filter == _Filter.all &&
                _search.text.trim().isEmpty &&
                _scope == null &&
                _instance == null)
        .toList(growable: false);
    final numbers = grouped.keys.toList(growable: false);
    return CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.keyF, control: true):
              _focusSearch,
          const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
              _focusSearch,
          const SingleActivator(LogicalKeyboardKey.escape): _clearSearch,
        },
        child: Focus(
            autofocus: true,
            child: Scaffold(
                appBar: AppBar(title: const Text('项目任务记录'), actions: [
                  IconButton(
                      key: const ValueKey('task-history.refresh'),
                      tooltip: '刷新本机记录',
                      onPressed: _busy ? null : _load,
                      icon: const Icon(Icons.refresh)),
                ]),
                body: FocusTraversalGroup(child:
                    SafeArea(child: LayoutBuilder(builder: (context, box) {
                  final wide = box.maxWidth >= 900 &&
                      MediaQuery.textScalerOf(context).scale(14) <= 18;
                  final count = _byInstance ? numbers.length : entries.length;
                  return ListView.builder(
                      key: const ValueKey('task-history.list'),
                      controller: _scroll,
                      itemCount: 1 + count,
                      itemBuilder: (context, index) {
                        if (index == 0) {
                          return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (_busy) const LinearProgressIndicator(),
                                _queries(wide, rows.length, visible.length,
                                    instances),
                                if (_view.entries.isEmpty && !_busy)
                                  const Padding(
                                      padding: EdgeInsets.all(20),
                                      child: Text(
                                          '暂无可用任务记录。发布或按原任务核对后，在此检索本机结果。',
                                          textAlign: TextAlign.center)),
                                if (rows.isEmpty && _view.entries.isNotEmpty)
                                  Padding(
                                      padding: const EdgeInsets.all(20),
                                      child: Column(children: [
                                        const Text(
                                            '没有匹配的实例观察；缺少本机快照或配置变化的任务可在“全部”按批次查看。'),
                                        const SizedBox(height: 8),
                                        OutlinedButton.icon(
                                            key: const ValueKey(
                                                'task-history.empty.reset'),
                                            onPressed:
                                                _busy ? null : _resetFilters,
                                            icon: const Icon(
                                                Icons.filter_alt_off_outlined),
                                            label: const Text('清空筛选并查看全部')),
                                      ])),
                              ]);
                        }
                        if (!_byInstance) {
                          final entry = entries[index - 1];
                          return _record(
                              entry, visible[entry] ?? const [], wide);
                        }
                        final number = numbers[index - 1];
                        return Card(
                            margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                            child: ExpansionTile(
                                expandedCrossAxisAlignment:
                                    CrossAxisAlignment.stretch,
                                initiallyExpanded: true,
                                title: Text(
                                    '实例 #${number.toString().padLeft(2, '0')}'),
                                childrenPadding:
                                    const EdgeInsets.symmetric(horizontal: 12),
                                children: [
                                  for (final (entry, item) in grouped[number]!)
                                    Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          Text(
                                              '任务 #${entry.number} · ${entry.record.manifest.version} · ${entry.stage.displayName}',
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .titleSmall),
                                          _instanceRow(item, wide: wide),
                                          Align(
                                              alignment: Alignment.centerLeft,
                                              child: TextButton(
                                                  onPressed: _busy ||
                                                          !entry.compatible
                                                      ? null
                                                      : () =>
                                                          _choose(entry, false),
                                                  child: const Text('核对原任务'))),
                                        ]),
                                ]));
                      });
                }))))));
  }
}
