import 'package:flutter/material.dart';

import 'core_diagnostic.dart';
import 'deck.dart';
import 'preferences.dart';
import 'update_panel.dart';
import 'workspace_defaults.dart';
import 'workspace_exchange_page.dart';

/// 路由中编辑副本。只有写入成功才告诉工作台应用新设置。
class SettingsPage extends StatefulWidget {
  const SettingsPage(
      {super.key,
      required this.initial,
      required this.deck,
      required this.store,
      required this.updates});
  final Preferences initial;
  final Deck deck;
  final DeckStore store;
  final UpdateController updates;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late ThemeMode theme = widget.initial.theme;
  late bool automatic = widget.initial.autoCheck;
  late bool daily = widget.initial.dailyCheck;
  late bool onQuit = widget.initial.macInstallOnQuit;
  late int minutes = widget.initial.sessionMinutes;
  late int preflightParallelism = widget.initial.preflightParallelism;
  late int? storageReserveMiB =
      widget.initial.storageReserveInvalid && !widget.initial.recovered
          ? null
          : widget.initial.storageReserveMiB;
  late int textPercent = widget.initial.textPercent;
  late int terminalFontSize = widget.initial.terminalFontSize;
  late bool showHiddenRemote = widget.initial.showHiddenRemote;
  late List<Project> choices = widget.deck.projects;
  Project? project;
  Stage? stage;
  Service? service;
  bool saving = false;
  String? error;
  bool get busy => saving || widget.updates.installing;

  @override
  void initState() {
    super.initState();
    widget.updates.addListener(updateChanged);
    final v = widget.initial;
    project = defaultProject(widget.deck, v);
    stage = defaultStage(project, v);
    service = defaultService(stage, v);
  }

