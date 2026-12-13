part of 'direct_page.dart';

/// 文字只存在于此页当前会话。不会自动取用剪贴板，不做链接检测、富文本或预览。
class _TextComposer extends StatelessWidget {
  const _TextComposer(
      this.controller, this.error, this.onChanged, this.onClear);
  final TextEditingController controller;
  final String? error;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final bytes = utf8.encode(controller.text).length;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text('发送文字', style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 6),
      const Text('请让对方切换到「接收文字」。对方同意后才会传输正文。'),
      const SizedBox(height: 12),
      TextField(
          key: const ValueKey('direct.textInput'),
          controller: controller,
          minLines: 3,
          maxLines: 6,
          keyboardType: TextInputType.multiline,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          smartDashesType: SmartDashesType.disabled,
          smartQuotesType: SmartQuotesType.disabled,
          autofillHints: null,
          inputFormatters: [
            TextInputFormatter.withFunction((oldValue, newValue) {
              if (newValue.text.length > directMaxTextBytes) {
                // 拒绝整次超长输入，不能悄悄截断或发送先前的草稿。
                onChanged(newValue.text);
                return oldValue;
              }
              return newValue;
            })
          ],
          onChanged: onChanged,
          decoration: InputDecoration(
            hintText: '输入文字，或手动粘贴',
            border: const OutlineInputBorder(),
            errorText: error,
            errorMaxLines: 3,
          )),
      Row(children: [
        Expanded(
            child: Text('UTF-8  $bytes / $directMaxTextBytes 字节',
                style: Theme.of(context).textTheme.bodySmall)),
        TextButton(
            key: const ValueKey('direct.clearText'),
            onPressed:
                controller.text.isEmpty && error == null ? null : onClear,
            child: const Text('清除')),
      ]),
      const SizedBox(height: 6),
    ]);
  }
}

class _TextRequest extends StatelessWidget {
  const _TextRequest(this.offer, this.onDecision);
  final DirectTextOffer offer;
  final ValueChanged<bool> onDecision;

  @override
  Widget build(BuildContext context) =>
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('收到文字请求', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text('来自  ${offer.peer}'),
        const SizedBox(height: 4),
        Text('UTF-8  ·  ${offer.size} 字节'),
        const SizedBox(height: 12),
        Text('SHA-256  ${offer.sha256}',
            key: const ValueKey('direct.textHash')),
        const SizedBox(height: 12),
        const Text('请核对发送方和摘要。正文尚未接收，请在 2 分钟内确认。'),
        const SizedBox(height: 6),
        const Text('仅在本页显示，不保存为文件，不会自动复制或打开链接。'),
        const SizedBox(height: 16),
        Wrap(spacing: 8, runSpacing: 6, children: [
          FilledButton.icon(
              key: const ValueKey('direct.acceptText'),
              onPressed: () => onDecision(true),
              icon: const Icon(Icons.notes, size: 18),
              label: const Text('接收并查看文字')),
          OutlinedButton(
              key: const ValueKey('direct.declineText'),
              onPressed: () => onDecision(false),
              child: const Text('拒绝')),
        ])
      ]);
}

class _ReceivedText extends StatelessWidget {
  const _ReceivedText(this.value, this.onCopy, this.onClear);
  final String value;
  final VoidCallback onCopy, onClear;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text('收到的文字  ·  ${utf8.encode(value).length} 字节',
          style: theme.textTheme.titleMedium),
      const SizedBox(height: 10),
      Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
              color: theme.colorScheme.primaryContainer,
              borderRadius: BorderRadius.circular(8)),
          constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * .36),
          child: SingleChildScrollView(
              primary: false,
              child: Text(value,
                  key: const ValueKey('direct.receivedText'),
                  style: theme.textTheme.bodyLarge?.copyWith(
                      height: 1.5,
                      color: theme.colorScheme.onPrimaryContainer)))),
      const SizedBox(height: 12),
      const Text('仅在本页保留。复制后由系统管理，清除本页不会清空剪贴板。'),
      const SizedBox(height: 12),
      Wrap(spacing: 8, runSpacing: 6, children: [
        FilledButton.icon(
            key: const ValueKey('direct.copyText'),
            onPressed: onCopy,
            icon: const Icon(Icons.copy, size: 18),
            label: const Text('复制文字')),
        OutlinedButton(
            key: const ValueKey('direct.clearText'),
            onPressed: onClear,
            child: const Text('清除文字')),
      ])
    ]);
  }
}
