part of 'direct_page.dart';

/// 编辑器依附当前请求，不打开独立路由。超时、拒绝和离开页面会一同销毁草稿。
class _ReceiveNameEditor extends StatefulWidget {
  const _ReceiveNameEditor(
      {super.key,
      required this.plan,
      required this.index,
      required this.onDone});
  final DirectSavePlan plan;
  final int index;
  final ValueChanged<DirectSavePlan?> onDone;

  @override
  State<_ReceiveNameEditor> createState() => _ReceiveNameEditorState();
}

class _ReceiveNameEditorState extends State<_ReceiveNameEditor> {
  late final TextEditingController _input;
  String? _issue;

  @override
  void initState() {
    super.initState();
    final current = widget.plan.names[widget.index];
    final suffix = widget.plan.extension(widget.index);
    _input = TextEditingController.fromValue(TextEditingValue(
        text: current,
        selection: TextSelection(
            baseOffset: 0, extentOffset: current.length - suffix.length)));
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _apply() {
    if (!mounted) return;
    final DirectSavePlan updated;
    try {
      updated = widget.plan.rename(widget.index, _input.text);
    } on TransferFailure catch (e) {
      setState(() => _issue = e.message);
      return;
    } on FileSystemException {
      setState(() => _issue = '无法核对文件名，请重新选择目录。');
      return;
    }
    widget.onDone(updated);
  }

  @override
  Widget build(BuildContext context) {
    final suffix = widget.plan.extension(widget.index);
    final suggested = widget.plan.suggestedName(widget.index);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const SizedBox(height: 14),
      TextField(
          key: const ValueKey('direct.receiveFileName'),
          controller: _input,
          autofocus: true,
          // 保留粘贴中的换行供文件名校验拒绝，避免单行控件悄悄改变名称。
          minLines: 1,
          maxLines: 3,
          textInputAction: TextInputAction.done,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          autocorrect: false,
          decoration: InputDecoration(
              labelText: '本机保存名',
              isDense: true,
              errorText: _issue,
              errorMaxLines: 5,
              border: const OutlineInputBorder()),
          onChanged: (_) {
            if (_issue != null) setState(() => _issue = null);
          },
          onSubmitted: (_) => _apply()),
      const SizedBox(height: 8),
      Text(
          '${suffix.isEmpty ? '原文件没有扩展名，请勿添加' : '请保留扩展名 $suffix'}。'
          '新名称仅用于本机，不发送给对方。',
          style: Theme.of(context).textTheme.bodySmall),
      Wrap(spacing: 6, runSpacing: 4, children: [
        TextButton(
            key: const ValueKey('direct.cancelRename'),
            onPressed: () => widget.onDone(null),
            child: const Text('取消改名')),
        if (widget.plan.names[widget.index] != suggested)
          TextButton(
              key: const ValueKey('direct.resetName'),
              onPressed: () {
                _input.text = suggested;
                setState(() => _issue = null);
              },
              child: const Text('恢复建议名')),
        FilledButton.tonal(
            key: const ValueKey('direct.applyName'),
            onPressed: _apply,
            child: const Text('应用名称')),
      ]),
      const SizedBox(height: 8),
    ]);
  }
}
