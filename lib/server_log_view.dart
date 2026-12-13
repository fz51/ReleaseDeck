import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

/// 仅识别脱敏行的等级标志。正文中的关键词仍交给普通检索。
enum ServerLogLevel {
  all('全部'),
  error('错误'),
  warning('警告');

  const ServerLogLevel(this.label);
  final String label;

  static const _fields = {'level', 'log.level', 'levelname', 'severity'};
  static final _timestamp =
      RegExp(r'^\[?(?:\d{4}[-/]\d\d[-/]\d\d[T ])?\d\d:\d\d:\d\d'
          r'(?:[.,]\d{1,9})?(?:Z|[+-]\d\d:?\d\d)?\]?[ \t|]+');
  static final _tag =
      RegExp(r'(?:\[([a-zA-Z]+)\]|\(([a-zA-Z]+)\)|([a-zA-Z]+)(?=$|[ \t:|]))');
  // 从行首逐个消费键值对，避免把 msg="... level=error ..." 当成独立标志。
  static final _field = RegExp(
      r'''([a-zA-Z0-9_.-]+)[ \t]*[:=][ \t]*(?:"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|([^"'\t ,]+))(?:[ \t,]+|$)''');

  static ServerLogLevel? _decode(Object? value) =>
      switch (value is String ? value.toUpperCase() : '') {
        'ERROR' || 'FATAL' || 'SEVERE' => error,
        'WARN' || 'WARNING' => warning,
        _ => null,
      };

  static ServerLogLevel? classify(String displayLine) {
    final line = displayLine.trimLeft();
    if (line.startsWith('{')) {
      try {
        final fields = jsonDecode(line);
        if (fields is Map<String, dynamic>) {
          for (final field in fields.entries) {
            if (_fields.contains(field.key.toLowerCase())) {
              return _decode(field.value);
            }
          }
        }
      } on FormatException {
        // 脱敏后的对象可能已不是完整 JSON。不要回退到扫描正文。
      }
      return null;
    }
    var start = _timestamp.firstMatch(line)?.end ?? 0;
    final tag = _tag.matchAsPrefix(line, start);
    if (tag != null) {
      final level = _decode(tag[1] ?? tag[2] ?? tag[3]);
      if (level != null) return level;
    }
    while (start < line.length) {
      final field = _field.matchAsPrefix(line, start);
      if (field == null) break;
      if (_fields.contains(field[1]!.toLowerCase())) {
        return _decode(field[2] ?? field[3] ?? field[4]);
      }
      start = field.end;
    }
    return null;
  }
}

/// 数据源只接受已经脱敏的显示窗口，不接触原始日志、SFTP 或未完成的行。
class ServerLogView extends StatefulWidget {
  const ServerLogView(
      {super.key,
      required this.display,
      required this.filter,
      required this.level,
      required this.onLevelChanged,
      required this.busy,
      required this.onSearch,
      required this.authorizeCopy,
      required this.onInspect});
  final String display;
  final Future<bool> Function() authorizeCopy;
  final TextEditingController filter;
  final ServerLogLevel level;
  final ValueChanged<ServerLogLevel> onLevelChanged;
  final bool busy;
  final VoidCallback onSearch, onInspect;

  @override
  State<ServerLogView> createState() => _ServerLogViewState();
}

