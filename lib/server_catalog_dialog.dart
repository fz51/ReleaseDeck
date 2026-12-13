import 'package:flutter/material.dart';
import 'server_connection.dart';

class ServerCatalogDialog extends StatefulWidget {
  const ServerCatalogDialog(
      {super.key, required this.catalog, required this.recent});
  final ServerCatalog catalog;
  final List<String> recent;
  @override
  State<ServerCatalogDialog> createState() => _ServerCatalogDialogState();
}

enum _Group { all, pinned, recent }

class _ServerCatalogDialogState extends State<ServerCatalogDialog> {
  late ServerCatalog catalog = widget.catalog;
  final query = TextEditingController();
  _Group group = _Group.all;
  bool saving = false;
  String? error;
  @override
  void dispose() {
    query.dispose();
    super.dispose();
  }

  Future<void> act(CatalogHost item, {bool toggle = false}) async {
    if (saving || error != null) return;
    setState(() => saving = true);
    try {
      final next =
          toggle ? await catalog.toggle(item) : await catalog.checked(item);
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (toggle) {
        setState(() {
          catalog = next;
          saving = false;
        });
      } else {
        Navigator.pop(context, item);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          saving = false;
          error = '主机记录已变化或保存失败，请关闭并重开主机簿。';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = catalog.search(query.text,
        pinnedOnly: group == _Group.pinned,
        recent: group == _Group.recent ? widget.recent : null);
    final theme = Theme.of(context);
    final blocked = saving || error != null;
    return Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        child: SizedBox(
            width: 640,
            height: 580,
            child: Padding(
                padding: const EdgeInsets.all(16),
                child: CustomScrollView(slivers: [
                  SliverToBoxAdapter(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                        Row(children: [
                          Expanded(
                              child: Text('主机簿',
                                  style: theme.textTheme.titleLarge)),
                          IconButton(
                              tooltip: '关闭主机簿',
                              onPressed:
                                  saving ? null : () => Navigator.pop(context),
                              icon: const Icon(Icons.close)),
                        ]),
                        Text('选择主机只在新标签打开，仍需手动连接。',
                            style: theme.textTheme.bodySmall),
                        const SizedBox(height: 12),
                        TextField(
                            key: const ValueKey('catalog.search'),
                            controller: query,
                            autofocus: true,
                            autocorrect: false,
                            enableSuggestions: false,
                            enableIMEPersonalizedLearning: false,
                            decoration: InputDecoration(
                                isDense: true,
                                prefixIcon: const Icon(Icons.search),
                                hintText: '主机、用户、项目或现场',
                                suffixIcon: query.text.isEmpty
                                    ? null
                                    : IconButton(
                                        tooltip: '清空搜索',
                                        icon: const Icon(Icons.clear),
                                        onPressed: () =>
                                            setState(query.clear))),
                            onChanged: (_) => setState(() {}),
                            onSubmitted: (_) {
                              if (rows.length == 1) act(rows.single);
                            }),
                        const SizedBox(height: 8),
                        Wrap(spacing: 6, children: [
                          for (final (value, name) in const [
                            (_Group.all, '全部'),
                            (_Group.pinned, '已置顶'),
                            (_Group.recent, '最近打开')
                          ])
                            ChoiceChip(
                                key: ValueKey('catalog.${value.name}'),
                                label: Text(name),
                                selected: group == value,
                                showCheckmark: false,
                                onSelected: blocked
                                    ? null
                                    : (_) => setState(() => group = value))
                        ]),
                        if (group == _Group.recent)
                          Text('仅列出本次从主机簿打开的最近 8 台，退出远程连接后清空。',
                              style: theme.textTheme.bodySmall),
                        if (error != null)
                          Text(error!,
                              style: TextStyle(color: theme.colorScheme.error)),
                        const Divider(),
                        if (rows.isEmpty)
                          Padding(
                              padding: const EdgeInsets.symmetric(vertical: 16),
                              child: Text(catalog.hosts.isEmpty
                                  ? '请先在会话页添加主机或配置项目服务。'
                                  : '没有匹配的主机')),
                      ])),
                  SliverList(
                      delegate: SliverChildBuilderDelegate((context, index) {
                    final row = rows[index];
                    final pinned = catalog.pinned(row);
                    final host = row.host;
                    return Row(key: ValueKey(row.binding), children: [
                      IconButton(
                          key: ValueKey('catalog.pin.${host.id}'),
                          tooltip: pinned ? '取消置顶' : '置顶主机',
                          onPressed:
                              blocked ? null : () => act(row, toggle: true),
                          icon: Icon(
                              pinned ? Icons.push_pin : Icons.push_pin_outlined,
                              color: pinned ? theme.colorScheme.primary : null,
                              size: 20)),
                      Expanded(
                          child: InkWell(
                              key: ValueKey('catalog.open.${host.id}'),
                              onTap: blocked ? null : () => act(row),
                              child: Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 12),
                                  child: Row(children: [
                                    Expanded(
                                        child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                          Text(host.name,
                                              style:
                                                  theme.textTheme.titleSmall),
                                          Text(host.service.endpoint),
                                          if (row.sources.isNotEmpty)
                                            Text(row.sources.join('  ·  '),
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style:
                                                    theme.textTheme.bodySmall),
                                        ])),
                                    const Tooltip(
                                        message: '在新标签打开',
                                        child:
                                            Icon(Icons.open_in_new, size: 18)),
                                  ]))))
                    ]);
                  }, childCount: rows.length))
                ]))));
  }
}
