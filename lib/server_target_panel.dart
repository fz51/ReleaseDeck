import 'package:flutter/material.dart';
import 'server_target.dart';

/// 展示的是发起排障的项目实例。普通会话和主机簿没有该上下文。
class ServerTargetPanel extends StatelessWidget {
  const ServerTargetPanel({
    super.key,
    required this.source,
    required this.connected,
    required this.files,
    required this.directory,
    required this.blocked,
    required this.openRoot,
    required this.readLog,
    this.compact = false,
  });

  final ServerTarget source;
  final bool connected, files, directory, blocked, compact;
  final VoidCallback openRoot, readLog;

  @override
  Widget build(BuildContext context) {
    final target = source.target;
    final service = target.service;
    final theme = Theme.of(context);
    final c = theme.colorScheme;
    final protected = target.stage.protected;
    final warning = theme.brightness == Brightness.dark
        ? const Color(0xffffcd7e)
        : const Color(0xff894700);
    final accent = protected ? warning : c.primary;
    final caption = Text(target.caption,
        key: const ValueKey('server.target.caption'),
        maxLines: compact ? 1 : null,
        overflow: compact ? TextOverflow.ellipsis : null,
        style:
            theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600));
    final title = Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
      if (protected) ...[
        DecoratedBox(
            decoration: BoxDecoration(
                color: warning.withOpacity(.1),
                borderRadius: BorderRadius.circular(4)),
            child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                child: Text('受保护',
                    style: theme.textTheme.labelMedium?.copyWith(
                        color: warning, fontWeight: FontWeight.bold)))),
        const SizedBox(width: 8),
      ],
      Expanded(
          child: compact
              ? Tooltip(message: target.caption, child: caption)
              : caption)
    ]);
    Widget action(String key, String label, IconData icon, String path,
        VoidCallback run) {
      final onPressed = blocked ? null : run;
      final id = ValueKey('server.target.$key');
      final child = key == 'root'
          ? FilledButton.icon(
              key: id,
              icon: Icon(icon, size: 17),
              label: Text(label),
              onPressed: onPressed)
          : OutlinedButton.icon(
              key: id,
              icon: Icon(icon, size: 17),
              label: Text(label),
              onPressed: onPressed);
      return Tooltip(message: path, child: child);
    }

    final actions = Wrap(spacing: 8, runSpacing: 4, children: [
      if (directory && source.canOpenRoot)
        action('root', '打开部署目录', Icons.folder_open_outlined, service.root,
            openRoot),
      if (source.canOpenLog)
        action(
            'log', '读取服务日志', Icons.subject_outlined, service.logFile, readLog)
    ]);
    final available = connected && files && actions.children.isNotEmpty;
    final text = theme.textTheme.bodySmall?.copyWith(color: c.onSurfaceVariant);
    return LayoutBuilder(builder: (context, bounds) {
      final wide = bounds.maxWidth >= 820 &&
          MediaQuery.textScalerOf(context).scale(14) <= 19;
      if (compact) {
        return Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(children: [
              Expanded(child: title),
              if (available && wide) actions
            ]));
      }
      final details =
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        title,
        const SizedBox(height: 6),
        Text(service.endpoint,
            style:
                theme.textTheme.bodyMedium?.copyWith(fontFamily: 'monospace')),
        if (source.canOpenRoot) Text('部署目录  ${service.root}', style: text),
        if (source.canOpenLog) Text('服务日志  ${service.logFile}', style: text),
        if (!connected) ...[
          const SizedBox(height: 6),
          Text('此标签只连接所选实例。请单独认证，其他主机可在新标签打开。', style: text),
        ],
        if (protected) ...[
          const SizedBox(height: 6),
          Text('操作会直接作用于主机，请先核实现场与路径。', style: text?.copyWith(color: warning)),
        ],
        if (available && !wide) ...[
          const SizedBox(height: 8),
          actions,
        ],
      ]);
      return Container(
          key: const ValueKey('server.target.panel'),
          padding: const EdgeInsets.only(left: 14),
          decoration: BoxDecoration(
              border: Border(left: BorderSide(width: 3, color: accent))),
          child: wide && available
              ? Row(children: [
                  Expanded(child: details),
                  const SizedBox(width: 14),
                  ConstrainedBox(
                      constraints:
                          BoxConstraints(maxWidth: bounds.maxWidth * .45),
                      child: actions),
                ])
              : details);
    });
  }
}
