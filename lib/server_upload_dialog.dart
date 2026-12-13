import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'server_files.dart';
import 'server_upload.dart';

/// 临时清单只属于当前会话。选择与预检阶段只读，重试需再次确认。
class ServerUploadDialog extends StatefulWidget {
  const ServerUploadDialog(
      {super.key,
      required this.endpoint,
      required this.directory,
      required this.session,
      required this.available,
      required this.current,
      required this.authorize,
      required this.run});
  final String endpoint, directory;
  final ServerUploadSession session;
  final ValueNotifier<bool> available;
  final bool Function() current;
  final Future<bool> Function() authorize;
  final Future<void> Function(ServerUploadBatch batch,
      ServerTransferCancel cancel, void Function() refresh) run;

  @override
  State<ServerUploadDialog> createState() => _UploadDialogState();
}

class _UploadDialogState extends State<ServerUploadDialog> {
  ServerUploadBatch? _batch;
  ServerTransferCancel? _cancel;
  final _scroll = ScrollController(keepScrollOffset: false);
  String? _error;
  bool _picking = false, _review = false, _attempted = false;
  bool get _busy => _cancel != null || _picking;
  bool get _live => mounted && widget.available.value && widget.current();

  @override
  void initState() {
    super.initState();
    widget.available.addListener(_availabilityChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _choose());
  }

  void _availabilityChanged() {
    if (!widget.available.value) _cancel?.cancel();
  }

