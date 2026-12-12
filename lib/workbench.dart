import 'package:flutter/material.dart';

import 'deck.dart';

/// 运行探测只来自 status。最近一次发版或读取日志成功，不能推断服务在线。
class WorkbenchSummary extends StatelessWidget {
  const WorkbenchSummary(
      {super.key,
      required this.target,
      required this.status,
      required this.refreshed,
      required this.probed,
      required this.trusted,
      required this.waiting,
      required this.failed,
      required this.notice,
      required this.operation,
      required this.progress,
      required this.actions});
  final Target target;
  final Json? status;
  final DateTime? refreshed, probed;
  final bool trusted;
  final String? waiting, failed, notice, operation;
  final double? progress;
  final Widget actions;

  String time(DateTime date) => date.toLocal().toString().substring(11, 19);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final green = dark ? const Color(0xff62e7c0) : const Color(0xff007760);
    final amber = dark ? const Color(0xffffc580) : const Color(0xff9b5200);
    final service = target.service;
    final guarded = target.stage.protected;
    final unknown = status?['pending'] == true || waiting != null;
    final busy = status?['busy'] == true;
    final hasSnapshot = status?['revision'] is String;
    final String current = status?['current'] ?? '';
    final String previous = status?['previous'] ?? '';
    final history = status?['history'];
    final Json? last =
        history is List ? history.whereType<Json>().firstOrNull : null;
    final lastAt = DateTime.tryParse(last?['at'] ?? '');
    final String source = service.healthUrl.isNotEmpty
        ? 'HTTP 就绪检查'
        : service.unit.isNotEmpty
            ? 'systemd 单元'
            : '仅校验文件';
    final (runtime, color) = unknown
        ? ('待核实', amber)
        : busy
            ? ('变更进行中', amber)
            : !hasSnapshot
                ? (
                    failed == null ? '未查询' : '查询失败',
                    failed == null ? c.onSurfaceVariant : c.error
                  )
                : current.isEmpty
                    ? ('尚未发布', c.onSurfaceVariant)
                    : switch (status?['runtime']) {
                        'http_ok' => ('HTTP 正常', green),
                        'systemd_active' => ('单元运行中', green),
                        'unhealthy' => ('检查未通过', c.error),
                        'files' => ('仅文件', c.onSurfaceVariant),
                        _ => ('待探测', c.onSurfaceVariant),
                      };
    final lastLabel = last == null
        ? (hasSnapshot ? '暂无记录' : '未查询')
        : '${last['action'] == 'rollback' ? '回退' : '发布'}${last['ok'] == true ? '成功' : last['restored'] == true ? '失败 · 已恢复' : '失败'}';
    Widget metric(String title, String value, String hint,
        {Color? accent, bool dot = false}) {
      return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(title,
                style: TextStyle(color: c.onSurfaceVariant, fontSize: 13)),
            const SizedBox(height: 6),
            Row(children: [
              if (dot) ...[
                Container(
                    width: 8,
                    height: 8,
                    decoration:
                        BoxDecoration(color: accent, shape: BoxShape.circle)),
                const SizedBox(width: 7)
              ],
              Expanded(
                  child: Tooltip(
                      message: value,
                      child: Text(value,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 19,
                              color: accent ?? c.onSurface,
                              fontWeight: FontWeight.w700)))),
            ]),
            const SizedBox(height: 3),
            Tooltip(
                message: hint,
                child: Text(hint,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.onSurfaceVariant, fontSize: 12))),
          ]);
    }

    return LayoutBuilder(builder: (context, box) {
      final narrow =
          box.maxWidth < 700 || MediaQuery.textScalerOf(context).scale(16) > 19;
      final metrics = [
        metric(
            unknown ? '上次确认版本' : '当前版本',
            current.isNotEmpty
                ? current
                : hasSnapshot
                    ? '未发布'
                    : '—',
            refreshed == null ? '连接后读取' : '读取于  ${time(refreshed!)}',
            accent: c.primary),
        metric(
            '运行状态',
            runtime,
            probed != null &&
                    ['http_ok', 'unhealthy', 'systemd_active']
                        .contains(status?['runtime'])
                ? '探测于  ${time(probed!)}'
                : source,
            accent: color,
            dot: true),
        metric(
            '可回退版本',
            previous.isEmpty ? '—' : previous,
            previous.isNotEmpty
                ? '上次验证成功'
                : hasSnapshot
                    ? '无可用版本'
                    : '连接后读取'),
        metric(
            '最近执行',
            lastLabel,
            lastAt == null
                ? '远端发布记录'
                : lastAt.toLocal().toString().substring(5, 16),
            accent: last == null
                ? c.onSurface
                : last['ok'] == true
                    ? green
                    : amber),
      ];
      final cols = box.maxWidth < 285
          ? 1
          : narrow
              ? 2
              : 4;
      Widget metricsRow(int start) =>
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (int i = start; i < start + cols; i++) ...[
              if (i != start)
                Container(
                    height: 65,
                    width: 1,
                    color: c.outlineVariant,
                    margin: EdgeInsets.symmetric(horizontal: narrow ? 12 : 24)),
              Expanded(child: metrics[i])
            ]
          ]);
      return Card(
          margin: EdgeInsets.zero,
          child: Padding(
              padding: EdgeInsets.all(narrow ? 16 : 24),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        alignment: WrapAlignment.spaceBetween,
                        children: [
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 9, vertical: 5),
                                decoration: BoxDecoration(
                                    color: guarded
                                        ? c.errorContainer
                                        : c.primaryContainer,
                                    borderRadius: BorderRadius.circular(7)),
                                child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                          guarded
                                              ? Icons.shield_outlined
                                              : Icons.lan_outlined,
                                          size: 15,
                                          color: guarded
                                              ? c.onErrorContainer
                                              : c.onPrimaryContainer),
                                      const SizedBox(width: 6),
                                      Text(guarded ? '操作保护' : '部署目标',
                                          style: TextStyle(
                                              color: guarded
                                                  ? c.onErrorContainer
                                                  : c.onPrimaryContainer,
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600))
                                    ])),
                            const SizedBox(width: 10),
                            Flexible(
                                child: Text(target.caption,
                                    overflow: TextOverflow.ellipsis,
                                    maxLines: 2,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w600))),
                          ]),
                          if (trusted && !narrow)
                            Row(mainAxisSize: MainAxisSize.min, children: [
                              Icon(Icons.verified_user_outlined,
                                  size: 15, color: green),
                              const SizedBox(width: 6),
                              Text('已信任主机指纹',
                                  style: TextStyle(fontSize: 12, color: green))
                            ]),
                        ]),
                    const SizedBox(height: 10),
                    SelectableText('${service.endpoint}  ·  ${service.root}',
                        style:
                            TextStyle(color: c.onSurfaceVariant, fontSize: 13)),
                    const Divider(height: 32),
                    for (int i = 0; i < metrics.length; i += cols) ...[
                      if (i > 0) const SizedBox(height: 16),
                      metricsRow(i),
                    ],
                    if (failed != null ||
                        notice != null ||
                        waiting != null ||
                        status?['pending'] == true) ...[
                      const SizedBox(height: 16),
                      Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                              color: (failed != null
                                      ? c.error
                                      : unknown
                                          ? amber
                                          : c.primary)
                                  .withOpacity(0.08),
                              borderRadius: BorderRadius.circular(10)),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (failed != null)
                                  SelectableText(failed!,
                                      style: TextStyle(color: c.error)),
                                if (notice != null) SelectableText(notice!),
                                if (waiting != null)
                                  SelectableText('待核对请求  $waiting',
                                      style: TextStyle(color: amber)),
                                if (status?['pending'] == true)
                                  const Text('远端状态不一致，已暂停变更。请核实实际链接、进程和日志。'),
                              ]))
                    ],
                    const SizedBox(height: 20),
                    if (operation != null) ...[
                      Text(operation!),
                      const SizedBox(height: 10),
                      if (ModalRoute.of(context)?.isCurrent == true)
                        LinearProgressIndicator(value: progress)
                    ] else
                      Wrap(
                          spacing: 16,
                          runSpacing: 10,
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            actions,
                            if (!narrow)
                              Text(
                                  guarded
                                      ? '发布与回退均需输入环境名'
                                      : service.unit.isNotEmpty
                                          ? service.unit
                                          : source,
                                  style: TextStyle(
                                      color: guarded
                                          ? c.error
                                          : c.onSurfaceVariant,
                                      fontSize: 13)),
                          ])
                  ])));
    });
  }
}

