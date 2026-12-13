import 'dart:async';

import 'package:flutter/material.dart';

import 'deck.dart';
import 'project_plan_view.dart';
import 'project_release.dart' show releaseFailure;
import 'release_manifest.dart';
import 'release_scope.dart';

Future<ReleaseBundle?> splitRelease(BuildContext context, ReleaseScope scope) =>
    Navigator.of(context).push<ReleaseBundle>(MaterialPageRoute(
        fullscreenDialog: true, builder: (_) => _SplitPage(scope)));

class _SplitPage extends StatefulWidget {
  const _SplitPage(this.scope);
  final ReleaseScope scope;
  @override
  State<_SplitPage> createState() => _SplitPageState();
}

class _SplitPageState extends State<_SplitPage> {
  ReleaseScope get scope => widget.scope;
  late ReleaseChoice choice = scope.select({});
  final search = TextEditingController();
  final versionText = TextEditingController();
  final scroll = ScrollController();
  final review = ScrollController();
  final selected = <String>{};
  String version = '';
  bool acknowledged = false;
  String? error;
  Completer<void>? stop;
  int copied = 0;
  bool get busy => stop != null;
  ColorScheme get colors => Theme.of(context).colorScheme;
  String? get versionIssue => version == scope.original.version
      ? '请使用与原包不同的新项目版本'
      : versionError(version);
  bool get ready =>
      !busy &&
      choice.problems.isEmpty &&
      versionIssue == null &&
      (choice.dependents.isEmpty || acknowledged);

  @override
  void dispose() {
    _cancel();
    scroll.dispose();
    review.dispose();
    search.dispose();
    versionText.dispose();
    super.dispose();
  }

  void _cancel() {
    final signal = stop;
    if (signal != null && !signal.isCompleted) signal.complete();
  }

  void _choose(String name) {
    if (busy) return;
    setState(() {
      if (!selected.remove(name)) selected.add(name);
      choice = scope.select(selected);
      acknowledged = false;
      error = null;
    });
    if (review.hasClients) review.jumpTo(0);
  }

  Future<void> _create() async {
    if (!ready) return;
    FocusScope.of(context).unfocus();
    final signal = Completer<void>();
    final clock = Stopwatch()..start();
    final total = choice.bytes;
    setState(() {
      stop = signal;
      error = null;
      copied = 0;
    });
    try {
      final result = await choice.create(version,
          acknowledgeDependents: acknowledged,
          cancel: signal.future, onCopied: (n) {
        if (!mounted ||
            signal.isCompleted ||
            (clock.elapsedMilliseconds < 100 && n != total)) return;
        clock.reset();
        setState(() => copied = n);
      });
      if (!mounted ||
          signal.isCompleted ||
          ModalRoute.of(context)?.isCurrent != true) {
        await result.close();
        throw const FormatException('已取消生成，原包保留。');
      }
      Navigator.pop(context, result);
    } catch (e) {
      if (mounted) {
        setState(() {
          stop = null;
          error = signal.isCompleted ? '已取消生成，原包保留。' : releaseFailure(e);
        });
      }
    }
  }

