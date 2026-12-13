import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'server_connection.dart';
import 'server_entry_widgets.dart';
import 'server_preview.dart';

/// 独立于日志窗口与目录状态。只能搜索已脱敏的内存快照，复制前重新核对。
class ServerPreviewDialog extends StatefulWidget {
  const ServerPreviewDialog(
      {super.key,
      required this.file,
      required this.endpoint,
      required this.read,
      required this.checkIdentity,
      required this.isCurrent});
  final ServerFile file;
  final String endpoint;
  final Future<String> Function() read;
  final Future<void> Function() checkIdentity;
  final bool Function() isCurrent;

  @override
  State<ServerPreviewDialog> createState() => _ServerPreviewDialogState();
}

class _ServerPreviewDialogState extends State<ServerPreviewDialog> {
  final _query = TextEditingController();
  final _focus = FocusNode();
  Timer? _guard;
  bool _checking = false, _revoked = false;
  final _scroll = ScrollController(keepScrollOffset: false);
  final _textKey = GlobalKey();
  String? _display, _error, _notice;
  List<(int, int)> _hits = [];
  int _index = 0;
  bool _copying = false;
  bool get _active => mounted && !_revoked && widget.isCurrent();

  // 仅重新核对本机信任与主机身份，不自动读取远端内容。
  Future<void> _checkAccess() async {
    if (!_active || _checking || _error != null) return;
    _checking = true;
    try {
      await widget.checkIdentity();
    } catch (_) {
      if (!mounted) return;
      _guard?.cancel();
      setState(() {
        _revoked = true;
        _display = _notice = null;
        _hits.clear();
        _query.clear();
        _error = '连接授权已变化或无法核验，请重新连接。';
      });
    } finally {
      _checking = false;
    }
  }

  (int, int, int)? get _line {
    final value = _display;
    if (value == null || _hits.isEmpty) return null;
    final offset = _hits[_index].$1;
    final start = offset == 0 ? 0 : value.lastIndexOf('\n', offset - 1) + 1;
    final stop = value.indexOf('\n', offset);
    final number = '\n'.allMatches(value.substring(0, start)).length + 1;
    return (number, start, stop < 0 ? value.length : stop);
  }

  void _find() {
    if (!_active || _display == null || _display!.isEmpty) return;
    _focus.requestFocus();
    _query.selection =
        TextSelection(baseOffset: 0, extentOffset: _query.text.length);
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _guard = Timer.periodic(
        const Duration(seconds: 2), (_) => unawaited(_checkAccess()));
  }

