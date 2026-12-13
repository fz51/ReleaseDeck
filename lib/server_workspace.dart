import 'dart:async';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'deck.dart';
import 'dialogs.dart';
import 'server_catalog_dialog.dart';
import 'server_connection.dart';
import 'server_page.dart';
import 'server_tab.dart';
import 'server_target.dart';

typedef RemoteStatus = ({
  int live,
  int connected,
  bool remembered,
  bool disconnected,
  bool connecting
});

/// 只有前台页能接受输入。关闭一个标签时只销毁属于该页的 SSH 和 SFTP。
class ServerWorkspace extends StatefulWidget {
  const ServerWorkspace(
      {super.key,
      required this.store,
      this.initial,
      this.source,
      this.active = true,
      this.onHome,
      this.onClose,
      this.onStatus,
      this.transport = const ServerTransport()});
  final DeckStore store;
  final bool active;
  final VoidCallback? onHome, onClose;
  final ValueChanged<RemoteStatus>? onStatus;
  final Service? initial;
  final Target? source;
  final ServerTransport transport;
  @override
  State<ServerWorkspace> createState() => _ServerWorkspaceState();
}

class _ServerWorkspaceState extends State<ServerWorkspace> {
  int _serial = 1;
  late final _tabs = [
    ServerTab(_serial, widget.initial, source: widget.source)
  ];
  late ServerTab _active = _tabs.first;
  bool _leave = false, _asking = false;
  final _strip = ScrollController();
  final _workspaceFocus = FocusNode(debugLabel: 'Server workspace');
  final _recent = <String>[];

