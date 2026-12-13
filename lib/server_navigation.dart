import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'server_bookmarks.dart';
import 'server_connection.dart';
import 'server_entry_widgets.dart';
import 'server_compare.dart';
import 'server_preview.dart';

/// Render only the last confirmed SFTP directory. Never parse a shell command,
/// a URI or the user's unsubmitted address as a destination.
class ServerDirectoryTrail extends StatelessWidget {
  const ServerDirectoryTrail({
    super.key,
    required this.directory,
    required this.enabled,
    required this.browse,
    required this.refresh,
    required this.copy,
    this.toggleTools,
    this.collapsed = false,
  });

  final String directory;
  final bool enabled;
  final ValueChanged<String> browse;
  final VoidCallback refresh, copy;
  final VoidCallback? toggleTools;
  final bool collapsed;

  @override
  Widget build(BuildContext context) {
    if (!serverBookmarkPath(directory)) {
      return const Text('当前路径无法安全显示，请重新读取目录。');
    }
    final names =
        directory == '/' ? <String>[] : directory.substring(1).split('/');
    final colors = Theme.of(context).colorScheme;
    final height = MediaQuery.textScalerOf(context).scale(15) + 25;
    final valid = enabled && names.isNotEmpty;
    return SizedBox(
        height: height,
        child: Row(children: [
          IconButton(
            key: const ValueKey('server.crumb.0'),
            tooltip: '根目录 /',
            onPressed: valid ? () => browse('/') : null,
            icon: const Icon(Icons.folder_open_outlined, size: 19),
            visualDensity: VisualDensity.compact,
          ),
          if (names.isEmpty)
            const Expanded(child: Text('/'))
          else
            Expanded(child: LayoutBuilder(builder: (context, box) {
              // Long paths open at the leaf. Only visible segments are built.
              return Align(
                  alignment: Alignment.centerLeft,
                  child: ListView.builder(
                    key: ValueKey(directory),
                    primary: false,
                    scrollDirection: Axis.horizontal,
                    reverse: true,
                    shrinkWrap: true,
                    itemCount: names.length,
                    itemBuilder: (context, i) {
                      final depth = names.length - i;
                      final path = '/${names.take(depth).join('/')}';
                      final leaf = depth == names.length;
                      return Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.chevron_right,
                            size: 15, color: colors.outline),
                        Tooltip(
                            message: path,
                            child: TextButton(
                                key: ValueKey('server.crumb.$depth'),
                                onPressed: enabled && !leaf
                                    ? () => browse(path)
                                    : null,
                                style: TextButton.styleFrom(
                                    minimumSize: const Size(24, 32),
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 7),
                                    disabledForegroundColor:
                                        leaf ? colors.onSurface : null),
                                child: ConstrainedBox(
                                    constraints: BoxConstraints(
                                        maxWidth: (box.maxWidth - 30)
                                            .clamp(40.0, 240.0)
                                            .toDouble()),
                                    child: Text(names[depth - 1],
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: leaf
                                            ? const TextStyle(
                                                fontWeight: FontWeight.w600)
                                            : null)))),
                      ]);
                    },
                  ));
            })),
          IconButton(
              key: const ValueKey('server.copy-directory'),
              tooltip: '复制当前目录路径',
              visualDensity: VisualDensity.compact,
              onPressed: enabled ? copy : null,
              icon: const Icon(Icons.copy_outlined, size: 18)),
          IconButton(
              key: const ValueKey('server.refresh-directory'),
              tooltip: '刷新当前目录  F5',
              visualDensity: VisualDensity.compact,
              onPressed: enabled ? refresh : null,
              icon: const Icon(Icons.refresh, size: 20)),
          if (toggleTools != null)
            IconButton(
                key: const ValueKey('server.toggle-file-tools'),
                tooltip: collapsed ? '展开文件工具' : '收起文件工具',
                visualDensity: VisualDensity.compact,
                onPressed: enabled ? toggleTools : null,
                icon: Icon(collapsed ? Icons.unfold_more : Icons.unfold_less,
                    size: 20)),
        ]));
  }
}

