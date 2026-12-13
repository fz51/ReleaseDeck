import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';
import 'dialogs.dart';
import 'server_tab.dart';
import 'work_tabs.dart';
import 'preferences.dart';
import 'terminal_channel.dart';
import 'terminal_search.dart';
import 'terminal_search_widgets.dart';
import 'terminal_keys.dart';

/// xterm 的输入法直接调用 textInput，不经过粘贴快捷键。文本不能伪装
/// 成 Enter、Ctrl、转义序列。多字提交与原生粘贴均走同一个确认对话框。
class _SessionTerminal extends Terminal {
  _SessionTerminal() : super(maxLines: 1500);
  ValueChanged<String>? confirmText;
  final control = TerminalControl();

  @override
  bool keyInput(TerminalKey key,
      {bool shift = false, bool alt = false, bool ctrl = false}) {
    final once = control.consume();
    return super.keyInput(key, shift: shift, alt: alt, ctrl: ctrl || once);
  }

  @override
  void textInput(String text) {
    if (!safeTerminalText(text)) {
      control.clear();
      return;
    }
    if (text.characters.skip(1).isNotEmpty) {
      control.clear();
      confirmText?.call(text);
    } else {
      final once = control.consume();
      final letter = text.toLowerCase();
      if (once && RegExp(r'^[A-Za-z]$').hasMatch(text)) {
        super.keyInput(
            TerminalKey
                .values[TerminalKey.keyA.index + letter.codeUnitAt(0) - 97],
            ctrl: true);
      } else {
        super.textInput(text);
      }
    }
  }

  @override
  void paste(String text) {
    control.clear();
    confirmText?.call(text);
  }

  void sendConfirmed(String text) {
    control.clear();
    if (!safeTerminalText(text)) return;
    if (bracketedPasteMode) {
      super.paste(text);
    } else {
      super.textInput(text);
    }
  }
}

/// 各会话持有各自的缓冲。服务端标题、图标、剪贴板、文件协议均不接到本机。
class LiveTerminal {
  final _terminal = _SessionTerminal();
  Terminal get terminal => _terminal;
  final _filter = TerminalOutputFilter();
  final TerminalChannel channel;
  final VoidCallback onFailure;
  bool _closed = false;
  bool _reading = false;
  bool _writable = false;
  bool _searching = false;
  final _searchResets = <VoidCallback>{};
  final _resizes = <VoidCallback>{};
  int _activation = 0;
  bool get open => !_closed;
  final bool Function()? canWrite;
  bool get _accepting => !_closed && _writable && (canWrite?.call() ?? true);
  (int, int, int, int)? _pendingSize;
  LiveTerminal(this.channel, this.onFailure, {this.canWrite}) {
    terminal.onOutput = (data) {
      if (!_accepting ||
          (!_reading && _searching) ||
          !safeTerminalInput(data)) {
        return;
      }
      try {
        channel.input(data);
      } catch (_) {
        _fail();
      }
    };
    terminal.onResize = (cols, rows, pw, ph) {
      if (_closed || cols < 1 || rows < 1) return;
      // xterm 在回调返回后才完成 reflow，下一微任务再索引新坐标。
      scheduleMicrotask(() {
        if (!_closed) {
          for (final callback in List<VoidCallback>.of(_resizes)) {
            callback();
          }
        }
      });
      _pendingSize = (cols, rows, pw, ph);
      _resizeIfActive();
    };
  }

  // 旁观端只在本地重排。切回时即使视口尺寸未变，仍将最后尺寸同步给自己的 PTY。
  void _resizeIfActive() {
    final size = _pendingSize;
    if (size == null || !_accepting) return;
    _pendingSize = null;
    try {
      channel.resize(size.$1, size.$2, size.$3, size.$4);
    } catch (_) {
      _fail();
    }
  }

  void enableInput(bool enabled) {
    if (_writable != enabled) _activation++;
    _writable = enabled;
    if (enabled) {
      _resizeIfActive();
    } else {
      _endSearch();
    }
  }

  void _endSearch() {
    _terminal.control.clear();
    _searching = false;
    for (final reset in List<VoidCallback>.of(_searchResets)) {
      reset();
    }
  }

  void receive(String data) {
    if (_closed) return;
    _reading = true;
    try {
      final visible = _filter.filter(data);
      if (visible.isNotEmpty) terminal.write(visible);
    } catch (_) {
      _fail();
    } finally {
      _reading = false;
    }
  }

  void _fail() {
    if (_closed) return;
    close();
    scheduleMicrotask(onFailure);
  }