/// 首次打开时给出可直接照做的准备步骤，避免在空白工作台上猜测目标机要求。
class GettingStarted extends StatelessWidget {
  const GettingStarted(
      {super.key, required this.onCreate, required this.onSettings});
  final VoidCallback onCreate, onSettings;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget step(IconData icon, String title, String body) => Padding(
        padding: const EdgeInsets.all(8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, color: colors.primary, size: 24),
          const SizedBox(height: 12),
          Text(title,
              style:
                  const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
          const SizedBox(height: 8),
          Text(body,
              style: TextStyle(
                  color: colors.onSurfaceVariant, height: 1.65, fontSize: 14)),
        ]));
    final steps = [
      step(Icons.folder_copy_outlined, '01   规划环境',
          '新建项目会创建开发、测试、灰度和生产环境。灰度与生产默认开启操作保护。'),
      step(Icons.dns_outlined, '02   接入测试服务',
          '准备 Linux、Python 3.9+ 和 SSH/SFTP。每个服务使用独立空目录，连接前核对主机指纹。'),
      step(Icons.fact_check_outlined, '03   验证一次回退',
          '先在开发环境依次发布两个版本。查看服务状态与日志，再回退到前一个已验证的版本。'),
    ];
    return LayoutBuilder(builder: (context, box) {
      final wide = box.maxWidth > 720;
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Container(
            padding: EdgeInsets.all(wide ? 36 : 22),
            decoration: BoxDecoration(
                color: const Color(0xff193459),
                borderRadius: BorderRadius.circular(18)),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Row(children: [
                Icon(Icons.layers_rounded, color: Color(0xff67e3c3)),
                SizedBox(width: 10),
                Text('ReleaseDeck',
                    style: TextStyle(
                        fontSize: 15,
                        color: Colors.white,
                        fontWeight: FontWeight.w600))
              ]),
              const SizedBox(height: 20),
              Text('创建第一个发布项目',
                  style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: wide ? 28 : 22)),
              const SizedBox(height: 10),
              const Text('从一个测试环境开始。连接配置保存在本机，版本和变更记录留在目标主机。',
                  style: TextStyle(color: Color(0xffcedcf4), height: 1.6)),
              const SizedBox(height: 24),
              Wrap(spacing: 14, runSpacing: 10, children: [
                FilledButton.icon(
                    style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xff66e2c5),
                        foregroundColor: const Color(0xff102944)),
                    onPressed: onCreate,
                    icon: const Icon(Icons.add),
                    label: const Text('新建项目')),
                TextButton.icon(
                    style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                        minimumSize: const Size(0, 44)),
                    onPressed: onSettings,
                    icon: const Icon(Icons.tune, size: 18),
                    label: const Text('工作区设置')),
              ])
            ])),
        const SizedBox(height: 18),
        Card(
            margin: EdgeInsets.zero,
            child: Padding(
                padding: const EdgeInsets.all(16),
                child: wide
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                            for (final item in steps) Expanded(child: item)
                          ])
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: steps))),
      ]);
    });
  }
}
