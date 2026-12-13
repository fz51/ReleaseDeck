import 'package:flutter/material.dart' hide StepState;
import 'project_release.dart';
import 'release_manifest.dart';

/// 收起时限制行高。长清单在展开详情和发布确认中始终逐字展示。
extension UpgradeStartView on ReleaseItem {
  bool get _longStarts =>
      allowedFrom.length > 3 || allowedFrom.join('、').length > 28;

  String versionChange(String current, {bool labeled = true}) =>
      labeled && allowedFrom.isNotEmpty
          ? '当前 $current → 待发 $version'
          : '$current → $version';

  String get upgradeRule =>
      allowedFrom.isEmpty ? '升级起点不限' : '仅允许从 ${allowedFrom.join('、')} 升级';

  String get upgradeSummary =>
      _longStarts ? '限定 ${allowedFrom.length} 个升级起点，展开核对' : upgradeRule;

  String get upgradeDetails => [
        if (_longStarts) upgradeRule,
        '升级起点按实例精确匹配，区分大小写，不允许首次部署。已核实版本、摘要和健康状态一致的实例跳过。'
      ].join('\n');
}

/// 每个实际写入实例分别计入上传量。只有完整预检通过才展示估算。
final class ProjectPlanTotals {
  final bool verified;
  final int total,
      unchanged,
      blocked,
      transfers,
      bytes,
      first,
      expandedBytes,
      expandedFiles;
  const ProjectPlanTotals._(
      this.verified,
      this.total,
      this.unchanged,
      this.blocked,
      this.transfers,
      this.bytes,
      this.first,
      this.expandedBytes,
      this.expandedFiles);
  factory ProjectPlanTotals(ProjectRun run) {
    int bytes = 0, transfers = 0, first = 0, unchanged = 0, blocked = 0;
    int expandedBytes = 0, expandedFiles = 0;
    for (final step in run.steps) {
      switch (step.state) {
        case StepState.ready:
          if (step.before.isEmpty) first++;
          bytes += step.item.size;
          expandedBytes += step.archive?.expandedBytes ?? 0;
          expandedFiles += step.archive?.files ?? 0;
          transfers++;
        case StepState.skipped:
          unchanged++;
        case StepState.failed:
          blocked++;
        default:
          break;
      }
    }
    return ProjectPlanTotals._(run.ready, run.steps.length, unchanged, blocked,
        transfers, bytes, first, expandedBytes, expandedFiles);
  }

  static String formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    for (final (unit, scale) in const [
      ('TiB', 1099511627776),
      ('GiB', 1073741824),
      ('MiB', 1048576),
      ('KiB', 1024)
    ]) {
      if (bytes >= scale) return '${(bytes / scale).toStringAsFixed(1)} $unit';
    }
    return '$bytes B';
  }

  String get summary {
    if (blocked > 0) return '$blocked 个实例未通过，请处理后重新预检';
    if (unchanged == total && total > 0) return '所有实例均已匹配';
    if (!verified) return '共 $total 个实例，先执行完整预检';
    return [
      '将发布 $transfers 个实例',
      '预计上传 ${formatSize(bytes)}',
      if (expandedFiles > 0)
        '解压 $expandedFiles 个文件 ${formatSize(expandedBytes)}',
      if (first > 0) '首次部署 $first'
    ].join('  ·  ');
  }
}

bool matchesProjectStep(ProjectStep step, String query) {
  final text = [
    step.label,
    step.target.service.address,
    step.item.version,
    step.current
  ].join(' ').toLowerCase();
  return query.trim().toLowerCase().split(RegExp(r'\s+')).every(text.contains);
}

/// 在长列表底部也能看到实际目标。筛选后的子集绝不隐式成为变更范围。
class ProjectActionBar extends StatelessWidget {
  const ProjectActionBar(
      {super.key,
      required this.run,
      required this.filtered,
      required this.busy,
      required this.onReset,
      required this.onCheck,
      required this.onDeploy});
  final ProjectRun run;
  final bool filtered, busy;
  final VoidCallback onReset, onCheck, onDeploy;