  void close() {
    _closed = true;
    _writable = false;
    _endSearch();
    _terminal.confirmText = null;
    terminal.onOutput = null;
    terminal.onResize = null;
  }
}

class _CopyIntent extends Intent {
  const _CopyIntent();
}

class _PasteIntent extends Intent {
  const _PasteIntent();
}

class _FindIntent extends Intent {
  const _FindIntent();
}

class _ExpandIntent extends Intent {
  const _ExpandIntent();
}

class InteractiveTerminal extends StatefulWidget {
  final LiveTerminal live;
  final String endpoint;
  final bool expanded;
  final int fontSize;
  final VoidCallback onExpand;
  const InteractiveTerminal(
      {super.key,
      required this.live,
      required this.endpoint,
      required this.expanded,
      required this.fontSize,
      required this.onExpand});
  @override
  State<InteractiveTerminal> createState() => _InteractiveTerminalState();
}

class _InteractiveTerminalState extends State<InteractiveTerminal> {
  final _view = TerminalController();
  final _focus = FocusNode(debugLabel: 'SSH terminal');
  final _queryFocus = FocusNode(debugLabel: 'Local terminal search');
  final _query = TextEditingController();
  final _scroll = ScrollController();
  final _terminalKey = GlobalKey<TerminalViewState>();
  final _surfaceKey = GlobalKey();
  late TerminalSearch _search;
  Timer? _rescan;
  bool _searchOpen = false;
  bool? _keysShown;
  late int size = widget.fontSize;
  bool _prompting = false;
  Terminal get _terminal => widget.live.terminal;
  void _insert(String text) => unawaited(_paste(text));

  @override
  void initState() {
    super.initState();
    _bindSearch(widget.live);
    widget.live._terminal.confirmText = _insert;
  }

  void _controlChanged() {
    if (mounted) setState(() {});
  }

  void _bindSearch(LiveTerminal live) {
    live._terminal.control.onChanged = _controlChanged;
    _search = TerminalSearch(live.terminal);
    live.terminal.addListener(_bufferChanged);
    live._searchResets.add(_inactive);
    live._resizes.add(_bufferChanged);
  }

  void _unbindSearch(LiveTerminal live) {
    live._terminal.control.onChanged = null;
    live._terminal.control.clear();
    live._searching = false;
    live.terminal.removeListener(_bufferChanged);
    live._searchResets.remove(_inactive);
    live._resizes.remove(_bufferChanged);
    _rescan?.cancel();
    // 当前帧的 CustomPaint 可能仍订阅旧模型，先擦除内容，树更新后再释放。
    final retired = _search;
    retired.clear();
    scheduleMicrotask(retired.dispose);
  }