  @override
  void didUpdateWidget(ServerWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active && !widget.active) _active.suspendInput?.call();
    final target = widget.source;
    if (widget.active &&
        target != null &&
        !identical(target, oldWidget.source)) {
      // 服务菜单只激活配置完整匹配且未撤权的实例，不复用同地址的独立主机。
      final match = _tabs
          .where((tab) =>
              !tab.retired &&
              tab.source != null &&
              ServerTarget(tab.source!).sameInstance(target))
          .firstOrNull;
      _active.suspendInput?.call();
      _tiles = const {};
      _active = match ?? ServerTab(++_serial, null, source: target);
      if (match == null) _tabs.add(_active);
      _reveal();
    }
  }

  @override
  void dispose() {
    _strip.dispose();
    _workspaceFocus.dispose();
    super.dispose();
  }

  bool get _current =>
      mounted &&
      widget.active &&
      !_asking &&
      !_leave &&
      ModalRoute.of(context)?.isCurrent == true;
  void _redraw() {
    if (!mounted) return;
    setState(() {});
    widget.onStatus?.call((
      live: _tabs.where((t) => t.live).length,
      connected: _tabs.where((t) => t.connected).length,
      remembered: _tabs.any((t) => t.remembered),
      disconnected: _tabs.any((t) => t.disconnected),
      connecting: _tabs.any((t) => t.connecting)
    ));
  }

  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_strip.hasClients) return;
      final c = _active.labelKey.currentContext;
      if (c != null) {
        Scrollable.ensureVisible(c,
            alignment: 0.5, duration: const Duration(milliseconds: 140));
      }
    });
  }

  void _switch(ServerTab next) {
    if (!_current || next == _active || _active.connecting) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _active.suspendInput?.call();
    setState(() {
      if (!_contains(next)) _tiles = const {};
      _active = next;
    });
    _reveal();
  }

  void _cycle(int delta) {
    if (!_current || (_tiles.isNotEmpty && !_valid(_tiles))) return;
    final order = _tiles.isEmpty ? _tabs : _tiles.keys.toList();
    _switch(order[(order.indexOf(_active) + delta) % order.length]);
  }

  Future<void> _catalog() async {
    if (!_current || _active.connecting) return;
    _asking = true;
    FocusManager.instance.primaryFocus?.unfocus();
    CatalogHost? chosen;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (!mounted ||
          !widget.active ||
          ModalRoute.of(context)?.isCurrent != true) return;
      final catalog = ServerCatalog(ServerRepository(prefs), widget.store);
      chosen = await showDialog<CatalogHost>(
          context: context,
          builder: (_) =>
              ServerCatalogDialog(catalog: catalog, recent: _recent));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('主机簿读取失败，已保留本机记录。')));
      }
    } finally {
      _asking = false;
      if (_current) _workspaceFocus.requestFocus();
    }
    if (!_current || _active.connecting || chosen == null) return;
    _recent.remove(chosen.visit);
    _recent.insert(0, chosen.visit);
    if (_recent.length > 8) _recent.removeLast();
    _add(chosen.host.service);
  }

  void _add([Service? initial]) {
    if (!_current || _active.connecting) return;
    final next = ServerTab(++_serial, initial);
    _tabs.add(next);
    _switch(next);
  }

  Future<void> _close(ServerTab tab) async {
    if (!_current) return;
    if (_tabs.length == 1) return _exit();
    if (tab.live) {
      _asking = true;
      final yes = await confirm(
          context,
          '关闭此会话',
          '${tab.caption}  ·  ${tab.endpoint}\n将中止本页连接和文件传输，清空本页输出。其他标签保持连接。已发出的目录操作不能撤销，结果不明时请重连核对。',
          '断开并关闭');
      _asking = false;
      if (!yes || !_current) return;
    }
    final index = _tabs.indexOf(tab);
    if (index < 0) return;
    if (tab == _active) FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      if (_contains(tab)) _tiles = const {};
      tab.suspendInput?.call();
      _tabs.removeAt(index);
      if (_active == tab) _active = _tabs[index.clamp(0, _tabs.length - 1)];
    });
    _redraw();
    _reveal();
  }

  Future<void> _exit() async {
    if (!_current) return;
    final live = _tabs.where((t) => t.live).length;
    if (live > 0) {
      _asking = true;
      final yes = await confirm(
          context,
          '断开所有会话',
          '仍有 $live 个会话正在使用。退出将关闭连接、中止传输并清空终端输出。已发出的目录操作不能撤销，结果不明时请重连核对。',
          '全部断开');
      _asking = false;
      if (!yes || !_current) return;
    }
    if (widget.onClose != null) {
      _active.suspendInput?.call();
      widget.onClose!();
      return;
    }
    setState(() => _leave = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context);
      }
    });
  }

  Widget _label(ServerTab tab) {
    final c = Theme.of(context).colorScheme;
    final selected = _active == tab;
    final disconnected = tab.disconnected && !tab.live;
    final state = tab.askingForAuth
        ? '等待授权'
        : tab.connecting
            ? '正在连接'
            : tab.transferring
                ? '传输中'
                : tab.connected
                    ? '已连接'
                    : disconnected
                        ? '已断开，需重新连接'
                        : '未连接';
    return Padding(
        key: tab.labelKey,
        padding: const EdgeInsets.only(right: 6),
        child: Material(
            color: selected ? c.primaryContainer : c.surface,
            borderRadius: BorderRadius.circular(7),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Semantics(
                  selected: selected,
                  button: true,
                  child: Tooltip(
                      message: tab.source == null
                          ? '${tab.endpoint}  $state'
                          : '${tab.source!.caption}\n${tab.endpoint}  $state',
                      child: InkWell(
                          key: ValueKey('sessions.select.${tab.id}'),
                          onTap: _active.connecting ? null : () => _switch(tab),
                          borderRadius: BorderRadius.circular(7),
                          child: Padding(
                              padding: const EdgeInsets.fromLTRB(11, 10, 4, 10),
                              child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                        tab.transferring
                                            ? Icons.sync_alt
                                            : tab.connected
                                                ? Icons.circle
                                                : disconnected
                                                    ? Icons.link_off
                                                    : Icons.circle_outlined,
                                        key: disconnected
                                            ? ValueKey(
                                                'sessions.disconnected.${tab.id}')
                                            : null,
                                        semanticLabel: state,
                                        size: tab.transferring || disconnected
                                            ? 16
                                            : 10,
                                        color: tab.connected
                                            ? const Color(0xff188454)
                                            : c.onSurfaceVariant),
                                    const SizedBox(width: 7),
                                    ConstrainedBox(
                                        constraints:
                                            const BoxConstraints(maxWidth: 186),
                                        child: Text('${tab.id}  ${tab.caption}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                                fontWeight: selected
                                                    ? FontWeight.w600
                                                    : FontWeight.w400,
                                                color: selected
                                                    ? c.onPrimaryContainer
                                                    : c.onSurface))),
                                  ]))))),
              IconButton(
                  key: ValueKey('sessions.close.${tab.id}'),
                  iconSize: 16,
                  tooltip: '关闭此会话',
                  onPressed: () => _close(tab),
                  icon: const Icon(Icons.close)),
            ])));
  }

  // 会话号和连接代数一起校验。平铺复用原页面，绝不复制 PTY 或共享输入。
  Map<ServerTab, int> _tiles = const {};
  bool _roomForGrid = false;
  bool _contains(ServerTab tab) => _tiles.containsKey(tab);

  bool _valid(Map<ServerTab, int> sessions) =>
      sessions.containsKey(_active) &&
      sessions.entries.every((item) =>
          _tabs.contains(item.key) &&
          item.key.terminalGeneration == item.value);

  Future<void> _tile({bool grid = false}) async {
    if (!_current) return;
    if (_tiles.isNotEmpty) {
      setState(() => _tiles = const {});
      _reveal();
      return;
    }
    final origin = _active;
    final available = {
      for (final t in _tabs)
        if (t.terminalGeneration != null) t: t.terminalGeneration!
    };
    if (!available.containsKey(origin) ||
        available.length < (grid ? 3 : 2) ||
        (grid && !_roomForGrid)) return;

    final peers = available.keys.where((t) => t != origin).toList();
    Set<ServerTab>? selected;
    if (peers.length == 1) {
      selected = {peers.single};
    } else {
      _asking = true;
      try {
        selected = await showDialog<Set<ServerTab>>(
          context: context,
          builder: (c) => grid
              ? _GridPicker(origin: origin, peers: peers)
              : SimpleDialog(title: const Text('选择对照终端'), children: [
                  for (final t in peers)
                    SimpleDialogOption(
                      key: ValueKey('sessions.compare.${t.id}'),
                      onPressed: () => Navigator.pop(c, {t}),
                      child: Text('${t.id}  ${t.caption}\n${t.endpoint}'),
                    ),
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(c),
                    child: const Text('取消'),
                  ),
                ]),
        );
      } finally {
        _asking = false;
      }
    }
    if (!mounted || !_current || selected == null) return;
    // 使用打开选择框时的快照，按标签栏排列。切换输入不改变格子位置。
    final chosen = {
      for (final item in available.entries)
        if (item.key == origin || selected.contains(item.key))
          item.key: item.value
    };
    if (_active != origin || !_valid(chosen) || (grid && !_roomForGrid)) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('会话或窗口已变化，未开启平铺。请重新选择。')));
      return;
    }
    setState(() => _tiles = chosen);
  }

  Widget _panels(BuildContext context, BoxConstraints body) {
    // 按实际可见区域留足标题、搜索、终端和辅助键空间，含安全区及软键盘。
    final enough = body.maxWidth >= 1000 &&
        body.maxHeight >= 520 &&
        MediaQuery.textScalerOf(context).scale(14) <= 21;
    if (enough != _roomForGrid) {
      _roomForGrid = enough;
      if (!enough && _tiles.length > 2) _tiles = const {};
      WidgetsBinding.instance.addPostFrameCallback((_) => _redraw());
    }
    final order = _tiles.keys.toList(growable: false);
    return Stack(fit: StackFit.expand, children: [
      if (_tiles.isNotEmpty) const Center(child: VerticalDivider(width: 2)),
      if (_tiles.length > 2)
        Positioned(
          left: _tiles.length == 3 ? body.maxWidth / 2 : 0,
          right: 0,
          top: body.maxHeight / 2 - 1,
          child: const Divider(height: 2),
        ),
      for (final tab in _tabs) _session(tab, body.biggest, order.indexOf(tab))
    ]);
  }

  Widget _session(ServerTab t, Size size, int index) {
    final active = t == _active;
    final tiled = index >= 0;
    // 三端时左侧整列，右侧上下排列。四端时按行排列。
    final tall = _tiles.length == 3;
    final right = tall ? index > 0 : index.isOdd;
    final stacked = tiled && (tall ? right : _tiles.length == 4);
    return Positioned(
        key: ValueKey(t.id),
        top: stacked && index >= 2 ? size.height / 2 + 1 : 0,
        bottom: stacked && index < 2 ? size.height / 2 + 1 : 0,
        left: tiled && right ? size.width / 2 + 1 : 0,
        right: tiled && !right ? size.width / 2 + 1 : 0,
        child: Offstage(
            offstage: !active && !tiled,
            child: TickerMode(
                enabled: active || tiled,
                child: PrimaryScrollController.none(
                    child: ServerTabScope(
                        tab: t,
                        active: widget.active && active,
                        tiled: tiled,
                        onUpdate: _redraw,
                        activate: () {
                          if (_contains(t) && _valid(_tiles)) {
                            _switch(t);
                          }
                        },
                        child: ExcludeFocus(
                            excluding: !active && !tiled,
                            child: IgnorePointer(
                                ignoring: !active && !tiled,
                                child: ServerPage(
                                    key: ObjectKey(t),
                                    source: t.source,
                                    store: widget.store,
                                    knownOnly: t.id != 1,
                                    transport: widget.transport,
                                    initial: t.initial))))))));
  }

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, bounds) => _layout(context, bounds));

  Widget _layout(BuildContext context, BoxConstraints bounds) {
    final wide = bounds.maxWidth >= 1000 &&
        bounds.maxHeight >= 460 &&
        MediaQuery.textScalerOf(context).scale(14) <= 28;
    final usable = _tabs.where((t) => t.terminalGeneration != null).length;
    final canTile = wide && _active.terminalGeneration != null && usable >= 2;
    // 收窄或任一端退出后，恢复宽窗或重连时均须重新选择。
    if (!canTile || (_tiles.isNotEmpty && !_valid(_tiles))) {
      _tiles = const {};
    }
    final canChooseGrid =
        canTile && _roomForGrid && usable >= 3 && _tiles.isEmpty;
    final live = _tabs.where((t) => t.live).length;
    // 填写凭据、等待主机核验时仍须保护标签，但尚未建立实际会话。
    final activeCount =
        _tabs.where((t) => t.connected || t.transferring).length;
    // 桌面把主机标签和工具放在一行。收窄后让标签独占一行，始终从左边开始。
    final inline = widget.onHome != null &&
        bounds.maxWidth >= 850 &&
        MediaQuery.textScalerOf(context).scale(14) <= 21;
    Widget strip() => Align(
        alignment: Alignment.centerLeft,
        heightFactor: 1,
        child: SingleChildScrollView(
          controller: _strip,
          scrollDirection: Axis.horizontal,
          padding:
              EdgeInsets.symmetric(horizontal: inline ? 0 : 12, vertical: 5),
          child: Row(children: [for (final tab in _tabs) _label(tab)]),
        ));
    return PopScope(
        canPop: widget.onHome != null || _leave || live == 0,
        onPopInvoked: (didPop) {
          if (!didPop && widget.onHome == null) unawaited(_exit());
        },
        child: Shortcuts(
            shortcuts: sessionKeys,
            child: Actions(
                actions: <Type, Action<Intent>>{
                  SessionIntent:
                      CallbackAction<SessionIntent>(onInvoke: (intent) {
                    switch (intent.action) {
                      case SessionKey.add:
                        _add();
                      case SessionKey.close:
                        unawaited(_close(_active));
                      case SessionKey.next:
                        _cycle(1);
                      case SessionKey.previous:
                        _cycle(-1);
                    }
                    return null;
                  })
                },
                child: Focus(
                    focusNode: _workspaceFocus,
                    autofocus: true,
                    child: Scaffold(
                        appBar: AppBar(
                            leading: widget.onHome == null
                                ? null
                                : BackButton(onPressed: widget.onHome),
                            titleSpacing: inline ? 0 : null,
                            title: inline
                                ? strip()
                                : widget.onHome != null && bounds.maxWidth < 540
                                    ? null
                                    : const Text('远程连接'),
                            toolbarHeight: widget.onHome == null
                                ? null
                                : inline
                                    ? 58
                                    : 46,
                            actions: [
                              if (activeCount > 0 &&
                                  MediaQuery.sizeOf(context).width >= 540)
                                Padding(
                                    padding: const EdgeInsets.only(right: 12),
                                    child: Text('$activeCount 个活动会话',
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodyMedium)),
                              if (canTile)
                                TextButton.icon(
                                  key: const ValueKey('sessions.split'),
                                  onPressed: () => _tile(),
                                  label: Text(_tiles.isNotEmpty
                                      ? '收起平铺'
                                      : canChooseGrid
                                          ? '双端平铺'
                                          : '平铺终端'),
                                  icon: Icon(
                                      _tiles.isEmpty
                                          ? Icons.vertical_split_outlined
                                          : Icons.fullscreen_exit,
                                      size: 18),
                                ),
                              if (canChooseGrid)
                                TextButton.icon(
                                  key: const ValueKey('sessions.grid'),
                                  onPressed: () => _tile(grid: true),
                                  icon: const Icon(Icons.grid_view_rounded,
                                      size: 18),
                                  label: const Text('多端平铺'),
                                ),
                              TextButton.icon(
                                  key: const ValueKey('sessions.catalog'),
                                  onPressed:
                                      _active.connecting ? null : _catalog,
                                  icon:
                                      const Icon(Icons.dns_outlined, size: 18),
                                  label: const Text('主机簿')),
                              IconButton(
                                  key: const ValueKey('sessions.add'),
                                  tooltip: '新建会话  Ctrl+Shift+T',
                                  onPressed: _active.connecting ? null : _add,
                                  icon: const Icon(Icons.add)),
                              if (widget.onClose != null && _tabs.length > 1)
                                IconButton(
                                    tooltip: '关闭全部远程标签',
                                    onPressed: _exit,
                                    icon: const Icon(
                                        Icons.layers_clear_outlined,
                                        size: 19)),
                            ]),
                        body: SafeArea(
                            child: Column(children: [
                          if (!inline) strip(),
                          const Divider(height: 1),
                          Expanded(child: LayoutBuilder(builder: _panels)),
                        ])))))));
  }
}

