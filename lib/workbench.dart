import 'dart:ui' show FontFeature;
import 'package:flutter/material.dart';

import 'deck.dart';

const _numeric = [FontFeature.tabularFigures()];

/// 运行探测只来自 status。最近一次发版或读取日志成功，不能推断服务在线。
class WorkbenchSummary extends StatelessWidget {
  const WorkbenchSummary({
    super.key,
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
    required this.actions,
    this.onService,
  });
  final Target target;
  final Json? status;
  final DateTime? refreshed, probed;
  final bool trusted;
  final String? waiting, failed, notice, operation;
  final double? progress;
  final Widget actions;
  final ValueChanged<int>? onService;

  String time(DateTime date) => date.toLocal().toString().substring(11, 19);

  Widget _serviceTitle(BuildContext context, bool narrow) {
    final service = target.service;
    final title = Text(service.displayName,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
            fontSize: narrow ? 23 : 27,
            height: 1.25,
            color: Theme.of(context).colorScheme.onSurface,
            fontWeight: FontWeight.w700));
    final services = target.stage.services;
    if (onService == null || services.length < 2) {
      return Tooltip(message: service.displayName, child: title);
    }
    return PopupMenuButton<int>(
      tooltip: '切换服务',
      enabled: operation == null,
      initialValue: services.indexOf(service),
      onSelected: onService,
      itemBuilder: (_) => [
        for (final (i, s) in services.indexed)
          PopupMenuItem(value: i, child: Text(s.displayName)),
      ],
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Flexible(child: title),
        const SizedBox(width: 4),
        const Icon(Icons.keyboard_arrow_down_rounded, size: 22),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final green = dark ? const Color(0xff5dd7a2) : const Color(0xff06734e);
    final amber = dark ? const Color(0xffffc580) : const Color(0xff965100);
    final service = target.service;
    final unknown = status?['pending'] == true || waiting != null;
    final busy = status?['busy'] == true;
    final hasSnapshot = status?['revision'] is String;
    final String current = status?['current'] ?? '';
    final String previous = status?['previous'] ?? '';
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
                        'http_ok' => (
                            service.verifyVersion
                                ? 'HTTP 正常 · 版本待验证'
                                : 'HTTP 正常',
                            service.verifyVersion ? amber : green
                          ),
                        'version_ok' => ('运行版本一致', green),
                        'version_mismatch' => ('运行版本未匹配', c.error),
                        'version_required' => ('须启用版本核验', c.error),
                        'systemd_active' => ('单元运行中', green),
                        'unhealthy' => ('检查未通过', c.error),
                        'files' => ('仅文件', c.onSurfaceVariant),
                        _ => ('待探测', c.onSurfaceVariant),
                      };

