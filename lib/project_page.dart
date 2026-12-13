import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart' hide StepState;
import 'package:flutter/services.dart';

import 'activity.dart';
import 'auth.dart';
import 'bundle_copy_panel.dart';
import 'deck.dart';
import 'manifest_editor.dart';
import 'offline_plan.dart';
import 'project_release.dart';
import 'project_rollback_dialog.dart';
import 'project_overview.dart';
import 'project_task_history.dart';
import 'project_task_history_page.dart';
import 'release_library.dart';
import 'project_plan_view.dart';
import 'library_page.dart';
import 'server_workspace.dart';
import 'release_manifest.dart';
import 'release_revision.dart';
import 'release_scope.dart';
import 'release_scope_page.dart';
import 'transport.dart';
import 'site_controls.dart';
import 'service_form.dart';

class ProjectPage extends StatefulWidget {
  const ProjectPage(
      {super.key,
      required this.project,
      required this.stage,
      required this.store,
      required this.transport,
      this.initialBundle,
      this.onScope,
      this.library});
  final Project project;
  final Stage stage;
  final void Function(Stage, Service?)? onScope;
  final DeckStore store;
  final SshTransport transport;
  final ReleaseBundle? initialBundle;
  final ReleaseLibrary? library;
  @override
  State<ProjectPage> createState() => _ProjectPageState();
}

class _ProjectPageState extends State<ProjectPage> with WidgetsBindingObserver {
  late Project project = widget.project;
  late Stage stage = widget.stage;
  late ReleaseBundle? bundle = widget.initialBundle;
  (ReleaseBundle, String)? _splitSource;
  late final library = widget.library ?? ReleaseLibrary();
  late final link = ProjectLink(
      store: widget.store,
      transport: widget.transport,
      auth: (s) async => mounted ? askAuth(context, s) : null,
      confirm: (s, fp) async => mounted && await confirmPin(context, s, fp));
  ProjectRun? task;
  ProjectTaskHistoryStore? _taskHistoryStore;
  String? _historyNotice;
  bool _historyOpen = false;
  String? error, operation;
  BundleCopyProgress? _copy;
  bool _confirming = false, _onlyFailures = false;
  final _search = TextEditingController();
  bool _changesOnly = false, _tools = false;
  void clearView() {
    _onlyFailures = false;
    _changesOnly = false;
    _search.clear();
  }

