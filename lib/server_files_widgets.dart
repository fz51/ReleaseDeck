import 'package:flutter/material.dart';

import 'library_page.dart' show libraryBytes;
import 'server_files.dart';

Future<({String name, String? sha256})?> serverTransferTarget(
        BuildContext context,
        {required bool upload,
        required String name,
        required String source,
        required String destination,
        String? observedSha256,
        int? size}) =>
    showDialog<({String name, String? sha256})>(
        context: context,
        builder: (_) => _TargetDialog(
            upload: upload,
            name: name,
            source: source,
            destination: destination,
            observedSha256: upload ? null : observedSha256,
            size: size));

class _TargetDialog extends StatefulWidget {
  const _TargetDialog(
      {required this.upload,
      required this.name,
      required this.source,
      required this.destination,
      required this.observedSha256,
      required this.size});
  final bool upload;
  final String name, source, destination;
  final String? observedSha256;
  final int? size;
  @override
  State<_TargetDialog> createState() => _TargetDialogState();
}

class _TargetDialogState extends State<_TargetDialog> {
  static final _hex = RegExp(r'^[0-9a-fA-F]{64}$');
  late final _name = TextEditingController(text: widget.name);
  final _expected = TextEditingController();
  final _nameFocus = FocusNode();
  final _digestFocus = FocusNode();
  String? _nameError, _digestError;

  bool _valid(String value) => value.length == 64 && _hex.hasMatch(value);
  bool get _invalidObservation {
    final value = widget.observedSha256;
    return value != null && !_valid(value);
  }

  @override
  void dispose() {
    _name.dispose();
    _expected.dispose();
    _nameFocus.dispose();
    _digestFocus.dispose();
    super.dispose();
  }

  void _focus(FocusNode field) {
    field.requestFocus();
    // 错误说明出现后重新定位，避免窄屏上输入框被软键盘或操作栏遮住。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !field.hasFocus) return;
      final input = field.context;
      if (input != null) Scrollable.ensureVisible(input, alignment: .5);
    });
  }

  void _confirm() {
    if (_invalidObservation || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final nameError = serverFileNameError(_name.text);
    final observed = widget.observedSha256?.toLowerCase();
    final input = _expected.text.trim();
    String? digestError;
    if (!widget.upload && input.isNotEmpty) {
      if (!_valid(input)) {
        digestError = '请输入完整的 64 位十六进制摘要';
      } else if (observed != null && observed != input.toLowerCase()) {
        digestError = '与本次连接读取的摘要不一致，请核对文件和摘要来源';
      }
    }
    if (nameError != null || digestError != null) {
      setState(() {
        _nameError = nameError;
        _digestError = digestError;
      });
      _focus(nameError != null ? _nameFocus : _digestFocus);
      return;
    }
    final digest = observed ?? (input.isEmpty ? null : input.toLowerCase());
    Navigator.pop(
        context, (name: _name.text, sha256: widget.upload ? null : digest));
  }

  String get _size {
    final n = widget.size;
    if (n == null || n < 0) return '大小未知';
    return n < 1024 ? '$n B' : '${libraryBytes(n)}（$n B）';
  }

  Widget _verification(ThemeData theme) {
    if (_invalidObservation) {
      return Text('本次连接的 SHA-256 无效。请取消并重新核对远端文件。',
          style: TextStyle(color: theme.colorScheme.error));
    }
    final observed = widget.observedSha256?.toLowerCase();
    final mono = theme.textTheme.bodyMedium?.copyWith(fontFamily: 'monospace');
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (observed != null) ...[
        Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
                color: theme.colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(7)),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('本次连接读取的 SHA-256', style: theme.textTheme.titleSmall),
                  const SizedBox(height: 4),
                  SelectableText(observed, style: mono),
                  const SizedBox(height: 6),
                  Text('下载内容须与此摘要一致才会保存。下方留空也会核对。',
                      style: theme.textTheme.bodySmall),
                ])),
        const SizedBox(height: 16),
      ],
      // 不过滤粘贴内容、不截断超长输入。任何非空的错误摘要都须由用户修正。
      TextField(
          key: const ValueKey('server.transfer-sha256'),
          controller: _expected,
          focusNode: _digestFocus,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          keyboardType: TextInputType.visiblePassword,
          textInputAction: TextInputAction.done,
          minLines: 1,
          maxLines: 4,
          style: mono,
          onChanged: (_) {
            if (_digestError != null) setState(() => _digestError = null);
          },
          decoration: InputDecoration(
              labelText: '预期 SHA-256（选填）',
              hintText: '粘贴可信来源的 64 位摘要',
              errorMaxLines: 4,
              errorText: _digestError)),
      if (observed == null) ...[
        const SizedBox(height: 8),
        Text('可填写从可信渠道获得的摘要。填写后，仅在下载内容匹配时保存。',
            style: theme.textTheme.bodySmall),
      ],
      const SizedBox(height: 8),
      Text('不覆盖同名文件。取消时会尝试清理本次暂存文件。', style: theme.textTheme.bodySmall),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final upload = widget.upload;
    final slim = MediaQuery.sizeOf(context).width < 500;
    return AlertDialog(
        scrollable: true,
        insetPadding: !upload && slim
            ? const EdgeInsets.symmetric(horizontal: 12, vertical: 16)
            : const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
        title: Text(upload ? '确认上传文件' : '确认下载文件'),
        content: SizedBox(
            width: upload ? 520 : 600,
            child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (upload)
                    const Text('来源')
                  else
                    Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        children: [
                          Text('来源', style: theme.textTheme.labelLarge),
                          Text(_size, style: theme.textTheme.bodySmall),
                        ]),
                  SelectableText(widget.source),
                  const SizedBox(height: 12),
                  Text('目标目录',
                      style: upload ? null : theme.textTheme.labelLarge),
                  SelectableText(widget.destination),
                  const SizedBox(height: 16),
                  TextField(
                      key: const ValueKey('server.transfer-name'),
                      controller: _name,
                      focusNode: _nameFocus,
                      autocorrect: false,
                      enableSuggestions: false,
                      textInputAction: upload ? null : TextInputAction.next,
                      onEditingComplete: upload || _invalidObservation
                          ? null
                          : () => _focus(_digestFocus),
                      onChanged: (_) {
                        if (_nameError != null) {
                          setState(() => _nameError = null);
                        }
                      },
                      decoration: InputDecoration(
                          labelText: '目标文件名',
                          errorMaxLines: 4,
                          errorText: _nameError)),
                  const SizedBox(height: 16),
                  if (upload)
                    const Text(
                        '仅创建新文件，不覆盖同名目标。上传后默认仅当前账号可读写。完成校验前使用独立暂存文件，取消会尝试清理本次暂存。')
                  else
                    _verification(theme),
                ])),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
              key: const ValueKey('server.transfer-confirm'),
              onPressed: _invalidObservation ? null : _confirm,
              child: Text(upload ? '确认上传' : '确认下载')),
        ]);
  }
}
