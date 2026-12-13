import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';

import 'deck.dart';
import 'log_redaction.dart';

/// 当前服务的远端执行记录。网络请求与认证仍由工作台统一处理。
class Activity extends StatefulWidget {
  const Activity(
      {super.key,
      required this.status,
      required this.service,
      required this.onLogs});

  final Json? status;
  final Service service;
  final VoidCallback? onLogs;

  @override
  State<Activity> createState() => _ActivityState();
}

class _ActivityState extends State<Activity> {
  final Set<String> _expanded = {};
  final _filter = TextEditingController();
  late bool _showLogs = widget.status?.containsKey('logs') ?? false;
  bool _waitingLogs = false;
  int _limit = 5;

  Color get _ink => Theme.of(context).colorScheme.onSurface;
  Color get _muted => Theme.of(context).colorScheme.onSurfaceVariant;
  Color get _border => Theme.of(context).colorScheme.outlineVariant;
  TextStyle get _numbers => TextStyle(
      color: _muted,
      fontSize: 12,
      fontFeatures: const [FontFeature.tabularFigures()]);

  @override
  void didUpdateWidget(Activity oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 服务切换后清除筛选、展开和读取进度，不能沿用另一个环境的日志。
    if (oldWidget.service != widget.service) {
      _filter.clear();
      _expanded.clear();
      _limit = 5;
      _showLogs = widget.status?.containsKey('logs') ?? false;
      _waitingLogs = false;
    } else if (oldWidget.status != widget.status) {
      if (widget.status?.containsKey('logs') == true) {
        _showLogs = true;
      } else if (!_waitingLogs) {
        _showLogs = false;
      }
      _waitingLogs = false;
    } else if (oldWidget.onLogs == null && widget.onLogs != null) {
      // 认证取消也会结束读取，但未必产生新快照。
      _waitingLogs = false;
    }
  }

  @override
  void dispose() {
    _filter.dispose();
    super.dispose();
  }

  void _requestLogs() {
    if (widget.onLogs == null || _waitingLogs) return;
    setState(() {
      _showLogs = true;
      _waitingLogs = true;
    });
    widget.onLogs!();
  }

  String _at(Json entry) {
    final date = DateTime.tryParse(entry['at']?.toString() ?? '')?.toLocal();
    return date == null ? '时间未知' : date.toString().split('.').first;
  }

  String _result(Json entry) =>
      '${entry['action'] == 'rollback' ? '回退' : '发布'}${entry['ok'] == true ? '成功' : entry['restored'] == true ? '失败 · 已恢复' : '失败'}';