  Widget _pick() {
    final query = search.text.trim().toLowerCase();
    final rows = scope.original.items.where((s) =>
        '${s.name} ${s.version} ${s.template}'.toLowerCase().contains(query));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text('原包服务   ${scope.original.items.length}',
          style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 6),
      Text('选择要发的服务。依赖自动加入，包含每项服务的全部实例。',
          style: TextStyle(color: colors.onSurfaceVariant)),
      if (scope.original.items.length > 6)
        Padding(
            padding: const EdgeInsets.only(top: 12),
            child: TextField(
                key: const ValueKey('split.search'),
                controller: search,
                enabled: !busy,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                    isDense: true,
                    hintText: '查找服务、版本或模板',
                    prefixIcon: const Icon(Icons.search, size: 18),
                    suffixIcon: query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清空搜索',
                            onPressed:
                                busy ? null : () => setState(search.clear),
                            icon: const Icon(Icons.close))))),
      const SizedBox(height: 12),
      if (rows.isEmpty) const Text('没有匹配项，已有选择会保留。'),
      for (final item in rows) _option(item),
    ]);
  }

  Widget _option(ReleaseItem item) {
    final explicit = selected.contains(item.name);
    final linked = !explicit && choice.items.contains(item);
    final issue = scope.issue(item.name);
    final detail = [
      item.version,
      item.template,
      '${scope.count(item.name)} 个实例'
    ].join('  ·  ');
    return Padding(
        padding: const EdgeInsets.only(bottom: 5),
        child: Material(
            color: explicit ? colors.primaryContainer : colors.surface,
            borderRadius: BorderRadius.circular(7),
            clipBehavior: Clip.antiAlias,
            child: CheckboxListTile(
              key: ValueKey('split.pick.${item.name}'),
              contentPadding:
                  const EdgeInsets.only(right: 12, left: 4, top: 3, bottom: 3),
              controlAffinity: ListTileControlAffinity.leading,
              value: linked ? null : explicit,
              tristate: true,
              onChanged: busy ? null : (_) => _choose(item.name),
              title: Text(item.name,
                  style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(detail),
                    if (linked)
                      Text('依赖已加入 · 点选可单独保留',
                          style: TextStyle(color: colors.primary)),
                    if (issue != null)
                      Text(issue, style: TextStyle(color: colors.error)),
                  ]),
            )));
  }

  Widget _step(int i, ReleaseItem item) {
    final direct = choice.roots.contains(item.name);
    return ExpansionTile(
        key: ValueKey('split.step.${item.name}'),
        shape: const Border(),
        collapsedShape: const Border(),
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: 8),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        title: Text('${i + 1}.  ${item.name}   ${item.version}',
            style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle:
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text([
            direct ? '已选' : '自动加入',
            '${scope.count(item.name)} 个实例',
            if (item.dependsOn.isNotEmpty) '依赖 ${item.dependsOn.join("、")}',
            if (item.compatibility.isNotEmpty) item.compatibility
          ].join('  ·  ')),
          if (item.allowedFrom.isNotEmpty) Text(item.upgradeSummary),
        ]),
        children: [
          if (item.allowedFrom.isNotEmpty) Text(item.upgradeDetails),
          Text(
              '${item.fileName}  ·  ${ProjectPlanTotals.formatSize(item.size)}'),
          SelectableText('SHA-256   ${item.sha256}'),
          for (final instance
              in scope.stage.services.where((s) => s.name == item.name))
            Text(
                '${instance.displayName}   ${instance.endpoint}   ${instance.root}'),
        ]);
  }

  Widget _preview() {
    final excluded =
        scope.original.items.where((item) => !choice.items.contains(item));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text('执行顺序', style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 6),
      Text('沿用原服务版本和 SHA-256。依赖也会发布，预检匹配的实例跳过。',
          style: TextStyle(color: colors.onSurfaceVariant)),
      if (choice.items.isNotEmpty) ...[
        for (final (i, item) in choice.ordered.indexed) _step(i, item),
        if (excluded.isNotEmpty)
          Text('不发布   ${excluded.map((s) => s.name).join("、")}',
              style: TextStyle(color: colors.onSurfaceVariant)),
      ],
      if (choice.problems.isNotEmpty)
        Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(choice.problems.join('\n'),
                style: TextStyle(
                    color:
                        choice.items.isEmpty ? colors.primary : colors.error))),
      if (choice.items.isNotEmpty && choice.problems.isEmpty) ...[
        const SizedBox(height: 16),
        TextField(
            key: const ValueKey('split.version'),
            controller: versionText,
            enabled: !busy,
            textInputAction: TextInputAction.done,
            decoration: InputDecoration(
                labelText: '新项目版本',
                hintText: '例如 2.4.1-web',
                errorMaxLines: 3,
                errorText: version.isEmpty ? null : versionIssue),
            onChanged: (v) => setState(() {
                  version = v;
                  acknowledged = false;
                  error = null;
                })),
        if (choice.dependents.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('可能受影响的下游   ${choice.dependents.map((s) => s.name).join("、")}',
              style:
                  TextStyle(color: colors.error, fontWeight: FontWeight.w600)),
          for (final item in choice.dependents)
            if (item.compatibility.isNotEmpty)
              Text('${item.name} · ${item.compatibility}'),
          CheckboxListTile(
              key: const ValueKey('split.ack'),
              value: acknowledged,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('我已核对这些下游服务保留现有版本时的兼容性'),
              onChanged: busy
                  ? null
                  : (v) => setState(() => acknowledged = v == true)),
        ],
        const SizedBox(height: 10),
        Text('只分析原包声明的依赖。请另行核对包外调用方。仅在本机生成，发布仍需预检和确认。',
            style: TextStyle(color: colors.onSurfaceVariant)),
      ],
    ]);
  }

  Widget _footer(bool wide) {
    final total = choice.bytes;
    final saving = copied == total
        ? '正在核对副本 SHA-256'
        : '正在生成副本   ${ProjectPlanTotals.formatSize(copied)}';
    final action = busy
        ? TextButton(
            onPressed: stop!.isCompleted ? null : () => setState(_cancel),
            child: Text(stop!.isCompleted ? '正在取消' : '取消生成'))
        : FilledButton.icon(
            key: const ValueKey('split.create'),
            onPressed: ready ? _create : null,
            icon: const Icon(Icons.layers_outlined, size: 18),
            label: const Text('生成并选用新包'));
    final summary = Text(
        busy
            ? saving
            : '${choice.items.length} 项服务  ·  ${choice.instances} 个实例  ·  ${ProjectPlanTotals.formatSize(total)}',
        style: const TextStyle(fontWeight: FontWeight.w600));
    return Material(
        color: colors.surface,
        child: Padding(
            padding:
                EdgeInsets.symmetric(horizontal: wide ? 24 : 12, vertical: 10),
            child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (error != null)
                    Semantics(
                        liveRegion: true,
                        child: Text(error!,
                            style: TextStyle(color: colors.error))),
                  if (busy)
                    LinearProgressIndicator(
                        value: copied == total ? null : copied / total),
                  if (wide)
                    Row(children: [Expanded(child: summary), action])
                  else ...[summary, const SizedBox(height: 6), action],
                ])));
  }

  Widget _header(bool wide) {
    final stage = scope.stage;
    final color = stage.protected ? colors.error : colors.onSurface;
    return Padding(
        padding: EdgeInsets.only(bottom: wide ? 16 : 10),
        child: Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('${scope.project.name}   /   ${scope.original.version}',
                  style: wide
                      ? Theme.of(context).textTheme.titleLarge
                      : Theme.of(context).textTheme.titleMedium),
              Row(mainAxisSize: MainAxisSize.min, children: [
                if (stage.protected) ...[
                  Icon(Icons.shield_outlined,
                      semanticLabel: '受保护环境', color: color, size: 18),
                  const SizedBox(width: 5),
                ],
                Flexible(
                    child: Text(stage.displayName,
                        style: TextStyle(
                            fontWeight: FontWeight.w600, color: color))),
              ]),
            ]));
  }

  Widget _layout(BuildContext context, BoxConstraints box) {
    final scale = MediaQuery.textScalerOf(context).scale(16);
    final wide = box.maxWidth >= 860 && scale <= 21 && box.maxHeight > 420;
    final sticky = box.maxHeight > 380 && scale <= 24 && box.maxWidth >= 330;
    // 长名称、高缩放或横屏键盘占用时，优先让完整目标可以滚动阅读。
    final pinHeader = wide ||
        (box.maxHeight > 500 &&
            scale <= 20 &&
            box.maxWidth >= 350 &&
            scope.stage.displayName.length +
                    scope.project.name.length +
                    scope.original.version.length <=
                34);
    final panel = Material(
        color: colors.surface,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
            padding: EdgeInsets.all(wide ? 20 : 14), child: _preview()));
    final header = _header(wide);
    final footer = _footer(wide);
    final body = wide
        ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
                flex: 4,
                child:
                    SingleChildScrollView(controller: scroll, child: _pick())),
            const SizedBox(width: 24),
            Expanded(
                flex: 6,
                child: SingleChildScrollView(controller: review, child: panel)),
          ])
        : SingleChildScrollView(
            controller: scroll,
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!pinHeader) header,
                  _pick(),
                  const SizedBox(height: 14),
                  panel,
                  if (!sticky) footer
                ]));
    return Column(children: [
      Expanded(
          child: Padding(
              padding: EdgeInsets.fromLTRB(
                  wide ? 24 : 12, wide ? 16 : 10, wide ? 24 : 12, 10),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (pinHeader) header,
                    Expanded(child: body),
                  ]))),
      if (sticky) footer,
    ]);
  }

  @override
  Widget build(BuildContext context) => PopScope(
      canPop: !busy,
      child: Scaffold(
          appBar: AppBar(
              title: const Text('按服务拆包'),
              automaticallyImplyLeading: false,
              leading: busy ? null : const CloseButton()),
          body: SafeArea(
              child: Center(
                  child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1160),
                      child: LayoutBuilder(builder: _layout))))));
}
