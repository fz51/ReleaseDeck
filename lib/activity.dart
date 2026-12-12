import 'package:flutter/material.dart';

import 'deck.dart';

/// 仅展示当前服务的远端快照。登录、权限确认和网络请求由外层统一处理。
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
  Color get _accent => Theme.of(context).colorScheme.primary;
  Color get _ink => Theme.of(context).colorScheme.onSurface;
  Color get _muted => Theme.of(context).colorScheme.onSurfaceVariant;
  Color get _border => Theme.of(context).colorScheme.outlineVariant;
  final _filter = TextEditingController();
  late bool _showLogs = widget.status?.containsKey('logs') ?? false;
  int _limit = 5;

  @override
  void didUpdateWidget(Activity oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 切换服务时清除本地筛选，不保留上个服务日志或展开进度。
    if (oldWidget.service != widget.service) {
      _filter.clear();
      _expanded.clear();
      _limit = 5;
      _showLogs = widget.status?.containsKey('logs') ?? false;
    } else if (oldWidget.status != widget.status) {
      // 空字符串也是有效的日志响应。收到普通状态或发布结果时回到历史。
      _showLogs = widget.status?.containsKey('logs') ?? false;
    }
  }

  @override
  void dispose() {
    _filter.dispose();
    super.dispose();
  }

  void _requestLogs() {
    if (widget.onLogs == null) return;
    setState(() => _showLogs = true);
    widget.onLogs!();
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Theme.of(context).colorScheme.surface,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: _border)),
      child: LayoutBuilder(builder: (context, constraints) {
        final compact = constraints.maxWidth < 480;
        return Padding(
            padding: EdgeInsets.all(compact ? 14 : 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Wrap(spacing: 4, children: [
                        _tab('发布历史', false),
                        _tab('日志', true),
                      ]),
                      TextButton.icon(
                        onPressed: widget.onLogs == null ? null : _requestLogs,
                        icon: Icon(
                            _showLogs
                                ? Icons.refresh_rounded
                                : Icons.article_outlined,
                            size: 18),
                        label: Text(_showLogs ? '刷新日志' : '查看日志'),
                      ),
                    ]),
                Divider(height: 24, color: _border),
                if (_showLogs)
                  ..._logs(compact)
                else
                  ..._history(constraints.maxWidth < 740 ||
                      MediaQuery.textScalerOf(context).scale(16) > 19),
              ],
            ));
      }),
    );
  }

  Widget _tab(String title, bool logs) {
    final selected = _showLogs == logs;
    return Semantics(
        selected: selected,
        child: TextButton(
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            backgroundColor:
                selected ? _accent.withOpacity(0.1) : Colors.transparent,
            foregroundColor: selected ? _accent : _muted,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          onPressed: logs
              ? (widget.onLogs == null ? null : _requestLogs)
              : () => setState(() => _showLogs = false),
          child:
              Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
        ));
  }

  List<Widget> _history(bool compact) {
    final raw = widget.status?['history'];
    if (raw is! List || raw.isEmpty) {
      return [
        _empty(Icons.history_rounded, raw is List ? '暂无发布记录' : '连接服务器后查看发布历史')
      ];
    }
    return [
      if (!compact)
        Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
                color: _muted.withOpacity(0.07),
                borderRadius: BorderRadius.circular(8)),
            child: DefaultTextStyle.merge(
                style: TextStyle(
                    color: _muted, fontSize: 13, fontWeight: FontWeight.w600),
                child: const Row(children: [
                  Expanded(flex: 4, child: Text('版本变更')),
                  Expanded(flex: 3, child: Text('执行结果')),
                  Expanded(flex: 3, child: Text('验证方式')),
                  Expanded(flex: 4, child: Text('执行时间 · 本地')),
                  SizedBox(width: 24),
                ]))),
      for (final entry in raw.whereType<Json>().take(_limit))
        _record(entry, compact),
      if (raw.length > _limit)
        TextButton(
            onPressed: () => setState(() => _limit += 10),
            child: Text('查看更多记录（剩余 ${raw.length - _limit} 条）')),
    ];
  }

  Widget _record(Json entry, bool compact) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final success = entry['ok'] == true;
    final color = success
        ? (dark ? const Color(0xff75e8cd) : const Color(0xff007963))
        : Theme.of(context).colorScheme.error;
    final from = entry['from'] as String? ?? '';
    final version = entry['version'] as String? ?? '';
    final action = entry['action'] == 'rollback' ? '回退' : '发布';
    final date = DateTime.tryParse(entry['at'] as String? ?? '')?.toLocal();
    final at = date == null ? '时间未知' : date.toString().split('.').first;
    final digest = entry['sha256'] as String? ?? '';
    final rid = entry['requestId'] as String? ?? '';
    final expanded = _expanded.contains(rid);
    final how = switch (entry['verified']) {
      'http' => 'HTTP 就绪',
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
        style:
            TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: _ink));
    final result = Align(
        alignment: Alignment.centerLeft,
        child: Container(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 9),
            decoration: BoxDecoration(
                color: color.withOpacity(0.09),
                borderRadius: BorderRadius.circular(7)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(
                  success
                      ? Icons.check_circle_outline_rounded
                      : Icons.error_outline_rounded,
                  size: 15,
                  color: color),
              const SizedBox(width: 5),
              Flexible(
                  child: Text('$action${success ? "成功" : "失败"}',
                      style: TextStyle(
                          color: color,
                          fontSize: 12,
                          fontWeight: FontWeight.w600))),
            ])));
    final arrow = Icon(expanded ? Icons.expand_less : Icons.expand_more,
        size: 21, color: _muted);
    void toggle() => setState(() {
          if (expanded) {
            _expanded.remove(rid);
          } else {
            _expanded.add(rid);
          }
        });
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Semantics(
          button: true,
          hint: expanded ? '收起详情' : '查看请求编号和摘要',
          child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: toggle,
              child: Padding(
                  padding: EdgeInsets.symmetric(
                      horizontal: compact ? 2 : 14, vertical: 14),
                  child: compact
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                              Row(children: [
                                Expanded(child: revision),
                                const SizedBox(width: 6),
                                Flexible(child: result),
                                arrow
                              ]),
                              const SizedBox(height: 5),
                              Text('$at  ·  $how',
                                  style:
                                      TextStyle(color: _muted, fontSize: 12)),
                            ])
                      : Row(children: [
                          Expanded(flex: 4, child: revision),
                          Expanded(flex: 3, child: result),
                          Expanded(
                              flex: 3,
                              child: Text(how,
                                  style:
                                      TextStyle(color: _muted, fontSize: 13))),
                          Expanded(
                              flex: 4,
                              child: Text(at,
                                  style:
                                      TextStyle(color: _muted, fontSize: 13))),
                          SizedBox(width: 24, child: arrow),
                        ])))),
      if (!success && entry['error'] != null)
        Padding(
            padding: const EdgeInsets.only(left: 12, bottom: 10),
            child: SelectableText(entry['error'].toString(),
                style: TextStyle(color: color))),
      if (expanded)
        Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
            child: SelectableText(
                [
                  if (rid.isNotEmpty) '请求编号  $rid',
                  if (digest.isNotEmpty) 'SHA-256  $digest',
                  if (digest.isEmpty && rid.isEmpty) '此记录没有请求编号或摘要',
                ].join('\n'),
                style: TextStyle(color: _muted, height: 1.8, fontSize: 13))),
      Divider(height: 1, color: _border),
    ]);
  }

  List<Widget> _logs(bool compact) {
    final service = widget.service;
    // 与服务端读取顺序保持一致，避免把发布记录当成应用输出。
    final source = service.logFile.isNotEmpty
        ? service.logFile
        : service.unit.isNotEmpty
            ? 'systemd · ${service.unit}'
            : '发布与回退记录';
    final content = widget.status?['logs'] as String?;
    final query = _filter.text.trim().toLowerCase();
    final text = (content ?? '')
        .split('\n')
        .where((line) => line.toLowerCase().contains(query))
        .join('\n');
    return [
      Text(source, style: TextStyle(color: _muted, fontSize: 13)),
      const SizedBox(height: 12),
      TextField(
        controller: _filter,
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          isDense: true,
          hintText: '按关键词筛选日志',
          prefixIcon: const Icon(Icons.search_rounded),
          suffixIcon: _filter.text.isEmpty
              ? null
              : IconButton(
                  tooltip: '清空筛选',
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => setState(_filter.clear)),
        ),
      ),
      const SizedBox(height: 12),
      if (text.trim().isEmpty)
        _empty(
            Icons.notes_rounded,
            content == null
                ? '尚未读取日志'
                : content.trim().isEmpty
                    ? '暂无日志'
                    : '没有匹配的日志')
      else
        // 内层限定最大高度，外层为 ListView。日志默认定位到底部，保留最新输出。
        Container(
          constraints: BoxConstraints(maxHeight: compact ? 300 : 420),
          decoration: BoxDecoration(
              color: const Color(0xff111e34),
              borderRadius: BorderRadius.circular(12)),
          padding: const EdgeInsets.all(14),
          child: SingleChildScrollView(
            primary: false,
            reverse: true,
            child: SelectableText(text,
                style: const TextStyle(
                    color: Color(0xffe3ebff),
                    fontFamily: 'monospace',
                    fontSize: 13,
                    height: 1.6)),
          ),
        ),
    ];
  }

  Widget _empty(IconData icon, String message) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Column(children: [
          Icon(icon, color: _muted, size: 28),
          const SizedBox(height: 10),
          Text(message,
              textAlign: TextAlign.center, style: TextStyle(color: _muted)),
        ]),
      );
}