/// Shared by the row button, secondary click and long press. All actions still
/// go through the owning session's validation after the menu is dismissed.
List<PopupMenuEntry<String>> serverFileActions(ServerFile file,
    {required bool preview,
    bool draft = false,
    required bool checksum,
    required bool permissions,
    required bool rename,
    required bool canChange}) {
  PopupMenuItem<String> item(String action, String title, IconData icon,
          {bool enabled = true}) =>
      PopupMenuItem<String>(
          value: action,
          enabled: enabled,
          height: 44,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 18),
            const SizedBox(width: 12),
            Flexible(child: Text(title))
          ]));
  final canRestrict =
      permissions && file.regular && !file.directory && !file.link;
  final canRename = rename && !file.link && (file.directory || file.regular);
  return [
    PopupMenuItem<String>(
        enabled: false,
        height: 38,
        child: SizedBox(
            width: 192,
            child: Text('已选 · ${file.name}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w600)))),
    const PopupMenuDivider(height: 8),
    if (preview && file.regular && !file.link && !file.directory) ...[
      item('preview', '只读预览', Icons.visibility_outlined),
      if (canCompareText(file))
        item('compare', '对比文本', Icons.difference_outlined),
      if (serverLogPathAllowed(file.path))
        item('log', '按日志查看', Icons.article_outlined),
    ],
    if (draft)
      item('draft', '编辑副本', Icons.edit_note_outlined, enabled: canChange),
    if (checksum) item('checksum', '核对 SHA-256', Icons.verified_user_outlined),
    item('details', '查看属性', Icons.info_outline),
    const PopupMenuDivider(height: 8),
    item('copy-name', '复制文件名', Icons.content_copy_outlined),
    item('copy-path', '复制完整路径', Icons.link_outlined),
    if (canRestrict || canRename) const PopupMenuDivider(height: 8),
    if (canRestrict)
      item('permissions', '收紧权限', Icons.lock_outline, enabled: canChange),
    if (canRename)
      item('rename', '同目录重命名', Icons.drive_file_rename_outline,
          enabled: canChange),
  ];
}

/// Shortcuts are descendants of the file pane only. A sibling SSH terminal
/// and a modal route must retain their own key bindings.
class ServerFileKeys extends StatelessWidget {
  const ServerFileKeys(
      {super.key,
      required this.child,
      required this.node,
      required this.address,
      required this.filter,
      required this.refresh,
      required this.back,
      required this.forward,
      required this.up});
  final Widget child;
  final FocusNode node;
  final VoidCallback address, filter, refresh, back, forward, up;

  @override
  Widget build(BuildContext context) => CallbackShortcuts(bindings: {
        const SingleActivator(LogicalKeyboardKey.keyL, control: true): address,
        const SingleActivator(LogicalKeyboardKey.keyL, meta: true): address,
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): filter,
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): filter,
        const SingleActivator(LogicalKeyboardKey.f5): refresh,
        const SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true): back,
        const SingleActivator(LogicalKeyboardKey.arrowRight, alt: true):
            forward,
        const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): up,
      }, child: Focus(focusNode: node, skipTraversal: true, child: child));
}

/// The same cell widths and trailing allocation are used by the heading
/// and by ordinary files, folders and links, even if download is unavailable.
class ServerFileColumns extends StatelessWidget {
  const ServerFileColumns({super.key, this.file});
  final ServerFile? file;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final item = file;
    final title = item == null;
    final muted = theme.colorScheme.onSurfaceVariant;
    final body = theme.textTheme.bodySmall?.copyWith(
        color: muted, fontFeatures: const [FontFeature.tabularFigures()]);
    Widget cell(String value, double width, {String? hint}) {
      Widget text = Text(value,
          maxLines: 1, overflow: TextOverflow.ellipsis, style: body);
      if (hint != null) text = Tooltip(message: hint, child: text);
      return SizedBox(width: width, child: text);
    }

    final size = item == null ? '文件大小' : serverEntrySize(item);
    final time = item == null
        ? '修改时间（本地）'
        : serverEntryTime(item.modified)
            .replaceFirst('修改 ', '')
            .replaceFirst(' · 本地', '');
    final mode = item == null
        ? '权限'
        : serverEntryMode(item.mode).replaceFirst('权限 ', '');
    final row = Row(children: [
      Expanded(
          child: title
              ? Text('名称', style: body)
              : Tooltip(
                  message: item.name,
                  child: Text(item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: item.directory
                              ? FontWeight.w600
                              : FontWeight.w400)))),
      const SizedBox(width: 16),
      cell(title ? '类型' : serverEntryType(item), 124),
      cell(
          title
              ? size
              : item.directory || item.link || !item.regular
                  ? '—'
                  : size.split('（').first,
          108,
          hint: !title && size.contains('（') ? size : null),
      cell(time, 184),
      cell(mode, 88),
    ]);
    if (!title) return row;
    return Container(
        key: const ValueKey('server.table-header'),
        margin: const EdgeInsets.only(top: 8),
        decoration: BoxDecoration(
            color: theme.colorScheme.onSurface.withOpacity(0.045),
            borderRadius: BorderRadius.circular(6)),
        padding: const EdgeInsets.fromLTRB(56, 9, 128, 9),
        child: row);
  }
}
