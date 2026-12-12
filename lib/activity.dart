import 'package:flutter/material.dart';

import 'deck.dart';

const _accent = Color(0xff4056d5);
const _ink = Color(0xff172641);
const _muted = Color(0xff607089);
const _border = Color(0xffe3e8f2);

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
  final _filter = TextEditingController();
  late bool _showLogs = widget.status?.containsKey('logs') ?? false;
  int _limit = 5;

  @override
  void didUpdateWidget(Activity oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 切换服务时清除本地筛选，不保留上个服务日志或展开进度。
    if (oldWidget.service != widget.service) {
      _filter.clear();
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
      color: Colors.white,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: const BorderSide(color: _border)),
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
                const Divider(height: 24, color: _border),
                if (_showLogs) ..._logs(compact) else ..._history(),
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
                selected ? const Color(0xffedf0ff) : Colors.transparent,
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

  List<Widget> _history() {
    final raw = widget.status?['history'];
    if (raw is! List || raw.isEmpty) {
      return [
        _empty(Icons.history_rounded, raw is List ? '暂无发布记录' : '连接服务器后查看发布历史')
      ];
    }
    // 远端已经按时间倒序返回记录，避免重复排序或把失败操作误标为当前版本。
    return [
      for (final entry in raw.whereType<Json>().take(_limit)) _record(entry),
      if (raw.length > _limit)
        TextButton(
          onPressed: () => setState(() => _limit += 10),
          child: Text('查看更多记录（剩余 ${raw.length - _limit} 条）'),
        ),
    ];
  }

  Widget _record(Json entry) {
    final success = entry['ok'] == true;
    final color = success ? const Color(0xff087c66) : const Color(0xffb83242);
    final from = entry['from'] as String? ?? '';
    final version = entry['version'] as String? ?? '';
    final action = entry['action'] == 'rollback' ? '回退' : '发布';
    final date = DateTime.tryParse(entry['at'] as String? ?? '')?.toLocal();
    final digest = entry['sha256'] as String? ?? '';
    return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
                success
                    ? Icons.check_circle_outline_rounded
                    : Icons.error_outline_rounded,
                color: color,
                size: 21),
            const SizedBox(width: 10),
            Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Wrap(
                      spacing: 10,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(from.isEmpty ? version : '$from → $version',
                            style: const TextStyle(
                                color: _ink, fontWeight: FontWeight.w700)),
                        Text('$action${success ? "成功" : "失败"}',
                            style: TextStyle(
                                color: color,
                                fontWeight: FontWeight.w600,
                                fontSize: 13)),
                      ]),
                  if (date != null)
                    Text(date.toString().split('.').first,
                        style: const TextStyle(
                            color: _muted, fontSize: 12, height: 1.8)),
                  if (!success && entry['error'] != null)
                    SelectableText(entry['error'].toString(),
                        style: TextStyle(color: color)),
                  if (digest.isNotEmpty)
                    SelectableText('SHA-256  $digest',
                        style: const TextStyle(
                            color: _muted,
                            fontFamily: 'monospace',
                            fontSize: 11)),
                ])),
          ],
        ));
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
      Text(source, style: const TextStyle(color: _muted, fontSize: 13)),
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
              color: _ink, borderRadius: BorderRadius.circular(12)),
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
              textAlign: TextAlign.center,
              style: const TextStyle(color: _muted)),
        ]),
      );
}