class _GridPicker extends StatefulWidget {
  const _GridPicker({required this.origin, required this.peers});

  final ServerTab origin;
  final List<ServerTab> peers;

  @override
  State<_GridPicker> createState() => _GridPickerState();
}

class _GridPickerState extends State<_GridPicker> {
  final _picked = <ServerTab>{};

  @override
  Widget build(BuildContext context) {
    final current = widget.origin;
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      scrollable: true,
      title: const Text('多端平铺'),
      content: SizedBox(
        width: 460,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('再选 2 至 3 个终端对照。只有当前终端能接收输入。'),
          const SizedBox(height: 12),
          ListTile(
            tileColor: colors.primaryContainer,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            leading: Icon(Icons.keyboard, color: colors.primary),
            title: Text('${current.id}  ${current.caption}'),
            subtitle: Text(current.endpoint),
            trailing: const Text('当前输入'),
          ),
          for (final tab in widget.peers)
            CheckboxListTile(
              key: ValueKey('sessions.pick.${tab.id}'),
              controlAffinity: ListTileControlAffinity.leading,
              title: Text('${tab.id}  ${tab.caption}'),
              subtitle: Text(tab.endpoint),
              value: _picked.contains(tab),
              onChanged: _picked.length == 3 && !_picked.contains(tab)
                  ? null
                  : (yes) {
                      setState(() {
                        if (yes == true) {
                          _picked.add(tab);
                        } else {
                          _picked.remove(tab);
                        }
                      });
                    },
            ),
        ]),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          key: const ValueKey('sessions.applyGrid'),
          onPressed: _picked.length < 2
              ? null
              : () => Navigator.pop(context, Set.of(_picked)),
          child: Text('平铺 ${_picked.length + 1} 个终端'),
        ),
      ],
    );
  }
}