  Color _resultColor(Json entry) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    if (entry['ok'] == true) {
      return dark ? const Color(0xff81c79f) : const Color(0xff287348);
    }
    if (entry['restored'] == true) {
      return dark ? const Color(0xffe5b967) : const Color(0xff946314);
    }
    return Theme.of(context).colorScheme.error;
  }

  @override
  Widget build(BuildContext context) {
    final raw = widget.status?['history'];
    final entries = raw is List ? raw.whereType<Json>().toList() : <Json>[];
    final last = entries.firstOrNull;
    final colors = Theme.of(context).colorScheme;
    return Material(
      key: const ValueKey('activity.panel'),
      color: colors.surface,
      borderRadius: BorderRadius.circular(8),
      child: LayoutBuilder(builder: (context, constraints) {
        final compact = constraints.maxWidth < 740 ||
            MediaQuery.textScalerOf(context).scale(16) > 20;
        return Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Wrap(
                      spacing: 12,
                      runSpacing: 4,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(_showLogs ? '日志' : '执行记录',
                            style: TextStyle(
                                color: _ink,
                                fontSize: 16,
                                fontWeight: FontWeight.w600)),
                        Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              if (_showLogs)
                                TextButton(
                                    key: const ValueKey('activity.history'),
                                    onPressed: () =>
                                        setState(() => _showLogs = false),
                                    child: const Text('发布历史')),
                              OutlinedButton.icon(
                                  key: const ValueKey('activity.logs'),
                                  onPressed:
                                      widget.onLogs == null || _waitingLogs
                                          ? null
                                          : _requestLogs,
                                  icon: Icon(
                                      _showLogs
                                          ? Icons.refresh_rounded
                                          : Icons.article_outlined,
                                      size: 16),
                                  label: Text(_waitingLogs
                                      ? '读取日志…'
                                      : _showLogs
                                          ? '刷新日志'
                                          : '查看日志')),
                            ]),
                      ]),
                  if (!_showLogs && last != null) ...[
                    const SizedBox(height: 8),
                    Wrap(
                        spacing: 12,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text('最近执行',
                              style: TextStyle(color: _muted, fontSize: 12)),
                          Text(_result(last),
                              key: const ValueKey('activity.latest-result'),
                              style: TextStyle(
                                  color: _resultColor(last),
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600)),
                          Text(_at(last),
                              key: const ValueKey('activity.latest-time'),
                              style: _numbers),
                          Text('${entries.length} 条记录 · 本地时间',
                              style: TextStyle(color: _muted, fontSize: 12)),
                        ]),
                  ],
                  if (widget.status?['pending'] == true) ...[
                    const SizedBox(height: 8),
                    Text('待核对 · 执行记录不能代替当前服务状态核实',
                        style: TextStyle(
                            color:
                                Theme.of(context).brightness == Brightness.dark
                                    ? const Color(0xffe5b967)
                                    : const Color(0xff946314),
                            fontSize: 12)),
                  ],
                  Divider(height: 24, color: _border.withOpacity(0.65)),
                  if (_showLogs)
                    ..._logs(compact)
                  else
                    ..._history(entries, raw is List, compact),
                ]));
      }),
    );
  }

  List<Widget> _history(List<Json> entries, bool connected, bool compact) {
    if (entries.isEmpty) {
      return [
        _empty(Icons.history_rounded, connected ? '暂无发布记录' : '连接服务器后查看发布历史')
      ];
    }
    return [
      if (!compact)
        Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
            child: DefaultTextStyle.merge(
                style: TextStyle(color: _muted, fontSize: 12),
                child: const Row(children: [
                  Expanded(child: Text('版本变更')),
                  SizedBox(width: 136, child: Text('执行结果')),
                  SizedBox(width: 116, child: Text('验证方式')),
                  SizedBox(width: 164, child: Text('执行时间')),
                  SizedBox(width: 24),
                ]))),
      for (var index = 0; index < entries.length && index < _limit; index++)
        _record(entries[index], index, compact),
      if (entries.length > _limit)
        Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
                key: const ValueKey('activity.more'),
                onPressed: () => setState(() => _limit += 10),
                child: Text('查看更多记录（剩余 ${entries.length - _limit} 条）'))),
    ];
  }

  Widget _record(Json entry, int index, bool compact) {
    final success = entry['ok'] == true;
    final color = _resultColor(entry);
    final from = entry['from']?.toString() ?? '';
    final version = entry['version']?.toString() ?? '';
    final digest = entry['sha256']?.toString() ?? '';
    final rid = entry['requestId']?.toString() ?? '';
    final recordKey = rid.isEmpty ? '$index:${entry['at']}:$version' : rid;
    final expanded = _expanded.contains(recordKey);
    final how = switch (entry['verified']) {
      'http' => 'HTTP 就绪',
      'http_version' => 'HTTP 与版本一致',
      'systemd' => 'systemd 运行',
      'files' => '文件切换',
      _ => entry['restored'] == true
          ? '已恢复原版本'
          : entry['restored'] == false
              ? '恢复失败'
              : '未记录',
    };
    final revision = Text(from.isEmpty ? version : '$from  →  $version',
        maxLines: expanded ? null : 1,
        overflow: expanded ? TextOverflow.visible : TextOverflow.ellipsis,
        style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w500,
            color: _ink,
            fontFeatures: const [FontFeature.tabularFigures()]));
    final result = Text(_result(entry),
        style:
            TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.w500));
    final arrow = Icon(expanded ? Icons.expand_less : Icons.expand_more,
        size: 18, color: _muted);
    void toggle() => setState(() {
          if (expanded) {
            _expanded.remove(recordKey);
          } else {
            _expanded.add(recordKey);
          }
        });
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Semantics(
          button: true,
          expanded: expanded,
          hint: expanded ? '收起详情' : '查看请求编号和摘要',
          child: InkWell(
              key: ValueKey('activity.record.$recordKey'),
              borderRadius: BorderRadius.circular(4),
              onTap: toggle,
              hoverColor: _ink.withOpacity(0.035),
              focusColor:
                  Theme.of(context).colorScheme.primary.withOpacity(0.1),
              child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
                  child: compact
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                              Row(children: [
                                Expanded(child: revision),
                                const SizedBox(width: 12),
                                Flexible(child: result),
                                const SizedBox(width: 4),
                                arrow,
                              ]),
                              const SizedBox(height: 6),
                              Wrap(spacing: 12, runSpacing: 4, children: [
                                Text(_at(entry), style: _numbers),
                                Text(how,
                                    style:
                                        TextStyle(color: _muted, fontSize: 12)),
                              ]),
                            ])
                      : Row(children: [
                          Expanded(child: revision),
                          SizedBox(width: 136, child: result),
                          SizedBox(
                              width: 116,
                              child: Text(how,
                                  style:
                                      TextStyle(color: _muted, fontSize: 12))),
                          SizedBox(
                              width: 164,
                              child: Text(_at(entry), style: _numbers)),
                          SizedBox(width: 24, child: arrow),
                        ])))),
      if (!success && entry['error'] != null)
        Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
            child: SelectableText(entry['error'].toString(),
                style: TextStyle(color: color, fontSize: 12, height: 1.5))),
      if (expanded)
        Padding(
            key: ValueKey('activity.detail.$recordKey'),
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
            child: SelectableText(
                [
                  if (rid.isNotEmpty) '请求编号  $rid',
                  if (digest.isNotEmpty) 'SHA-256  $digest',
                  if (digest.isEmpty && rid.isEmpty) '此记录没有请求编号或摘要',
                ].join('\n'),
                style: TextStyle(
                    color: _muted,
                    height: 1.7,
                    fontFamily: 'monospace',
                    fontSize: 12))),
      Divider(height: 1, color: _border.withOpacity(0.55)),
    ]);
  }

  List<Widget> _logs(bool compact) {
    final service = widget.service;
    final source = service.logFile.isNotEmpty
        ? service.logFile
        : service.unit.isNotEmpty
            ? 'systemd · ${service.unit}'
            : '发布与回退记录';
    final value = widget.status?['logs'];
    final content = value is String ? redactLog(value) : null;
    final query = _filter.text.trim().toLowerCase();
    final text = (content ?? '')
        .split('\n')
        .where((line) => line.toLowerCase().contains(query))
        .join('\n');
    return [
      Text('来源  $source', style: TextStyle(color: _muted, fontSize: 12)),
      const SizedBox(height: 12),
      TextField(
        key: const ValueKey('activity.log-filter'),
        controller: _filter,
        onChanged: (_) => setState(() {}),
        style: const TextStyle(fontSize: 13),
        decoration: InputDecoration(
          isDense: true,
          hintText: '按关键词筛选日志',
          prefixIcon: const Icon(Icons.search_rounded, size: 18),
          suffixIcon: _filter.text.isEmpty
              ? null
              : IconButton(
                  tooltip: '清空筛选',
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: () => setState(_filter.clear)),
        ),
      ),
      const SizedBox(height: 12),
      if (_waitingLogs) ...[
        const LinearProgressIndicator(minHeight: 2),
        _empty(Icons.hourglass_empty_rounded, '正在读取日志…'),
      ] else if (text.trim().isEmpty)
        _empty(
            Icons.notes_rounded,
            content == null
                ? '尚未读取日志'
                : content.trim().isEmpty
                    ? '暂无日志'
                    : '没有匹配的日志')
      else
        Container(
          key: const ValueKey('activity.log-output'),
          constraints: BoxConstraints(maxHeight: compact ? 300 : 360),
          decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.onSurface.withOpacity(0.035),
              borderRadius: BorderRadius.circular(6)),
          padding: const EdgeInsets.all(12),
          child: SingleChildScrollView(
            primary: false,
            reverse: true,
            child: SelectableText(text,
                style: TextStyle(
                    color: _ink,
                    fontFamily: 'monospace',
                    fontSize: 12,
                    height: 1.6)),
          ),
        ),
    ];
  }

  Widget _empty(IconData icon, String message) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Row(children: [
        Icon(icon, color: _muted, size: 20),
        const SizedBox(width: 10),
        Expanded(
            child:
                Text(message, style: TextStyle(color: _muted, fontSize: 13))),
      ]));
}