  bool _ownsPanel = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = ServerTabScope.maybeOf(context);
    if (scope?.active == false) _inactive();
    final owns = scope != null && scope.tiled && scope.active;
    if (owns && !_ownsPanel) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _ownsPanel && !_searchOpen && widget.live._accepting) {
          _focus.requestFocus();
        }
      });
    }
    _ownsPanel = owns;
  }

  void _inactive() {
    widget.live._terminal.control.clear();
    if (_view.selection != null) _view.clearSelection();
    if (!_searchOpen && _query.text.isEmpty) return;
    _rescan?.cancel();
    widget.live._searching = false;
    _query.clear();
    _queryFocus.unfocus();
    _view.clearSelection();
    _search.clear();
    _searchOpen = false;
    if (mounted) setState(() {});
  }

  void _bufferChanged() {
    if (!_searchOpen || !mounted) return;
    // 来流、滚屏和 reflow 使旧 cell 坐标失效，先撤下高亮再合并重扫。
    _search.invalidate();
    // 持续输出也每100ms重扫，不能不断延后而让搜索永远停在无效状态。
    if (_rescan?.isActive == true) return;
    _rescan = Timer(const Duration(milliseconds: 100), () {
      if (!mounted ||
          !_searchOpen ||
          !widget.live.open ||
          !widget.live._writable) return;
      _rescan = null;
      _search.refresh();
      setState(() {});
    });
  }

  void _find() {
    if (!widget.live.open ||
        !widget.live._writable ||
        ServerTabScope.maybeOf(context)?.active == false ||
        ModalRoute.of(context)?.isCurrent != true) return;
    widget.live._terminal.control.clear();
    widget.live._searching = true;
    setState(() => _searchOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searchOpen) {
        _queryFocus.requestFocus();
        _query.selection =
            TextSelection(baseOffset: 0, extentOffset: _query.text.length);
      }
    });
  }

  void _changeQuery(String value) {
    _rescan?.cancel();
    _search.find(value);
    setState(() {});
    _revealSearch();
  }

  void _moveSearch({bool previous = false}) {
    _search.move(previous: previous);
    setState(() {});
    _revealSearch();
    _queryFocus.requestFocus();
  }

  void _revealSearch() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_searchOpen ||
          !_scroll.hasClients ||
          _search.current == null) return;
      final view = _terminalKey.currentState;
      if (view == null) return;
      final desired =
          _search.current!.begin.y * view.renderTerminal.lineHeight -
              _scroll.position.viewportDimension / 2;
      _scroll.jumpTo(
          desired.clamp(0, _scroll.position.maxScrollExtent).toDouble());
    });
  }

  void _closeSearch() {
    _inactive();
    if (widget.live.open && widget.live._writable) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_searchOpen && widget.live.open) _focus.requestFocus();
      });
    }
  }

  @override
  void didUpdateWidget(InteractiveTerminal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.live != oldWidget.live) {
      oldWidget.live._terminal.confirmText = null;
      _unbindSearch(oldWidget.live);
      _query.clear();
      _queryFocus.unfocus();
      _searchOpen = false;
      _keysShown = null;
      _bindSearch(widget.live);
      widget.live._terminal.confirmText = _insert;
      _view.clearSelection();
    }
  }

  bool _current(LiveTerminal live, int activation) =>
      mounted &&
      widget.live == live &&
      live.open &&
      live._accepting &&
      live._activation == activation &&
      ModalRoute.of(context)?.isCurrent == true;

  void _note(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  void dispose() {
    if (widget.live._terminal.confirmText == _insert) {
      widget.live._terminal.confirmText = null;
    }
    _unbindSearch(widget.live);
    _query.clear();
    _query.dispose();
    _queryFocus.dispose();
    _scroll.dispose();
    _focus.dispose();
    _view.dispose();
    super.dispose();
  }

  Future<void> _paste([String? inserted]) async {
    final live = widget.live;
    live._terminal.control.clear();
    final activation = live._activation;
    if (_prompting || _searchOpen || !_current(live, activation)) return;
    _prompting = true;
    try {
      final content = inserted ??
          (await Clipboard.getData(Clipboard.kTextPlain))?.text ??
          '';
      if (!mounted || _searchOpen || !_current(live, activation)) return;
      if (!safeTerminalText(content)) {
        _note('仅可粘贴非空单行文本，不含控制字符，最多 16,384 字符。');
        return;
      }
      if (!await confirm(
          context,
          '粘贴至当前终端',
          '${widget.endpoint}\n将发送 ${content.characters.length} 个字符，不追加回车。请先核实文本来源与目标。',
          '粘贴')) return;
      if (_searchOpen || !_current(live, activation)) return;
      live._terminal.sendConfirmed(content);
      _focus.requestFocus();
    } catch (_) {
      _note('无法粘贴，请检查剪贴板权限或重新连接。');
    } finally {
      _prompting = false;
    }
  }

  Future<void> _copy() async {
    final live = widget.live;
    final activation = live._activation;
    if (!_current(live, activation)) return;
    final range = _view.selection;
    if (range == null) {
      _note('请先在终端中选中要复制的内容。');
      return;
    }
    try {
      final raw = _terminal.buffer.getText(range);
      final text = terminalSelection(raw);
      if (text.isEmpty) return;
      await Clipboard.setData(ClipboardData(text: text));
      if (_current(live, activation)) {
        _view.clearSelection();
        if (raw != text) _note('已过滤控制字符或遮盖常见凭据，粘贴前请核实内容。');
      }
    } catch (_) {
      _note('复制失败，请重新选择。');
    }
  }

  bool get _auxiliaryAllowed =>
      widget.live.open &&
      widget.live._accepting &&
      !_searchOpen &&
      ServerTabScope.maybeOf(context)?.active != false &&
      ModalRoute.of(context)?.isCurrent == true;

  void _auxiliary(TerminalKey key, {bool interrupt = false}) {
    if (!_auxiliaryAllowed) {
      widget.live._terminal.control.clear();
      return;
    }
    if (interrupt) widget.live._terminal.control.clear();
    _terminal.keyInput(key, ctrl: interrupt);
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, constraints) {
        final scope = ServerTabScope.maybeOf(context);
        final observing = scope?.active == false;
        final tiled = scope?.tiled ?? false;
        // 同一账号可开多个终端，平铺时以标签号区分同地址的会话。
        final address = scope != null && scope.tiled
            ? '${scope.tab.id}  ${widget.endpoint}'
            : widget.endpoint;
        final colors = Theme.of(context).colorScheme;
        final narrow = constraints.maxWidth < 700;
        final platform = Theme.of(context).platform;
        final mobile = platform == TargetPlatform.android ||
            platform == TargetPlatform.iOS;
        final showKeys = !observing && !_searchOpen && (_keysShown ?? mobile);
        final body =
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Container(
              margin: tiled
                  ? const EdgeInsets.symmetric(vertical: 4)
                  : EdgeInsets.zero,
              padding: tiled ? const EdgeInsets.only(left: 6) : EdgeInsets.zero,
              decoration: tiled
                  ? BoxDecoration(
                      color:
                          observing ? colors.surface : colors.primaryContainer,
                      borderRadius: BorderRadius.circular(7))
                  : null,
              child: Row(children: [
                if (scope != null && scope.tiled) ...[
                  Tooltip(
                      message: observing ? '当前只读，切换输入至 $address' : '只有此终端允许输入',
                      child: TextButton.icon(
                        key: ValueKey('sessions.activate.${scope.tab.id}'),
                        onPressed: observing ? scope.activate : null,
                        icon: Icon(
                            observing
                                ? Icons.visibility_outlined
                                : Icons.keyboard,
                            size: 17),
                        label: Text(observing ? '切换输入' : '当前输入'),
                        style: TextButton.styleFrom(
                            disabledForegroundColor: colors.primary),
                      )),
                  if (observing) const Text('只读'),
                  const SizedBox(width: 12),
                ],
                Expanded(
                    child: Tooltip(
                        message: scope != null && scope.tiled
                            ? '${scope.tab.caption}  ·  $address'
                            : address,
                        child: Text(address,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 13, fontWeight: FontWeight.w600)))),
                if (!observing || !tiled) ...[
                  IconButton(
                      key: const ValueKey('tty.search.open'),
                      tooltip: '查找当前终端  Ctrl+Shift+F',
                      onPressed: widget.live.open ? _find : null,
                      icon: const Icon(Icons.search, size: 19)),
                  IconButton(
                      tooltip: '复制选区',
                      icon: const Icon(Icons.content_copy_outlined, size: 18),
                      onPressed: _copy),
                  IconButton(
                      key: const ValueKey('tty.paste'),
                      tooltip: '粘贴单行文本',
                      icon: const Icon(Icons.content_paste_outlined, size: 18),
                      onPressed: _searchOpen ? null : _paste),
                  PopupMenuButton<int>(
                      tooltip: '本次终端字号',
                      icon: const Icon(Icons.format_size_outlined, size: 19),
                      initialValue: size,
                      onSelected: (v) => setState(() => size = v),
                      itemBuilder: (_) => [
                            for (final n in terminalFontSizes)
                              PopupMenuItem<int>(value: n, child: Text('$n px'))
                          ]),
                  IconButton(
                      key: const ValueKey('tty.keys.toggle'),
                      tooltip: showKeys ? '收起终端辅助键' : '显示终端辅助键',
                      onPressed: _searchOpen
                          ? null
                          : () {
                              widget.live._terminal.control.clear();
                              setState(() => _keysShown = !showKeys);
                            },
                      icon: Icon(
                          showKeys
                              ? Icons.keyboard_hide_outlined
                              : Icons.keyboard_outlined,
                          size: 19)),
                  if (!tiled && !showKeys && !narrow && !_searchOpen)
                    IconButton(
                        key: const ValueKey('tty.key.Ctrl+C'),
                        tooltip: '向当前终端发送 Ctrl+C 中断',
                        onPressed: () =>
                            _auxiliary(TerminalKey.keyC, interrupt: true),
                        icon: const Icon(Icons.stop_circle_outlined, size: 19)),
                  if (!tiled)
                    IconButton(
                        key: const ValueKey('tty.expand'),
                        tooltip: widget.expanded ? '还原终端' : '最大化终端',
                        onPressed: widget.onExpand,
                        icon: Icon(widget.expanded
                            ? Icons.fullscreen_exit_rounded
                            : Icons.fullscreen_rounded)),
                ] else
                  const SizedBox(height: 48),
              ])),
          if (_searchOpen)
            TerminalSearchBar(
                search: _search,
                controller: _query,
                focus: _queryFocus,
                onChanged: _changeQuery,
                onPrevious: () => _moveSearch(previous: true),
                onNext: _moveSearch,
                onCase: () {
                  _search.find(_query.text, matchCase: !_search.caseSensitive);
                  setState(() {});
                  _revealSearch();
                  _queryFocus.requestFocus();
                },
                onClose: _closeSearch),
          Expanded(
              child: ExcludeFocus(
                  excluding: observing,
                  child: IgnorePointer(
                      ignoring: observing,
                      child: ClipRRect(
                          borderRadius: BorderRadius.circular(7),
                          child: Actions(
                              actions: <Type, Action<Intent>>{
                                _FindIntent:
                                    CallbackAction<_FindIntent>(onInvoke: (_) {
                                  _find();
                                  return null;
                                }),
                                _CopyIntent:
                                    CallbackAction<_CopyIntent>(onInvoke: (_) {
                                  unawaited(_copy());
                                  return null;
                                }),
                                _PasteIntent:
                                    CallbackAction<_PasteIntent>(onInvoke: (_) {
                                  unawaited(_paste());
                                  return null;
                                }),
                                _ExpandIntent: CallbackAction<_ExpandIntent>(
                                    onInvoke: (_) {
                                  if (!tiled && !observing) widget.onExpand();
                                  return null;
                                }),
                              },
                              child: Stack(
                                  key: _surfaceKey,
                                  fit: StackFit.expand,
                                  children: [
                                    TerminalView(
                                      _terminal,
                                      key: _terminalKey,
                                      scrollController: _scroll,
                                      readOnly: observing || _searchOpen,
                                      hardwareKeyboardOnly:
                                          observing || _searchOpen,
                                      simulateScroll:
                                          !observing && !_searchOpen,
                                      controller: _view,
                                      autofocus: !observing &&
                                          !tiled &&
                                          widget.expanded &&
                                          MediaQuery.sizeOf(context).width >=
                                              800,
                                      textStyle: TerminalStyle(
                                          fontSize: size.toDouble(),
                                          height: 1.24,
                                          fontFamily: 'monospace'),
                                      padding: const EdgeInsets.all(8),
                                      focusNode: _focus,
                                      shortcuts: const {
                                        ...sessionKeys,
                                        ...workAreaKeys,
                                        SingleActivator(LogicalKeyboardKey.keyF,
                                            control: true,
                                            shift: true): _FindIntent(),
                                        SingleActivator(LogicalKeyboardKey.keyC,
                                            control: true,
                                            shift: true): _CopyIntent(),
                                        SingleActivator(LogicalKeyboardKey.keyV,
                                            control: true,
                                            shift: true): _PasteIntent(),
                                        SingleActivator(LogicalKeyboardKey.keyC,
                                            meta: true): _CopyIntent(),
                                        SingleActivator(LogicalKeyboardKey.keyV,
                                            meta: true): _PasteIntent(),
                                        SingleActivator(LogicalKeyboardKey.f11):
                                            _ExpandIntent(),
                                      },
                                    ),
                                    if (_searchOpen)
                                      Positioned.fill(
                                          child: IgnorePointer(
                                              child: CustomPaint(
                                                  key: const ValueKey(
                                                      'tty.search.highlights'),
                                                  painter: TerminalSearchPainter(
                                                      search: _search,
                                                      view: () => _terminalKey
                                                          .currentState,
                                                      surface: () => _surfaceKey
                                                              .currentContext
                                                              ?.findRenderObject()
                                                          as RenderBox?,
                                                      scrolling: _scroll)))),
                                  ])))))),
          if (showKeys)
            TerminalKeysBar(
                key: const ValueKey('tty.keys.bar'),
                control: widget.live._terminal.control.armed,
                compact: constraints.maxHeight < 300,
                onControl: () {
                  if (!_auxiliaryAllowed) return;
                  widget.live._terminal.control.toggle();
                  _focus.requestFocus();
                },
                onKey: _auxiliary,
                onInterrupt: () =>
                    _auxiliary(TerminalKey.keyC, interrupt: true)),
        ]);
        return CallbackShortcuts(bindings: {
          const SingleActivator(LogicalKeyboardKey.keyF,
              control: true, shift: true): _find,
          if (_searchOpen) ...{
            const SingleActivator(LogicalKeyboardKey.escape): _closeSearch,
            const SingleActivator(LogicalKeyboardKey.enter): _moveSearch,
            const SingleActivator(LogicalKeyboardKey.enter, shift: true): () =>
                _moveSearch(previous: true),
          },
        }, child: body);
      });
}
