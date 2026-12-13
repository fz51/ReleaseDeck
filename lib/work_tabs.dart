import 'dart:ui' show FontFeature;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

enum WorkArea {
  dashboard('工作台', '工作台', Icons.space_dashboard_outlined),
  remote('远程连接', '远程', Icons.terminal_rounded),
  direct('文件直传', '直传', Icons.swap_horiz_rounded);

  const WorkArea(this.title, this.compact, this.icon);
  final String title, compact;
  final IconData icon;
}

class WorkAreaIntent extends Intent {
  const WorkAreaIntent(this.area);
  final WorkArea area;
}

// Ctrl+Shift+F 始终留给当前终端查找。用独立的数字组合键切换工具。
const workAreaKeys = <ShortcutActivator, Intent>{
  SingleActivator(LogicalKeyboardKey.digit1, control: true):
      WorkAreaIntent(WorkArea.dashboard),
  SingleActivator(LogicalKeyboardKey.digit2, control: true):
      WorkAreaIntent(WorkArea.remote),
  SingleActivator(LogicalKeyboardKey.digit3, control: true):
      WorkAreaIntent(WorkArea.direct),
  SingleActivator(LogicalKeyboardKey.digit1, meta: true):
      WorkAreaIntent(WorkArea.dashboard),
  SingleActivator(LogicalKeyboardKey.digit2, meta: true):
      WorkAreaIntent(WorkArea.remote),
  SingleActivator(LogicalKeyboardKey.digit3, meta: true):
      WorkAreaIntent(WorkArea.direct),
};

class WorkTabs extends StatelessWidget {
  const WorkTabs(
      {super.key,
      required this.active,
      required this.open,
      required this.remote,
      required this.direct,
      required this.home,
      required this.remoteLabel,
      required this.transfer,
      required this.remoteAlert});

  final WorkArea active;
  final ValueChanged<WorkArea>? open;
  final Widget? remote, direct;
  final Widget home;
  final String remoteLabel;
  final bool remoteAlert;
  final ValueListenable<({String label, bool attention})> transfer;

  Widget _button(BuildContext context, WorkArea tab, bool narrow, String status,
      bool alert) {
    final colors = Theme.of(context).colorScheme;
    final selected = active == tab;
    final color = selected ? colors.primary : colors.onSurfaceVariant;
    final isApple = Theme.of(context).platform == TargetPlatform.macOS;
    final tip =
        '${tab.title}  ${isApple ? "⌘" : "Ctrl+"}${tab.index + 1}${status.isEmpty ? "" : "  ·  $status"}';
    return Semantics(
        selected: selected,
        button: true,
        child: Tooltip(
            message: tip,
            child: InkWell(
                key: ValueKey('work.${tab.name}'),
                onTap: open == null ? null : () => open!(tab),
                child: Container(
                    // 状态更新时保持相邻标签和点击位置不变。
                    width: narrow
                        ? null
                        : tab == WorkArea.dashboard
                            ? 128
                            : 188,
                    padding: EdgeInsets.symmetric(horizontal: narrow ? 6 : 12),
                    height: 44,
                    decoration: BoxDecoration(
                        color: selected
                            ? colors.primaryContainer.withOpacity(0.56)
                            : null,
                        border: Border(
                            bottom: BorderSide(
                                width: 2,
                                color: selected
                                    ? colors.primary
                                    : Colors.transparent))),
                    alignment: Alignment.center,
                    child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Icon(tab.icon, size: 18, color: color),
                          const SizedBox(width: 7),
                          Text(narrow ? tab.compact : tab.title,
                              style: TextStyle(
                                  color: color,
                                  fontSize: 14,
                                  fontWeight: selected
                                      ? FontWeight.w700
                                      : FontWeight.w500)),
                          if (status.isNotEmpty) ...[
                            const SizedBox(width: 7),
                            if (narrow)
                              Icon(Icons.circle,
                                  semanticLabel: status,
                                  size: 7,
                                  color: alert ? colors.error : colors.primary)
                            else
                              Text(status,
                                  style: TextStyle(
                                      fontSize: 12,
                                      color:
                                          alert ? colors.error : colors.primary,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures()
                                      ])),
                          ]
                        ]))))));
  }

  // 不滚动页面、不创建新路由。隐藏工具不参与焦点、手势或可访问性遍历。
  Widget _panel(WorkArea tab, Widget? child) {
    final visible = tab == active;
    return Offstage(
        offstage: !visible,
        child: TickerMode(
            enabled: visible,
            child: ExcludeFocus(
                excluding: !visible,
                child: FocusScope(
                    autofocus: visible,
                    child: PrimaryScrollController.none(
                        child: child == null
                            ? const SizedBox.shrink()
                            : tab == WorkArea.dashboard
                                ? child
                                : ScaffoldMessenger(child: child))))));
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final narrow = MediaQuery.sizeOf(context).width < 650 ||
        MediaQuery.textScalerOf(context).scale(14) > 21;
    Widget button(WorkArea tab, String status, bool alert) {
      final item = _button(context, tab, narrow, status, alert);
      return narrow ? Expanded(child: item) : item;
    }

    return Shortcuts(
        shortcuts: workAreaKeys,
        child: Actions(
            actions: {
              WorkAreaIntent:
                  CallbackAction<WorkAreaIntent>(onInvoke: (intent) {
                open?.call(intent.area);
                return null;
              })
            },
            child: Focus(
                autofocus: true,
                child: Material(
                    color: colors.surface,
                    child: SafeArea(
                        left: false,
                        right: false,
                        bottom: false,
                        child: Column(children: [
                          SafeArea(
                              top: false,
                              bottom: false,
                              child: Row(children: [
                                button(WorkArea.dashboard, '', false),
                                button(
                                    WorkArea.remote, remoteLabel, remoteAlert),
                                // 按进度刷新这一项，避免后台传输反复重建前台终端。
                                ValueListenableBuilder(
                                    valueListenable: transfer,
                                    builder: (context, status, _) => button(
                                        WorkArea.direct,
                                        status.label,
                                        status.attention)),
                              ])),
                          Divider(height: 1, color: colors.outlineVariant),
                          Expanded(
                              child: Stack(fit: StackFit.expand, children: [
                            _panel(WorkArea.dashboard, home),
                            _panel(WorkArea.remote, remote),
                            _panel(WorkArea.direct, direct),
                          ]))
                        ]))))));
  }
}