  @override
  Widget build(BuildContext context) {
    final totals = ProjectPlanTotals(run);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final narrow = MediaQuery.sizeOf(context).width < 750 ||
        MediaQuery.textScalerOf(context).scale(16) > 22;
    final caption = filtered
        ? '筛选仅供查看，清除后才能提交整批'
        : run.active
            ? '正在核验，请等待结果'
            : run.stopping
                ? '已停止，请重新预检'
                : totals.summary;
    final summary = Row(children: [
      Icon(run.stage.protected ? Icons.shield_outlined : Icons.layers_outlined,
          size: 19,
          color: run.stage.protected ? colors.error : colors.onSurfaceVariant),
      const SizedBox(width: 9),
      Expanded(
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
            if (!narrow)
              Text('${run.stage.displayName}  ·  ${run.manifest.version}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall),
            Text(narrow ? '${run.stage.displayName}  ·  $caption' : caption,
                key: const ValueKey('batch.scopeSummary'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                    color: totals.blocked > 0 && !filtered
                        ? colors.error
                        : colors.onSurfaceVariant))
          ]))
    ]);
    final buttons = Wrap(
        spacing: 10,
        runSpacing: 4,
        alignment: WrapAlignment.end,
        children: [
          if (filtered)
            OutlinedButton(
                key: const ValueKey('batch.resetFilters'),
                onPressed: busy ? null : onReset,
                child: const Text('清除筛选'))
          else
            OutlinedButton.icon(
                key: const ValueKey('batch.check'),
                onPressed: busy ? null : onCheck,
                icon: const Icon(Icons.fact_check_outlined, size: 18),
                label: const Text('执行预检')),
          FilledButton.icon(
              key: const ValueKey('batch.deploy'),
              onPressed: !busy && !filtered && run.ready ? onDeploy : null,
              icon: const Icon(Icons.rocket_launch_outlined, size: 18),
              label: const Text('一键发布'))
        ]);
    final short = MediaQuery.sizeOf(context).height -
            MediaQuery.viewInsetsOf(context).bottom <
        430;
    return DecoratedBox(
        decoration: BoxDecoration(
            color: colors.surface,
            border: Border(top: BorderSide(color: colors.outlineVariant))),
        child: SafeArea(
            top: false,
            child: Align(
                heightFactor: 1,
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1080),
                    child: Padding(
                        padding: EdgeInsets.symmetric(
                            horizontal: narrow ? 14 : 28,
                            vertical: narrow ? 8 : 12),
                        child: narrow
                            ? Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                    if (!short) ...[
                                      summary,
                                      const SizedBox(height: 4)
                                    ],
                                    buttons
                                  ])
                            : Row(children: [
                                Expanded(child: summary),
                                const SizedBox(width: 16),
                                buttons
                              ]))))));
  }
}

class PlanTableHeader extends StatelessWidget {
  const PlanTableHeader({super.key});
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return ColoredBox(
        color: t.colorScheme.onSurface.withOpacity(.045),
        child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 9, 54, 9),
            child: DefaultTextStyle(
                style: t.textTheme.labelMedium!
                    .copyWith(color: t.colorScheme.onSurfaceVariant),
                child: const Row(children: [
                  Expanded(flex: 22, child: Text('顺序 / 实例')),
                  SizedBox(width: 10),
                  Expanded(flex: 27, child: Text('当前 → 目标版本')),
                  SizedBox(width: 10),
                  Expanded(flex: 35, child: Text('主机 / 运行状态')),
                  SizedBox(width: 10),
                  Expanded(flex: 16, child: Text('执行状态'))
                ]))));
  }
}

/// 摘要始终取最紧张的一步。用户可在一个面板中核对所有实例，无须
/// 反复展开单行。未返回卷信息的旧执行器不参与最低值估算。
class ProjectStorageSummary extends StatelessWidget {
  const ProjectStorageSummary({super.key, required this.run});
  final ProjectRun run;