  String source = '本次选择';
  bool get busy => operation != null;
  final Map<String, String> observations = {};
  final Map<String, Json> logs = {};
  ColorScheme get colors => Theme.of(context).colorScheme;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initTaskHistory());
    if (bundle != null) prepare();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) link.clear();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);

    _copy?.dispose();
    _search.dispose();
    link.dispose();
    unawaited(bundle?.close());
    unawaited(_splitSource?.$1.close());
    super.dispose();
  }

  Future<void> _initTaskHistory() async {
    try {
      final store = await ProjectTaskHistoryStore.open();
      if (mounted) setState(() => _taskHistoryStore = store);
    } catch (_) {
      if (mounted) setState(() => _historyNotice = '本机观察记录暂不可用；原任务仍须按原请求核对。');
    }
  }

  // 只有明确的原任务查询/执行尝试收尾才记录观察。导出或浏览不会刷新观察时间。
  Future<void> _observeTask(
      ProjectRun run, Future<void> Function() action) async {
    ProjectTaskHistoryStore? history;
    Map<String, String?>? trustAtStart;
    try {
      history = _taskHistoryStore ??= await ProjectTaskHistoryStore.open();
      trustAtStart = await history.begin(run, widget.store);
    } catch (_) {
      if (mounted) _historyNotice = '本机观察不可用；实际结果请按原任务核对。';
    }
    try {
      await action();
    } finally {
      if (run.started &&
          !run.active &&
          history != null &&
          trustAtStart != null) {
        try {
          await history.capture(run, widget.store, trustAtStart: trustAtStart);
        } catch (_) {
          if (mounted) _historyNotice = '本机观察未保存；实际结果请按原任务重新核对。';
        }
      }
    }
  }

  Future<void> openTaskHistory() async {
    if (busy || _historyOpen) return;
    _historyOpen = true;
    try {
      final picked = await showProjectTaskHistory(context,
          project: project, store: widget.store, link: link);
      if (!mounted || picked == null) return;
      await work('打开原任务', () async {
        ProjectRecord check() {
          final row = liveProjectTask(
              widget.store,
              project,
              picked.record.id,
              picked.stage.id,
              picked.record.plan,
              picked.record.manifest.digest);
          if (row == null ||
              row.encode() != picked.record.encode() ||
              _taskHistoryStore?.allows(row) != true) {
            throw const FormatException('原任务、范围或项目配置已变化，请重新打开任务记录。');
          }
          return row;
        }

        var row = check();
        if (picked.reopen) {
          final matches = (await library.entries(project))
              .where(
                  (e) => !e.missing && e.manifest.digest == row.manifest.digest)
              .toList();
          if (matches.length != 1) {
            throw const FormatException('本机版本库缺少原包，请先导入相同清单。');
          }
          final opened = await _readEntry(matches.single);
          try {
            row = check();
          } catch (_) {
            await opened.close();
            rethrow;
          }
          if (!mounted) {
            await opened.close();
            return;
          }
          _switch(picked.stage);
          await adopt(opened, '原任务项目包');
        } else {
          _switch(picked.stage);
        }
        await recover(record: row);
      });
    } catch (_) {
      if (mounted) note('任务记录暂不可用，请核对本机配置和原任务。');
    } finally {
      _historyOpen = false;
    }
  }

  void refresh() {
    if (mounted) setState(() {});
  }

  void note(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> work(String label, Future<void> Function() fn) async {
    if (busy) return;
    setState(() {
      operation = label;
      clearView();
      error = null;
    });
    try {
      await fn();
    } catch (e) {
      error = releaseFailure(e);
    } finally {
      operation = null;
      refresh();
    }
  }

  void prepare() {
    clearView();
    _tools = false;
    task = null;
    error = null;
    logs.clear();
    if (bundle != null) {
      try {
        task = ProjectRun(
            project: project,
            stage: stage,
            manifest: bundle!.manifest,
            files: bundle!.files,
            link: link,
            changed: refresh);
      } catch (e) {
        error = releaseFailure(e);
      }
    }
  }

  Future<void> adopt(ReleaseBundle? value, String origin) async {
    if (value == null) return;
    if (!mounted) {
      await value.close();
      return;
    }
    final old = bundle;
    final held = _splitSource?.$1;
    _splitSource = null;
    bundle = value;
    source = origin;
    prepare();
    await Future.wait([
      if (old != null && old != value) old.close(),
      if (held != null && held != value) held.close(),
    ]);
  }

  bool get _canSplit =>
      _splitSource == null &&
      bundle != null &&
      bundle!.manifest.items.length > 1 &&
      bundle!.manifest.projectId == project.id &&
      stage.services.isNotEmpty &&
      (task == null ||
          !task!.started && task!.manifest.digest == bundle!.manifest.digest);

  Future<void> _split() async {
    if (!_canSplit) return;
    final original = bundle!;
    final before = task;
    final scope = await ReleaseScope.load(original, project, stage);
    if (!mounted) return;
    final next = await splitRelease(context, scope);
    if (next == null) {
      if (mounted && task == null) prepare();
      return;
    }
    try {
      if (!mounted) return;
      final stored =
          widget.store.load().projects.where((p) => p.id == project.id);
      if (!_canSplit ||
          original != bundle ||
          before != task ||
          stage != scope.stage ||
          stored.length != 1 ||
          jsonEncode(stored.single) != jsonEncode(project)) {
        throw const FormatException('项目或目标已变化，未选用新包。请返回工作台重新打开。');
      }
      // 保留一份原包以便直接换回。两个方向都不继承预检、凭据或任务编号。
      link.clear();
      observations.clear();
      _splitSource = (original, source);
      bundle = next;
      source = '从 ${original.manifest.version} 按服务拆包';
      prepare();
    } finally {
      if (bundle != next) await next.close();
    }
  }

  Future<void> _restoreSource() async {
    final previous = _splitSource;
    if (previous == null || task?.started == true) return;
    link.clear();
    observations.clear();
    await adopt(previous.$1, previous.$2);
  }

  Future<void> revise() async {
    final original = bundle;
    final current = task;
    if (original == null ||
        current == null ||
        original.manifest.digest != current.manifest.digest) return;
    if (current.resumeCode != null) return;
    final base = ReleaseRevision(original, project, stage);
    final next =
        await createProjectRelease(context, project, stage, revision: base);
    if (next == null) return;
    link.clear();
    observations.clear();
    await adopt(next, '基于 ${original.manifest.version} 创建');
  }

  // 取消只影响当前本机复制，不影响原任务、预检或已经保存的包。
  Future<T> _copying<T>(String label, ReleaseManifest manifest,
      Future<T> Function(BundleCopyProgress progress) action) async {
    if (!mounted || _copy != null) throw const FormatException('操作已取消');
    final progress = BundleCopyProgress(label, manifest.payloadBytes);
    setState(() => _copy = progress);
    try {
      return await action(progress);
    } finally {
      if (mounted) {
        setState(() => _copy = null);
        progress.dispose();
      }
    }
  }

  Future<ReleaseBundle> _readEntry(LibraryEntry entry) => _copying(
      '正在从版本库提取项目包',
      entry.manifest,
      (p) => library.open(entry, cancel: p.cancelled, onCopied: p.update));

  Future<void> openLibrary() async {
    final entry = await showReleaseLibrary(context,
        library: library, project: project, current: bundle?.manifest);
    // 版本库报告用于选择。取包时仍逐字节独立复验，不能复用之前的核验结果。
    if (!mounted || entry == null) return;
    await adopt(await _readEntry(entry), '本机版本库');
  }

  Future<void> recover({ProjectRecord? record}) async {
    if (record != null) {
      final history =
          _taskHistoryStore ??= await ProjectTaskHistoryStore.open();
      if (!mounted) return;
      final live = liveProjectTask(widget.store, project, record.id, stage.id,
          record.plan, record.manifest.digest);
      if (record.stageId != stage.id ||
          live == null ||
          live.encode() != record.encode() ||
          !history.allows(live)) {
        throw const FormatException('原任务已变化、存在冲突或已被清理，请重新选择。');
      }
      record = live;
    }
    if (!mounted) return;
    final m = record?.manifest ?? bundle?.manifest;
    if (m == null) {
      note('请先导入同一项目包，再粘贴任务编号。');
      return;
    }
    String? id = record?.id;
    String? plan = record?.plan;
    String? resumeCode;
    if (id == null) {
      var raw = '';
      final value = await showDialog<String>(
          context: context,
          builder: (c) => AlertDialog(
                  title: const Text('从其他设备核对任务'),
                  scrollable: true,
                  content: Column(mainAxisSize: MainAxisSize.min, children: [
                    const Text(
                        '导入同一项目包并选择原环境。本机需独立授权。任务编号和核对码只查记录，接力码会额外预检全部实例，确认后才继续。'),
                    TextField(
                        key: const ValueKey('batch.code'),
                        autofocus: true,
                        maxLength: 256,
                        onChanged: (v) => raw = v.trim(),
                        decoration:
                            const InputDecoration(labelText: '任务编号、核对码或接力码')),
                  ]),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(c),
                        child: const Text('取消')),
                    FilledButton(
                        onPressed: () => Navigator.pop(c, raw),
                        child: const Text('核对'))
                  ]));
      if (value == null || !mounted) return;
      final tokens = value.split('.');
      if (tokens.length > 2 && tokens.length != 4) {
        throw const FormatException('任务编号或接力码无效');
      }
      id = tokens.first;
      plan = tokens.length >= 2 ? tokens[1] : null;
      if (tokens.length == 4) resumeCode = value;
    }
    final run = ProjectRun(
        project: project,
        stage: stage,
        manifest: m,
        files: resumeCode == null ? const {} : bundle!.files,
        id: id,
        expectedPlan: plan,
        link: link,
        changed: refresh);
    task = run;
    logs.clear();
    observations.clear();
    if (resumeCode != null) {
      await _observeTask(run, () => run.preflightResume(resumeCode!));
      return;
    }
    await _observeTask(run, run.reconcile);
    if (run.steps.every((s) => s.state == StepState.absent)) {
      error = '所有目标均无此批次记录。请核对任务编号、现场、目标和项目包。';
    }
  }

  Future<void> checkRemaining(ProjectRun previous) async {
    if (!previous.mayRecover || task != previous) return;
    final digest = previous.manifest.digest;
    // 只接受同一份清单。不能按显示版本号选包，也不能静默丢弃另一个正在编辑的包。
    if (bundle != null && bundle!.manifest.digest != digest) {
      throw const FormatException('已打开其他项目包。请打开原包，再从近期任务核对本批次。');
    }
    if (bundle == null) {
      final matches = (await library.entries(project))
          .where((e) => !e.missing && e.manifest.digest == digest);
      if (matches.length != 1) {
        throw FormatException(
            '本地版本库缺少原包 ${previous.manifest.version}。请导入相同清单，再从近期任务核对。');
      }
      final opened = await _readEntry(matches.single);
      if (!mounted || task != previous) {
        await opened.close();
        return;
      }
      bundle = opened;
      source = '本地版本库';
    }
    final run = ProjectRun(
        project: project,
        stage: stage,
        manifest: previous.manifest,
        files: bundle!.files,
        id: previous.id,
        expectedPlan: previous.plan,
        link: link,
        changed: refresh);
    task = run;
    logs.clear();
    observations.clear();
    await _observeTask(run, run.preflightRecovery);
  }

  void _switch(Stage selected, [Service? service]) {
    widget.onScope?.call(selected, service);
    if (selected.id == stage.id) return;
    setState(() {
      if (selected.siteId != stage.siteId) link.clear();
      stage = selected;
      observations.clear();
      prepare();
    });
  }

  Future<void> _saveProject(Deck snapshot, Project next, String selected,
      {Service? service}) async {
    final latest = widget.store.load();
    if (jsonEncode(snapshot.projects) != jsonEncode(latest.projects)) {
      throw const FormatException('项目配置已变化。请返回工作台重新打开后再操作。');
    }
    final projects = [...latest.projects];
    final i = projects.indexWhere((p) => p.id == next.id);
    if (i < 0) throw const FormatException('项目已移除');
    projects[i] = next;
    await widget.store.save(latest.withProjects(projects));
    if (!mounted) return;
    project = next;
    final scope = next.stages.singleWhere((e) => e.id == selected);
    if (stage.siteId != scope.siteId) link.clear();
    stage = scope;
    observations.clear();
    widget.onScope?.call(stage, service);
    prepare();
  }

  Future<void> editSite({bool add = false}) async {
    final snapshot = widget.store.load();
    final current = snapshot.projects.singleWhere((p) => p.id == project.id);
    final original = current.stages.singleWhere((s) => s.id == stage.id);
    final next = await siteDialog(context, current, original, add: add);
    if (!mounted || next == null) return;
    await _saveProject(snapshot, next, add ? next.stages.last.id : stage.id);
  }

  Future<void> addInstance() async {
    final snapshot = widget.store.load();
    final current = snapshot.projects.singleWhere((p) => p.id == project.id);
    final original = current.stages.singleWhere((s) => s.id == stage.id);
    final service = await editService(context, snapshot, original);
    if (service == null || !mounted) return;
    final next = current.withStages([
      for (final e in current.stages)
        e.id == original.id ? e.withServices([...e.services, service]) : e
    ]);
    await _saveProject(snapshot, next, stage.id, service: service);
  }

  Future<void> overview() async {
    if (busy) return;
    link.clear();
    var visitedRemote = false;
    final selected = await Navigator.of(context).push<Stage>(MaterialPageRoute(
        builder: (_) => ProjectOverview(
            onRemote: () => visitedRemote = true,
            project: project,
            link: link,
            manifest: bundle?.manifest)));
    if (!mounted) return;
    link.clear();
    if (visitedRemote) {
      logs.clear();
      observations.clear();
    }
    if (selected != null && selected.id != stage.id) {
      _switch(selected);
    } else if (task?.started != true) {
      // 跨环境查询结束后，不保留进入总览前的预检资格。
      setState(prepare);
    } else if (visitedRemote) {
      final run = task!;
      await work('重新核对原任务', () => _observeTask(run, run.reconcile));
    }
  }

  Future<void> inspect() async {
    observations.clear();
    for (final service in stage.services) {
      if (!mounted) return;
      final t = Target(project, stage, service);
      observations[t.identity] = '正在查询';
      refresh();
      try {
        final lookup = link.pending(t);
        final snap =
            await link.send(t, t.command('status', lookupRequestId: lookup));
        observations[t.identity] = lookup != null
            ? '本机请求待核对，请回到工作台处理'
            : snap['ok'] != true ||
                    snap['pending'] == true ||
                    snap['busy'] == true
                ? snap['error'] ?? '等待核对'
                : snap['current'] == ''
                    ? '尚未发布'
                    : '${snap['current']}  ·  ${runtimeLabel(snap['runtime'])}';
      } catch (e) {
        observations[t.identity] = releaseFailure(e);
      }
      refresh();
    }
  }

  Future<void> readLogs(Target t) => work('读取实例日志', () async {
        final snap = await link.send(t, t.command('logs'));
        if (snap['logs'] is! String) {
          throw TransportFailure(snap['error'] ?? '日志不可用');
        }
        logs[t.identity] = snap;
      });

  Future<void> undoBatch(ProjectRun run) async {
    ProjectRollbackReview? snapshot;
    await _observeTask(run, () async {
      snapshot = await run.reviewRollback();
    });
    final review = snapshot;
    if (!mounted || review == null || task != run || run.stopping) return;
    setState(() => _confirming = true);
    bool? confirmed;
    try {
      confirmed = await showProjectRollbackDialog(context, run, review);
    } finally {
      _confirming = false;
      if (mounted) refresh();
    }
    if (confirmed != true || !mounted || task != run) return;
    observations.clear();
    logs.clear();
    await _observeTask(run, () => run.rollback(approved: review));
  }

  Future<void> execute(ProjectRun run, {bool resume = false}) async {
    final steps = run.steps.where((s) => s.state == StepState.ready);
    final recovery = run.canRecover;
    final title = recovery
        ? '续发剩余实例'
        : resume
            ? '接力发布'
            : '发布项目';
    final form = GlobalKey<FormState>();
    // 保护弹窗仍锁定页面，确认之前不显示正在发布的进度。
    _confirming = true;
    final bool? yes;
    try {
      yes = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
                  title: Text('$title · ${stage.displayName}'),
                  scrollable: true,
                  content: SizedBox(
                      width: 490,
                      child: Form(
                          key: form,
                          child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                    '${project.name}  /  ${run.manifest.version}  ·  ${steps.length} 个实例',
                                    style: Theme.of(c).textTheme.titleMedium),
                                const SizedBox(height: 8),
                                SelectableText(
                                    '清单 SHA-256  ${run.manifest.digest}',
                                    style: Theme.of(c)
                                        .textTheme
                                        .bodySmall
                                        ?.copyWith(
                                            color: colors.onSurfaceVariant,
                                            height: 1.45)),
                                if (resume || recovery) ...[
                                  const SizedBox(height: 4),
                                  SelectableText('原任务  ${run.id}',
                                      style: Theme.of(c)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(
                                              color: colors.onSurfaceVariant,
                                              height: 1.45)),
                                  const SizedBox(height: 12),
                                  Text(recovery
                                      ? '已核实前 ${run.steps.length - steps.length} 个实例。将再次复查原任务，按原请求编号只发布下列剩余实例。'
                                      : '已核实前 ${run.steps.length - steps.length} 个实例。只发布下列剩余实例，本次停止后无法再次接力。'),
                                ],
                                if (run.storageReserveBytes > 0) ...[
                                  const SizedBox(height: 10),
                                  Text(
                                      '每卷最低余量  ${ProjectPlanTotals.formatSize(run.storageReserveBytes)}。上传前将再次检查，空间不足则停止。'),
                                ],
                                const Divider(height: 24),
                                for (final s in steps) ...[
                                  Text(
                                      '${s.label}   ${s.item.versionChange(s.current.isEmpty ? "首次部署" : s.current)}',
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w600)),
                                  Text(
                                      '${s.target.service.endpoint}  ${s.target.service.root}'),
                                  if (s.target.service.verifyVersion)
                                    const Text(
                                        '将核对 X-Release-Version，首次成功启用后旧客户端不能管理该目录。'),
                                  if (s.target.service.healthUrl.isEmpty)
                                    Text(s.target.service.unit.isEmpty
                                        ? '仅核实文件，未配置业务检查'
                                        : '仅验证 systemd 状态'),
                                  if (s.item.allowedFrom.isNotEmpty)
                                    Text(s.item.upgradeRule),
                                  if (s.item.compatibility.isNotEmpty)
                                    Text('请人工核实  ${s.item.compatibility}'),
                                  const SizedBox(height: 10),
                                ],
                                if (steps
                                    .any((s) => s.item.allowedFrom.isNotEmpty))
                                  const Text('确认后将再次核对升级起点，不符合条件则停止发布。'),
                                const Text('逐台执行，异常时停止。回退只恢复应用版本，不撤销数据库变更。'),
                                if (steps.any((s) => s.before.isEmpty))
                                  const Text('包含首次部署实例，无旧版可退。请先准备人工恢复方案。'),
                                if (stage.protected) const SizedBox(height: 16),
                                if (stage.protected)
                                  TextFormField(
                                      key: const ValueKey('batch.guard'),
                                      autocorrect: false,
                                      decoration: InputDecoration(
                                          labelText:
                                              '请输入「${stage.displayName}」确认'),
                                      validator: (v) => v == stage.displayName
                                          ? null
                                          : stage.site.isEmpty
                                              ? '环境名不一致'
                                              : '环境或现场名不一致'),
                              ]))),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(c),
                        child: const Text('取消')),
                    FilledButton(
                        key: const ValueKey('batch.confirm'),
                        onPressed: () {
                          if (form.currentState!.validate()) {
                            Navigator.pop(c, true);
                          }
                        },
                        child: Text(recovery
                            ? '确认续发'
                            : resume
                                ? '确认接力'
                                : '确认发布'))
                  ]));
    } finally {
      _confirming = false;
      if (mounted) refresh();
    }
    if (yes != true || !mounted || run != task) return;
    observations.clear();
    logs.clear();
    if (recovery) {
      await _observeTask(run, run.recoverRemaining);
    } else if (resume) {
      await _observeTask(run, run.resume);
    } else {
      await _observeTask(run, run.deploy);
    }
  }

  Future<void> exportBundle() async {
    if (busy) return;
    final current = bundle;
    if (current == null ||
        current.manifest.projectId != project.id ||
        (task != null && current.manifest.digest != task!.manifest.digest)) {
      note('项目包与当前任务不匹配，请重新核对。');
      return;
    }
    final m = current.manifest;
    final name =
        'ReleaseDeck-${m.projectId.substring(0, 8)}-${m.version}-${m.digest.substring(0, 12)}.rdbundle';
    Directory? chosen;
    await work('选择项目包保存位置', () async {
      final directory =
          await FilePicker.platform.getDirectoryPath(dialogTitle: '选择项目包导出目录');
      if (!mounted ||
          directory == null ||
          directory.isEmpty ||
          bundle != current) {
        return;
      }
      if (await FileSystemEntity.type(directory, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const FormatException('请使用本机可写的普通目录。');
      }
      chosen = Directory(await Directory(directory).resolveSymbolicLinks());
    });
    final folder = chosen;
    if (!mounted || folder == null || current != bundle) return;
    final out = File.fromUri(folder.uri.resolve(name));
    final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
              scrollable: true,
              title: const Text('导出当前项目包'),
              content: SizedBox(
                  width: 510,
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                            '${project.name}  ·  ${m.version}  ·  ${m.items.length} 个服务'),
                        const SizedBox(height: 10),
                        for (final item in m.ordered) ...[
                          Text(
                              '${item.name}  ${item.version}  ·  ${item.fileName}'),
                          if (item.allowedFrom.isNotEmpty)
                            Text(item.upgradeRule),
                        ],
                        const SizedBox(height: 12),
                        SelectableText('清单 SHA-256  ${m.digest}',
                            style: Theme.of(c).textTheme.bodySmall),
                        const SizedBox(height: 12),
                        Text(out.path),
                        const SizedBox(height: 8),
                        const Text(
                            '包含完整制品及兼容说明，不含安装单、登录凭据或操作记录。请核对制品内容并妥善保管。不会覆盖已有文件。')
                      ])),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(c, false),
                    child: const Text('取消')),
                FilledButton(
                    key: const ValueKey('batch.export-confirm'),
                    onPressed: () => Navigator.pop(c, true),
                    child: const Text('确认导出'))
              ],
            ));
    if (ok != true || !mounted || current != bundle) return;
    await work('导出并核对项目包', () async {
      if (await folder.resolveSymbolicLinks() != folder.path ||
          await FileSystemEntity.type(folder.path, followLinks: false) !=
              FileSystemEntityType.directory) {
        throw const FormatException('保存目录已变化，请重新选择。');
      }
      if (await FileSystemEntity.type(out.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FormatException('已有同名项目包，未覆盖。请另选目录。');
      }
      await _copying(
          '正在导出项目包',
          m,
          (p) => ReleaseBundle.write(out, m, current.files,
              cancel: p.cancelled, onCopied: p.update));
      note('已核验并导出 $name');
    });
  }

  Future<void> exportOffline(ProjectRun run) async {
    OfflinePlan? prepared;
    await work('核对离线安装单与制品', () async {
      prepared = await OfflinePlan.fromRun(run);
    });
    final plan = prepared;
    if (!mounted || task != run || plan == null) return;
    final host = run.steps.first.target.service;
    final hashStyle = Theme.of(context).textTheme.bodySmall;
    final save = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
                title: const Text('核对离线安装单'),
                scrollable: true,
                insetPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
                content: SizedBox(
                    width: 660,
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                              '${project.name}  /  ${run.manifest.version}  →  ${stage.displayName}',
                              style: Theme.of(c).textTheme.titleMedium),
                          if (stage.protected)
                            Text('受保护环境，请核对完整现场和授权范围。',
                                style: TextStyle(color: colors.error)),
                          Text(
                              'Linux 单机  ${host.address}  ·  部署账号  ${host.user}'),
                          SelectableText('独立离线任务号  ${plan.id}'),
                          const Divider(height: 24),
                          for (final s in run.steps) ...[
                            Text(
                                '${s.index + 1}.  ${s.label}  ·  ${s.item.version}  ·  ${s.item.template}',
                                style: const TextStyle(
                                    fontWeight: FontWeight.w600)),
                            Text(
                                '目录  ${s.target.service.root}  ·  systemd 单元  ${s.target.service.unit.isEmpty ? "未配置" : s.target.service.unit}'),
                            Text(
                                '健康检查  ${s.target.service.healthUrl.isEmpty ? "未配置" : s.target.service.healthUrl}'),
                            if (s.target.service.verifyVersion)
                              const Text('必须返回与目标版本一致的 X-Release-Version'),
                            if (s.item.allowedFrom.isNotEmpty)
                              Text(s.item.upgradeRule),
                            if (s.item.compatibility.isNotEmpty)
                              Text('兼容说明  ${s.item.compatibility}'),
                            const SizedBox(height: 12),
                          ],
                          SelectableText('项目清单 SHA-256  ${run.manifest.digest}',
                              style: hashStyle),
                          const SizedBox(height: 8),
                          SelectableText('安装单 SHA-256  ${plan.sha256}',
                              style: hashStyle),
                          const Divider(height: 24),
                          const Text('仅导出安装单，不连接主机或上传制品。单内含连接信息和部署路径，请限制访问。'),
                          const SizedBox(height: 8),
                          const Text(
                              '另存同一份 .rdbundle 和可信的离线工具。独立传递并核对安装单 SHA-256，确认部署主机和普通账号。目录不能含符号链接。'),
                          const SizedBox(height: 8),
                          const Text(
                              '先用 preflight 生成审核码，核对后执行 deploy。回退需用 rollback-preview 生成新审核码再执行 rollback，不撤销数据库变更。'),
                        ])),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c),
                      child: const Text('取消')),
                  TextButton(
                      key: const ValueKey('offline.copy'),
                      onPressed: () => Navigator.pop(c, false),
                      child: const Text('复制安装单')),
                  if (Platform.isWindows || Platform.isLinux)
                    FilledButton(
                        key: const ValueKey('offline.save'),
                        onPressed: () => Navigator.pop(c, true),
                        child: const Text('另存为 JSON')),
                ]));
    if (!mounted || task != run || save == null) return;
    await work('复核并导出安装单', () => deliverOffline(run, plan, save));
  }

  Future<void> deliverOffline(
      ProjectRun run, OfflinePlan plan, bool save) async {
    File? destination;
    if (save) {
      final path = await FilePicker.platform.saveFile(
          dialogTitle: '另存离线安装单',
          fileName: 'ReleaseDeck-offline-${plan.id}.json');
      if (!mounted || path == null || path.isEmpty) return;
      destination = File(path);
    }
    await plan.verify(run);
    if (!mounted || task != run) return;
    if (destination == null) {
      await Clipboard.setData(ClipboardData(text: plan.text));
      note('已复制离线安装单，请保留原始文本并及时清理剪贴板');
    } else {
      try {
        await plan.save(destination);
      } on PathExistsException {
        throw const FormatException('文件已存在，请更换名称，原文件未覆盖');
      }
      note('已保存离线安装单，请另存对应项目包并独立传递摘要');
    }
  }

  Widget _controls(ProjectRun? run) {
    final has = stage.services.isNotEmpty;
    final choose = <Widget>[
      OutlinedButton.icon(
          onPressed: busy || !has
              ? null
              : () => work('选择制品', () async {
                    await adopt(
                        await createProjectRelease(context, project, stage),
                        '本机选择的制品');
                  }),
          icon: const Icon(Icons.add, size: 18),
          label: const Text('创建项目包')),
      OutlinedButton.icon(
          onPressed: busy
              ? null
              : () => work('导入项目包', () async {
                    await adopt(
                        await importProjectRelease(context, project), '导入的离线包');
                  }),
          icon: const Icon(Icons.file_open_outlined, size: 18),
          label: const Text('导入离线包')),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (bundle == null) ...choose,
            TextButton.icon(
                onPressed: busy ? null : () => work('核实本地版本', openLibrary),
                icon: const Icon(Icons.inventory_2_outlined, size: 18),
                label: const Text('本地版本库')),
            if (bundle != null) ...[
              if (_canSplit)
                TextButton.icon(
                    key: const ValueKey('batch.split'),
                    onPressed: busy ? null : () => work('核对原包依赖', _split),
                    icon: const Icon(Icons.call_split_outlined, size: 18),
                    label: const Text('按服务拆包')),
              if (_splitSource != null && run?.started != true)
                TextButton.icon(
                    key: const ValueKey('batch.restoreSource'),
                    onPressed:
                        busy ? null : () => work('重新打开原包', _restoreSource),
                    icon: const Icon(Icons.undo, size: 18),
                    label: const Text('换回原包')),
              if (run != null &&
                  run.resumeCode == null &&
                  !run.canRecover &&
                  run.manifest.digest == bundle!.manifest.digest)
                TextButton.icon(
                    key: const ValueKey('batch.revise'),
                    onPressed: busy ? null : () => work('准备原包', revise),
                    icon: const Icon(Icons.difference_outlined, size: 18),
                    label: const Text('基于原包更新')),
              TextButton(
                  onPressed: busy
                      ? null
                      : () => work('保存本机副本', () async {
                            final current = bundle!;
                            await _copying(
                                '正在保存到本地版本库',
                                current.manifest,
                                (p) => library.save(current,
                                    cancel: p.cancelled, onCopied: p.update));
                            note('已保存到本地版本库。Android 系统可能清理缓存');
                          }),
                  child: Text('保存 ${bundle!.manifest.version} 到版本库')),
              if (run?.started == true && bundle != null)
                TextButton(
                    onPressed: busy ? null : () => setState(prepare),
                    child: Text('新建 ${bundle!.manifest.version} 任务')),
              OutlinedButton.icon(
                  key: const ValueKey('batch.tools'),
                  onPressed:
                      busy ? null : () => setState(() => _tools = !_tools),
                  icon: Icon(_tools ? Icons.expand_less : Icons.expand_more,
                      size: 18),
                  label: Text(_tools ? '收起操作' : '更多操作')),
            ],
          ]),
      if (_tools && bundle != null)
        Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  ...choose,
                  if ((Platform.isWindows || Platform.isLinux) &&
                      (run == null ||
                          run.manifest.digest == bundle!.manifest.digest))
                    TextButton.icon(
                        key: const ValueKey('batch.export'),
                        onPressed: busy ? null : exportBundle,
                        icon: const Icon(Icons.save_alt_outlined, size: 18),
                        label: const Text('导出项目包')),
                  if (run != null && !run.started)
                    TextButton.icon(
                        key: const ValueKey('batch.offline'),
                        onPressed: busy ? null : () => exportOffline(run),
                        icon: const Icon(Icons.description_outlined, size: 18),
                        label: const Text('离线安装单')),
                  TextButton(
                      onPressed:
                          busy ? null : () => work('核对原任务', () => recover()),
                      child: const Text('跨设备核对')),
                ]))
    ]);
  }

  Widget _title(bool narrow) {
    final full = '项目发布   /   ${project.name}';
    if (!narrow) return Text(full);
    final text = Theme.of(context).textTheme;
    // 先保留项目名和全部操作。大字号下把页面类型移到长按提示。
    return Tooltip(
        message: full,
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (MediaQuery.textScalerOf(context).scale(16) <= 19)
                Text('项目发布',
                    maxLines: 1,
                    style: text.labelSmall
                        ?.copyWith(color: colors.onSurfaceVariant)),
              Text(project.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      text.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
            ]));
  }

  Widget step(ProjectRun run, ProjectStep s) {
    final svc = s.target.service;
    final fail = [
          StepState.failed,
          StepState.unknown,
          StepState.restored,
          StepState.superseded
        ].contains(s.state) ||
        s.state == StepState.changed && !s.healthy;
    final detail = logs[s.target.identity];
    final state = Text(s.state.title,
        style: TextStyle(
            fontWeight: FontWeight.w600,
            color: fail ? colors.error : colors.primary));
    final compact = MediaQuery.sizeOf(context).width < 830 ||
        MediaQuery.textScalerOf(context).scale(16) > 20;
    final label = Text('${s.index + 1}.  ${s.label}',
        style: const TextStyle(fontWeight: FontWeight.w600));
    final pending = run.started && s.state.awaitingVerification;
    final deficits = s.volumes.where((v) => v.failed);
    var rowDetail = s.detail;
    if (s.state == StepState.failed &&
        deficits.isNotEmpty &&
        s.detail == deficits.map((v) => v.detail).join(' · ')) {
      final gaps = deficits
          .map(
              (v) => '${v.label}卷缺口 ${ProjectPlanTotals.formatSize(-v.margin)}')
          .join(' · ');
      rowDetail = '$gaps，请释放空间后重新预检';
    }
    final change = Text(!run.started
        ? s.item.versionChange(s.current.isEmpty ? '—' : s.current,
            labeled: compact)
        : pending
            ? '当前待核对  ·  计划 ${s.item.version}'
            : '当前 ${s.current.isEmpty ? "—" : s.current}  ·  计划 ${s.item.version}');
    final health = pending
        ? '运行状态待核对'
        : s.runtime.isEmpty
            ? '未探测'
            : runtimeLabel(s.runtime);
    final host = Text('${svc.address}  ·  $health',
        style: Theme.of(context)
            .textTheme
            .bodyMedium
            ?.copyWith(color: colors.onSurfaceVariant));
    return ExpansionTile(
        key: ValueKey((run.id, s.index)),
        tilePadding: const EdgeInsets.symmetric(horizontal: 14),
        title: compact
            ? Wrap(
                spacing: 10,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [label, change, state])
            : Row(children: [
                Expanded(flex: 22, child: label),
                const SizedBox(width: 10),
                Expanded(flex: 27, child: change),
                const SizedBox(width: 10),
                Expanded(flex: 35, child: host),
                const SizedBox(width: 10),
                Expanded(flex: 16, child: state)
              ]),
        subtitle: !compact &&
                s.item.allowedFrom.isEmpty &&
                s.detail.isEmpty &&
                s.progress == null
            ? null
            : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (compact) host,
                if (s.item.allowedFrom.isNotEmpty) Text(s.item.upgradeSummary),
                if (s.detail.isNotEmpty)
                  Text(rowDetail,
                      style: TextStyle(color: fail ? colors.error : null)),
                if (s.progress != null)
                  LinearProgressIndicator(value: s.progress),
              ]),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        childrenPadding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
        children: [
          SelectableText(
              '${svc.endpoint}   ${svc.root}\n${s.item.fileName}  ·  ${s.item.size} 字节\nSHA-256  ${s.item.sha256}'),
          if (s.archive case final info?)
            Text(
                '本机 ZIP 已校验  ·  ${info.files} 个文件  ·  解压 ${ProjectPlanTotals.formatSize(info.expandedBytes)}'),
          if (s.item.dependsOn.isNotEmpty)
            Text('前置服务  ${s.item.dependsOn.join("、")}'),
          if (s.item.allowedFrom.isNotEmpty) Text(s.item.upgradeDetails),
          if (s.item.compatibility.isNotEmpty)
            Text('兼容说明（人工核实）  ${s.item.compatibility}'),
          if (svc.unit.isNotEmpty) Text('单元  ${svc.unit}'),
          if (svc.healthUrl.isNotEmpty) Text('就绪地址  ${svc.healthUrl}'),
          if (s.pinned != null) SelectableText('主机指纹  ${s.pinned}'),
          if (s.canRollback) Text('本次发布前  ${s.before}'),
          if (run.started)
            SelectableText('发布请求  ${run.requestFor(s, "deploy")}'),
          if (s.checks.isNotEmpty) ...[
            const Divider(),
            const Text('发布前预检', style: TextStyle(fontWeight: FontWeight.bold)),
            for (final check in s.checks)
              Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Text(
                      '${switch (check["state"]) {
                        "ok" => "通过",
                        "warn" => "注意",
                        _ => "失败"
                      }}  ${check["label"]}   ${check["detail"]}',
                      style: TextStyle(
                          color:
                              check["state"] == "fail" ? colors.error : null))),
          ],
          Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                  onPressed: busy
                      ? null
                      : () async {
                          link.clear();
                          await Navigator.push<void>(
                              context,
                              MaterialPageRoute(
                                  builder: (_) => ServerWorkspace(
                                      store: widget.store, source: s.target)));
                          if (!mounted) return;
                          link.clear();
                          logs.clear();
                          observations.clear();
                          if (!run.started) {
                            setState(prepare);
                          } else {
                            await work('重新核对原任务',
                                () => _observeTask(run, run.reconcile));
                          }
                        },
                  icon: const Icon(Icons.terminal_rounded, size: 18),
                  label: const Text('打开此主机终端'))),
          if (detail == null)
            Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                    onPressed: busy ? null : () => readLogs(s.target),
                    icon: const Icon(Icons.subject, size: 18),
                    label: Text(svc.unit.isEmpty && svc.logFile.isEmpty
                        ? '查看发布日志'
                        : '查看服务日志'))),
          if (detail != null)
            Activity(
                status: detail,
                service: svc,
                onLogs: busy ? null : () => readLogs(s.target)),
        ]);
  }

  @override
  Widget build(BuildContext context) {
    final run = task;
    final failed =
        run?.steps.where((s) => s.state == StepState.failed).length ?? 0;
    final filterable = run != null &&
        !busy &&
        !run.started &&
        failed > 0 &&
        failed < run.steps.length;
    final narrow = MediaQuery.sizeOf(context).width < 620;
    final canFilterChanges = run != null &&
        run.ready &&
        run.steps.any((s) => s.state == StepState.skipped);
    final activeChanges = canFilterChanges && _changesOnly;
    final searchable = run != null && !run.started && run.steps.length >= 4;
    final query = searchable ? _search.text.trim() : '';
    final filtered = activeChanges || query.isNotEmpty;
    final visible = run?.steps
            .where((s) =>
                (!filterable ||
                    !_onlyFailures ||
                    s.state == StepState.failed) &&
                (!activeChanges || s.state == StepState.ready) &&
                (query.isEmpty || matchesProjectStep(s, query)))
            .toList() ??
        const <ProjectStep>[];
    final history =
        ProjectRecord.read(widget.store, project, stage).where((record) {
      try {
        final live = liveProjectTask(widget.store, project, record.id, stage.id,
            record.plan, record.manifest.digest);
        return live != null &&
            live.encode() == record.encode() &&
            _taskHistoryStore?.allows(live) == true;
      } catch (_) {
        return false;
      }
    }).toList();
    final heading = Theme.of(context)
        .textTheme
        .titleLarge
        ?.copyWith(fontWeight: FontWeight.w600);
    return PopScope(
        canPop: !busy,
        child: Scaffold(
            appBar: AppBar(title: _title(narrow), actions: [
              IconButton(
                  key: const ValueKey('batch.task-history'),
                  tooltip: '项目任务记录',
                  onPressed: busy || _historyOpen ? null : openTaskHistory,
                  icon: const Icon(Icons.manage_search)),
              if (narrow)
                IconButton(
                    tooltip: '项目总览',
                    key: const ValueKey('batch.overview'),
                    onPressed: busy ? null : overview,
                    icon: const Icon(Icons.view_list_outlined))
              else
                TextButton.icon(
                    key: const ValueKey('batch.overview'),
                    onPressed: busy ? null : overview,
                    icon: const Icon(Icons.view_list_outlined, size: 19),
                    label: const Text('项目总览')),
              IconButton(
                  onPressed: busy
                      ? null
                      : () {
                          link.clear();
                          note('已清除本页认证会话');
                        },
                  tooltip: '清除本页认证',
                  icon: const Icon(Icons.lock_reset_outlined))
            ]),
            bottomNavigationBar: run == null || run.started
                ? null
                : ProjectActionBar(
                    run: run,
                    busy: busy,
                    filtered: filtered,
                    onReset: () {
                      FocusScope.of(context).unfocus();
                      setState(clearView);
                    },
                    onCheck: () => work('核验制品与目标', run.preflight),
                    onDeploy: () => work('项目发布', () => execute(run))),
            body: SafeArea(
                child: Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 1080),
                        child: ListView(
                            keyboardDismissBehavior:
                                ScrollViewKeyboardDismissBehavior.onDrag,
                            padding: EdgeInsets.fromLTRB(
                                narrow ? 14 : 28, 18, narrow ? 14 : 28, 48),
                            children: [
                              Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    for (final e
                                        in environmentChoices(project, stage))
                                      ChoiceChip(
                                          selected: stage.environmentId ==
                                              e.environmentId,
                                          label: Text(
                                              '${e.name}  ${e.services.length}'),
                                          avatar: e.protected
                                              ? const Icon(
                                                  Icons.shield_outlined,
                                                  size: 16)
                                              : null,
                                          onSelected:
                                              busy ? null : (_) => _switch(e)),
                                    if (sitesIn(project, stage).length > 1)
                                      SiteSelector(
                                          project: project,
                                          stage: stage,
                                          onSelect: busy ? null : _switch),
                                    TextButton.icon(
                                        onPressed:
                                            busy || (run?.started ?? false)
                                                ? null
                                                : () => work(
                                                    '更新客户现场', () => editSite()),
                                        icon: const Icon(
                                            Icons.location_on_outlined,
                                            size: 18),
                                        label: Text(
                                            sitesIn(project, stage).length > 1
                                                ? '修改现场名称'
                                                : stage.site.isEmpty
                                                    ? '设置现场'
                                                    : stage.site)),
                                    TextButton.icon(
                                        key: const ValueKey('batch.add-site'),
                                        onPressed: busy
                                            ? null
                                            : () => work('添加客户现场',
                                                () => editSite(add: true)),
                                        icon: const Icon(
                                            Icons.add_location_alt_outlined,
                                            size: 18),
                                        label: const Text('添加现场')),
                                  ]),
                              const SizedBox(height: 14),
                              if (stage.protected)
                                Padding(
                                    padding: const EdgeInsets.only(bottom: 12),
                                    child: Text(
                                        stage.site.isEmpty
                                            ? '${stage.name}为受保护环境，发布和回退前需输入环境名。'
                                            : '操作保护 · 发布和回退前需完整输入「${stage.displayName}」。',
                                        style: TextStyle(color: colors.error))),
                              _controls(run),
                              if (_copy != null) ...[
                                const SizedBox(height: 14),
                                BundleCopyPanel(_copy!),
                              ] else if (busy && !_confirming) ...[
                                const SizedBox(height: 14),
                                const LinearProgressIndicator(),
                                Wrap(
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text(run?.rollbackProgress ??
                                          run?.originProgress ??
                                          (run != null && run.checkingFiles
                                              ? '正在核对 ${run.manifest.items.length} 份本机制品的 SHA-256'
                                              : operation!)),
                                      if (run != null &&
                                          run.active &&
                                          !run.stopping)
                                        TextButton(
                                            onPressed: run.stopAfterCurrent,
                                            child: Text(run.checkingFiles
                                                ? '取消制品核验'
                                                : run.steps
                                                            .where((s) =>
                                                                s.state ==
                                                                StepState
                                                                    .checking)
                                                            .length >
                                                        1
                                                    ? '等待在途检查结束后停止'
                                                    : '当前实例结束后停止'))
                                    ])
                              ],
                              if (_historyNotice != null)
                                Text(_historyNotice!,
                                    style: TextStyle(color: colors.error)),
                              if (error != null)
                                Padding(
                                    padding: const EdgeInsets.only(top: 12),
                                    child: Text(error!,
                                        style: TextStyle(color: colors.error))),
                              const SizedBox(height: 18),
                              if (run == null) ...[
                                Wrap(
                                    spacing: 16,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text('${stage.displayName}实例',
                                          style: heading),
                                      TextButton.icon(
                                          key: const ValueKey(
                                              'batch.add-instance'),
                                          onPressed: busy
                                              ? null
                                              : () =>
                                                  work('添加服务实例', addInstance),
                                          icon: const Icon(Icons.add, size: 18),
                                          label: const Text('添加实例')),
                                    ]),
                                if (stage.services.isEmpty)
                                  const Padding(
                                      padding:
                                          EdgeInsets.symmetric(vertical: 18),
                                      child:
                                          Text('此目标尚无实例。请为该现场添加服务、主机和独立部署目录。'))
                                else ...[
                                  Align(
                                      alignment: Alignment.centerLeft,
                                      child: TextButton.icon(
                                          onPressed: busy
                                              ? null
                                              : () => work('逐台查询实例状态', inspect),
                                          icon: const Icon(Icons.refresh),
                                          label: const Text('查询全部实例'))),
                                  Card(
                                      child: Column(children: [
                                    for (final svc in stage.services)
                                      ListTile(
                                          title: Text([
                                            svc.name,
                                            svc.instanceName
                                          ]
                                              .where((v) => v.isNotEmpty)
                                              .join(' / ')),
                                          subtitle: Text(
                                              '${svc.endpoint}   ${svc.root}\n${observations[Target(project, stage, svc).identity] ?? '待查询'}')),
                                  ])),
                                  const SizedBox(height: 10),
                                  const Text(
                                      '创建一个项目包，或打开此前保存的版本。选择环境后，按依赖和实例顺序预检。切换环境不会自动发布。'),
                                ],
                              ] else ...[
                                Wrap(
                                    spacing: 14,
                                    runSpacing: 6,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                          '${run.manifest.version}  →  ${stage.displayName}',
                                          style: heading),
                                      Text(
                                          '${run.manifest.items.length} 项服务  ·  ${run.steps.length} 个实例'),
                                      Text(run.started ? '任务核对' : source,
                                          style: TextStyle(
                                              color: colors.onSurfaceVariant)),
                                    ]),
                                const SizedBox(height: 6),
                                SelectableText(
                                    '清单 SHA-256  ${run.manifest.digest}',
                                    style: TextStyle(
                                        color: colors.onSurfaceVariant,
                                        fontSize: 13)),
                                if (!run.started) _PreflightStatus(run: run),
                                ProjectStorageSummary(run: run),
                                if (searchable) ...[
                                  const SizedBox(height: 10),
                                  TextField(
                                      key: const ValueKey('batch.search'),
                                      controller: _search,
                                      enabled: !busy,
                                      onChanged: (_) => refresh(),
                                      decoration: InputDecoration(
                                          isDense: true,
                                          prefixIcon: const Icon(Icons.search,
                                              size: 19),
                                          hintText: '筛选服务、实例、主机或版本',
                                          suffixIcon: _search.text.isEmpty
                                              ? null
                                              : IconButton(
                                                  tooltip: '清空搜索',
                                                  icon: const Icon(Icons.close,
                                                      size: 18),
                                                  onPressed: () => setState(
                                                      _search.clear)))),
                                ],
                                if (canFilterChanges)
                                  Align(
                                      alignment: Alignment.centerLeft,
                                      child: FilterChip(
                                          key: const ValueKey(
                                              'batch.onlyChanges'),
                                          label: Text(_changesOnly
                                              ? '只看将发布的实例 · 查看全部'
                                              : '只看将发布的实例'),
                                          selected: _changesOnly,
                                          onSelected: busy
                                              ? null
                                              : (v) => setState(
                                                  () => _changesOnly = v))),
                                if (filterable)
                                  Align(
                                      alignment: Alignment.centerLeft,
                                      child: FilterChip(
                                          key: const ValueKey(
                                              'batch.onlyFailures'),
                                          label: Text(_onlyFailures
                                              ? '仅显示 $failed 个未通过实例 · 查看全部'
                                              : '只看未通过的实例（$failed）'),
                                          selected: _onlyFailures,
                                          onSelected: (v) => setState(
                                              () => _onlyFailures = v))),
                                if (run.started)
                                  Wrap(
                                      spacing: 8,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        SelectableText('任务  ${run.id}'),
                                        TextButton.icon(
                                            onPressed: () async {
                                              await Clipboard.setData(ClipboardData(
                                                  text:
                                                      '${run.id}.${run.plan}'));
                                              note('已复制核对码，在另一台设备导入相同项目包后粘贴');
                                            },
                                            icon: const Icon(
                                                Icons.copy_outlined,
                                                size: 16),
                                            label: const Text('复制核对码')),
                                        if (run.resumeCode != null && !busy)
                                          TextButton.icon(
                                              key: const ValueKey(
                                                  'batch.copyResume'),
                                              onPressed: () async {
                                                await Clipboard.setData(
                                                    ClipboardData(
                                                        text: run.resumeCode!));
                                                note(
                                                    '已复制接力码。另一台设备导入原项目包后，选择「跨设备核对」粘贴。');
                                              },
                                              icon: const Icon(
                                                  Icons.copy_outlined,
                                                  size: 16),
                                              label: const Text('复制接力码')),
                                      ]),
                                if (!busy && run.resumeCode != null)
                                  Text(run.canResume
                                      ? '接力预检通过。确认后再次核验原任务，只执行剩余实例。'
                                      : '已安全停止。跨设备续发请先复制接力码。在原设备可从近期任务重新核对。'),
                                if (!busy && run.mayRecover)
                                  const Text('原批次部分成功。可用原项目包核验未执行的实例，预检不会发版。'),
                                if (!busy && run.canRecover)
                                  Text(
                                      '续发预检通过，剩余 ${run.steps.where((s) => s.state == StepState.ready).length} 个实例。请核对目标后确认。'),
                                const SizedBox(height: 12),
                                if (filtered || filterable && _onlyFailures)
                                  Padding(
                                      padding: const EdgeInsets.only(bottom: 6),
                                      child: Text(
                                          '显示 ${visible.length} / ${run.steps.length} 个实例 · 发布范围不变',
                                          key: const ValueKey('batch.shown'),
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodySmall)),
                                if (visible.isEmpty)
                                  const Padding(
                                      padding: EdgeInsets.all(16),
                                      child: Text('没有匹配的实例，请修改筛选条件。'))
                                else
                                  Card(
                                      clipBehavior: Clip.antiAlias,
                                      margin: EdgeInsets.zero,
                                      child: Column(children: [
                                        if (MediaQuery.sizeOf(context).width >=
                                                830 &&
                                            MediaQuery.textScalerOf(context)
                                                    .scale(16) <=
                                                20)
                                          const PlanTableHeader(),
                                        for (final (i, s)
                                            in visible.indexed) ...[
                                          if (i > 0) const Divider(height: 1),
                                          step(run, s),
                                        ]
                                      ])),
                                const SizedBox(height: 14),
                                if (run.steps
                                    .every((s) => s.state == StepState.skipped))
                                  const Text('所有实例已是相同版本和制品，无需发布。'),
                                if (run.started &&
                                    run.steps.any((s) =>
                                        s.state == StepState.changed &&
                                        !s.canRollback))
                                  const Text(
                                      '存在首次部署或无可验证旧版本的实例。请先人工核实，整批回退已停用。'),
                                if (run.started)
                                  Wrap(spacing: 10, runSpacing: 8, children: [
                                    if (!busy && run.mayRecover)
                                      OutlinedButton.icon(
                                          key: const ValueKey(
                                              'batch.checkRemaining'),
                                          onPressed: () => work('按原任务核验制品与全部实例',
                                              () => checkRemaining(run)),
                                          icon: const Icon(
                                              Icons.fact_check_outlined),
                                          label: const Text('续发预检')),
                                    if (!busy && run.canRecover)
                                      FilledButton.icon(
                                          key: const ValueKey(
                                              'batch.recoverRemaining'),
                                          onPressed: () => work(
                                              '复核原批次并续发', () => execute(run)),
                                          icon: const Icon(
                                              Icons.play_arrow_rounded),
                                          label: const Text('续发剩余实例')),
                                    if (run.canResume)
                                      FilledButton.icon(
                                          key: const ValueKey('batch.resume'),
                                          onPressed: busy
                                              ? null
                                              : () => work(
                                                  '复验并接力发布',
                                                  () => execute(run,
                                                      resume: true)),
                                          icon: const Icon(
                                              Icons.play_arrow_rounded),
                                          label: const Text('接力发布')),
                                    OutlinedButton(
                                        onPressed: busy
                                            ? null
                                            : () => work(
                                                '按原请求逐台核对',
                                                () => _observeTask(
                                                    run, run.reconcile)),
                                        child: const Text('重新核对')),
                                    OutlinedButton(
                                        onPressed: !busy && run.canRollback
                                            ? () => work(
                                                '逆序回退', () => undoBatch(run))
                                            : null,
                                        child: const Text('回退已切换实例')),
                                  ]),
                              ],
                              if (history.isNotEmpty) ...[
                                const SizedBox(height: 26),
                                Text('近期任务', style: heading),
                                const Text('选择记录后按原请求重新查询，不会重复执行。'),
                                for (final record in history)
                                  ListTile(
                                      contentPadding: EdgeInsets.zero,
                                      leading:
                                          const Icon(Icons.history_rounded),
                                      title: Text(
                                          '${record.manifest.version}   ·   ${record.at.toLocal().toString().split(".").first}'),
                                      subtitle: Text(record.id),
                                      onTap: busy
                                          ? null
                                          : () => work('核对原任务',
                                              () => recover(record: record))),
                              ],
                            ]))))));
  }
}

