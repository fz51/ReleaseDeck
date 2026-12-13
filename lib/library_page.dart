import 'dart:async';

import 'package:flutter/material.dart';

import 'deck.dart';
import 'library_diff.dart';
import 'project_plan_view.dart' show UpgradeStartView;
import 'release_library.dart';
import 'release_manifest.dart';

Future<LibraryEntry?> showReleaseLibrary(BuildContext context,
        {required ReleaseLibrary library,
        required Project project,
        ReleaseManifest? current}) =>
    Navigator.of(context).push<LibraryEntry>(MaterialPageRoute(
        builder: (_) => ReleaseLibraryPage(
            library: library, project: project, current: current)));

String libraryBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GiB';
}

String _date(DateTime at) => at.toLocal().toString().split('.').first;
String _failure(Object error) =>
    error is FormatException && error.source == null
        ? error.message
        : '无法读取或修改本机缓存，请检查文件、目录权限和可用空间。';

/// 只返回待选用的库条目；调用方仍必须 library.open(entry) 重新校验缓存。
class ReleaseLibraryPage extends StatefulWidget {
  const ReleaseLibraryPage(
      {super.key, required this.library, required this.project, this.current});
  final ReleaseLibrary library;
  final Project project;
  final ReleaseManifest? current;
  @override
  State<ReleaseLibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<ReleaseLibraryPage> {
  final _search = TextEditingController();
  final _reports = <String, LibraryVerification>{};
  List<LibraryEntry> _entries = const [];
  LibraryEntry? _selected;
  Completer<void>? _cancel;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    if (_cancel?.isCompleted == false) _cancel!.complete();
    _search.dispose();
    super.dispose();
  }

