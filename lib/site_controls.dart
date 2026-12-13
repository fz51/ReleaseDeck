import 'package:flutter/material.dart';

import 'deck.dart';

/// 每个环境只出现一次；切换环境时尽量保持同一个客户现场。
Iterable<Stage> environmentChoices(Project project, Stage selected) sync* {
  final groups = <String, List<Stage>>{};
  for (final stage in project.stages) {
    (groups[stage.environmentId] ??= []).add(stage);
  }
  for (final group in groups.values) {
    yield group.where((e) => e.id == selected.id).firstOrNull ??
        group.where((e) => e.siteId == selected.siteId).firstOrNull ??
        group.first;
  }
}

List<Stage> sitesIn(Project p, Stage s) =>
    p.stages.where((e) => e.environmentId == s.environmentId).toList();

class SiteSelector extends StatelessWidget {
  const SiteSelector(
      {super.key,
      required this.project,
      required this.stage,
      required this.onSelect});
  final Project project;
  final Stage stage;
  final ValueChanged<Stage>? onSelect;

  @override
  Widget build(BuildContext context) {
    final choices = sitesIn(project, stage);
    String title(Stage s) => s.site.isEmpty ? '默认现场' : s.site;
    final label = title(stage);
    final c = Theme.of(context).colorScheme;
    // 按部署范围 ID 选择，重名环境、现场改名都不能改变其绑定。
    return PopupMenuButton<String>(
        key: const ValueKey('site.select'),
        tooltip: '切换客户现场',
        enabled: onSelect != null,
        initialValue: stage.id,
        onSelected: (id) {
          if (id != stage.id) {
            onSelect?.call(choices.singleWhere((e) => e.id == id));
          }
        },
        itemBuilder: (context) => [
              for (final choice in choices)
                PopupMenuItem<String>(
                    value: choice.id,
                    child: Row(children: [
                      Expanded(child: Text(title(choice))),
                      const SizedBox(width: 8),
                      Text('${choice.services.length} 实例',
                          style: Theme.of(context).textTheme.bodySmall),
                    ])),
            ],
        child: Container(
            constraints: const BoxConstraints(maxWidth: 260, minHeight: 40),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
                color: c.primaryContainer.withOpacity(.6),
                borderRadius: BorderRadius.circular(6)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.location_on_outlined, size: 18, color: c.primary),
              const SizedBox(width: 5),
              Flexible(
                  child: Text(label,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: c.onSurface, fontWeight: FontWeight.w600))),
              const Icon(Icons.arrow_drop_down, size: 20),
            ])));
  }
}

/// 所有更改只作用于还没有写入本机的项目副本，等待调用方保存成功。
Future<Project?> siteDialog(BuildContext context, Project project, Stage stage,
    {required bool add}) {
  final key = GlobalKey<FormState>();
  var value = add ? '' : stage.site;
  final shared = stage.siteId.isNotEmpty &&
      project.stages.where((e) => e.siteId == stage.siteId).length > 1;
  Project? change;
  return showDialog<Project>(
      context: context,
      builder: (ctx) {
        void submit() {
          if (key.currentState!.validate()) Navigator.pop(ctx, change);
        }

        return AlertDialog(
            title: Text(add ? '添加客户现场' : '客户现场'),
            scrollable: true,
            content: SizedBox(
                width: 420,
                child: Form(
                    key: key,
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('${project.name} / ${stage.name}',
                              style: Theme.of(ctx).textTheme.titleMedium),
                          const SizedBox(height: 12),
                          Text(add
                              ? '新现场从空实例列表开始，沿用本环境的操作保护。已有实例不会移动。创建后本机配置升级为多现场格式，旧客户端无法读取，请先备份。'
                              : shared
                                  ? '本次改名会同步更新该客户在其他环境的现场名称，原部署目录和标识保留。'
                                  : '只修改显示名称，不改变现有服务器绑定。'),
                          if (add &&
                              sitesIn(project, stage)
                                  .every((e) => e.site.isEmpty))
                            const Text('原有实例保留在默认现场，可随后为其命名。'),
                          const SizedBox(height: 16),
                          TextFormField(
                              key: const ValueKey('site.name'),
                              initialValue: value,
                              autofocus: true,
                              maxLength: 48,
                              decoration: const InputDecoration(
                                  labelText: '现场名称', hintText: '例如 深圳门店'),
                              onChanged: (v) => value = v.trim(),
                              onFieldSubmitted: (_) => submit(),
                              validator: (_) {
                                try {
                                  change = add
                                      ? project.withAdditionalSite(stage, value)
                                      : project.withSiteName(stage, value);
                                  return null;
                                } on FormatException catch (e) {
                                  return e.message;
                                }
                              }),
                        ]))),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
              FilledButton(
                  key: const ValueKey('site.save'),
                  onPressed: submit,
                  child: Text(add ? '创建现场' : '保存')),
            ]);
      });
}