/// 只显示本次检查事实。不会把哈希完成、在途请求或历史版本当成部署成功。
class _PreflightStatus extends StatelessWidget {
  const _PreflightStatus({required this.run});
  final ProjectRun run;

  @override
  Widget build(BuildContext context) {
    final elapsed = run.preflightElapsed;
    final checking =
        run.steps.where((s) => s.state == StepState.checking).length;
    if (run.checkingFiles ||
        (elapsed == null && checking == 0 && !run.filesVerified)) {
      return const SizedBox.shrink();
    }
    final checks = run.steps.where((s) => s.state == StepState.failed).length;
    final skipped = run.steps.where((s) => s.state == StepState.skipped).length;
    final ready = run.steps.where((s) => s.state == StepState.ready).length;
    final total = run.steps.length, complete = checks + skipped + ready;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final blocked = checks > 0 || !run.filesVerified;
    final checkingNow = run.active && elapsed == null;
    final String title;
    if (run.stopping) {
      title = run.active ? '正在停止预检' : '预检已停止，请重新检查';
    } else if (!run.filesVerified) {
      title = '制品核验未完成，暂不能发布';
    } else if (checkingNow) {
      title = '已检查 $complete / $total 个实例 · $checking 个检查中';
    } else if (checks > 0) {
      title = '$checks 个实例未通过，整批暂停';
    } else if (skipped == total) {
      title = '实例均已匹配';
    } else if (run.ready) {
      title = '预检已通过';
    } else {
      title = '请核对全部目标';
    }
    final color = blocked ? colors.error : colors.primary;
    final caption = <String>[
      if (run.filesVerified) '${run.manifest.items.length} 份制品一致',
      if (ready > 0) '待发布 $ready',
      if (skipped > 0) '可跳过 $skipped',
      if (elapsed != null && run.preflightPeak > 0 && run.filesVerified)
        '预检用时 ${(elapsed.inMilliseconds / 1000).toStringAsFixed(1)} 秒',
      if (run.preflightPeak > 1) '最多同时检查 ${run.preflightPeak} 个地址',
    ].join('  ·  ');
    return Padding(
        key: const ValueKey('batch.preflightSummary'),
        padding: const EdgeInsets.only(top: 12),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(
              blocked
                  ? Icons.error_outline
                  : checkingNow || run.stopping
                      ? Icons.pending_outlined
                      : Icons.fact_check_outlined,
              size: 19,
              color: color),
          const SizedBox(width: 8),
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Text(title,
                    style: theme.textTheme.titleSmall?.copyWith(color: color)),
                if (caption.isNotEmpty)
                  Text(caption,
                      style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant, height: 1.55))
              ])),
        ]));
  }
}
