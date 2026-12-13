import 'dart:async';

import 'package:flutter/material.dart';

import 'server_connection.dart';
import 'server_entry_widgets.dart';
import 'server_permissions.dart';

/// 只审阅当前目录快照，返回用户确认的低九位。调用方须重新核对授权和远端属性。
Future<int?> serverPermissionDialog(BuildContext context,
    {required ServerFile file,
    required String endpoint,
    required String? protectedTarget,
    required bool Function() isCurrent}) async {
  if (!isCurrent()) return null;
  return showDialog<int>(
      context: context,
      builder: (_) => _PermissionDialog(
          file: file,
          endpoint: endpoint,
          protectedTarget: protectedTarget,
          isCurrent: isCurrent));
}

class _PermissionDialog extends StatefulWidget {
  const _PermissionDialog({
    required this.file,
    required this.endpoint,
    required this.protectedTarget,
    required this.isCurrent,
  });

  final ServerFile file;
  final String endpoint;
  final String? protectedTarget;
  final bool Function() isCurrent;

  @override
  State<_PermissionDialog> createState() => _PermissionDialogState();
}

class _PermissionDialogState extends State<_PermissionDialog>
    with WidgetsBindingObserver {
  static const _labels = ['读', '写', '执行'];
  late final int _original = (widget.file.mode ?? 0) & 0x1ff;
  late int _mode = _original;
  late final Timer _guard;
  bool _nameMatches = false, _expired = false, _closing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _guard = Timer.periodic(const Duration(milliseconds: 400), (_) {
      if (_expired || !widget.isCurrent()) _expire();
    });
  }

  @override
  void dispose() {
    _guard.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _expire();
  }

  void _expire() {
    if (!mounted || _closing) return;
    // 若上方另有弹窗，先清空本页，等自己重新位于顶部再退出。
    if (!_expired) setState(() => _expired = true);
    _close();
  }

  void _close([int? result]) {
    if (_closing || ModalRoute.of(context)?.isCurrent != true) return;
    _closing = true;
    _guard.cancel();
    Navigator.of(context).pop(result);
  }

  String? get _modeError => _mode == _original
      ? null
      : serverPermissionError(widget.file, mode: _mode);

  bool get _ready =>
      _mode != _original &&
      (widget.protectedTarget == null || _nameMatches) &&
      _modeError == null;

  void _confirm() {
    if (_expired || !widget.isCurrent()) return _expire();
    if (serverPermissionError(widget.file) == null && _ready) _close(_mode);
  }

  String _octal(int mode) => mode.toRadixString(8).padLeft(4, '0');

  Widget _bit(String role, int shift, int index) {
    final bit = (4 >> index) << shift;
    final value = (_mode & bit) != 0;
    final label = '$role${_labels[index]}';
    if (shift == 6 || (_original & bit) == 0) {
      return Semantics(
          label: label,
          checked: value,
          enabled: false,
          child: Icon(value ? Icons.check : Icons.remove,
              color: Theme.of(context).colorScheme.onSurfaceVariant, size: 18));
    }
    return Center(
        child: Checkbox(
            key: ValueKey('server.permissions.bit.$bit'),
            semanticLabel: label,
            value: value,
            onChanged: (checked) => setState(() {
                  _mode = checked == true ? _mode | bit : _mode & ~bit;
                })));
  }

  TableRow _row(String role, int shift) => TableRow(children: [
        Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(role)),
        for (var index = 0; index < 3; index++) _bit(role, shift, index)
      ]);

  Widget _review(ThemeData theme) {
    final file = widget.file;
    final colors = theme.colorScheme;
    final warning = colors.brightness == Brightness.dark
        ? const Color(0xffffce80)
        : const Color(0xff804800);
    final protected = widget.protectedTarget;
    final error = _modeError;
    return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.endpoint, style: theme.textTheme.titleSmall),
          Text(file.path),
          Text(
              'UID ${file.uid ?? '未知'} · GID ${file.gid ?? '未知'} · ${serverEntrySize(file)}',
              style: theme.textTheme.bodySmall),
          const SizedBox(height: 12),
          Wrap(
              spacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('文件权限'),
                Text('${_octal(_original)} → ${_octal(_mode)}',
                    style: theme.textTheme.titleMedium?.copyWith(
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        color: colors.primary)),
              ]),
          const SizedBox(height: 8),
          Table(
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              border: TableBorder(
                  horizontalInside: BorderSide(color: colors.outlineVariant)),
              children: [
                TableRow(children: [
                  const Text('权限'),
                  for (final label in _labels)
                    Center(
                        child: Text(label, style: theme.textTheme.labelMedium)),
                ]),
                _row('属主', 6),
                _row('同组', 3),
                _row('其他', 0),
              ]),
          Wrap(spacing: 8, children: [
            OutlinedButton(
                key: const ValueKey('server.permissions.private'),
                onPressed: (_mode & 0x3f) == 0
                    ? null
                    : () => setState(() => _mode &= 0x1c0),
                child: const Text('仅限属主')),
            TextButton(
                key: const ValueKey('server.permissions.removeWrite'),
                onPressed: (_mode & 0x12) == 0
                    ? null
                    : () => setState(() => _mode &= ~0x12),
                child: const Text('撤去同组和其他的写入权')),
          ]),
          const SizedBox(height: 4),
          Text('属主权限保持不变。只能撤去同组或其他用户已有的权限。', style: theme.textTheme.bodySmall),
          const SizedBox(height: 10),
          Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(7),
                  color: warning.withOpacity(0.10)),
              child:
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(Icons.warning_amber_rounded, size: 20, color: warning),
                const SizedBox(width: 8),
                Expanded(
                    child: Text('收紧权限可能中断服务。更改也会影响此文件的所有硬链接，并可能改变 ACL 掩码。',
                        style: theme.textTheme.bodyMedium
                            ?.copyWith(color: warning)))
              ])),
          if (protected != null) ...[
            const SizedBox(height: 12),
            Text('受保护实例 · $protected',
                style:
                    theme.textTheme.titleSmall?.copyWith(color: colors.error)),
            const SizedBox(height: 8),
            TextField(
                key: const ValueKey('server.permissions.name'),
                autocorrect: false,
                enableSuggestions: false,
                enableInteractiveSelection: false,
                textInputAction: TextInputAction.done,
                decoration: const InputDecoration(
                    isDense: true,
                    labelText: '手输完整文件名以确认',
                    hintText: '区分大小写，不含路径'),
                onChanged: (text) =>
                    setState(() => _nameMatches = text == file.name)),
          ],
          if (error != null) Text(error, style: TextStyle(color: colors.error))
        ]);
  }

  @override
  Widget build(BuildContext context) {
    if (_expired) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final issue = serverPermissionError(widget.file);
    final slim = MediaQuery.sizeOf(context).width < 500;
    return AlertDialog(
        scrollable: true,
        insetPadding:
            EdgeInsets.symmetric(horizontal: slim ? 12 : 32, vertical: 12),
        title: const Text('收紧文件权限'),
        titlePadding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
        contentPadding: const EdgeInsets.fromLTRB(20, 10, 20, 12),
        content: SizedBox(
            width: 480,
            child: issue == null
                ? _review(theme)
                : Text(issue,
                    style: TextStyle(color: theme.colorScheme.error))),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        actions: [
          TextButton(
              key: const ValueKey('server.permissions.cancel'),
              onPressed: () => _close(),
              child: const Text('取消')),
          if (issue == null)
            FilledButton(
                key: const ValueKey('server.permissions.confirm'),
                onPressed: _ready ? _confirm : null,
                child: const Text('确认收紧'))
        ]);
  }
}