  @override
  Widget build(BuildContext context) {
    if (!run.hasStorageReview ||
        run.active ||
        (run.started && !run.canRecover && !run.canResume)) {
      return const SizedBox.shrink();
    }
    if (!run.storagePolicyCurrent) {
      return const Text('最低余量设置已变更，请重新预检。');
    }
    final rows = [
      for (final step in run.steps)
        for (final v in step.volumes) (step: step, volume: v)
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    final worst =
        rows.reduce((a, b) => a.volume.margin <= b.volume.margin ? a : b);
    final v = worst.volume;
    final theme = Theme.of(context);
    final color =
        v.failed ? theme.colorScheme.error : theme.colorScheme.onSurface;
    const format = ProjectPlanTotals.formatSize;
    final missing = run.steps
        .where((s) => s.state == StepState.ready && s.volumes.isEmpty)
        .length;
    final policy = v.reserve == 0 ? '基础容量检查' : '每卷至少保留 ${format(v.reserve)}';
    final label = v.failed
        ? '空间缺口 ${format(-v.margin)}'
        : '峰值时最少剩余 ${format(v.remaining)}';
    final limit = '${worst.step.label} · ${v.label}卷';
    return Padding(
        key: const ValueKey('batch.storageSummary'),
        padding: const EdgeInsets.only(top: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Icon(Icons.storage_outlined, size: 19, color: color)),
          const SizedBox(width: 8),
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Text(label,
                    style: theme.textTheme.titleSmall?.copyWith(color: color)),
                Text('$limit  ·  $policy', style: theme.textTheme.bodySmall),
                if (missing > 0)
                  Text('另有 $missing 个待发实例没有卷数据，未计入估算。',
                      style: theme.textTheme.bodySmall),
              ])),
          TextButton(
              key: const ValueKey('batch.storageDetails'),
              onPressed: () => showDialog<void>(
                  context: context,
                  builder: (context) => AlertDialog(
                        title: const Text('逐项核对磁盘余量'),
                        content: ConstrainedBox(
                            constraints:
                                const BoxConstraints.tightFor(width: 560)
                                    .copyWith(maxHeight: 420),
                            child: ListView.builder(
                                shrinkWrap: true,
                                itemCount: rows.length + 1,
                                itemBuilder: (context, i) {
                                  if (i == 0) {
                                    return Padding(
                                        padding:
                                            const EdgeInsets.only(bottom: 10),
                                        child: Text(
                                            '$policy。按执行顺序估算，包含前序保留的版本和本次暂存或解压。检查不会锁定空间。'
                                            '${missing > 0 ? "另有 $missing 个待发实例未报告容量。" : ""}'
                                            '${v.failed ? "请先核实挂载和配额，腾出空间后重新预检。" : ""}',
                                            style: theme.textTheme.bodySmall));
                                  }
                                  final entry = rows[i - 1];
                                  final step = entry.step, vol = entry.volume;
                                  final paint = vol.failed
                                      ? theme.colorScheme.error
                                      : theme.colorScheme.onSurface;
                                  return Padding(
                                      padding: const EdgeInsets.symmetric(
                                          vertical: 7),
                                      child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                                '${step.index + 1}. ${step.label}  ·  ${vol.label}卷',
                                                style:
                                                    theme.textTheme.titleSmall),
                                            Text(step.target.service.endpoint,
                                                style:
                                                    theme.textTheme.bodySmall),
                                            const SizedBox(height: 5),
                                            Text(
                                                '可用 ${format(vol.remaining + vol.required)}  ·  批次峰值 ${format(vol.required)}'),
                                            if (vol.prior > 0)
                                              Text(
                                                  '其中前序保留 ${format(vol.prior)}  ·  本次峰值 ${format(vol.peak)}',
                                                  style: theme
                                                      .textTheme.bodySmall),
                                            Text(
                                                vol.failed
                                                    ? '距目标还差 ${format(-vol.margin)}（${-vol.margin} 字节）'
                                                    : '峰值时预计剩余 ${format(vol.remaining)}',
                                                style: theme
                                                    .textTheme.bodyMedium
                                                    ?.copyWith(color: paint)),
                                            const Divider(height: 16)
                                          ]));
                                })),
                        actions: [
                          TextButton(
                              onPressed: () => Navigator.of(context).pop(),
                              child: const Text('关闭'))
                        ],
                      )),
              child: const Text('空间明细'))
        ]));
  }
}
