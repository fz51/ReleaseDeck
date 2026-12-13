import 'dart:math';

import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

import 'terminal_search.dart';

/// xterm 3.5 的 addHighlight 尚未实现；按公开的 cell 几何绘制，不改缓冲属性。
class TerminalSearchPainter extends CustomPainter {
  TerminalSearchPainter(
      {required this.search,
      required this.view,
      required this.surface,
      required Listenable scrolling})
      : super(repaint: Listenable.merge([search, scrolling]));
  final TerminalSearch search;
  final TerminalViewState? Function() view;
  final RenderBox? Function() surface;

  @override
  void paint(Canvas canvas, Size size) {
    if (!search.valid || search.matches.isEmpty) return;
    final state = view(), box = surface();
    if (state == null || box == null) return;
    final render = state.renderTerminal;
    if (!render.attached || !render.hasSize) return;
    final origin = render.localToGlobal(Offset.zero, ancestor: box);
    final first = max(0, render.getCellOffset(Offset.zero).y);
    final last = min(state.widget.terminal.buffer.height - 1,
        render.getCellOffset(Offset(0, render.size.height)).y);
    canvas.save();
    canvas.clipRect(origin & render.size);
    for (var i = 0; i < search.matches.length; i++) {
      final range = search.matches[i];
      for (var y = max(first, range.begin.y);
          y <= min(last, range.end.y);
          y++) {
        final start = y == range.begin.y ? range.begin.x : 0;
        final end =
            y == range.end.y ? range.end.x : state.widget.terminal.viewWidth;
        if (start >= end) continue;
        final a = render.getOffset(CellOffset(start, y)) + origin;
        final b = render.getOffset(CellOffset(end, y)) + origin;
        final rect = Rect.fromLTWH(a.dx, a.dy, b.dx - a.dx, render.lineHeight);
        canvas.drawRect(
            rect,
            Paint()
              ..color = i == search.index
                  ? const Color(0x88ffca28)
                  : const Color(0x44ffee58));
        if (i == search.index) {
          canvas.drawRect(
              rect.deflate(.5),
              Paint()
                ..color = const Color(0xffffca28)
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1);
        }
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(TerminalSearchPainter oldDelegate) => true;
}

class TerminalSearchBar extends StatelessWidget {
  const TerminalSearchBar(
      {super.key,
      required this.search,
      required this.controller,
      required this.focus,
      required this.onChanged,
      required this.onPrevious,
      required this.onNext,
      required this.onCase,
      required this.onClose});
  final TerminalSearch search;
  final TextEditingController controller;
  final FocusNode focus;
  final ValueChanged<String> onChanged;
  final VoidCallback onPrevious, onNext, onCase, onClose;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
        final field = TextField(
            key: const ValueKey('tty.search.query'),
            controller: controller,
            focusNode: focus,
            maxLength: 256,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            autocorrect: false,
            autofillHints: null,
            textInputAction: TextInputAction.search,
            onEditingComplete: () {},
            onSubmitted: (_) => onNext(),
            onChanged: onChanged,
            decoration: const InputDecoration(
                isDense: true,
                counterText: '',
                hintText: '查找当前终端缓冲（仅本机）',
                prefixIcon: Icon(Icons.search, size: 18)));
        final controls = SizedBox(
            width: box.maxWidth >= 620 ? 224 : box.maxWidth,
            child: Row(children: [
              Expanded(
                  child: Text(
                      search.invalid
                          ? '单行，最多256字符'
                          : !search.valid
                              ? '正在更新…'
                              : search.query.isEmpty
                                  ? '仅本机'
                                  : search.matches.isEmpty
                                      ? '无匹配'
                                      : '${search.index + 1}/${search.matches.length}${search.limited ? '+' : ''}',
                      key: const ValueKey('tty.search.count'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis)),
              IconButton(
                  key: const ValueKey('tty.search.case'),
                  tooltip: '区分大小写',
                  isSelected: search.caseSensitive,
                  onPressed: onCase,
                  icon: const Icon(Icons.text_fields, size: 18)),
              IconButton(
                  key: const ValueKey('tty.search.previous'),
                  tooltip: '上一个匹配  Shift+Enter',
                  onPressed: search.current == null ? null : onPrevious,
                  icon: const Icon(Icons.keyboard_arrow_up, size: 20)),
              IconButton(
                  key: const ValueKey('tty.search.next'),
                  tooltip: '下一个匹配  Enter',
                  onPressed: search.current == null ? null : onNext,
                  icon: const Icon(Icons.keyboard_arrow_down, size: 20)),
            ]));
        final close = IconButton(
            key: const ValueKey('tty.search.close'),
            tooltip: '关闭查找  Escape',
            onPressed: onClose,
            icon: const Icon(Icons.close, size: 18));
        return Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (box.maxWidth >= 620)
                    Row(children: [Expanded(child: field), controls, close])
                  else ...[
                    Row(children: [Expanded(child: field), close]),
                    Align(alignment: Alignment.centerRight, child: controls)
                  ],
                  if (search.limited)
                    const Text('仅搜索最近的有界缓冲，最多显示1000处匹配。',
                        style: TextStyle(fontSize: 11)),
                ]));
      });
}
