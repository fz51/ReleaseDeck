part of 'direct_page.dart';

enum _Receipt { pending, confirmed, unknown }

/// 回执跟随本次选择的文件。编辑、切换页面和重新配对都不能重置其他项的结果。
class _Selected {
  _Selected(this.file, this.size, {this.snapshot})
      : name = file.uri.pathSegments.lastOrNull ?? '';
  final File file;
  final DirectFolderSnapshot? snapshot;
  final String name;
  int size;
  late final check = DirectSourceCheck(
      name: name, size: size, expectedSha256: snapshot?.digest);
  _Receipt receipt = _Receipt.pending;
  bool get pending => receipt == _Receipt.pending;
}

String _bytes(int value) {
  const units = ['B', 'KiB', 'MiB', 'GiB'];
  var amount = value.toDouble();
  var i = 0;
  while (amount >= 1024 && i < units.length - 1) {
    amount /= 1024;
    i++;
  }
  final decimals = amount == amount.roundToDouble() ? 0 : 1;
  return '${amount.toStringAsFixed(decimals)} ${units[i]}';
}

typedef _SkippedSelection = ({String name, int size, bool queued});

Future<bool?> _confirmPartialSelection(
    BuildContext context,
    List<({String name, int size})> additions,
    List<_SkippedSelection> skipped) {
  final bytes = additions.fold<int>(0, (sum, file) => sum + file.size);
  return showDialog<bool>(
    context: context,
    builder: (context) {
      final theme = Theme.of(context);
      return AlertDialog(
        scrollable: true,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        title: Text('有 ${skipped.length} 个文件重名'),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('文件名不区分大小写。同名文件的内容可能不同，原列表和回执会保留。'),
              const SizedBox(height: 16),
              Text('加入待发  ·  ${additions.length} 项  ·  ${_bytes(bytes)}',
                  style: theme.textTheme.titleSmall
                      ?.copyWith(color: theme.colorScheme.primary)),
              for (final file in additions) ...[
                const SizedBox(height: 8),
                Text(file.name),
                Text(_bytes(file.size), style: theme.textTheme.bodySmall),
              ],
              const Divider(height: 24),
              Text('跳过以下文件', style: theme.textTheme.titleSmall),
              for (final file in skipped) ...[
                const SizedBox(height: 8),
                Text(file.name),
                Text(
                    '${file.queued ? "列表已有同名项" : "本次选择内重名"}  ·  ${_bytes(file.size)}',
                    style: theme.textTheme.bodySmall),
              ],
              const SizedBox(height: 12),
              const Text('如需发送同名文件，请先改名或分开发送。'),
            ],
          ),
        ),
        actions: [
          TextButton(
              key: const ValueKey('direct.conflicts.cancel'),
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              key: const ValueKey('direct.conflicts.add'),
              onPressed: () => Navigator.pop(context, true),
              child: Text('仅添加 ${additions.length} 项')),
        ],
      );
    },
  );
}

String _duration(int seconds) {
  if (seconds < 60) return '$seconds 秒';
  if (seconds < 3600) return '${seconds ~/ 60} 分 ${seconds % 60} 秒';
  return '${seconds ~/ 3600} 小时 ${seconds % 3600 ~/ 60} 分';
}

extension _TransferReport on DirectProgress {
  /// 协议明确报告未保存时优先采信。手动取消可能抢在回执之前，按待核实处理。
  bool missingReceipt({int? saved, bool uncertain = false}) {
    final n = saved ?? completed;
    return n < items.length &&
        (uncertain ||
            (saved == null &&
                started &&
                current == n &&
                done == items[current].size));
  }

  /// 未确认的最后一项可能已落盘但丢失回执，不能算作已成功或已失败。
  String report(String title,
      {required bool receiving, int? saved, bool uncertain = false}) {
    final n = (saved ?? completed).clamp(0, items.length);
    final ambiguous =
        !receiving && missingReceipt(saved: saved, uncertain: uncertain);
    final remaining = items.length - n - (ambiguous ? 1 : 0);
    return [
      title,
      '${receiving ? "已保存" : "对方已确认保存"} $n / ${items.length} 个文件',
      for (var i = 0; i < n; i++) '${i + 1}. ${items[i].name}',
      if (ambiguous) '第 ${n + 1} 个文件「${items[n].name}」未收到保存回执，请先在接收端核实。',
      if (remaining > 0)
        '未完成 $remaining 个文件，从「${items[n + (ambiguous ? 1 : 0)].name}」开始。',
    ].join('\n');
  }
}

class _LastBatchView extends StatelessWidget {
  const _LastBatchView(this.items,
      {required this.onReuse, required this.onForget});
  final List<_Selected> items;
  final VoidCallback? onReuse, onForget;

  @override
  Widget build(BuildContext context) {
    final bytes = items.fold<int>(0, (sum, item) => sum + item.size);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('上次成功发送 ${items.length} 个文件  ·  ${_bytes(bytes)}',
          style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 4),
      const Text('加入待发后仍需重新配对和确认。选择新文件会收起此快捷入口，收发记录仅在本页保留。'),
      if (items.any((item) => item.snapshot != null))
        const Text('再次发送会复用原 ZIP 快照，不会重新读取文件夹。'),
      const SizedBox(height: 6),
      Wrap(spacing: 8, runSpacing: 4, children: [
        OutlinedButton.icon(
            key: const ValueKey('direct.reuse'),
            icon: const Icon(Icons.playlist_add, size: 18),
            onPressed: onReuse,
            label: const Text('再发给其他设备')),
        TextButton(
            key: const ValueKey('direct.forget'),
            onPressed: onForget,
            child: const Text('清除本批')),
      ]),
      const Divider(height: 24),
    ]);
  }
}