    final hasProbe = probed != null &&
        [
          'http_ok',
          'unhealthy',
          'systemd_active',
          'version_ok',
          'version_mismatch'
        ].contains(status?['runtime']);
    final timestamp = hasProbe
        ? '探测于  ${time(probed!)}'
        : refreshed != null
            ? '读取于  ${time(refreshed!)}'
            : service.healthUrl.isNotEmpty
                ? 'HTTP 就绪检查'
                : service.unit.isNotEmpty
                    ? 'systemd 单元'
                    : '仅校验文件';
    final label = TextStyle(
        fontSize: 13, color: c.onSurfaceVariant, fontFeatures: _numeric);
    final health = Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
          color: color.withOpacity(dark ? .15 : .08),
          borderRadius: BorderRadius.circular(6)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.circle, size: 8, color: color),
        const SizedBox(width: 7),
        Flexible(
            child: Text(runtime,
                style: TextStyle(
                    color: color, fontWeight: FontWeight.w600, fontSize: 13))),
      ]),
    );

    Widget version(String name, String value, {bool primary = false}) {
      return Row(mainAxisSize: MainAxisSize.min, children: [
        Text(name, style: label),
        const SizedBox(width: 10),
        Flexible(
            child: Tooltip(
                message: value,
                child: Text(value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: primary ? 18 : 16,
                        fontFeatures: _numeric,
                        fontWeight: primary ? FontWeight.w700 : FontWeight.w500,
                        color: c.onSurface)))),
      ]);
    }

    return LayoutBuilder(builder: (context, box) {
      final narrow =
          box.maxWidth < 740 || MediaQuery.textScalerOf(context).scale(16) > 20;
      final identity = Wrap(
          spacing: 14,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [_serviceTitle(context, narrow), health]);
      final warn = failed != null
          ? c.error
          : unknown
              ? amber
              : c.primary;
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (narrow || operation != null)
          identity
        else
          Row(children: [
            Expanded(child: identity),
            const SizedBox(width: 16),
            actions,
          ]),
        const SizedBox(height: 8),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Tooltip(
                  message: trusted ? '已信任主机指纹' : '首次连接需要核对主机指纹',
                  child: Icon(
                      trusted
                          ? Icons.verified_user_outlined
                          : Icons.dns_outlined,
                      color: c.onSurfaceVariant,
                      size: 16))),
          const SizedBox(width: 7),
          Expanded(
              child: SelectableText('${service.endpoint}   ·   ${service.root}',
                  style: label.copyWith(height: 1.5))),
        ]),
        const SizedBox(height: 18),
        Wrap(
            spacing: narrow ? 22 : 38,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              version(
                  unknown ? '上次确认版本' : '当前版本',
                  current.isNotEmpty
                      ? current
                      : hasSnapshot
                          ? '未发布'
                          : '—',
                  primary: true),
              version('可回退版本', previous.isEmpty ? '—' : previous),
              Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(
                    hasProbe
                        ? Icons.monitor_heart_outlined
                        : Icons.schedule_outlined,
                    size: 16,
                    color: c.onSurfaceVariant),
                const SizedBox(width: 6),
                Flexible(child: Text(timestamp, style: label)),
              ]),
              if (target.stage.protected)
                Text(
                    target.stage.site.isEmpty ? '发布与回退需输入环境名' : '发布与回退需确认环境和现场',
                    style: label.copyWith(color: amber)),
            ]),
        if (failed != null || notice != null || unknown) ...[
          const SizedBox(height: 16),
          Semantics(
              liveRegion: true,
              child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                      color: warn.withOpacity(.08),
                      borderRadius: BorderRadius.circular(8)),
                  child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                            failed != null
                                ? Icons.error_outline
                                : unknown
                                    ? Icons.pending_actions
                                    : Icons.info_outline,
                            color: warn,
                            size: 19),
                        const SizedBox(width: 10),
                        Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                              if (failed != null)
                                SelectableText(failed!,
                                    style: TextStyle(color: c.error)),
                              if (notice != null) SelectableText(notice!),
                              if (waiting != null)
                                SelectableText('待核对请求  $waiting',
                                    style: TextStyle(
                                        color: amber, fontFeatures: _numeric)),
                              if (status?['pending'] == true)
                                const Text('远端状态不一致，已暂停变更。请核实实际链接、进程和日志。'),
                            ])),
                      ]))),
        ],
        if (operation != null) ...[
          const SizedBox(height: 16),
          Text(operation!, style: label),
          const SizedBox(height: 8),
          if (ModalRoute.of(context)?.isCurrent == true)
            LinearProgressIndicator(value: progress, minHeight: 3)
        ] else if (narrow) ...[
          const SizedBox(height: 14),
          actions,
        ],
      ]);
    });
  }
}

class GettingStarted extends StatelessWidget {
  const GettingStarted(
      {super.key, required this.onCreate, required this.onSettings});
  final VoidCallback onCreate, onSettings;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget step(IconData icon, String title, String body) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 13),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, color: colors.primary, size: 21),
          const SizedBox(width: 14),
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Text(title,
                    style: const TextStyle(
                        fontWeight: FontWeight.w600, fontSize: 15)),
                const SizedBox(height: 4),
                Text(body,
                    style:
                        TextStyle(color: colors.onSurfaceVariant, height: 1.6)),
              ])),
        ]));
    return Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 580),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('创建第一个发布项目',
                  style: TextStyle(fontSize: 25, fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              Text('项目配置保存在本机。连接服务后，可以查看目标主机上的版本和发布记录。',
                  style:
                      TextStyle(color: colors.onSurfaceVariant, height: 1.6)),
              const SizedBox(height: 20),
              Wrap(spacing: 10, runSpacing: 8, children: [
                FilledButton.icon(
                    onPressed: onCreate,
                    icon: const Icon(Icons.add, size: 19),
                    label: const Text('新建项目')),
                TextButton.icon(
                    onPressed: onSettings,
                    icon: const Icon(Icons.tune, size: 18),
                    label: const Text('工作区设置')),
              ]),
              const Divider(height: 40),
              step(Icons.folder_copy_outlined, '规划环境',
                  '默认创建开发、测试、灰度和生产环境。灰度与生产开启操作保护。'),
              step(Icons.dns_outlined, '接入测试服务',
                  '准备支持 SSH、SFTP 和 Python 3.9+ 的 Linux 主机。为每个服务指定独立空目录。'),
              step(Icons.restore_rounded, '验证回退',
                  '在开发环境依次发布两个版本，查看运行状态与日志，再回退到前一个版本。'),
            ])));
  }
}