  Future<void> _load({bool internal = false}) async {
    if (_busy && !internal) return;
    setState(() {
      _busy = true;
      _error = null;
      _reports.clear();
    });
    try {
      final rows = await widget.library.entries(widget.project);
      if (!mounted) return;
      final digest = _selected?.manifest.digest;
      setState(() {
        _entries = rows;
        _selected =
            rows.where((row) => row.manifest.digest == digest).firstOrNull;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = _failure(error);
          _entries = const [];
          _selected = null;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _verify(LibraryEntry entry) async {
    if (_busy) return;
    final cancel = _cancel = Completer<void>();
    setState(() {
      _busy = true;
      _error = null;
      _reports.remove(entry.manifest.digest);
    });
    try {
      final result = await widget.library.verify(entry, cancel: cancel.future);
      if (mounted && identical(_cancel, cancel)) {
        setState(() {
          if (cancel.isCompleted) {
            _error = '核验已取消，选用前请重新核验。';
          } else {
            _reports[entry.manifest.digest] = result;
          }
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = _failure(error));
    } finally {
      if (mounted && identical(_cancel, cancel)) {
        setState(() {
          _cancel = null;
          _busy = false;
        });
      }
    }
  }

  Future<void> _remove(LibraryEntry entry) async {
    if (_busy) return;
    final yes = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
              title: const Text('移除本机缓存'),
              content: Text(
                  '移除 ${widget.project.name} / ${entry.manifest.version} 的本机副本？\n'
                  '清单 ${entry.manifest.digest.substring(0, 16)}…\n'
                  '远端版本、执行记录和当前已打开的项目包保持不变。'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('取消')),
                FilledButton(
                    key: const ValueKey('library.delete.confirm'),
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('移除')),
              ],
            ));
    if (!mounted || yes != true || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.library.remove(entry);
      if (mounted) await _load(internal: true);
    } catch (error) {
      if (mounted) setState(() => _error = _failure(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  bool _matches(LibraryEntry entry) {
    final text = [
      entry.manifest.version,
      for (final item in entry.manifest.items)
        '${item.name} ${item.version} ${item.fileName}'
    ].join(' ').toLowerCase();
    return _search.text
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .every((word) => text.contains(word));
  }

  String _availability(LibraryEntry entry) {
    final report = _reports[entry.manifest.digest];
    return report == null
        ? entry.missing
            ? '包缺失或长度异常'
            : '尚未核验'
        : report.ok
            ? '核验通过'
            : '核验未通过';
  }

  Widget _list(bool wide) {
    final rows = _entries.where(_matches).toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      TextField(
          key: const ValueKey('library.search'),
          controller: _search,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(
              labelText: '检索版本或服务', prefixIcon: Icon(Icons.search))),
      Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text('${rows.length} 个版本 · ${widget.project.name}',
              style: Theme.of(context).textTheme.titleSmall)),
      Expanded(
          child: rows.isEmpty
              ? Center(
                  child: Text(
                      _entries.isEmpty
                          ? '当前项目尚无本地版本。\n创建或导入后，选择「保存到版本库」。'
                          : '没有匹配的版本或服务。',
                      textAlign: TextAlign.center))
              : ListView.separated(
                  key: const ValueKey('library.list'),
                  itemCount: rows.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 6),
                  itemBuilder: (context, i) {
                    final entry = rows[i];
                    final plan = entry.manifest;
                    final selected = _selected?.manifest.digest == plan.digest;
                    return Card(
                        child: ListTile(
                      key: ValueKey('library.entry.${plan.digest}'),
                      selected: selected,
                      leading: Icon(entry.missing
                          ? Icons.report_outlined
                          : Icons.inventory_2_outlined),
                      title: Text(plan.version),
                      subtitle: Text(
                          '${plan.items.length} 项服务 · ${libraryBytes(entry.bytes)} · ${_availability(entry)}\n'
                          '保存于 ${_date(entry.at)}\n${plan.items.map((item) => item.name).join(' · ')}'),
                      isThreeLine: true,
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _busy
                          ? null
                          : () => setState(() {
                                _selected = entry;
                                _error = null;
                              }),
                    ));
                  })),
    ]);
  }

  Widget _item(ReleaseItem item, LibraryItemVerification? check,
      LibraryItemDifference? difference) {
    final colors = Theme.of(context).colorScheme;
    final invalid = check != null && check.state != LibraryItemState.verified;
    final originalStarts = difference?.before?.allowedFrom ?? const <String>[];
    final showSources =
        item.allowedFrom.isNotEmpty || originalStarts.isNotEmpty;
    return Card(
        child: ExpansionTile(
      key: ValueKey('library.item.${item.name}'),
      tilePadding: const EdgeInsets.symmetric(horizontal: 12),
      childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      title: Text('${item.name} · ${item.version}'),
      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('${libraryBytes(item.size)} · ${item.template}'),
        Text('依赖：${item.dependsOn.isEmpty ? '无' : item.dependsOn.join('、')}'),
        if (showSources) Text(item.upgradeSummary),
        Text(check?.label ?? '尚未核验',
            key: ValueKey('library.status.${item.name}'),
            style: TextStyle(color: invalid ? colors.error : colors.primary)),
        if (difference?.changed == true) Text(difference!.changes.join(' · ')),
      ]),
      children: [
        SelectableText('文件：${item.fileName}'),
        if (item.allowedFrom.isNotEmpty) Text(item.upgradeDetails),
        if (item.compatibility.isNotEmpty)
          Text('约束说明：${item.compatibility}（仅供人工核对）'),
        SelectableText('清单 SHA-256：${item.sha256}'),
        if (check?.actualSha256 != null)
          SelectableText('实际 SHA-256：${check!.actualSha256}'),
        if (check?.availableBytes != null && check!.availableBytes != item.size)
          Text('按清单预计范围可读取 ${check.availableBytes} / ${item.size} B'),
        if (difference?.before != null && difference!.changed)
          Text(
              '${showSources ? '原包服务版本  ' : '当前服务版本：'}${difference.before!.version} · ${libraryBytes(difference.before!.size)}'),
        if (difference?.before != null && difference!.changed) ...[
          Text(
              '原依赖：${difference.before!.dependsOn.isEmpty ? '无' : difference.before!.dependsOn.join('、')}'),
          Text('原部署类型：${difference.before!.template}'),
          if (showSources)
            Text(
                '原包升级起点  ${originalStarts.isEmpty ? '不限' : originalStarts.join('、')}'),
          Text(
              '原约束说明：${difference.before!.compatibility.isEmpty ? '无' : difference.before!.compatibility}'),
          SelectableText('原清单 SHA-256：${difference.before!.sha256}'),
        ],
      ],
    ));
  }

  Widget _detail(bool wide, LibraryEntry entry) {
    final report = _reports[entry.manifest.digest];
    final plan = entry.manifest;
    final current = widget.current;
    final comparable = current != null && current.projectId == plan.projectId;
    final difference = comparable ? LibraryDifference(current, plan) : null;
    final checks = {
      for (final check in report?.items ?? <LibraryItemVerification>[])
        check.item.name: check
    };
    final changes = {
      for (final row in difference?.items ?? <LibraryItemDifference>[])
        row.name: row
    };
    return ListView(
        key: const ValueKey('library.detail'),
        padding: EdgeInsets.zero,
        children: [
          if (!wide)
            Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                    key: const ValueKey('library.back'),
                    onPressed:
                        _busy ? null : () => setState(() => _selected = null),
                    icon: const Icon(Icons.arrow_back),
                    label: const Text('版本列表'))),
          Text(plan.version, style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: 6),
          Text('${plan.items.length} 项服务 · 总计 ${libraryBytes(entry.bytes)}'),
          Text('清单项目：${plan.project}\n来源：本机缓存\n本机保存时间：${_date(entry.at)}'),
          const SizedBox(height: 12),
          Wrap(spacing: 8, runSpacing: 8, children: [
            if (_cancel != null)
              TextButton.icon(
                  key: const ValueKey('library.cancel'),
                  onPressed: _cancel!.isCompleted
                      ? null
                      : () {
                          final cancel = _cancel;
                          if (cancel != null && !cancel.isCompleted) {
                            setState(cancel.complete);
                          }
                        },
                  icon: const Icon(Icons.stop_circle_outlined),
                  label: Text(_cancel!.isCompleted ? '正在取消…' : '取消核验')),
            OutlinedButton.icon(
                key: const ValueKey('library.verify'),
                onPressed: _busy ? null : () => _verify(entry),
                icon: const Icon(Icons.fact_check_outlined),
                label: Text(_busy && _cancel != null ? '正在核验…' : '核验整包与制品')),
            FilledButton.icon(
                key: const ValueKey('library.choose'),
                onPressed: _busy || report?.ok != true
                    ? null
                    : () => Navigator.pop(context, entry),
                icon: const Icon(Icons.check),
                label: const Text('选用此版本')),
            TextButton.icon(
                key: const ValueKey('library.remove'),
                onPressed: _busy ? null : () => _remove(entry),
                icon: const Icon(Icons.delete_outline),
                label: const Text('移除缓存')),
          ]),
          const SizedBox(height: 10),
          Text(report?.message ?? '列表仅检查包是否存在及长度。需要核验后才可选用，选用时会再次读取原缓存。',
              key: const ValueKey('library.verification'),
              style: TextStyle(
                  color: report != null && !report.ok
                      ? Theme.of(context).colorScheme.error
                      : null)),
          if (report != null) Text('本次核验时间：${_date(report.at)}'),
          const SizedBox(height: 16),
          if (current != null)
            Card(
                child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                        key: const ValueKey('library.diff'),
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('与当前已打开的 ${current.version} 比较',
                              style: Theme.of(context).textTheme.titleSmall),
                          Text(!comparable
                              ? '项目标识不同，无法比较。'
                              : difference!.same
                                  ? '清单与当前一致。'
                                  : difference.summary.join('\n')),
                          for (final removed in difference?.items
                                  .where((row) => row.removed) ??
                              <LibraryItemDifference>[])
                            Text(
                                '删除：${removed.name} · ${removed.before!.version}'),
                        ]))),
          const SizedBox(height: 8),
          Text('服务与依赖', style: Theme.of(context).textTheme.titleMedium),
          for (final item in plan.ordered)
            _item(item, checks[item.name], changes[item.name]),
          const SizedBox(height: 12),
          SelectableText('清单 SHA-256：${plan.digest}',
              style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 8),
          Text('摘要用于核对内容，不能代替来源认证。缓存不包含制作者来源时间。',
              style: Theme.of(context).textTheme.bodySmall),
        ]);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('本地版本库'), actions: [
          IconButton(
              key: const ValueKey('library.refresh'),
              tooltip: '刷新本机版本',
              onPressed: _busy ? null : _load,
              icon: const Icon(Icons.refresh)),
        ]),
        body: SafeArea(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(_error!,
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error))),
              Expanded(
                  child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: LayoutBuilder(builder: (context, box) {
                        final wide = box.maxWidth >= 860;
                        final selected = _selected;
                        if (!wide) {
                          return selected == null
                              ? _list(false)
                              : _detail(false, selected);
                        }
                        return Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(flex: 4, child: _list(true)),
                              const VerticalDivider(width: 32),
                              Expanded(
                                  flex: 6,
                                  child: selected == null
                                      ? const Center(
                                          child: Text('选择版本，查看制品、依赖和清单差异。'))
                                      : _detail(true, selected)),
                            ]);
                      }))),
            ])),
      );
}
