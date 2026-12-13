import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'server_compare.dart';
import 'server_connection.dart';
import 'server_entry_widgets.dart';
import 'server_preview.dart';

class ServerCompareDialog extends StatefulWidget {
  const ServerCompareDialog({
    super.key,
    required this.file,
    required this.endpoint,
    required this.files,
    required this.read,
    required this.checkIdentity,
    required this.isCurrent,
    this.pickLocal,
    this.computeSteps,
  });
  final ServerFile file;
  final String endpoint;
  final List<ServerFile> files;
  final Future<String> Function(ServerFile) read;
  final Future<void> Function() checkIdentity;
  final bool Function() isCurrent;
  final Future<File?> Function()? pickLocal;
  final CompareSteps? computeSteps;

  @override
  State<ServerCompareDialog> createState() => _CompareDialogState();
}

class _CompareDialogState extends State<ServerCompareDialog>
    with WidgetsBindingObserver {
  CompareSelection? _selection;
  Timer? _timer;
  bool _checking = false, _closed = false, _loading = false, _picking = false;
  bool _spaces = false, _all = false;
  final _filter = TextEditingController();
  final _keys = FocusNode(skipTraversal: true);
  String? _error;
  ComparedText? _diff;
  ServerFile? _other;
  File? _local;
  int _index = 0;
  bool get _active => mounted && !_closed && widget.isCurrent();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    try {
      _selection = CompareSelection(widget.file, widget.files);
      _timer =
          Timer.periodic(const Duration(milliseconds: 750), (_) => _verify());
    } on ServerPreviewFailure catch (e) {
      _closed = true;
      _error = e.message;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Paused/hidden stops Flutter frames. Release references here instead of
    // relying on the navigator's next rendered frame to dispose this state.
    if (state != AppLifecycleState.resumed &&
        !(state == AppLifecycleState.inactive && _picking)) {
      _revoke();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _closed = true;
    _timer?.cancel();
    _keys.dispose();
    _filter.dispose();
    super.dispose();
  }

  void _clear() {
    _filter.clear();
    _other = null;
    _local = null;
    _error = null;
    _diff = null;
    _index = 0;
    _spaces = false;
    _all = false;
  }

  void _revoke() {
    if (!mounted || _closed) return;
    _timer?.cancel();
    setState(() {
      _clear();
      _selection = null;
      _closed = true;
      _loading = false;
      _error = '连接授权已变化或无法核验，请重新连接。';
    });
  }

  Future<void> _verify() async {
    if (!mounted || _closed || _checking || _picking || _loading) return;
    if (!_active) return _revoke();
    _checking = true;
    try {
      await widget.checkIdentity();
      if (!_picking && !_active) _revoke();
    } catch (_) {
      if (!_picking) _revoke();
    } finally {
      _checking = false;
    }
  }

  Future<void> _compare(
      {ServerFile? remote, File? local, bool pick = false}) async {
    if (!_active || _loading || _selection == null) return;
    // Leave the search field without removing focus from this dialog.
    _keys.requestFocus();
    setState(() {
      _clear();
      _loading = true;
    });
    try {
      if (pick) {
        await widget.checkIdentity();
        if (!_active) return;
        _picking = true;
        try {
          local = await widget.pickLocal!();
        } finally {
          _picking = false;
        }
        if (local == null || !_active) return;
      }
      final diff = await _selection!.compare(
          remote: remote,
          local: local,
          read: widget.read,
          isCurrent: () => _active,
          checkIdentity: widget.checkIdentity,
          computeSteps: widget.computeSteps);
      if (!_active) return;
      _diff = diff;
      _other = remote;
      _local = local;
    } on ServerPreviewFailure catch (e) {
      if (_active) _error = e.message;
    } catch (_) {
      if (_active) _error = '无法完成对比，请核对文件、授权与本机核心。';
    } finally {
      if (_active) {
        setState(() => _loading = false);
      } else {
        _revoke();
      }
    }
  }

  void _choose() {
    if (_active && !_loading) setState(_clear);
  }

  void _jump(int delta) {
    final count = _diff?.changes.length ?? 0;
    if (!_active || count < 2) return;
    setState(() {
      _index = (_index + delta) % count;
      _all = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final diff = _diff;
    // Keep a stable panel for navigation between changes. Use the taller
    // layout for full files, large type and narrow, wrapped columns.
    final compactResult = diff != null &&
        !_all &&
        diff.changes.isNotEmpty &&
        MediaQuery.sizeOf(context).width >= 800 &&
        MediaQuery.textScalerOf(context).scale(14) <= 16 &&
        diff.changes.every((block) => block.end - block.start <= 6);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.f7): () => _jump(1),
        const SingleActivator(LogicalKeyboardKey.f7, shift: true): () =>
            _jump(-1)
      },
      child: Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
        clipBehavior: Clip.antiAlias,
        backgroundColor: colors.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: Focus(
          focusNode: _keys,
          autofocus: true,
          child: ConstrainedBox(
            constraints: BoxConstraints(
                maxWidth: 1050, maxHeight: compactResult ? 508 : 640),
            child: LayoutBuilder(builder: (context, box) {
              final narrow = box.maxWidth < 540 ||
                  MediaQuery.textScalerOf(context).scale(14) > 20;
              final pad = narrow ? 12.0 : 22.0;
              final dense = box.maxHeight < 440;
              final alert = colors.error;
              return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                        padding: EdgeInsets.fromLTRB(pad, 4, 6, 4),
                        child: Row(children: [
                          if (!narrow) ...[
                            Icon(Icons.difference_outlined,
                                color: colors.primary),
                            const SizedBox(width: 10)
                          ],
                          Expanded(
                              child: Text('对比文本',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleMedium)),
                          if (diff != null && !narrow) ...[
                            TextButton.icon(
                                key: const ValueKey('server.compare.choose'),
                                onPressed: _choose,
                                icon: const Icon(Icons.find_replace, size: 19),
                                label: const Text('切换对照')),
                            TextButton.icon(
                                key: const ValueKey('server.compare.recheck'),
                                onPressed: () =>
                                    _compare(remote: _other, local: _local),
                                icon: const Icon(Icons.refresh, size: 19),
                                label: const Text('重新核对')),
                            const SizedBox(width: 10),
                          ] else if (diff != null) ...[
                            IconButton(
                                key: const ValueKey('server.compare.choose'),
                                tooltip: '选择其他文件',
                                onPressed: _choose,
                                icon: const Icon(Icons.find_replace)),
                            IconButton(
                                key: const ValueKey('server.compare.recheck'),
                                tooltip: '重新读取并核对',
                                onPressed: () =>
                                    _compare(remote: _other, local: _local),
                                icon: const Icon(Icons.refresh))
                          ],
                          IconButton(
                              key: const ValueKey('server.compare.close'),
                              tooltip: '关闭对比',
                              onPressed: () => Navigator.of(context).pop(),
                              icon: const Icon(Icons.close))
                        ])),
                    const Divider(height: 1),
                    if (_loading)
                      const Expanded(
                          child: Center(
                              child: SingleChildScrollView(
                                  child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                            CircularProgressIndicator(),
                            SizedBox(height: 12),
                            Text('正在核对两侧文本…')
                          ]))))
                    else if (_error != null)
                      Expanded(
                          child: Center(
                              child: SingleChildScrollView(
                                  padding: EdgeInsets.all(pad),
                                  child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(Icons.error_outline, color: alert),
                                        const SizedBox(height: 10),
                                        Text(_error!,
                                            key: const ValueKey(
                                                'server.compare.error'),
                                            textAlign: TextAlign.center,
                                            style: TextStyle(color: alert)),
                                        if (!_closed) ...[
                                          const SizedBox(height: 12),
                                          OutlinedButton(
                                              key: const ValueKey(
                                                  'server.compare.choose'),
                                              onPressed: _choose,
                                              child: const Text('选择其他文件'))
                                        ]
                                      ]))))
                    else if (diff == null)
                      Expanded(child: _options(theme, pad, dense))
                    else
                      Expanded(
                          key: const ValueKey('server.compare.result'),
                          child: _result(theme, pad, narrow, dense, diff)),
                  ]);
            }),
          ),
        ),
      ),
    );
  }

  Widget _options(ThemeData theme, double pad, bool dense) {
    final filter = _filter.text.trim().toLowerCase();
    final available = _selection!.options;
    final entries =
        available.where((f) => f.name.toLowerCase().contains(filter)).toList();
    final pick = widget.pickLocal;
    return ListView.builder(
        key: const ValueKey('server.compare.files'),
        padding: EdgeInsets.fromLTRB(pad, 12, pad, 16),
        itemCount: entries.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(widget.endpoint, style: theme.textTheme.labelMedium),
                  const SizedBox(height: 4),
                  Text(widget.file.path, style: theme.textTheme.titleSmall),
                  const SizedBox(height: 6),
                  Text('选择右侧文件。仅比较脱敏后的 UTF-8 文本，每份最多 64 KiB、4096 行。不会写入任何一侧。',
                      style: theme.textTheme.bodySmall),
                  if (pick != null)
                    Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: OutlinedButton.icon(
                            key: const ValueKey('server.compare.local'),
                            icon: const Icon(Icons.computer_outlined, size: 18),
                            onPressed: () => _compare(pick: true),
                            label: const Text('选择本机文件'))),
                  const SizedBox(height: 14),
                  if (available.isNotEmpty)
                    TextField(
                        key: const ValueKey('server.compare.filter'),
                        controller: _filter,
                        autocorrect: false,
                        enableSuggestions: false,
                        onChanged: (_) => setState(() {}),
                        decoration: const InputDecoration(
                            isDense: true,
                            prefixIcon: Icon(Icons.search),
                            hintText: '筛选同目录文件')),
                  const SizedBox(height: 10),
                  if (entries.isEmpty)
                    Text(available.isEmpty
                        ? '同目录下没有其他可对比的普通文件。'
                        : '没有符合筛选条件的文件。')
                  else
                    Text('同一远程目录  ·  ${entries.length} 项',
                        style: theme.textTheme.labelMedium),
                ]);
          }
          final item = entries[index - 1];
          return ListTile(
            key: ValueKey('server.compare.other.${item.path}'),
            dense: dense,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.description_outlined),
            title: Text(item.name),
            subtitle: Text(serverEntrySize(item)),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _compare(remote: item),
          );
        });
  }

  Widget _result(
      ThemeData theme, double pad, bool narrow, bool dense, ComparedText diff) {
    final colors = theme.colorScheme;
    final count = diff.changes.length;
    final name = _other?.name ?? _local!.uri.pathSegments.last;
    final note = diff.ending;
    final block = count == 0 || _all ? null : diff.changes[_index];
    final start = block == null
        ? 0
        : (block.start - 2)
            .clamp(_index == 0 ? 0 : diff.changes[_index - 1].end, block.start)
            .toInt();
    final end = block == null
        ? diff.rows.length
        : (block.end + 2)
            .clamp(
                block.end,
                _index + 1 == count
                    ? diff.rows.length
                    : diff.changes[_index + 1].start)
            .toInt();
    final dark = theme.brightness == Brightness.dark;
    final green = dark ? const Color(0xff81d8b1) : const Color(0xff116943);
    final red = colors.error;
    final mono = theme.textTheme.bodyMedium!
        .copyWith(fontFamily: 'monospace', height: 1.5);
    final dim = mono.copyWith(color: colors.onSurfaceVariant, fontSize: 12);
    final right = _other == null ? '本机' : '同目录';
    final wide = !narrow && MediaQuery.sizeOf(context).width >= 800;
    final side = wide ? sideBySide(diff.rows, start, end) : null;
    final width = MediaQuery.textScalerOf(context)
        .scale(narrow ? 30 : 42)
        .clamp(26.0, 60.0)
        .toDouble();

    Widget number(int? n) => SizedBox(
        width: width,
        child: Text(n?.toString() ?? '', style: dim, textAlign: TextAlign.end));
    Widget cell(ComparedLine? row, {bool rightColumn = false}) {
      if (row == null) {
        return ColoredBox(
            color: colors.onSurface.withOpacity(.04), child: const SizedBox());
      }
      final color = row.left == null
          ? green
          : row.right == null
              ? red
              : null;
      final content = _spaces
          ? row.text.replaceAll(' ', '·').replaceAll('\t', '→   ')
          : row.text;
      return ColoredBox(
          color: color?.withOpacity(dark ? .13 : .075) ?? Colors.transparent,
          child: Padding(
              padding: EdgeInsets.symmetric(
                  horizontal: narrow ? 4 : 10, vertical: 5),
              child:
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (wide)
                  number(rightColumn ? row.right : row.left)
                else ...[number(row.left), number(row.right)],
                SizedBox(
                    width: narrow ? 24 : 32,
                    child: Text(
                        row.left == null
                            ? '+'
                            : row.right == null
                                ? '−'
                                : '',
                        textAlign: TextAlign.center,
                        style: mono.copyWith(
                            color: color, fontWeight: FontWeight.bold))),
                Expanded(
                    child: Text(content.isEmpty ? '（空行）' : content,
                        style: mono.copyWith(
                            color: color ?? colors.onSurface,
                            fontStyle:
                                content.isEmpty ? FontStyle.italic : null))),
              ])));
    }

    Widget half(SideBySideLine pair) {
      return IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(child: cell(pair.left)),
        VerticalDivider(width: 1, thickness: 1, color: colors.outlineVariant),
        Expanded(child: cell(pair.right, rightColumn: true)),
      ]));
    }

    Widget source(String label, String path, IconData icon) {
      return Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        Icon(icon, size: 16, color: colors.onSurfaceVariant),
        const SizedBox(width: 8),
        Text(label,
            style: theme.textTheme.labelMedium
                ?.copyWith(color: colors.onSurfaceVariant)),
        const SizedBox(width: 8),
        Expanded(child: Text(path, style: theme.textTheme.titleSmall)),
      ]);
    }

    final a = source('左', widget.file.path, Icons.dns_outlined);
    final b = source('右 · $right', name,
        _other == null ? Icons.computer : Icons.dns_outlined);
    final label = theme.textTheme.labelLarge;
    final controls = Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 2,
        children: [
          if (count > 0) ...[
            Text('−${diff.removed}',
                style: mono.copyWith(color: red, fontWeight: FontWeight.w600)),
            const SizedBox(width: 6),
            Text('+${diff.added}',
                style:
                    mono.copyWith(color: green, fontWeight: FontWeight.w600)),
            const SizedBox(width: 6),
            if (count > 1 && !_all)
              IconButton(
                  key: const ValueKey('server.compare.previous'),
                  tooltip: '上一处差异（Shift+F7）',
                  onPressed: () => _jump(-1),
                  icon: const Icon(Icons.keyboard_arrow_up)),
            Text(_all ? '共 $count 处' : '${_index + 1} / $count 处',
                style: label),
            if (count > 1 && !_all)
              IconButton(
                  key: const ValueKey('server.compare.next'),
                  tooltip: '下一处差异（F7）',
                  onPressed: () => _jump(1),
                  icon: const Icon(Icons.keyboard_arrow_down)),
            if (narrow)
              IconButton(
                  key: const ValueKey('server.compare.all'),
                  tooltip: _all ? '仅看差异' : '查看全文',
                  isSelected: _all,
                  onPressed: () => setState(() => _all = !_all),
                  icon: const Icon(Icons.subject))
            else
              TextButton.icon(
                  key: const ValueKey('server.compare.all'),
                  onPressed: () => setState(() => _all = !_all),
                  icon: Icon(_all ? Icons.difference_outlined : Icons.subject,
                      size: 17),
                  label: Text(_all ? '仅看差异' : '查看全文')),
          ],
          IconButton(
              key: const ValueKey('server.compare.spaces'),
              tooltip: '显示空格与制表符',
              isSelected: _spaces,
              onPressed: () => setState(() => _spaces = !_spaces),
              icon: const Icon(Icons.space_bar))
        ]);
    return LayoutBuilder(builder: (context, box) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        ConstrainedBox(
            constraints:
                BoxConstraints(maxHeight: box.maxHeight * (narrow ? .52 : .48)),
            child: SingleChildScrollView(
                primary: false,
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                          padding:
                              EdgeInsets.fromLTRB(pad, dense ? 3 : 10, pad, 4),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(children: [
                                  Icon(Icons.lock_outline,
                                      size: 15, color: colors.primary),
                                  const SizedBox(width: 6),
                                  Expanded(
                                      child: Text(widget.endpoint,
                                          style: theme.textTheme.labelMedium))
                                ]),
                                const SizedBox(height: 5),
                                Text('比较脱敏后的文本，已统一换行符。隐藏内容和原始字节可能不同。',
                                    style: theme.textTheme.bodySmall),
                                if (diff.same)
                                  Text(diff.rows.isEmpty ? '两侧均为空文本' : '可见文本相同',
                                      style: label?.copyWith(
                                          color: colors.primary)),
                                if (note != null)
                                  Text(note,
                                      style: label?.copyWith(
                                          color: colors.primary)),
                                if (diff.rows.isNotEmpty) controls,
                              ])),
                      ColoredBox(
                          color: colors.onSurface.withOpacity(dark ? .06 : .04),
                          child: Padding(
                              padding: EdgeInsets.symmetric(
                                  horizontal: pad, vertical: 10),
                              child: wide
                                  ? Row(children: [
                                      Expanded(child: a),
                                      const SizedBox(width: 36),
                                      Expanded(child: b)
                                    ])
                                  : Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                          a,
                                          const SizedBox(height: 5),
                                          b
                                        ]))),
                    ]))),
        const Divider(height: 1),
        Expanded(
            child: diff.rows.isEmpty
                ? const Center(child: Text('没有可显示的行'))
                : ListView.builder(
                    key: ValueKey('compare.lines.$_index.$_all.$wide'),
                    primary: false,
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    itemCount: side?.length ?? (end - start),
                    itemBuilder: (context, index) => side == null
                        ? cell(diff.rows[start + index])
                        : half(side[index]))),
        if (!dense && diff.rows.isNotEmpty) ...[
          const Divider(height: 1),
          Padding(
              padding: EdgeInsets.symmetric(horizontal: pad, vertical: 8),
              child: Wrap(
                  spacing: 14,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                        '左 ${diff.rows.length - diff.added} 行   ·   右 ${diff.rows.length - diff.removed} 行',
                        style: theme.textTheme.labelMedium),
                    Text(block == null ? '全文' : '每处最多显示前后 2 行',
                        style: theme.textTheme.bodySmall),
                    if (!narrow && count > 1)
                      Text('F7 下一处   ·   Shift+F7 上一处',
                          style: theme.textTheme.bodySmall)
                  ])),
        ],
      ]);
    });
  }
}
