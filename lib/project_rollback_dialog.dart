import 'package:flutter/material.dart' hide StepState;

import 'project_release.dart';

/// 只展示已核验的回退范围。调用方在写入前仍需以同一份审核结果复核全批。
Future<bool?> showProjectRollbackDialog(
    BuildContext context, ProjectRun run, ProjectRollbackReview review) {
  return showDialog<bool>(
      context: context,
      builder: (_) => _RollbackDialog(run: run, review: review));
}

class _RollbackDialog extends StatefulWidget {
  const _RollbackDialog({required this.run, required this.review});
  final ProjectRun run;
  final ProjectRollbackReview review;

  @override
  State<_RollbackDialog> createState() => _RollbackDialogState();
}

class _RollbackDialogState extends State<_RollbackDialog> {
  final _form = GlobalKey<FormState>();
  final _guard = FocusNode();

  @override
  void dispose() {
    _guard.dispose();
    super.dispose();
  }

  void _confirm() {
    if (ModalRoute.of(context)?.isCurrent != true) return;
    if (widget.run.stage.protected && _form.currentState?.validate() != true) {
      _guard.requestFocus();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final field = _form.currentContext;
        if (mounted && field != null) {
          Scrollable.ensureVisible(field, alignment: 0.5);
        }
      });
      return;
    }
    Navigator.pop(context, true);
  }

  String _verification(ProjectStep step) {
    final service = step.target.service;
    final checks = [
      if (service.unit.isNotEmpty) 'systemd 状态',
      if (service.healthUrl.isNotEmpty) 'HTTP 健康检查',
      if (service.verifyVersion) 'X-Release-Version',
    ];
    return checks.isEmpty ? '仅核实文件，未配置业务检查' : checks.join('、');
  }

  String _reason(ProjectStep step) => switch (step.state) {
        StepState.skipped => '版本和制品摘要一致，未切换',
        StepState.ready || StepState.waiting => '未执行发布',
        StepState.restored => '发布失败后已恢复',
        StepState.failed => '发布失败，未确认切换',
        _ => step.state.title,
      };

  Widget _target(ThemeData theme, ProjectStep step, int order) {
    final service = step.target.service;
    final muted = theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Padding(
        key: ValueKey('batch.rollback.target.${step.index}'),
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(order.toString().padLeft(2, '0'),
              style: theme.textTheme.titleSmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          const SizedBox(width: 12),
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    spacing: 14,
                    runSpacing: 2,
                    children: [
                      Text(step.label, style: theme.textTheme.titleSmall),
                      Text('${step.current} → ${step.before}',
                          style: theme.textTheme.titleSmall
                              ?.copyWith(color: theme.colorScheme.primary)),
                    ]),
                const SizedBox(height: 3),
                Wrap(spacing: 12, children: [
                  Text(service.endpoint, style: theme.textTheme.bodyMedium),
                  Text(service.root, style: theme.textTheme.bodyMedium),
                ]),
                const SizedBox(height: 3),
                Text('旧版制品 SHA-256  ${step.beforeSha}',
                    style: muted?.copyWith(fontFamily: 'monospace')),
                const SizedBox(height: 2),
                Text('回退后核验  ${_verification(step)}', style: muted),
                if (!step.healthy)
                  Text('当前运行状态  ${runtimeLabel(step.runtime)}',
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: theme.colorScheme.error)),
              ])),
        ]));
  }

  Widget _plan(ThemeData theme) {
    final run = widget.run;
    final targets = widget.review.targets;
    final included = targets.map((s) => s.index).toSet();
    final excluded =
        run.steps.where((s) => !included.contains(s.index)).toList();
    final muted = theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final identifier = muted?.copyWith(fontFamily: 'monospace');
    return SelectionArea(
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(
          '${run.project.name}  /  ${run.manifest.version}  ·  回退 ${targets.length} 个实例',
          style: theme.textTheme.titleMedium),
      const SizedBox(height: 6),
      Text('原任务  ${run.id}', style: identifier),
      Text('清单 SHA-256  ${run.manifest.digest}', style: identifier),
      const SizedBox(height: 12),
      Text('旧版文件已核实，实例未锁定。写入前将复核全批，按发布逆序逐台回退，异常时停止。',
          style: theme.textTheme.bodyMedium),
      Text('只恢复应用版本，不撤销数据库变更。', style: theme.textTheme.bodyMedium),
      const SizedBox(height: 16),
      Wrap(alignment: WrapAlignment.spaceBetween, spacing: 12, children: [
        Text('回退顺序', style: muted),
        Text('当前 → 旧版', style: muted),
      ]),
      for (final (index, step) in targets.indexed) ...[
        const Divider(height: 8),
        _target(theme, step, index + 1),
      ],
      if (excluded.isNotEmpty) ...[
        const Divider(height: 16),
        Text('本次不回退 · ${excluded.length} 个实例',
            style: theme.textTheme.titleSmall),
        for (final step in excluded)
          Padding(
              key: ValueKey('batch.rollback.excluded.${step.index}'),
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${step.label}  ·  ${_reason(step)}',
                        style: theme.textTheme.bodyMedium),
                    Text(
                        '${step.target.service.endpoint}  ${step.target.service.root}',
                        style: muted),
                  ])),
      ],
    ]));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final stage = widget.run.stage;
    final narrow = MediaQuery.sizeOf(context).width < 600;
    final pad = narrow ? 16.0 : 24.0;
    return AlertDialog(
        scrollable: true,
        insetPadding:
            EdgeInsets.symmetric(horizontal: narrow ? 10 : 32, vertical: 12),
        titlePadding: EdgeInsets.fromLTRB(pad, 18, pad, 0),
        title: Text('回退已切换实例 · ${stage.displayName}',
            style: theme.textTheme.titleLarge?.copyWith(
                fontSize: narrow ? 18 : 20, fontWeight: FontWeight.w600)),
        contentPadding: EdgeInsets.fromLTRB(pad, 10, pad, 12),
        content: SizedBox(
            width: 684,
            child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _plan(theme),
                  if (stage.protected) ...[
                    const SizedBox(height: 16),
                    Form(
                        key: _form,
                        child: TextFormField(
                            key: const ValueKey('batch.guard'),
                            focusNode: _guard,
                            autocorrect: false,
                            enableSuggestions: false,
                            textInputAction: TextInputAction.done,
                            decoration: InputDecoration(
                                labelText: '请输入「${stage.displayName}」确认'),
                            validator: (v) => v == stage.displayName
                                ? null
                                : stage.site.isEmpty
                                    ? '环境名不一致'
                                    : '环境或现场名不一致')),
                  ],
                ])),
        actionsPadding: EdgeInsets.fromLTRB(pad, 0, pad, 14),
        actions: [
          TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context),
              child: const Text('取消')),
          FilledButton(
              key: const ValueKey('batch.confirm'),
              onPressed: widget.review.targets.isEmpty ? null : _confirm,
              child: const Text('确认回退')),
        ]);
  }
}
