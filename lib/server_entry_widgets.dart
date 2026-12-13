import 'package:flutter/material.dart';

import 'server_connection.dart';
import 'server_files.dart';

String serverEntryType(ServerFile file) => file.link
    ? '符号链接（不操作）'
    : file.directory
        ? '目录'
        : file.regular
            ? '普通文件'
            : '特殊文件（不操作）';
String serverEntrySize(ServerFile file) {
  if (file.link) return '不读取链接目标大小';
  if (file.directory) return '目录内容大小未统计';
  if (file.size < 0) return '大小未知';
  if (file.size < 1024) return '${file.size} B';
  final units = ['KiB', 'MiB', 'GiB', 'TiB'];
  var value = file.size / 1024;
  var index = 0;
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024;
    index++;
  }
  return '${value.toStringAsFixed(1)} ${units[index]}（${file.size} B）';
}

String serverEntryTime(int? modified) {
  if (modified == null) return '修改时间未提供';
  try {
    return '修改 ${DateTime.fromMillisecondsSinceEpoch(modified * 1000, isUtc: true).toLocal().toString().split('.').first} · 本地';
  } catch (_) {
    return '修改时间无效';
  }
}

String serverEntryMode(int? mode) => mode == null
    ? '权限未提供'
    : '权限 ${(mode & 0xfff).toRadixString(8).padLeft(4, '0')}';

Future<void> serverEntryDetails(
        BuildContext context, String endpoint, ServerFile file) =>
    showDialog<void>(
        context: context,
        builder: (dialog) => AlertDialog(
              scrollable: true,
              title: const Text('远端条目属性'),
              content: SizedBox(
                  width: 520,
                  child: SelectionArea(
                      child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(file.name,
                          style: const TextStyle(fontWeight: FontWeight.w600)),
                      const SizedBox(height: 8),
                      Text(endpoint),
                      Text(file.path),
                      const SizedBox(height: 12),
                      Text(serverEntryType(file)),
                      Text(serverEntrySize(file)),
                      Text(serverEntryTime(file.modified)),
                      Text(serverEntryMode(file.mode)),
                      if (file.uid != null || file.gid != null)
                        Text(
                            'UID ${file.uid ?? '未知'} · GID ${file.gid ?? '未知'}'),
                      const SizedBox(height: 12),
                      const Text('属性来自上次目录读取；不统计子目录容量，也不修改远端权限。'),
                    ],
                  ))),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(dialog),
                    child: const Text('关闭'))
              ],
            ));

Future<String?> serverEntryTarget(BuildContext context,
        {required String endpoint,
        required String parent,
        ServerFile? source}) =>
    showDialog<String>(
        context: context,
        builder: (_) =>
            _EntryDialog(endpoint: endpoint, parent: parent, source: source));

class _EntryDialog extends StatefulWidget {
  const _EntryDialog(
      {required this.endpoint, required this.parent, this.source});
  final String endpoint, parent;
  final ServerFile? source;
  @override
  State<_EntryDialog> createState() => _EntryDialogState();
}

class _EntryDialogState extends State<_EntryDialog> {
  late final _name = TextEditingController(text: widget.source?.name ?? '');
  String? _error;
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _confirm() {
    final error = serverFileNameError(_name.text);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    if (widget.source?.name.toLowerCase() == _name.text.toLowerCase()) {
      setState(() => _error = '新名称须不同，不支持仅修改大小写。');
      return;
    }
    Navigator.pop(context, _name.text);
  }

  @override
  Widget build(BuildContext context) {
    final source = widget.source;
    final target = '${widget.parent == '/' ? '' : widget.parent}/${_name.text}';
    return AlertDialog(
      scrollable: true,
      title: Text(source == null ? '新建单层目录' : '同目录重命名'),
      content: SizedBox(
          width: 560,
          child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(widget.endpoint,
                    style: const TextStyle(fontWeight: FontWeight.w600)),
                if (source != null) ...[
                  const SizedBox(height: 12),
                  const Text('原条目'),
                  SelectableText(source.path),
                  Text(
                      '${serverEntryType(source)} · ${serverEntrySize(source)}'),
                  Text(serverEntryTime(source.modified)),
                ],
                const SizedBox(height: 12),
                TextField(
                    key: const ValueKey('server.entry-name'),
                    controller: _name,
                    autofocus: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                        labelText: source == null ? '新目录名称' : '新名称',
                        errorText: _error),
                    onChanged: (_) => setState(() => _error = null)),
                const SizedBox(height: 12),
                const Text('完整目标路径'),
                SelectableText(target,
                    key: const ValueKey('server.entry-target')),
                const SizedBox(height: 12),
                Text(source == null
                    ? '只创建当前目录下的一层；已存在的目标（含链接）一律不覆盖。请求以 0700 创建，不修改已有条目的权限。'
                    : '仅在同一目录内重命名，不覆盖已有目标、不移动子目录或文件内容。本机服务配置不会自动修改。'),
                const SizedBox(height: 6),
                const Text('操作发出后不能撤销请求；若响应中断，需刷新目录核对，不能直接重试。'),
              ])),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
            key: const ValueKey('server.entry-confirm'),
            onPressed: _confirm,
            child: Text(source == null ? '确认新建目录' : '确认重命名'))
      ],
    );
  }
}