class _SelectionView extends StatelessWidget {
  const _SelectionView(this.items,
      {required this.locked,
      required this.onRemove,
      required this.onPrioritize,
      required this.onReplace,
      required this.onReview});
  final List<_Selected> items;
  final bool locked;
  final ValueChanged<_Selected> onRemove, onPrioritize, onReview, onReplace;

  @override
  Widget build(BuildContext context) {
    int bytes(Iterable<_Selected> files) =>
        files.fold<int>(0, (n, item) => n + item.size);
    final pending = items.where((item) => item.pending).toList();
    final theme = Theme.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('已选 ${items.length} 个文件  ·  ${_bytes(bytes(items))}',
          style: theme.textTheme.titleSmall),
      if (pending.length != items.length) ...[
        const SizedBox(height: 6),
        Text('本次待发 ${pending.length} 个文件  ·  ${_bytes(bytes(pending))}',
            key: const ValueKey('direct.pending'),
            style: theme.textTheme.titleSmall
                ?.copyWith(color: theme.colorScheme.primary)),
        const Text('只发送待发项。已确认和待核实的文件会跳过。'),
      ],
      if (pending.any((item) => item.check.needsSelection))
        Text('请先重选或移除已变化的文件，其他文件会保留。',
            style: TextStyle(color: theme.colorScheme.error))
      else if (pending
          .any((item) => item.snapshot == null && item.check.verified))
        const Text('已保留待发文件。请重新配对，发送前会再次核对原文件内容。'),
      for (final (i, item) in items.indexed)
        Row(children: [
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Text(item.name),
                Text(_bytes(item.size), style: theme.textTheme.bodySmall),
                if (item.snapshot != null)
                  Text(
                      item.pending
                          ? '文件夹 ZIP 快照 · ${item.snapshot!.fileCount} 个文件'
                          : '临时 ZIP 不再保留',
                      style: theme.textTheme.bodySmall),
                if (item.pending &&
                    item.snapshot == null &&
                    (item.check.verified || item.check.needsSelection))
                  TextButton(
                      key: ValueKey('direct.replace.$i'),
                      onPressed: locked ? null : () => onReplace(item),
                      child: Text(
                          item.check.needsSelection ? '文件已变化，重选' : '重选此文件',
                          style: item.check.needsSelection
                              ? TextStyle(color: theme.colorScheme.error)
                              : null)),
                if (item.receipt == _Receipt.confirmed)
                  Text('已收到保存回执', style: theme.textTheme.bodySmall),
                if (item.receipt == _Receipt.unknown)
                  TextButton.icon(
                      key: ValueKey('direct.review.$i'),
                      onPressed: locked ? null : () => onReview(item),
                      icon: const Icon(Icons.help_outline, size: 18),
                      label: const Text('待核实，查看处理方式')),
              ])),
          if (item.pending && item != pending.first)
            IconButton(
                key: ValueKey('direct.prioritize.$i'),
                tooltip: '移至待发首位',
                onPressed: locked ? null : () => onPrioritize(item),
                icon: const Icon(Icons.vertical_align_top, size: 18)),
          IconButton(
              key: ValueKey('direct.remove.$i'),
              tooltip: '移除 ${item.name}',
              onPressed: locked ? null : () => onRemove(item),
              icon: const Icon(Icons.close, size: 18)),
        ])
    ]);
  }
}

enum _Reviewed { remove, retry }

Future<_Reviewed?> _reviewReceipt(BuildContext context, _Selected file) {
  return showDialog<_Reviewed>(
      context: context,
      builder: (context) => AlertDialog(
            title: const Text('核实上次保存结果'),
            content: SingleChildScrollView(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Text(file.name,
                      style: Theme.of(context).textTheme.titleSmall),
                  Text(_bytes(file.size)),
                  const SizedBox(height: 12),
                  const Text('未收到保存回执，文件可能已保存。请与上次接收方核对文件内容和大小，接收方也可能另存了文件名。'),
                  const SizedBox(height: 8),
                  Text(file.snapshot != null
                      ? '临时 ZIP 不再保留。核实后请移除此记录，确需重发时请重新选取并核对文件夹。'
                      : '移除只影响本机列表。确认未保存后可重新加入待发，仍需重新配对并由对方确认。'),
                ])),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('暂不处理')),
              TextButton(
                  key: const ValueKey('direct.review.remove'),
                  onPressed: () => Navigator.pop(context, _Reviewed.remove),
                  child: Text(file.snapshot == null ? '已保存，移除' : '已核实，移除')),
              if (file.snapshot == null)
                OutlinedButton(
                    key: const ValueKey('direct.review.retry'),
                    onPressed: () => Navigator.pop(context, _Reviewed.retry),
                    child: const Text('确认未保存，加入待发')),
            ],
          ));
}
