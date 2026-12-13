import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'server_batch.dart';
import 'server_connection.dart';
import 'server_entry_widgets.dart';
import 'server_files.dart';

/// 从当前筛选结果选取同一目录的普通文件。关闭对话框即释放队列和本机路径。
class ServerBatchDialog extends StatefulWidget {
  const ServerBatchDialog(
      {super.key,
      required this.endpoint,
      required this.directory,
      required this.files,
      required this.session,
      required this.available,
      required this.current,
      required this.authorize,
      required this.run});
  final String endpoint, directory;
  final List<ServerFile> files;
  final ServerFileSession session;
  final ValueNotifier<bool> available;
  final bool Function() current;
  final Future<bool> Function() authorize;
  final Future<void> Function(ServerDownloadBatch batch, Directory directory,
      ServerTransferCancel cancel, VoidCallback refresh) run;

  @override
  State<ServerBatchDialog> createState() => _ServerBatchDialogState();
}

class _ServerBatchDialogState extends State<ServerBatchDialog> {
  late final _files = widget.files
      .where((f) => batchDownloadable(widget.directory, f))
      .toList();
  final _selected = <ServerFile>{};
  final _scroll = ScrollController(keepScrollOffset: false);
  ServerDownloadBatch? _batch;
  Directory? _folder;
  bool _picking = false, _finished = false;
  ServerTransferCancel? _cancel;
  String? _error;
  bool get _running => _cancel != null;
  bool get _busy => _running || _picking;
  bool get _review => _folder != null;
  bool get _current => mounted && widget.available.value && widget.current();

  @override
  void dispose() {
    _cancel?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  void _top() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _choose() async {
    if (_busy || !_current || _selected.isEmpty) return;
    setState(() {
      _picking = true;
      _error = null;
    });
    try {
      final batch = _batch ??
          ServerDownloadBatch(
              session: widget.session,
              directory: widget.directory,
              files: _files.where(_selected.contains).toList());
      final path =
          await FilePicker.platform.getDirectoryPath(dialogTitle: '选择本批下载保存目录');
      if (!_current || path == null || path.isEmpty) return;
      _top();
      setState(() {
        _batch = batch;
        _folder = Directory(path);
      });
    } catch (error) {
      if (mounted) {
        setState(() => _error =
            error is ServerTransferFailure ? error.message : '无法选择本机保存目录，请重试。');
      }
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _start() async {
    final batch = _batch, folder = _folder;
    if (!_current || _busy || batch == null || folder == null) return;
    final cancel = ServerTransferCancel(
        beforeSave: widget.authorize, beforePublish: widget.authorize);
    _top();
    setState(() {
      _folder = null;
      _cancel = cancel;
      _error = null;
    });
    try {
      await widget.run(batch, folder, cancel, () {
        if (mounted && identical(_cancel, cancel)) setState(() {});
      });
    } catch (error) {
      if (mounted) {
        setState(() => _error = error is ServerTransferFailure
            ? error.message
            : '批量下载已停止，请核实目标目录。');
      }
    } finally {
      if (mounted) {
        setState(() {
          _cancel = null;
          _finished = true;
        });
      }
    }
  }

  Widget _result(ServerDownloadItem item) {
    final colors = Theme.of(context).colorScheme;
    final (label, icon, color) = switch (item.state) {
      ServerDownloadState.waiting => (
          '未开始',
          Icons.schedule,
          colors.onSurfaceVariant
        ),
      ServerDownloadState.running => (
          '进行中',
          Icons.downloading_outlined,
          colors.primary
        ),
      ServerDownloadState.saved => (
          '已保存',
          Icons.check_circle_outline,
          colors.primary
        ),
      ServerDownloadState.failed => ('失败', Icons.error_outline, colors.error),
      ServerDownloadState.cancelled => (
          '已取消',
          Icons.stop_circle_outlined,
          colors.onSurfaceVariant
        ),
      ServerDownloadState.uncertain => (
          '待核实',
          Icons.help_outline,
          colors.error
        ),
    };
    final sha = item.result?.sha256;
    final title =
        Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(item.file.name, style: Theme.of(context).textTheme.titleSmall),
      Wrap(spacing: 8, children: [
        Text(label, style: TextStyle(color: color)),
        Text(serverEntrySize(item.file),
            style: Theme.of(context).textTheme.bodySmall),
      ]),
      if (item.message.isNotEmpty)
        Text(item.message,
            style:
                Theme.of(context).textTheme.bodySmall?.copyWith(color: color)),
    ]);
    return ExpansionTile(
      key: ValueKey('batch.result.${item.file.name}'),
      tilePadding: const EdgeInsets.symmetric(horizontal: 6),
      childrenPadding: const EdgeInsets.fromLTRB(6, 0, 6, 12),
      leading: Icon(icon, color: color, size: 22),
      title: title,
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SelectableText('来源  ${item.file.path}'),
        if (item.path.isNotEmpty) SelectableText('目标  ${item.path}'),
        if (sha != null) SelectableText('SHA-256  $sha'),
      ],
    );
  }