class _ServerLogViewState extends State<ServerLogView>
    with AutomaticKeepAliveClientMixin {
  final _scroll = ScrollController(keepScrollOffset: false);
  final _paragraph = GlobalKey();
  final _focus = FocusNode();
  String _query = '', _selected = '';
  List<String> _lines = [];
  List<ServerLogLevel?>? _levels;
  final _matches = <int>[];
  final _starts = <int>[];
  String _filtered = '';
  bool _context = false;
  int _current = -1, _revision = 0;
  int? _mark;
  String get _line => _lines[_matches[_current]];

  bool get _filtering =>
      _query.isNotEmpty || widget.level != ServerLogLevel.all;

  @override
  bool get wantKeepAlive => _filtering;

  @override
  void initState() {
    super.initState();
    _index();
  }

  @override
  void didUpdateWidget(ServerLogView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.display != oldWidget.display) _levels = null;
    if (widget.display != oldWidget.display ||
        widget.filter.text != _query ||
        widget.level != oldWidget.level) {
      // 用户手动读取新增行时，保留仍在原处的选中行和滚动位置。
      final appended = _current >= 0 &&
          widget.filter.text == _query &&
          widget.level == oldWidget.level &&
          oldWidget.display.endsWith('\n') &&
          widget.display.startsWith(oldWidget.display);
      _index(keepPosition: appended);
      updateKeepAlive();
    }
  }

  void _index({bool keepPosition = false}) {
    _selected = '';
    _query = widget.filter.text;
    if (!_filtering) _context = false;
    _matches.clear();
    _starts.clear();
    _lines = _filtering ? widget.display.split('\n') : [];
    if (_lines.isNotEmpty && _lines.last.isEmpty) _lines.removeLast();
    // 只在启用等级过滤时解析一次，同一显示窗口内输入关键词复用行索引。
    if (widget.level != ServerLogLevel.all) {
      _levels ??= _lines.map(ServerLogLevel.classify).toList(growable: false);
    }
    final needle = _query.toLowerCase();
    final buffer = StringBuffer();
    for (var i = 0; i < _lines.length; i++) {
      final line = _lines[i];
      if (widget.level != ServerLogLevel.all && _levels![i] != widget.level) {
        continue;
      }
      if (needle.isNotEmpty && !line.toLowerCase().contains(needle)) continue;
      if (_matches.isNotEmpty) buffer.write('\n');
      _matches.add(i);
      _starts.add(buffer.length);
      buffer.write(line);
    }
    _filtered = buffer.toString();
    if (!keepPosition) {
      _current = _matches.length - 1;
      _reveal();
    }
  }

  // 使用实际排版后的坐标定位，长行换行及大字体下仍把命中处移入视口。
  // 只移动日志自己的滚动条，不改变外层页面位置或输入焦点。
  void _reveal() {
    final revision = ++_revision;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || revision != _revision || !_scroll.hasClients) return;
      final position = _scroll.position;
      var target = position.maxScrollExtent;
      final paragraph = _paragraph.currentContext?.findRenderObject();
      if (_current >= 0 && _mark != null && paragraph is RenderParagraph) {
        final match = _line.toLowerCase().indexOf(_query.toLowerCase());
        final offset = _mark! + match.clamp(0, _line.length);
        target = paragraph
                .getOffsetForCaret(TextPosition(offset: offset), Rect.zero)
                .dy -
            position.viewportDimension / 2;
      }
      _scroll.jumpTo(target.clamp(0.0, position.maxScrollExtent).toDouble());
    });
  }

  void _move(int delta) {
    if (_matches.length < 2) return;
    setState(() {
      _current = (_current + delta) % _matches.length;
      _reveal();
    });
  }

  Future<void> _copy({bool selection = false}) async {
    if (!mounted || widget.busy || (!selection && _current < 0)) return;
    final value = selection ? _selected : _line;
    if (value.isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    final revision = _revision;
    if (!await widget.authorizeCopy() ||
        !mounted ||
        widget.busy ||
        revision != _revision ||
        (selection ? value != _selected : _current < 0 || value != _line)) {
      return;
    }
    var message = selection ? '已复制选中日志。' : '已复制当前显示行。';
    try {
      await Clipboard.setData(ClipboardData(text: value));
    } catch (_) {
      message = '无法复制，请重试。';
    }
    if (mounted && revision == _revision) {
      messenger.showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Widget _selectionArea({required Widget child}) => Actions(
          actions: {
            CopySelectionTextIntent:
                CallbackAction<CopySelectionTextIntent>(onInvoke: (_) {
              _copy(selection: true);
              return null;
            }),
          },
          child: SelectionArea(
              onSelectionChanged: (selection) {
                _selected = selection?.plainText ?? '';
                if (_selected.isNotEmpty) widget.onInspect();
              },
              contextMenuBuilder: (context, region) =>
                  AdaptiveTextSelectionToolbar.buttonItems(
                      anchors: region.contextMenuAnchors,
                      buttonItems: [
                        for (final item in region.contextMenuButtonItems)
                          if (item.type == ContextMenuButtonType.copy)
                            ContextMenuButtonItem(
                                type: ContextMenuButtonType.copy,
                                onPressed: () {
                                  region.hideToolbar();
                                  _copy(selection: true);
                                })
                          else if (item.type == ContextMenuButtonType.selectAll)
                            item,
                      ]),
              child: child));

  TextSpan _content(ColorScheme colors) {
    final style = TextStyle(
        fontFamily: 'monospace',
        fontSize: 13,
        height: 1.5,
        color: colors.onSurface);
    _mark = null;
    if (_current < 0) {
      return TextSpan(
          style: style,
          text: !_filtering && widget.display.isNotEmpty
              ? widget.display
              : widget.busy
                  ? '正在读取…'
                  : widget.level != ServerLogLevel.all
                      ? '没有符合条件的日志。可切换到「全部」或修改关键字。'
                      : _query.isNotEmpty
                          ? '没有匹配的日志。'
                          : '选择文件或输入路径后读取。');
    }
    final index = _matches[_current];
    String before, after;
    if (_context) {
      before = _lines
          .sublist((index - 2).clamp(0, index), index)
          .map((line) => '$line\n')
          .join();
      after = _lines.skip(index + 1).take(2).map((line) => '\n$line').join();
    } else {
      final start = _starts[_current];
      before = _filtered.substring(0, start);
      after = _filtered.substring(start + _line.length);
    }
    _mark = before.length;
    return TextSpan(style: style, children: [
      TextSpan(text: before),
      TextSpan(
          text: _line,
          style: TextStyle(
              color: colors.onPrimary, backgroundColor: colors.primary)),
      TextSpan(text: after),
    ]);
  }

  @override
  void dispose() {
    _revision++;
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final colors = Theme.of(context).colorScheme;
    final many = _matches.length > 1;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.f3): () => _move(1),
            const SingleActivator(LogicalKeyboardKey.f3, shift: true): () =>
                _move(-1),
          },
          child: TextField(
            key: const ValueKey('server.log-filter'),
            controller: widget.filter,
            focusNode: _focus,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            onChanged: (_) => widget.onSearch(),
            onEditingComplete: () {},
            onSubmitted: (_) => _move(1),
            decoration: InputDecoration(
              isDense: true,
              labelText: '检索日志内容',
              prefixIcon: const Icon(Icons.search, size: 18),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      key: const ValueKey('server.log-clear'),
                      tooltip: widget.level == ServerLogLevel.all
                          ? '清空检索并回到末尾'
                          : '清空关键字，保留等级筛选',
                      onPressed: () {
                        widget.filter.clear();
                        widget.onSearch();
                        _focus.requestFocus();
                      },
                      icon: const Icon(Icons.clear, size: 18)),
            ),
          )),
      TextFieldTapRegion(
          child: Wrap(
              spacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
            Text('等级标志', style: Theme.of(context).textTheme.bodySmall),
            for (final level in ServerLogLevel.values)
              ChoiceChip(
                key: ValueKey('server.log-level.${level.name}'),
                label: Text(level.label),
                tooltip: switch (level) {
                  ServerLogLevel.all => '取消等级筛选，保留关键字',
                  ServerLogLevel.error => 'ERROR、FATAL、SEVERE',
                  ServerLogLevel.warning => 'WARN、WARNING',
                },
                visualDensity: VisualDensity.compact,
                selected: widget.level == level,
                showCheckmark: false,
                onSelected: (_) {
                  if (widget.level == level) return;
                  _revision++;
                  widget.onLevelChanged(level);
                },
              ),
            if (_filtering) ...[
              for (final contextMode in [false, true])
                ChoiceChip(
                    key: ValueKey(contextMode
                        ? 'server.log-context'
                        : 'server.log-matches'),
                    label: Text(contextMode ? '带上下文' : '仅匹配行'),
                    selected: contextMode == _context,
                    showCheckmark: false,
                    onSelected: (_) => setState(() {
                          _context = contextMode;
                          _reveal();
                        })),
              Text(
                  _current < 0
                      ? '0 条匹配'
                      : '${_current + 1} / ${_matches.length} 条 · 窗口第 ${_matches[_current] + 1} 行',
                  key: const ValueKey('server.log-count'),
                  style: Theme.of(context).textTheme.bodySmall),
              IconButton(
                  key: const ValueKey('server.log-previous'),
                  tooltip: '上一个匹配行',
                  onPressed: many ? () => _move(-1) : null,
                  icon: const Icon(Icons.keyboard_arrow_up)),
              IconButton(
                  key: const ValueKey('server.log-forward'),
                  tooltip: '下一个匹配行',
                  onPressed: many ? () => _move(1) : null,
                  icon: const Icon(Icons.keyboard_arrow_down)),
              IconButton(
                  key: const ValueKey('server.log-copy'),
                  tooltip: '复制当前显示行',
                  onPressed: _current >= 0 ? _copy : null,
                  icon: const Icon(Icons.copy_outlined, size: 18)),
            ],
          ])),
      const SizedBox(height: 8),
      Container(
        key: const ValueKey('server.log-output'),
        height: 300,
        decoration: BoxDecoration(
            color: colors.onSurface.withOpacity(0.035),
            borderRadius: BorderRadius.circular(6)),
        padding: const EdgeInsets.all(12),
        child: NotificationListener<UserScrollNotification>(
            onNotification: (event) {
              if (event.direction == ScrollDirection.forward) {
                widget.onInspect();
              }
              return false;
            },
            child: SingleChildScrollView(
                primary: false,
                controller: _scroll,
                child: _selectionArea(
                    child: Builder(
                        builder: (context) => RichText(
                              key: _paragraph,
                              text: _content(colors),
                              textScaler: MediaQuery.textScalerOf(context),
                              selectionRegistrar:
                                  SelectionContainer.maybeOf(context),
                              selectionColor: DefaultSelectionStyle.of(context)
                                      .selectionColor ??
                                  colors.primary.withOpacity(0.25),
                            ))))),
      )
    ]);
  }
}
