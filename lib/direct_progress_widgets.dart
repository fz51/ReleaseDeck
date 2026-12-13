part of 'direct_page.dart';

/// 进度条只表示文件内容传输量。接收方落盘和发送方拿到保存回执
/// 才能增加已保存数量，不能因为显示了 100% 就把整批判为成功。
class _ProgressView extends StatelessWidget {
  const _ProgressView(this.meter, {required this.receiving});
  final DirectProgress meter;
  final bool receiving;

  (IconData, String) get _phase {
    if (meter.completed == meter.items.length) {
      return (Icons.done_all, '正在结束传输');
    }
    if (!meter.started) {
      if (receiving) return (Icons.download_outlined, '等待接收数据');
      if (meter.prepared == meter.items.length) {
        return (Icons.devices_outlined, '等待连接和接收确认');
      }
      return (Icons.fact_check_outlined, '准备发送');
    }
    if (meter.completed > meter.current) {
      return (Icons.skip_next_outlined, '准备下一项');
    }
    if (!meter.moving) {
      return receiving
          ? (Icons.fact_check_outlined, '校验 SHA-256 并保存')
          : (Icons.schedule, '等待保存回执');
    }
    if (meter.stalled) return (Icons.schedule, '等待新的数据块');
    return receiving
        ? (Icons.download_rounded, '正在接收')
        : (Icons.upload_rounded, '正在发送');
  }

  @override
  Widget build(BuildContext context) {
    final items = meter.items;
    final item = items[meter.current];
    final bytes = meter.transferred;
    final size = meter.total;
    final batch = items.length > 1;
    final saved = receiving ? '已保存' : '对方已确认保存';
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final (icon, phase) = _phase;
    final percent = bytes * 100 ~/ size;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Icon(icon, color: colors.primary),
        const SizedBox(width: 8),
        Expanded(
            child: Text(phase,
                key: const ValueKey('direct.phase'),
                style: theme.textTheme.titleMedium)),
        const SizedBox(width: 6),
        if (meter.started)
          Text('$percent%',
              key: const ValueKey('direct.percent'),
              style: theme.textTheme.titleLarge?.copyWith(
                  color: colors.primary, fontWeight: FontWeight.w700)),
      ]),
      const SizedBox(height: 10),
      ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: LinearProgressIndicator(
              key: const ValueKey('direct.total'),
              minHeight: 8,
              semanticsLabel: '整批内容传输量',
              value: bytes / size)),
      const SizedBox(height: 8),
      Text('总进度  ${_bytes(bytes)} / ${_bytes(size)}'),
      if (batch)
        Text('$saved ${meter.completed} / ${items.length} 个文件',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: colors.onSurfaceVariant)),
      if (meter.started) ...[
        const SizedBox(height: 12),
        _Rates(meter),
        const SizedBox(height: 12),
        Text(batch ? '第 ${meter.current + 1} 个  ·  ${item.name}' : item.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall),
        if (batch) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(
              key: const ValueKey('direct.item'),
              semanticsLabel: '当前文件传输量',
              value: meter.done / item.size),
          const SizedBox(height: 6),
          Text(
              '当前文件 ${meter.done * 100 ~/ item.size}%  ·  ${_bytes(meter.done)} / ${_bytes(item.size)}',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: colors.onSurfaceVariant)),
        ],
      ] else ...[
        const SizedBox(height: 12),
        if (!receiving && meter.prepared != null)
          if (meter.prepared! < items.length)
            Text(
                '本机校验 ${meter.prepared! + 1} / ${items.length}  ·  ${items[meter.prepared!].name}',
                key: const ValueKey('direct.preparing'))
          else
            const Text('本机 SHA-256 校验完成，尚未发送文件内容。',
                key: ValueKey('direct.prepared'))
        else
          Text(receiving ? '已确认接收，等待第一块数据。' : '正在准备文件或等待对方确认…'),
      ],
    ]);
  }
}

class _Rates extends StatelessWidget {
  const _Rates(this.meter);
  final DirectProgress meter;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final rate = meter.bytesPerSecond;
    final eta = meter.remainingSeconds;
    final pending = meter.moving && !meter.stalled ? '估算中' : '—';
    Widget metric(String label, String value, String key) => Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label,
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: colors.onPrimaryContainer)),
          const SizedBox(height: 2),
          Text(value,
              key: ValueKey('direct.$key'),
              style: theme.textTheme.titleMedium?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: colors.onPrimaryContainer,
                  fontWeight: FontWeight.w700)),
        ]));
    return DecoratedBox(
        decoration: BoxDecoration(
            color: colors.primaryContainer,
            borderRadius: BorderRadius.circular(10)),
        child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              metric(
                  '平均速度',
                  rate == null ? pending : '${_bytes(rate.round())}/s',
                  'speed'),
              const SizedBox(width: 8),
              metric('预计剩余', eta == null ? pending : _duration(eta), 'eta'),
            ])));
  }
}

class _QueueStatus extends StatelessWidget {
  const _QueueStatus(this.meter, {required this.receiving});
  final DirectProgress meter;
  final bool receiving;
  String _status(int index) {
    if (index < meter.completed) return receiving ? '已保存' : '对方已确认保存';
    if (!meter.started && !receiving && meter.prepared != null) {
      if (index == meter.prepared) return '正在校验';
      if (index > meter.prepared!) return '等待校验';
      return '已校验，等待传输';
    }
    if (!meter.started || index > meter.current) return '等待传输';
    if (!meter.moving) return receiving ? '正在校验' : '等待确认';
    if (meter.stalled) return '等待数据';
    return receiving ? '正在接收' : '正在发送';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Divider(height: 22),
      for (var i = 0; i < meter.items.length; i++)
        Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(
                  i < meter.completed
                      ? Icons.check_circle_outline
                      : i == meter.current && meter.started
                          ? Icons.swap_vert
                          : Icons.schedule,
                  size: 18,
                  color:
                      i < meter.completed || i == meter.current && meter.started
                          ? colors.primary
                          : colors.onSurfaceVariant),
              const SizedBox(width: 8),
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    Text('${i + 1}. ${meter.items[i].name}'),
                    Text('${_status(i)}  ·  ${_bytes(meter.items[i].size)}',
                        key: ValueKey('direct.status.$i'),
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: colors.onSurfaceVariant)),
                  ]))
            ]))
    ]);
  }
}
