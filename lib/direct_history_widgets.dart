part of 'direct_page.dart';

class _HistoryPage extends StatelessWidget {
  const _HistoryPage(
      {required this.entries,
      required this.sourceChoice,
      required this.showLocation});
  final List<_FileHistory> entries;
  final _SourceChoice? Function(_FileKey key) sourceChoice;
  final ValueChanged<int> showLocation;

  Future<void> _clear(BuildContext context) async {
    final clear = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
                title: const Text('清空文件收发记录？'),
                content:
                    const Text('将移除本页的全部记录和上次发送快捷入口。已接收的文件、当前待发列表和待核实项会保留。'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(dialog, false),
                      child: const Text('取消')),
                  FilledButton(
                      key: const ValueKey('direct.history.confirmClear'),
                      onPressed: () => Navigator.pop(dialog, true),
                      child: const Text('确认清空')),
                ]));
    if (context.mounted && clear == true) {
      Navigator.pop(context, const _HistoryAction.clear());
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
        appBar: AppBar(title: const Text('文件收发记录'), actions: [
          if (entries.isNotEmpty)
            TextButton(
                key: const ValueKey('direct.history.clear'),
                onPressed: () => _clear(context),
                child: const Text('清空记录')),
        ]),
        body: SafeArea(
            child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 820),
                    child: ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 18, 16, 24),
                        itemCount: entries.length + 1,
                        itemBuilder: (context, index) {
                          if (index == 0) {
                            return Padding(
                                padding: const EdgeInsets.only(bottom: 14),
                                child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                          '仅保留本页最近 $_recentLimit 次文件传输，离开直传页后清空。',
                                          style: theme.textTheme.bodyMedium),
                                      const SizedBox(height: 4),
                                      Text('不记录文字或对方身份。选用已发送原件后仍需重新配对并核验内容。',
                                          style: theme.textTheme.bodySmall
                                              ?.copyWith(
                                                  color: theme.colorScheme
                                                      .onSurfaceVariant)),
                                      if (entries.isEmpty) ...[
                                        const SizedBox(height: 72),
                                        Center(
                                            child: Icon(Icons.history,
                                                size: 42,
                                                color: theme.colorScheme
                                                    .onSurfaceVariant)),
                                        const SizedBox(height: 12),
                                        const Center(child: Text('本页暂无文件收发记录')),
                                      ]
                                    ]));
                          }
                          final batch = entries[index - 1];
                          return _HistoryCard(
                              entry: batch,
                              sourceChoice: sourceChoice,
                              showLocation: () => showLocation(batch.number));
                        })))));
  }
}

class _HistoryCard extends StatelessWidget {
  const _HistoryCard(
      {required this.entry,
      required this.sourceChoice,
      required this.showLocation});
  final _FileHistory entry;
  final _SourceChoice? Function(_FileKey key) sourceChoice;
  final VoidCallback showLocation;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final number = entry.number;
    final attention = entry.uncertain ||
        (!entry.cancelled && entry.confirmed < entry.files.length);
    return Container(
        key: ValueKey('direct.history.batch.$number'),
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
        decoration: BoxDecoration(
            color: colors.surface,
            border: Border.all(color: colors.outlineVariant),
            borderRadius: BorderRadius.circular(12)),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Icon(
                entry.receiving ? Icons.download_rounded : Icons.upload_rounded,
                color: colors.primary),
            const SizedBox(width: 8),
            Expanded(
                child: Text('${entry.receiving ? "接收" : "发送"} · 第 $number 批',
                    style: theme.textTheme.titleMedium)),
            const SizedBox(width: 4),
            DecoratedBox(
                decoration: BoxDecoration(
                    color: attention
                        ? colors.errorContainer
                        : colors.primaryContainer,
                    borderRadius: BorderRadius.circular(7)),
                child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    child: Text(entry.outcome,
                        key: ValueKey('direct.history.outcome.$number'),
                        style: theme.textTheme.labelLarge?.copyWith(
                            color: attention
                                ? colors.onErrorContainer
                                : colors.onPrimaryContainer)))),
          ]),
          const SizedBox(height: 6),
          Text(
              '${entry.clock}  ·  ${entry.nearby ? "附近设备" : "手动配对"}  ·  ${entry.receiving ? "已保存" : "已确认"} ${entry.confirmed} / ${entry.files.length}',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: colors.onSurfaceVariant)),
          if (entry.uncertain)
            Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text('未收到保存回执，请先与接收方核实。',
                    style: TextStyle(color: colors.error))),
          for (final (index, file) in entry.files.indexed) ...[
            const Divider(height: 18),
            _row(context, index, file),
          ],
          if (entry.receiving && entry.confirmed > 0)
            Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                    key: ValueKey('direct.history.location.$number'),
                    onPressed: showLocation,
                    icon: const Icon(Icons.folder_outlined, size: 18),
                    label: const Text('查看当时的保存目录'))),
        ]));
  }

  Widget _row(BuildContext context, int index, _RecordedFile file) {
    final theme = Theme.of(context);
    final key = (entry.number, index);
    final choice = sourceChoice(key);
    final status = switch (file.state) {
      _FileReceipt.saved => entry.receiving ? '本机已保存' : '对方已确认保存',
      _FileReceipt.uncertain => '回执不明',
      _FileReceipt.incomplete => '未完成',
    };
    return Row(children: [
      Expanded(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(file.name, style: theme.textTheme.titleSmall),
        const SizedBox(height: 3),
        Text('${_bytes(file.size)}  ·  $status',
            key: ValueKey('direct.history.status.${entry.number}.$index'),
            style: theme.textTheme.bodySmall?.copyWith(
                color: file.state == _FileReceipt.uncertain
                    ? theme.colorScheme.error
                    : theme.colorScheme.onSurfaceVariant)),
      ])),
      if (choice != null) ...[
        const SizedBox(width: 8),
        if (choice == _SourceChoice.add)
          TextButton(
              key: ValueKey('direct.history.add.${entry.number}.$index'),
              onPressed: () => Navigator.pop(context, _HistoryAction.use(key)),
              child: Text(choice.label))
        else
          Flexible(child: Text(choice.label, style: theme.textTheme.bodySmall)),
      ],
    ]);
  }
}