  void updateChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.updates.removeListener(updateChanged);
    super.dispose();
  }

  Future<void> save() async {
    if (saving || widget.updates.installing) return;
    final reserve = storageReserveMiB;
    if (reserve == null) {
      setState(() => error = '请在「项目发版空间预检」中重新选择每卷最低余量，再保存设置。');
      return;
    }
    final value = Preferences(
        theme: theme,
        autoCheck: automatic,
        dailyCheck: automatic && daily,
        macInstallOnQuit: automatic && onQuit,
        sessionMinutes: minutes,
        preflightParallelism: preflightParallelism,
        storageReserveMiB: reserve,
        textPercent: textPercent,
        terminalFontSize: terminalFontSize,
        showHiddenRemote: showHiddenRemote,
        instanceId: service?.instanceId ?? '',
        project: project?.name ?? '',
        projectId: project?.id ?? '',
        stage: stage?.name ?? '',
        stageId: stage?.id ?? '',
        service: service?.name ?? '');
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await widget.store.savePreferences(value);
      if (mounted) Navigator.of(context).pop(value);
    } catch (_) {
      if (mounted) {
        setState(() {
          saving = false;
          error = '保存失败，请检查设备存储空间。';
        });
      }
    }
  }

  Future<void> exchange() async {
    if (busy) return;
    final imported = await Navigator.of(context).push<bool>(MaterialPageRoute(
        builder: (_) => WorkspaceExchangePage(store: widget.store)));
    if (!mounted || imported != true) return;
    // 只合并新增的项目，保留用户尚未提交的默认项目及关联表单值。
    final latest = widget.store.load();
    setState(() {
      choices = [
        ...choices,
        ...latest.projects.where((p) => !choices.any((v) => v.id == p.id))
      ];
    });
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已导入项目，连接时须重新验证主机。')));
  }

  Widget section(IconData icon, String name, List<Widget> items) {
    final colors = Theme.of(context).colorScheme;
    return Card(
        margin: const EdgeInsets.only(bottom: 16),
        child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(children: [
                    Icon(icon, color: colors.primary, size: 21),
                    const SizedBox(width: 10),
                    Expanded(
                        child: Text(name,
                            style: const TextStyle(
                                fontWeight: FontWeight.w700, fontSize: 17)))
                  ]),
                  const SizedBox(height: 16),
                  ...items
                ])));
  }

  Widget pick<T>(String label, List<T> items, T? value, String Function(T) name,
      void Function(T?) change,
      {bool wrap = false}) {
    return DropdownButtonFormField<T>(
        key: ValueKey((label, value)),
        decoration: InputDecoration(labelText: label),
        isExpanded: true,
        isDense: !wrap,
        value: value,
        items: [
          const DropdownMenuItem(value: null, child: Text('按列表顺序')),
          for (final item in items)
            DropdownMenuItem(
                value: item,
                child: Text(name(item),
                    overflow:
                        wrap ? TextOverflow.visible : TextOverflow.ellipsis))
        ],
        onChanged:
            busy || items.isEmpty ? null : (v) => setState(() => change(v)));
  }

  Widget storageSection(ColorScheme scheme) {
    String label(int n) => n == 0
        ? '仅检查基础容量'
        : n < 1024
            ? '$n MiB'
            : '${n ~/ 1024} GiB';
    final reserve = storageReserveMiB;
    return section(Icons.storage_outlined, '项目发版空间预检', [
      if (widget.initial.storageReserveInvalid) ...[
        Text('原空间设置无法读取。本机在线项目发版已暂停，确认余量并保存设置后恢复。',
            style: TextStyle(color: scheme.error)),
        const SizedBox(height: 12),
      ],
      DropdownButtonFormField<int>(
        key: const ValueKey('settings.storageReserveMiB'),
        decoration: const InputDecoration(labelText: '每卷最低余量'),
        hint: const Text('请重新选择'),
        value: reserve,
        isExpanded: true,
        items: [
          for (final n in storageReserveOptionsMiB)
            DropdownMenuItem(
                value: n,
                child: Text(label(n),
                    maxLines: 1, overflow: TextOverflow.ellipsis))
        ],
        onChanged: busy
            ? null
            : (value) => setState(() {
                  storageReserveMiB = value;
                  error = null;
                }),
      ),
      const SizedBox(height: 12),
      if (reserve != null) ...[
        Text(reserve == 0
            ? '只检查空间能否满足发版需要，不要求额外余量。'
            : '扣除发版所需空间后，每个卷须至少剩余 ${label(reserve)}。预检不会占用或锁定空间。'),
        const SizedBox(height: 8),
      ],
      Text('仅适用于本机发起的在线项目发版，含续发和接力。不影响回退、单服务发版或离线计划。',
          style: TextStyle(color: scheme.onSurfaceVariant)),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return PopScope(
        canPop: !saving && !widget.updates.installing,
        child: Scaffold(
            appBar: AppBar(title: const Text('设置'), actions: [
              Padding(
                  padding: const EdgeInsets.only(right: 16),
                  child: FilledButton(
                      onPressed:
                          saving || widget.updates.installing ? null : save,
                      child: Text(saving ? '保存中' : '保存设置')))
            ]),
            bottomNavigationBar: error == null
                ? null
                : SafeArea(
                    top: false,
                    child: Semantics(
                        liveRegion: true,
                        child: ColoredBox(
                            color: scheme.errorContainer,
                            child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Text(error!,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                        color: scheme.onErrorContainer)))))),
            body: SafeArea(
                child: Center(
                    child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 780),
                        child: ListView(
                            padding: const EdgeInsets.fromLTRB(16, 20, 16, 40),
                            children: [
                              section(Icons.palette_outlined, '外观', [
                                Wrap(spacing: 8, runSpacing: 6, children: [
                                  for (final (mode, icon, title) in const [
                                    (
                                      ThemeMode.system,
                                      Icons.brightness_auto_outlined,
                                      '跟随系统'
                                    ),
                                    (
                                      ThemeMode.light,
                                      Icons.light_mode_outlined,
                                      '浅色'
                                    ),
                                    (
                                      ThemeMode.dark,
                                      Icons.dark_mode_outlined,
                                      '深色'
                                    )
                                  ])
                                    ChoiceChip(
                                        showCheckmark: false,
                                        avatar: Icon(icon, size: 17),
                                        label: Text(title),
                                        selected: theme == mode,
                                        onSelected: busy
                                            ? null
                                            : (_) =>
                                                setState(() => theme = mode))
                                ]),
                                const SizedBox(height: 16),
                                DropdownButtonFormField<int>(
                                  key: const ValueKey('settings.textScale'),
                                  decoration: const InputDecoration(
                                      labelText: '界面字号（相对系统）'),
                                  isExpanded: true,
                                  value: textPercent,
                                  items: [
                                    for (final n in const [90, 100, 110, 120])
                                      DropdownMenuItem(
                                          value: n, child: Text('$n%'))
                                  ],
                                  onChanged: busy
                                      ? null
                                      : (v) => setState(() => textPercent = v!),
                                ),
                              ]),
                              section(Icons.space_dashboard_outlined, '启动时打开', [
                                if (choices.isEmpty)
                                  const Text('新建项目后，可指定启动时打开的项目、环境和服务。')
                                else ...[
                                  pick<Project>(
                                      '默认项目', choices, project, (v) => v.name,
                                      (v) {
                                    project = v;
                                    stage = null;
                                    service = null;
                                  }),
                                  const SizedBox(height: 16),
                                  pick<Stage>('默认环境', project?.stages ?? [],
                                      stage, (v) => v.displayName, (v) {
                                    stage = v;
                                    service = null;
                                  }, wrap: true),
                                  const SizedBox(height: 16),
                                  pick<Service>(
                                      '默认服务',
                                      stage?.services ?? [],
                                      service,
                                      (v) => v.displayName,
                                      (v) => service = v),
                                  const SizedBox(height: 12),
                                  const Text('下次启动生效。不会自动连接主机或执行发布。'),
                                ]
                              ]),
                              section(Icons.key_outlined, '登录会话', [
                                DropdownButtonFormField<int>(
                                    key: const ValueKey('settings.session'),
                                    decoration: const InputDecoration(
                                        labelText: '无操作后清除认证信息'),
                                    value: minutes,
                                    isExpanded: true,
                                    items: [
                                      for (final n in const [0, 2, 5, 10])
                                        DropdownMenuItem(
                                            value: n,
                                            child: Text(
                                                n == 0 ? '每次连接都验证' : '$n 分钟'))
                                    ],
                                    onChanged: busy
                                        ? null
                                        : (v) => setState(() => minutes = v!)),
                                const SizedBox(height: 12),
                                const Text('口令和私钥只在内存中使用。更改时限后会清除当前凭据。'),
                                const SizedBox(height: 6),
                                const Text(
                                    '远程连接可在登录时勾选记住密码。时限从首次连接成功起算，仅供原标签手动重连，不因重连续期。'),
                                const SizedBox(height: 20),
                                DropdownButtonFormField<int>(
                                  key: const ValueKey(
                                      'settings.preflightParallelism'),
                                  decoration: const InputDecoration(
                                      labelText: '预检并行主机数'),
                                  value: preflightParallelism,
                                  isExpanded: true,
                                  items: const [
                                    DropdownMenuItem(
                                        value: 1, child: Text('1 台（串行）')),
                                    DropdownMenuItem(
                                        value: 2, child: Text('最多 2 台')),
                                    DropdownMenuItem(
                                        value: 4, child: Text('最多 4 台')),
                                  ],
                                  onChanged: busy
                                      ? null
                                      : (v) => setState(
                                          () => preflightParallelism = v!),
                                ),
                                const SizedBox(height: 12),
                                const Text(
                                    '仅对同一发布范围内已授权的不同主机并行预检，只读取状态。首次认证、同一主机的预检、发版和回退仍串行执行。'),
                                if (minutes == 0) ...[
                                  const SizedBox(height: 8),
                                  Text('每次连接都验证时，预检始终串行。并行数会保留，启用会话缓存后生效。',
                                      style: TextStyle(color: scheme.primary)),
                                ],
                              ]),
                              storageSection(scheme),
                              section(
                                  Icons.system_update_alt_rounded, '应用与更新', [
                                const Text('ReleaseDeck   ·   $buildLabel',
                                    style:
                                        TextStyle(fontWeight: FontWeight.w600)),
                                SwitchListTile.adaptive(
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('启动时自动检查更新'),
                                    subtitle: Text(widget.updates.mac.supported
                                        ? '每天最多一次，向 GitHub 查询公开发行信息。'
                                        : '每天最多一次，仅向 GitHub 查询公开发行信息。不会自动安装。'),
                                    value: automatic,
                                    onChanged: busy
                                        ? null
                                        : (v) => setState(() {
                                              automatic = v;
                                              if (!v) {
                                                daily = false;
                                                onQuit = false;
                                              }
                                            })),
                                if (automatic)
                                  SwitchListTile.adaptive(
                                      contentPadding: EdgeInsets.zero,
                                      title: const Text('保持打开时每天复查'),
                                      subtitle: const Text(
                                          '仅在工作台前台空闲时查询。与启动检查共用 24 小时间隔，已下载的更新保留。'),
                                      value: daily,
                                      onChanged: busy
                                          ? null
                                          : (v) => setState(() => daily = v)),
                                if (automatic &&
                                    widget.updates.mac.supported &&
                                    (widget.updates.mac.trusted || onQuit))
                                  SwitchListTile.adaptive(
                                      contentPadding: EdgeInsets.zero,
                                      title: const Text('退出时自动安装 Mac 更新'),
                                      subtitle: Text(widget.updates.mac.active
                                          ? '本次更新已开始。要停止本次安装，请在下方取消更新。'
                                          : '自动检查发现新版本后下载并验签，正常退出时安装，不主动中断工作。保存后生效。'),
                                      value: onQuit,
                                      onChanged: busy ||
                                              (!onQuit &&
                                                  !widget.updates.mac.trusted)
                                          ? null
                                          : (v) => setState(() => onQuit = v)),
                                AnimatedBuilder(
                                    animation: widget.updates,
                                    builder: (context, _) {
                                      final at = (widget.updates.checkedAt ??
                                              widget.store.lastCheck)
                                          ?.toLocal();
                                      return Text(
                                          at == null
                                              ? '尚未检查'
                                              : '上次检查  ${at.toString().split(".").first}',
                                          style: TextStyle(
                                              color: scheme.onSurfaceVariant,
                                              fontSize: 13));
                                    }),
                                const Divider(height: 28),
                                UpdatePanel(
                                    controller: widget.updates,
                                    canInstall: () =>
                                        mounted &&
                                        !saving &&
                                        ModalRoute.of(context)?.isCurrent ==
                                            true),
                              ]),
                              section(Icons.devices_outlined, '设备与终端', [
                                DropdownButtonFormField<int>(
                                  key: const ValueKey('settings.terminalSize'),
                                  isExpanded: true,
                                  decoration: const InputDecoration(
                                      labelText: '远程终端字号'),
                                  value: terminalFontSize,
                                  items: [
                                    for (final n in terminalFontSizes)
                                      DropdownMenuItem(
                                          value: n, child: Text('$n px'))
                                  ],
                                  onChanged: busy
                                      ? null
                                      : (v) =>
                                          setState(() => terminalFontSize = v!),
                                ),
                                const SizedBox(height: 8),
                                SwitchListTile.adaptive(
                                    key: const ValueKey(
                                        'settings.showHiddenRemote'),
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('默认显示远程隐藏项'),
                                    subtitle: const Text(
                                        '仅影响新 SFTP 会话的文件列表。关闭后默认隐藏名称以点开头的条目，不更改文件或权限。'),
                                    value: showHiddenRemote,
                                    onChanged: busy
                                        ? null
                                        : (v) => setState(
                                            () => showHiddenRemote = v)),
                                const SizedBox(height: 16),
                                OutlinedButton.icon(
                                    key: const ValueKey('settings.exchange'),
                                    onPressed: busy ? null : exchange,
                                    icon: const Icon(Icons.import_export),
                                    label: const Text('项目配置导入与导出')),
                                const SizedBox(height: 8),
                                const Text('迁移只添加新项目，不复制认证信息和主机信任。导入后立即生效。'),
                                const Divider(height: 28),
                                CoreDiagnostic(enabled: !busy),
                              ])
                            ]))))));
  }
}
