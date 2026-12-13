import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'server_compare.dart';
import 'server_connection.dart';
import 'server_draft.dart';
import 'server_entries.dart';
import 'server_preview.dart';

class ServerDraftDialog extends StatefulWidget {
  const ServerDraftDialog({
    super.key,
    required this.file,
    required this.endpoint,
    required this.protectedTarget,
    required this.isCurrent,
    required this.checkIdentity,
    required this.open,
    required this.taken,
    required this.confirm,
    this.computeSteps,
  });
  final ServerFile file;
  final String endpoint;
  final String? protectedTarget;
  final bool Function() isCurrent;
  final Future<void> Function() checkIdentity;
  final Future<ServerDraft> Function() open;
  final bool Function(String) taken;
  final ValueChanged<DraftReview> confirm;
  final CompareSteps? computeSteps;

  @override
  State<ServerDraftDialog> createState() => _DraftState();
}

class _DraftState extends State<ServerDraftDialog> with WidgetsBindingObserver {
  final _body = TextEditingController();
  final _name = TextEditingController();
  final _proof = TextEditingController();
  late final Timer _guard;
  bool _busy = true, _expired = false, _checking = false, _discard = false;
  String? _error;
  ServerDraft? _source;
  DraftReview? _review;
  bool get _valid => mounted && !_expired && widget.isCurrent();
  bool get _dirty => _source != null && _source!.text != _body.text;
  bool get _confirmed =>
      widget.protectedTarget == null || _proof.text == _review?.name;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _guard = Timer.periodic(const Duration(milliseconds: 750), (_) => _check());
    unawaited(_open());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _expire();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _guard.cancel();
    _name.dispose();
    _body.dispose();
    _proof.dispose();
    _source = null;
    _review = null;
    super.dispose();
  }

  void _expire([String? message]) {
    if (!mounted || _expired) return;
    _guard.cancel();
    setState(() {
      _expired = true;
      _busy = false;
      _discard = false;
      _source = null;
      _review = null;
      _body.clear();
      _proof.clear();
      _name.clear();
      _error = message ?? '连接或授权已变化，草稿已清除。';
    });
  }

  Future<void> _check() async {
    if (!mounted || _checking || _expired) return;
    if (!_valid) return _expire();
    _checking = true;
    try {
      await widget.checkIdentity();
      if (!_valid) _expire();
    } catch (_) {
      _expire();
    } finally {
      _checking = false;
    }
  }

  Future<void> _open() async {
    try {
      await widget.checkIdentity();
      if (!_valid) return _expire();
      final source = await widget.open();
      await widget.checkIdentity();
      if (!_valid || !identical(source.file, widget.file)) return _expire();
      setState(() {
        _source = source;
        _name.text = '${widget.file.name}.draft';
        _body.text = source.text;
        _busy = false;
      });
    } on ServerPreviewFailure catch (e) {
      _expire(e.message);
    } catch (_) {
      _expire('无法打开原文件，请核对内容、权限与连接。');
    }
  }

  Future<void> _inspect() async {
    if (!_valid || _busy || _source == null || _review != null || _discard) {
      return;
    }
    FocusScope.of(context).unfocus();
    final name = _name.text, value = _body.text;
    if (widget.taken(name)) {
      setState(() => _error = '同名条目已存在，请换一个副本名称。');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.checkIdentity();
      if (!_valid) return _expire();
      final change =
          await _source!.review(name, value, compute: widget.computeSteps);
      await widget.checkIdentity();
      if (!_valid || _body.text != value || _name.text != name) {
        return _expire();
      }
      setState(() {
        _proof.clear();
        _review = change;
      });
    } on ServerPreviewFailure catch (e) {
      if (_valid) setState(() => _error = e.message);
    } on ServerEntryFailure catch (e) {
      if (_valid) setState(() => _error = e.message);
    } catch (_) {
      _expire();
    } finally {
      if (_valid) setState(() => _busy = false);
    }
  }

  void _save(DraftReview change) {
    if (!identical(change, _review) ||
        !_valid ||
        _busy ||
        _discard ||
        !_confirmed) {
      return;
    }
    if (_name.text != change.name ||
        _body.text != change.text ||
        widget.taken(change.name)) {
      _expire();
      return;
    }
    _busy = true;
    widget.confirm(change);
    Navigator.pop(context);
  }

  void _back() {
    if (!_expired && _dirty && !_discard) {
      setState(() => _discard = true);
    } else {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final theme = Theme.of(context).textTheme;
    final change = _review;
    final source = _source;
    final compact = MediaQuery.sizeOf(context).width < 640;
    return PopScope(
        canPop: false,
        onPopInvoked: (didPop) {
          if (!didPop) _back();
        },
        child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.keyS, control: true):
                  _inspect,
              const SingleActivator(LogicalKeyboardKey.keyS, meta: true):
                  _inspect,
              const SingleActivator(LogicalKeyboardKey.escape): _back,
            },
            child: Dialog(
                insetPadding: EdgeInsets.all(compact ? 6 : 24),
                clipBehavior: Clip.antiAlias,
                surfaceTintColor: Colors.transparent,
                backgroundColor: colors.surface,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14)),
                child: ConstrainedBox(
                    constraints:
                        const BoxConstraints(maxWidth: 920, maxHeight: 680),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                              padding: const EdgeInsets.fromLTRB(18, 5, 5, 5),
                              child: Row(children: [
                                Icon(
                                    change == null
                                        ? Icons.edit_note
                                        : Icons.difference_outlined,
                                    size: 22,
                                    color: colors.primary),
                                const SizedBox(width: 9),
                                Expanded(
                                    child: Text(
                                        change == null ? '编辑副本' : '核对副本',
                                        style: theme.titleMedium,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis)),
                                if (source != null)
                                  Text(source.encoding, style: theme.bodySmall),
                                IconButton(
                                    onPressed: _back,
                                    icon: const Icon(Icons.close),
                                    tooltip: '关闭'),
                              ])),
                          const Divider(height: 1),
                          Expanded(
                              child: _expired
                                  ? Center(
                                      child: SingleChildScrollView(
                                          padding: const EdgeInsets.all(20),
                                          child: Text(_error!)))
                                  : _busy
                                      ? Center(
                                          child: SingleChildScrollView(
                                              child: Column(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                              const CircularProgressIndicator(),
                                              const SizedBox(height: 16),
                                              Text(source == null
                                                  ? '核对来源与文件内容…'
                                                  : '正在核对更改…')
                                            ])))
                                      : change == null
                                          ? _editor()
                                          : _summary(change)),
                          if (!_busy && !_expired) ...[
                            const Divider(height: 1),
                            Padding(
                                padding:
                                    const EdgeInsets.fromLTRB(14, 8, 14, 8),
                                child: Wrap(
                                    alignment: WrapAlignment.end,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    spacing: 10,
                                    runSpacing: 4,
                                    children: [
                                      if (_discard) ...[
                                        TextButton(
                                            onPressed: () => setState(
                                                () => _discard = false),
                                            child: const Text('继续编辑')),
                                        FilledButton(
                                            onPressed: _back,
                                            child: const Text('放弃更改'))
                                      ] else if (change == null) ...[
                                        TextButton(
                                            onPressed: _back,
                                            child: const Text('取消')),
                                        FilledButton(
                                            key: const ValueKey('draft.review'),
                                            onPressed: _inspect,
                                            child: const Text('核对更改')),
                                      ] else ...[
                                        TextButton(
                                            onPressed: () {
                                              setState(() {
                                                _proof.clear();
                                                _review = null;
                                              });
                                            },
                                            child: const Text('返回编辑')),
                                        FilledButton(
                                            key: const ValueKey('draft.save'),
                                            onPressed: _confirmed
                                                ? () => _save(change)
                                                : null,
                                            child: const Text('保存远端副本')),
                                      ]
                                    ])),
                          ]
                        ])))));
  }

  Widget _origin() {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(widget.endpoint, style: Theme.of(context).textTheme.labelLarge),
      Text(widget.file.path, style: const TextStyle(fontFamily: 'monospace')),
    ]);
  }

  Widget _editor() {
    final theme = Theme.of(context);
    return LayoutBuilder(
        builder: (context, box) => ListView(
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
                children: [
                  _origin(),
                  if (_error != null)
                    Text(_error!,
                        style: TextStyle(color: theme.colorScheme.error)),
                  const SizedBox(height: 14),
                  TextField(
                      controller: _name,
                      key: const ValueKey('draft.name'),
                      autocorrect: false,
                      enableSuggestions: false,
                      enableIMEPersonalizedLearning: false,
                      decoration: const InputDecoration(
                          filled: true, labelText: '同目录新文件名 · 以 .draft 结尾')),
                  const SizedBox(height: 12),
                  SizedBox(
                      height: math.max(192.0, box.maxHeight - 224),
                      child: TextField(
                          key: const ValueKey('draft.body'),
                          controller: _body,
                          maxLines: null,
                          minLines: null,
                          expands: true,
                          keyboardType: TextInputType.multiline,
                          style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 14,
                              height: 1.55),
                          autocorrect: false,
                          enableSuggestions: false,
                          enableIMEPersonalizedLearning: false,
                          smartDashesType: SmartDashesType.disabled,
                          smartQuotesType: SmartQuotesType.disabled,
                          textAlignVertical: TextAlignVertical.top,
                          decoration: const InputDecoration(
                              filled: true,
                              alignLabelWithHint: true,
                              labelText: '副本内容',
                              border: OutlineInputBorder()))),
                  const SizedBox(height: 8),
                  Text('只新建副本，保留原件。请勿填写口令或密钥。切到后台会丢弃更改。',
                      style: theme.textTheme.bodySmall),
                  if (box.maxWidth >= 580)
                    Text('Ctrl / ⌘ + S 核对更改　·　64 KiB 以内　·　最多 4096 行',
                        style: theme.textTheme.bodySmall),
                ]));
  }

  Widget _summary(DraftReview change) {
    final theme = Theme.of(context), colors = theme.colorScheme;
    final modified = change.diff.rows
        .where((line) => line.left == null || line.right == null)
        .toList(growable: false);
    final protected = widget.protectedTarget;
    return ListView.builder(
        key: const ValueKey('draft.diff'),
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 16),
        itemCount: modified.length + 2,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _origin(),
                  const SizedBox(height: 12),
                  Text('另存为', style: theme.textTheme.labelMedium),
                  Text(change.path, style: theme.textTheme.titleMedium),
                  const SizedBox(height: 4),
                  Text('${change.size} B　·　权限 0600　·　原件保留',
                      style: theme.textTheme.bodySmall),
                  const SizedBox(height: 4),
                  Text('请先确认目录的加载规则。服务可能自动读取新文件。',
                      style: theme.textTheme.bodySmall),
                  const SizedBox(height: 12),
                  Wrap(spacing: 12, runSpacing: 4, children: [
                    Text('新增 ${change.diff.added} 行',
                        style: theme.textTheme.labelLarge),
                    Text('移除 ${change.diff.removed} 行',
                        style: theme.textTheme.labelLarge),
                    Text('· 空格　→ 制表符', style: theme.textTheme.bodySmall),
                    if (change.diff.ending != null)
                      Text(change.diff.rightTerminated ? '新增末尾换行' : '移除末尾换行'),
                  ]),
                  const SizedBox(height: 8),
                ]);
          }
          if (index <= modified.length) return _line(modified[index - 1]);
          return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 12),
                Text('原件 SHA-256', style: theme.textTheme.labelMedium),
                Text(change.original.sha256,
                    style:
                        const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                const SizedBox(height: 6),
                Text('副本 SHA-256', style: theme.textTheme.labelMedium),
                Text(change.sha256,
                    style:
                        const TextStyle(fontFamily: 'monospace', fontSize: 12)),
                const SizedBox(height: 12),
                if (protected != null) ...[
                  const SizedBox(height: 12),
                  Text('受保护实例 · $protected',
                      style: theme.textTheme.labelLarge
                          ?.copyWith(color: colors.error)),
                  const SizedBox(height: 10),
                  TextField(
                      key: const ValueKey('draft.proof'),
                      controller: _proof,
                      autocorrect: false,
                      enableSuggestions: false,
                      enableIMEPersonalizedLearning: false,
                      decoration:
                          const InputDecoration(labelText: '手输完整副本文件名以确认'),
                      onChanged: (_) => setState(() {})),
                ]
              ]);
        });
  }

  Widget _line(ComparedLine line) {
    final removed = line.right == null;
    final colors = Theme.of(context).colorScheme;
    final tone = removed ? colors.error : colors.primary;
    const mono = TextStyle(fontFamily: 'monospace', fontSize: 14, height: 1.5);
    return Container(
        color: tone.withOpacity(.08),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
              width: 62,
              child: Text('${removed ? "−" : "+"} ${line.left ?? line.right}',
                  style: mono.copyWith(color: tone))),
          Expanded(
              child: Text(
                  line.text.replaceAll(' ', '·').replaceAll('\t', '→   '),
                  style: mono)),
        ]));
  }
}