  @override
  void dispose() {
    _display = null;
    _hits.clear();
    _guard?.cancel();
    _focus.dispose();
    _query.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load({bool copy = false, bool lineOnly = false}) async {
    if (copy && (!_active || _copying || _display == null)) return;
    final previous = _display;
    final line = lineOnly ? _line : null;
    if (lineOnly && line == null) return;
    if (copy) {
      setState(() {
        _copying = true;
        _notice = null;
        _display = null;
      });
    }
    try {
      final value = serverPreviewDisplay(await widget.read());
      if (!_active) return;
      if (copy && value != previous) {
        throw const ServerPreviewFailure('文件内容已变化，请刷新目录后重新选择。');
      }
      if (copy) {
        try {
          final safe = line == null ? value : value.substring(line.$2, line.$3);
          await Clipboard.setData(ClipboardData(text: safe));
          _notice = line == null ? '已复制脱敏文本。' : '已复制脱敏文本第 ${line.$1} 行。';
        } catch (_) {
          _notice = '无法复制到剪贴板。';
        }
      }
      if (_active) setState(() => _display = value);
    } catch (error) {
      if (!_active) return;
      setState(() {
        _query.clear();
        _hits.clear();
        _display = null;
        _error =
            error is ServerPreviewFailure ? error.message : '无法预览，请核实连接与读取权限。';
      });
    } finally {
      if (_active && copy) {
        setState(() => _copying = false);
        _reveal();
      }
    }
  }

  void _search(String query) {
    final value = _display;
    if (value == null || !_active) return;
    setState(() {
      _notice = null;
      _index = 0;
      _hits = query.isEmpty
          ? []
          : [
              for (final match in RegExp(RegExp.escape(query),
                      caseSensitive: false, unicode: true)
                  .allMatches(value))
                (match.start, match.end)
            ];
    });
    _reveal();
  }

  void _move(int delta) {
    if (_hits.length < 2) return;
    setState(() {
      _notice = null;
      _index = (_index + delta) % _hits.length;
    });
    _reveal();
  }

  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_active || !_scroll.hasClients) return;
      final paragraph = _textKey.currentContext?.findRenderObject();
      if (paragraph is! RenderParagraph) return;
      final position = _scroll.position;
      final start = _hits.isEmpty ? 0 : _hits[_index].$1;
      final y = paragraph
          .getOffsetForCaret(TextPosition(offset: start), Rect.zero)
          .dy;
      _scroll.jumpTo((y - position.viewportDimension / 2)
          .clamp(0.0, position.maxScrollExtent)
          .toDouble());
    });
  }

  Widget _content(String value, ColorScheme colors) {
    final selected = _hits.isEmpty ? null : _hits[_index];
    return Container(
      key: const ValueKey('server.preview-output'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
          color: colors.surface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: colors.outlineVariant)),
      child: value.isEmpty
          ? const Center(child: Text('空文件'))
          : Scrollbar(
              controller: _scroll,
              child: SingleChildScrollView(
                controller: _scroll,
                child: RichText(
                  key: _textKey,
                  textScaler: MediaQuery.textScalerOf(context),
                  text: TextSpan(
                    style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 13,
                        height: 1.5,
                        color: colors.onSurface),
                    children: selected == null
                        ? [TextSpan(text: value)]
                        : [
                            TextSpan(text: value.substring(0, selected.$1)),
                            TextSpan(
                                text: value.substring(selected.$1, selected.$2),
                                style: TextStyle(
                                    backgroundColor: colors.primary,
                                    color: colors.onPrimary)),
                            TextSpan(text: value.substring(selected.$2)),
                          ],
                  ),
                ),
              ),
            ),
    );
  }

  Widget _searchControls(ThemeData theme) {
    final colors = theme.colorScheme;
    final line = _line;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      TextField(
        key: const ValueKey('server.preview-search'),
        controller: _query,
        focusNode: _focus,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        maxLength: 256,
        textInputAction: TextInputAction.search,
        onChanged: _search,
        onSubmitted: (_) => _move(1),
        decoration: InputDecoration(
            labelText: '查找脱敏文本',
            suffixIcon: _query.text.isEmpty
                ? null
                : IconButton(
                    key: const ValueKey('server.preview-clear'),
                    tooltip: '清空查找',
                    onPressed: () {
                      _query.clear();
                      _search('');
                      _focus.requestFocus();
                    },
                    icon: const Icon(Icons.close, size: 18)),
            isDense: true,
            counterText: '',
            border: const OutlineInputBorder()),
      ),
      if (_query.text.isNotEmpty)
        Row(children: [
          Expanded(
              child: Wrap(
                  spacing: 10,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                Text(_hits.isEmpty ? '无匹配' : '${_index + 1} / ${_hits.length}',
                    key: const ValueKey('server.preview-count')),
                if (line != null)
                  Text('第 ${line.$1} 行',
                      key: const ValueKey('server.preview-line'),
                      style: theme.textTheme.labelMedium
                          ?.copyWith(color: colors.primary)),
              ])),
          if (line != null)
            IconButton(
                tooltip: '重新核对并复制当前脱敏行',
                key: const ValueKey('server.preview-copy-line'),
                onPressed: () => _load(copy: true, lineOnly: true),
                icon: const Icon(Icons.content_copy, size: 18)),
          IconButton(
              tooltip: '上一个匹配',
              key: const ValueKey('server.preview-previous'),
              onPressed: _hits.length > 1 ? () => _move(-1) : null,
              icon: const Icon(Icons.keyboard_arrow_up)),
          IconButton(
              tooltip: '下一个匹配',
              key: const ValueKey('server.preview-next'),
              onPressed: _hits.length > 1 ? () => _move(1) : null,
              icon: const Icon(Icons.keyboard_arrow_down)),
        ]),
    ]);
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): _find,
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _find,
        const SingleActivator(LogicalKeyboardKey.f3): () => _move(1),
        const SingleActivator(LogicalKeyboardKey.f3, shift: true): () =>
            _move(-1),
      }, child: Focus(autofocus: true, child: _dialog(context)));

  Widget _dialog(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final value = _display;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780, maxHeight: 700),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
          child: LayoutBuilder(
              builder: (context, box) => Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(children: [
                          Expanded(
                              child: Text('只读预览',
                                  style: theme.textTheme.titleMedium,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis)),
                          IconButton(
                              key: const ValueKey('server.preview-copy'),
                              tooltip: '重新核对并复制脱敏文本',
                              onPressed: value == null || value.isEmpty
                                  ? null
                                  : () => _load(copy: true),
                              icon: const Icon(Icons.copy_outlined)),
                          IconButton(
                              key: const ValueKey('server.preview-close'),
                              tooltip: '关闭预览',
                              onPressed: () => Navigator.pop(context),
                              icon: const Icon(Icons.close)),
                        ]),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                              maxHeight: ((box.maxHeight - 56) * .62)
                                  .clamp(0.0, box.maxHeight)
                                  .toDouble()),
                          child: SingleChildScrollView(
                            primary: false,
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text(widget.endpoint,
                                      style: theme.textTheme.labelMedium),
                                  Text(widget.file.path,
                                      style: theme.textTheme.titleSmall),
                                  Text(serverEntrySize(widget.file),
                                      style: theme.textTheme.bodySmall),
                                  const SizedBox(height: 4),
                                  Text(
                                      '仅临时显示 UTF-8 文本，最多 64 KiB。已尽量遮盖常见凭据，复制前会重读核对，请自行复核。',
                                      style: theme.textTheme.bodySmall),
                                  if (_notice != null)
                                    Text(_notice!,
                                        style:
                                            TextStyle(color: colors.primary)),
                                  if (value != null && value.isNotEmpty) ...[
                                    const SizedBox(height: 10),
                                    _searchControls(theme),
                                  ]
                                ]),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Expanded(
                          child: _error != null
                              ? SingleChildScrollView(
                                  child: Text(_error!,
                                      style: TextStyle(color: colors.error)))
                              : value == null
                                  ? Center(
                                      child:
                                          Text(_copying ? '正在重新核对…' : '正在读取…'))
                                  : _content(value, colors),
                        )
                      ])),
        ),
      ),
    );
  }
}