  Widget _row(ServerFile file, bool live) {
    if (_review) {
      return ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(file.name),
          subtitle: Text(serverEntrySize(file)),
          leading: const Icon(Icons.description_outlined));
    }
    return CheckboxListTile(
        key: ValueKey('batch.item.${file.name}'),
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: Text(file.name),
        subtitle: Text(serverEntrySize(file)),
        value: _selected.contains(file),
        onChanged: _busy || !live
            ? null
            : (value) => setState(() {
                  _error = null;
                  if (value == true) {
                    _selected.add(file);
                  } else {
                    _selected.remove(file);
                  }
                }));
  }

  Widget _actions(bool live) {
    final all = _selected.length == _files.length;
    final retry = _batch?.pending.length ?? 0;
    return Wrap(
        alignment: WrapAlignment.end,
        spacing: 8,
        runSpacing: 4,
        children: [
          if (_running)
            OutlinedButton(
                key: const ValueKey('batch.cancel'),
                onPressed:
                    _cancel!.cancelled ? null : () => setState(_cancel!.cancel),
                child: Text(_cancel!.cancelled ? '正在取消…' : '取消下载'))
          else if (!_finished && !_review) ...[
            TextButton(
                key: const ValueKey('batch.all'),
                onPressed: !live || _busy
                    ? null
                    : () => setState(() {
                          _error = null;
                          if (all) {
                            _selected.clear();
                          } else {
                            _selected.addAll(_files);
                          }
                        }),
                child: Text(all ? '清空选择' : '全选')),
            FilledButton(
                key: const ValueKey('batch.choose'),
                onPressed: !live || _busy || _selected.isEmpty ? null : _choose,
                child: const Text('选择保存目录')),
          ] else if (_review) ...[
            TextButton(
                onPressed: () => setState(() {
                      _folder = null;
                      if (!_finished) _batch = null;
                    }),
                child: const Text('返回')),
            FilledButton(
                key: const ValueKey('batch.start'),
                onPressed: live ? _start : null,
                child: const Text('确认下载')),
          ] else ...[
            if (live && retry != 0)
              OutlinedButton(
                  key: const ValueKey('batch.retry'),
                  onPressed: _busy ? null : _choose,
                  child: Text('重试未完成（$retry）')),
            FilledButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                child: const Text('完成')),
          ]
        ]);
  }

  Widget _section(double height, List<Widget> content) => ConstrainedBox(
      constraints: BoxConstraints(maxHeight: height),
      child: SingleChildScrollView(
          primary: false,
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: content)));

  Widget _body(bool live, double height) {
    final batch = _batch;
    final rows = batch == null
        ? <ServerDownloadItem>[]
        : _review
            ? batch.pending
            : batch.items;
    final selected = batch == null ? _selected : rows.map((r) => r.file);
    final total = selected.fold<int>(0, (sum, file) => sum + file.size);
    final active =
        rows.where((r) => r.state == ServerDownloadState.running).firstOrNull;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final heading = _review
        ? '确认下载'
        : _running
            ? '正在下载'
            : _finished
                ? '下载结果'
                : '批量下载';
    final summary = batch == null
        ? '已选 ${_selected.length} 项 · $total B'
        : _review
            ? '将下载 ${rows.length} 项 · $total B'
            : '已保存 ${batch.saved} / ${rows.length} 项${batch.uncertain == 0 ? '' : ' · ${batch.uncertain} 项待核实'}';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(child: Text(heading, style: theme.textTheme.titleLarge)),
        IconButton(
            key: const ValueKey('batch.close'),
            tooltip: '关闭批量下载',
            onPressed: _busy ? null : () => Navigator.pop(context),
            icon: const Icon(Icons.close)),
      ]),
      _section(height * .36, [
        SelectableText('${widget.endpoint}:${widget.directory}',
            style: theme.textTheme.bodyMedium),
        if (_review)
          SelectableText('保存到  ${_folder!.path}',
              style: theme.textTheme.titleSmall),
        const SizedBox(height: 6),
        Text(summary,
            key: const ValueKey('batch.summary'),
            style: theme.textTheme.titleSmall?.copyWith(color: colors.primary)),
        const SizedBox(height: 4),
        Text(
            batch == null
                ? '仅列出当前筛选中可用原名保存的普通文件，每件最多 2 GiB。'
                : _review
                    ? '按原名逐件保存并核对 SHA-256。同名不覆盖，遇错即停。'
                    : _running
                        ? '取消后保留已保存的文件。'
                        : '展开查看路径与摘要。重试会跳过已保存和待核实的文件。',
            style: theme.textTheme.bodySmall),
        if (!live || _error != null)
          Text(!live ? '原会话已结束或授权已变化，请核实本机目录。' : _error!,
              style: TextStyle(color: colors.error)),
      ]),
      const SizedBox(height: 10),
      const Divider(height: 1),
      Expanded(
          child: Scrollbar(
              controller: _scroll,
              child: ListView.separated(
                  key: const ValueKey('batch.list'),
                  controller: _scroll,
                  itemCount: batch == null ? _files.length : rows.length,
                  separatorBuilder: (context, index) =>
                      const Divider(height: 1),
                  itemBuilder: (context, index) {
                    if (batch != null && !_review) return _result(rows[index]);
                    return _row(
                        batch == null ? _files[index] : rows[index].file, live);
                  }))),
      const Divider(height: 1),
      const SizedBox(height: 8),
      _section(height * .29, [
        if (active != null) ...[
          Text(
              '第 ${rows.indexOf(active) + 1} 件 · ${active.file.name} · ${active.done} / ${active.file.size} B',
              key: const ValueKey('batch.progress'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis),
          const SizedBox(height: 5),
          LinearProgressIndicator(
              value:
                  active.file.size == 0 ? 0 : active.done / active.file.size),
          const SizedBox(height: 6),
        ],
        _actions(live),
      ]),
    ]);
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
      valueListenable: widget.available,
      builder: (context, live, _) => PopScope(
          canPop: !_busy,
          child: Dialog(
              insetPadding: const EdgeInsets.all(12),
              child: ConstrainedBox(
                  constraints:
                      const BoxConstraints(maxWidth: 700, maxHeight: 660),
                  child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                      child: LayoutBuilder(
                          builder: (context, box) =>
                              _body(live, box.maxHeight)))))));
}
