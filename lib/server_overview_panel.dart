import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'server_bookmarks.dart';
import 'server_connection.dart';
import 'server_overview.dart';
import 'server_tab.dart';
import 'transport_failure.dart';

/// 仅在当前页内持有两次采样的差值及最新快照，不写历史记录。
class ServerOverviewPanel extends StatefulWidget {
  const ServerOverviewPanel(
      {super.key,
      required this.session,
      required this.endpoint,
      required this.current,
      required this.defined,
      required this.authorize});
  final ServerOverviewSession session;
  final String endpoint;
  final bool Function() current, defined;
  final Future<bool> Function() authorize;
  @override
  State<ServerOverviewPanel> createState() => _ServerOverviewPanelState();
}

class _ServerOverviewPanelState extends State<ServerOverviewPanel>
    with WidgetsBindingObserver {
  late final StreamSubscription<String?> _revocations;
  late final StreamSubscription<void> _definitions;
  final _refreshFocus = FocusNode(debugLabel: 'Linux overview');
  Timer? _next, _expiry;
  int _epoch = 0;
  bool _busy = false,
      _auto = false,
      _active = true,
      _visible = true,
      _revoked = false;
  ServerOverview? _sample;
  double? _cpu;
  String? _message;
  String _at = '';
  bool get _ready =>
      mounted && _visible && _active && !_revoked && widget.current();
  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    binding.addObserver(this);
    binding.addPostFrameCallback((_) {
      if (_ready) _refreshFocus.requestFocus();
    });
    _visible = binding.lifecycleState == null ||
        binding.lifecycleState == AppLifecycleState.resumed;
    _revocations = ServerBookmarkRepository.revocations.listen((key) {
      if (key == null || key == widget.endpoint) _deny();
    });
    _definitions = ServerRepository.definitionChanges.listen((_) {
      if (_ready && !widget.defined()) _deny();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _active = (ServerTabScope.maybeOf(context)?.active ?? true) &&
        ModalRoute.of(context)?.isCurrent != false;
    if (!_active) _clear();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setState(() {
      _visible = state == AppLifecycleState.resumed;
      if (!_visible) _clear();
    });
  }

  void _clear([String? reason]) {
    _epoch++;
    _next?.cancel();
    _expiry?.cancel();
    _sample = null;
    _cpu = null;
    _at = '';
    _auto = false;
    _busy = false;
    _message = reason;
  }

  void _deny() {
    if (!mounted || _revoked) return;
    setState(() {
      _revoked = true;
      _clear();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _refreshFocus.dispose();
    _clear();
    unawaited(_revocations.cancel());
    unawaited(_definitions.cancel());
    super.dispose();
  }

  Future<bool> _verify(int epoch) async {
    if (epoch != _epoch || !_ready) return false;
    var valid = false;
    try {
      valid = await widget.authorize().timeout(const Duration(seconds: 5));
    } catch (_) {}
    if (epoch != _epoch || !mounted) return false;
    if (!valid || !_ready) {
      _deny();
      return false;
    }
    return true;
  }

  // 手动模式只复核本机授权，绝不定期读取远端。每次完成后再排下一次，
  // 不在网络缓慢时叠加请求；回到前台必须重新主动读取。
  void _schedule(int epoch) {
    _next?.cancel();
    _next = Timer(const Duration(seconds: 5), () async {
      if (epoch != _epoch || !_ready) return;
      if (_auto) {
        await _refresh();
      } else if (await _verify(epoch)) {
        _schedule(epoch);
      }
    });
  }

  Future<void> _refresh() async {
    if (!_ready || _busy) return;
    final epoch = ++_epoch;
    bool current() => epoch == _epoch && _ready;
    _next?.cancel();
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      if (!await _verify(epoch) || !current()) return;
      final sample = await widget.session
          .readOverview(isCurrent: current)
          .timeout(const Duration(seconds: 22));
      if (!current() || !await _verify(epoch) || !current()) return;
      setState(() {
        _cpu = sample.cpuPercentSince(_sample);
        _sample = sample;
        _busy = false;
        final now = DateTime.now();
        _at = [now.hour, now.minute, now.second]
            .map((n) => n.toString().padLeft(2, '0'))
            .join(':');
      });
      _expiry?.cancel();
      _expiry = Timer(const Duration(minutes: 1), () {
        if (!mounted) return;
        setState(() {
          if (_busy) {
            _sample = null;
            _cpu = null;
          } else {
            _clear('快照已过期，请重新读取。');
          }
        });
      });
      _schedule(epoch);
    } catch (error) {
      if (!mounted || epoch != _epoch) return;
      setState(() => _clear(error is TransportFailure
          ? error.message
          : '读取失败，已停止刷新。请核实 SFTP 和 /proc 权限。'));
    }
  }

  String _memory(int kib) => kib >= 1048576
      ? '${(kib / 1048576).toStringAsFixed(1)} GiB'
      : '${(kib / 1024).toStringAsFixed(1)} MiB';

  Widget _metrics(ServerOverview value) {
    final duration = Duration(seconds: value.uptimeSeconds.floor());
    final load = [value.load1, value.load5, value.load15]
        .map((n) => n.toStringAsFixed(2))
        .toList();
    final theme = Theme.of(context), colors = theme.colorScheme;
    Widget metric(IconData icon, String title, String number, String foot,
        {double? progress}) {
      return DecoratedBox(
          decoration: BoxDecoration(
              color: colors.primary.withOpacity(0.045),
              border: Border.all(color: colors.outlineVariant),
              borderRadius: BorderRadius.circular(14)),
          child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Icon(icon, size: 18, color: colors.primary),
                      const SizedBox(width: 7),
                      Expanded(
                          child: Text(title, style: theme.textTheme.labelLarge))
                    ]),
                    const SizedBox(height: 10),
                    Text(number,
                        style: theme.textTheme.titleLarge
                            ?.copyWith(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 10),
                    if (progress != null) ...[
                      LinearProgressIndicator(
                          value: progress / 100, minHeight: 4),
                      const SizedBox(height: 8)
                    ],
                    Text(foot,
                        style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant, height: 1.5)),
                  ])));
    }

    final items = [
      metric(
          Icons.memory,
          'CPU 使用率',
          _cpu == null ? '待再采样' : '${_cpu!.toStringAsFixed(1)}%',
          _cpu == null ? '再次刷新后计算区间均值' : '两次采样间均值，扣除 I/O 等待',
          progress: _cpu),
      metric(
          Icons.storage_outlined,
          '内存使用率',
          '${value.memoryPercent.toStringAsFixed(1)}%',
          '可用 ${_memory(value.memoryAvailableKiB)} / 共 ${_memory(value.memoryTotalKiB)}',
          progress: value.memoryPercent),
      metric(Icons.show_chart, '平均负载', load.first,
          '近 1 分钟\n5 分钟 ${load[1]}  ·  15 分钟 ${load[2]}'),
      metric(
          Icons.schedule_outlined,
          '运行时长',
          '${duration.inDays} 天 ${duration.inHours.remainder(24)} 时',
          '${duration.inMinutes.remainder(60)} 分 ${duration.inSeconds.remainder(60)} 秒\n自系统启动以来'),
    ];
    return LayoutBuilder(builder: (context, box) {
      final factor = MediaQuery.textScalerOf(context).scale(14) / 14;
      final width = box.maxWidth / factor;
      final columns = width >= 860
          ? 4
          : width >= 322
              ? 2
              : 1;
      return Column(children: [
        for (var i = 0; i < items.length; i += columns)
          Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: IntrinsicHeight(
                  child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                    for (var j = 0; j < columns; j++) ...[
                      if (j > 0) const SizedBox(width: 10),
                      Expanded(child: items[i + j]),
                    ]
                  ]))),
      ]);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final value = _ready ? _sample : null;
    final message = _revoked ? '授权已变化或无法核验，请重新连接。' : _message;
    return CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.f5): _refresh},
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Wrap(
              alignment: WrapAlignment.spaceBetween,
              runSpacing: 8,
              spacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('Linux 运行概况', style: theme.textTheme.titleMedium),
                Wrap(
                    spacing: 10,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      FilledButton.icon(
                          key: const ValueKey('server.overview-refresh'),
                          focusNode: _refreshFocus,
                          // 允许刷新期间保留键盘焦点；_refresh 同步拦截重复触发。
                          onPressed: _ready ? _refresh : null,
                          icon: const Icon(Icons.refresh, size: 18),
                          label: Text(_busy
                              ? '读取中…'
                              : value == null
                                  ? '读取概况'
                                  : '刷新')),
                      FilterChip(
                          key: const ValueKey('server.overview-auto'),
                          label: const Text('每 5 秒刷新'),
                          selected: _auto,
                          onSelected: !_ready || _busy && !_auto
                              ? null
                              : (enabled) {
                                  if (!enabled) {
                                    setState(() => _clear('已关闭定时刷新。'));
                                  } else {
                                    setState(() => _auto = true);
                                    unawaited(_refresh());
                                  }
                                }),
                    ]),
              ]),
          const SizedBox(height: 10),
          if (_busy) const LinearProgressIndicator(minHeight: 2),
          if (message != null)
            Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(message,
                    key: const ValueKey('server.overview-message'),
                    style:
                        TextStyle(color: theme.colorScheme.onSurfaceVariant))),
          if (value != null) ...[
            _metrics(value),
            Text('本机时间 $_at 更新  ·  快照 1 分钟后失效',
                style: theme.textTheme.bodySmall),
            const SizedBox(height: 4),
          ],
          Text('仅通过 SFTP 读取 /proc 的汇总数据。离开页面即停止刷新并清空快照。',
              style: theme.textTheme.bodySmall),
        ]));
  }
}
