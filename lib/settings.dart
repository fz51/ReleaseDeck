import 'package:flutter/material.dart';

import 'deck.dart';
import 'preferences.dart';
import 'update_panel.dart';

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
  late int minutes = widget.initial.sessionMinutes;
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
    project =
        widget.deck.projects.where((p) => p.name == v.project).firstOrNull;
    stage = project?.stages.where((s) => s.name == v.stage).firstOrNull;
    service = stage?.services.where((s) => s.name == v.service).firstOrNull;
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
    final value = Preferences(
        theme: theme,
        autoCheck: automatic,
        sessionMinutes: minutes,
        project: project?.name ?? '',
        stage: stage?.name ?? '',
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
      void Function(T?) change) {
    return DropdownButtonFormField<T>(
        key: ValueKey((label, value)),
        decoration: InputDecoration(labelText: label),
        isExpanded: true,
        value: value,
        items: [
          const DropdownMenuItem(value: null, child: Text('按列表顺序')),
          for (final item in items)
            DropdownMenuItem(
                value: item,
                child: Text(name(item), overflow: TextOverflow.ellipsis))
        ],
        onChanged:
            busy || items.isEmpty ? null : (v) => setState(() => change(v)));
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
                              ]),
                              section(Icons.space_dashboard_outlined, '启动时打开', [
                                if (widget.deck.projects.isEmpty)
                                  const Text('新建项目后，可指定启动时打开的项目、环境和服务。')
                                else ...[
                                  pick<Project>('默认项目', widget.deck.projects,
                                      project, (v) => v.name, (v) {
                                    project = v;
                                    stage = null;
                                    service = null;
                                  }),
                                  const SizedBox(height: 16),
                                  pick<Stage>('默认环境', project?.stages ?? [],
                                      stage, (v) => v.name, (v) {
                                    stage = v;
                                    service = null;
                                  }),
                                  const SizedBox(height: 16),
                                  pick<Service>(
                                      '默认服务',
                                      stage?.services ?? [],
                                      service,
                                      (v) => v.name,
                                      (v) => service = v),
                                  const SizedBox(height: 12),
                                  const Text('下次启动生效。不会自动连接主机或执行发布。'),
                                ]
                              ]),
                              section(Icons.key_outlined, '登录会话', [
                                DropdownButtonFormField<int>(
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
                              ]),
                              section(
                                  Icons.system_update_alt_rounded, '应用与更新', [
                                const Text('ReleaseDeck   ·   $buildLabel',
                                    style:
                                        TextStyle(fontWeight: FontWeight.w600)),
                                SwitchListTile.adaptive(
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('启动时自动检查更新'),
                                    subtitle: const Text(
                                        '每天最多一次，仅向 GitHub 查询公开发行信息。不会自动安装。'),
                                    value: automatic,
                                    onChanged: busy
                                        ? null
                                        : (v) => setState(() => automatic = v)),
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
                              ])
                            ]))))));
  }
}