  @override
  void dispose() {
    widget.available.removeListener(_availabilityChanged);
    _cancel?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  void _top() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _choose() async {
    if (_busy || !_live || _attempted) return;
    setState(() {
      _picking = true;
      _batch = null;
      _error = null;
      _review = false;
    });
    try {
      final picks = await FilePicker.platform.pickFiles(
          dialogTitle: '选择要上传的普通文件',
          allowMultiple: true,
          withData: false,
          allowCompression: false);
      if (!_live || picks == null || picks.files.isEmpty) return;
      final files = <File>[];
      for (final picked in picks.files) {
        final path = picked.path;
        if (path == null ||
            path.isEmpty ||
            File(path).uri.pathSegments.last != picked.name) {
          throw const ServerTransferFailure('所选内容无法按原名读取，请选择本机普通文件。');
        }
        files.add(File(path));
      }
      final cancel = ServerTransferCancel(beforeSave: widget.authorize);
      setState(() {
        _picking = false;
        _cancel = cancel;
      });
      final batch = await ServerUploadBatch.prepare(
          session: widget.session,
          directory: widget.directory,
          files: files,
          cancel: cancel);
      if (!_live || cancel.cancelled) return;
      setState(() {
        _batch = batch;
        _review = true;
      });
    } catch (error) {
      if (mounted) {
        setState(() => _error =
            error is ServerTransferFailure ? error.message : '选择文件失败，请重新选择。');
      }
    } finally {
      if (mounted) {
        setState(() {
          _picking = false;
          _cancel = null;
        });
      }
    }
  }

  Future<void> _start() async {
    final batch = _batch;
    if (!_live || _busy || !_review || batch == null || batch.pending.isEmpty) {
      return;
    }
    final cancel = ServerTransferCancel(beforeSave: widget.authorize);
    _top();
    setState(() {
      _cancel = cancel;
      _error = null;
      _review = false;
      _attempted = true;
    });
    try {
      await widget.run(batch, cancel, () {
        if (mounted && identical(_cancel, cancel)) setState(() {});
      });
    } catch (error) {
      if (mounted) {
        setState(() => _error =
            error is ServerTransferFailure ? error.message : '上传已停止，请核实远端目录。');
      }
    } finally {
      if (mounted) setState(() => _cancel = null);
    }
  }

  Widget _row(ServerUploadItem row, int i) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final (label, icon, color) = switch (row.state) {
      ServerUploadState.waiting => (
          '未开始',
          Icons.schedule,
          colors.onSurfaceVariant
        ),
      ServerUploadState.running => (
          '进行中',
          Icons.file_upload_outlined,
          colors.primary
        ),
      ServerUploadState.saved => (
          '已上传',
          Icons.check_circle_outline,
          colors.primary
        ),
      ServerUploadState.failed => ('失败', Icons.error_outline, colors.error),
      ServerUploadState.cancelled => (
          '已取消',
          Icons.stop_circle_outlined,
          colors.onSurfaceVariant
        ),
      ServerUploadState.uncertain => ('待核实', Icons.help_outline, colors.error),
    };
    final digest = 'SHA-256  ${row.sha256}';
    final digestStyle =
        theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace');
    return ExpansionTile(
      key: ValueKey('upload.${_review ? 'file' : 'result'}.${row.name}'),
      tilePadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      childrenPadding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      leading: _review
          ? Text('${i + 1}',
              style:
                  theme.textTheme.titleSmall?.copyWith(color: colors.primary))
          : Icon(icon, size: 22, color: color),
      title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(row.name, style: theme.textTheme.titleSmall),
        Wrap(spacing: 10, children: [
          if (!_review)
            Text(label,
                style: theme.textTheme.labelMedium?.copyWith(color: color)),
          Text('${row.size} B', style: theme.textTheme.bodySmall),
        ]),
        if (!_review && row.message.isNotEmpty)
          Text(row.message,
              style: theme.textTheme.bodySmall?.copyWith(color: color)),
        if (_review) Text(digest, style: digestStyle),
      ]),
      children: [
        SelectableText('本机  ${row.source.file.path}'),
        SelectableText('目标  ${row.path}'),
        if (!_review) SelectableText(digest, style: digestStyle),
      ],
    );
  }

  Widget _actions(bool live) {
    final remaining = _batch?.pending.length ?? 0;
    final cancel = _cancel;
    void close() => Navigator.of(context).pop();
    return Wrap(
        alignment: WrapAlignment.end,
        spacing: 8,
        runSpacing: 4,
        children: [
          if (cancel != null)
            OutlinedButton(
                key: const ValueKey('upload.cancel'),
                onPressed:
                    cancel.cancelled ? null : () => setState(cancel.cancel),
                child: Text(cancel.cancelled
                    ? '正在取消…'
                    : _batch == null
                        ? '取消预检'
                        : '取消上传'))
          else if (!_picking && live && _review) ...[
            TextButton(
                onPressed: _attempted
                    ? () => setState(() => _review = false)
                    : _choose,
                child: Text(_attempted ? '返回结果' : '重新选择')),
            FilledButton(
                key: const ValueKey('upload.start'),
                onPressed: _start,
                child: Text('确认上传 $remaining 项')),
          ] else if (!_picking) ...[
            if (live && _batch == null)
              FilledButton(onPressed: _choose, child: const Text('选择文件')),
            if (live && _attempted && remaining > 0)
              OutlinedButton(
                  key: const ValueKey('upload.retry'),
                  onPressed: () {
                    _top();
                    setState(() => _review = true);
                  },
                  child: Text('重试未完成（$remaining）')),
            if (_batch != null || !live)
              FilledButton(onPressed: close, child: const Text('完成')),
          ]
        ]);
  }

  Widget _section(double height, List<Widget> children) => ConstrainedBox(
      constraints: BoxConstraints(maxHeight: height),
      child: SingleChildScrollView(
          primary: false,
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children)));

  Widget _body(bool live, double height) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final batch = _batch;
    final rows = batch == null
        ? <ServerUploadItem>[]
        : _review
            ? batch.pending
            : batch.items;
    final total = rows.fold<int>(0, (sum, item) => sum + item.size);
    final active =
        rows.where((i) => i.state == ServerUploadState.running).firstOrNull;
    final heading = batch == null
        ? '批量上传'
        : _review
            ? '核对上传清单'
            : _busy
                ? '正在上传'
                : '上传结果';
    final summary = batch == null
        ? '每批 1–64 个文件 · 单件 1 B–2 GiB · 合计最多 8 GiB'
        : _review
            ? '将上传 ${rows.length} 项 · $total B'
            : '已上传 ${batch.saved} / ${rows.length} 项${batch.uncertain == 0 ? '' : ' · ${batch.uncertain} 项待核实'}';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(child: Text(heading, style: theme.textTheme.titleLarge)),
        IconButton(
            key: const ValueKey('upload.close'),
            tooltip: '关闭批量上传',
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close)),
      ]),
      _section(height * .37, [
        SelectableText(widget.endpoint, style: theme.textTheme.titleSmall),
        SelectableText(widget.directory),
        const SizedBox(height: 6),
        Text(summary,
            key: const ValueKey('upload.summary'),
            style: theme.textTheme.titleSmall?.copyWith(color: colors.primary)),
        const SizedBox(height: 4),
        Text(
            _review
                ? '按原名逐件上传并复核 SHA-256。同名不覆盖，遇错即停。展开核对路径。'
                : batch == null
                    ? '确认前只读取本机文件和远端目录。'
                    : _busy
                        ? '取消将停止后续文件，已上传的内容会保留。'
                        : '展开查看路径与摘要。重试会跳过已上传和待核实的文件。',
            style: theme.textTheme.bodySmall),
        if (!live || _error != null)
          Text(!live ? '原会话已结束或授权已变化，请核实目标目录。' : _error!,
              style: TextStyle(color: colors.error)),
      ]),
      const SizedBox(height: 10),
      const Divider(height: 1),
      if (batch == null)
        Expanded(
            child: Center(
                child: Text(_picking
                    ? '等待选择…'
                    : _cancel == null
                        ? '请选择普通文件。'
                        : '正在预检文件、摘要和目标目录…')))
      else
        Expanded(
            child: Scrollbar(
                controller: _scroll,
                child: ListView.separated(
                    key: const ValueKey('upload.list'),
                    controller: _scroll,
                    itemCount: rows.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) => _row(rows[i], i)))),
      const Divider(height: 1),
      const SizedBox(height: 8),
      _section(height * .28, [
        if (active != null) ...[
          Text(
              '第 ${rows.indexOf(active) + 1} 件 · ${active.message} · ${active.done} / ${active.size} B',
              key: const ValueKey('upload.progress')),
          Text(active.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 4),
          LinearProgressIndicator(value: active.done / active.size),
          const SizedBox(height: 5),
        ],
        _actions(live)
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
                      const BoxConstraints(maxWidth: 710, maxHeight: 660),
                  child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                      child: LayoutBuilder(
                          builder: (context, box) =>
                              _body(live, box.maxHeight)))))));
}
