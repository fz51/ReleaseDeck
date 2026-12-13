import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'activity.dart';
import 'auth.dart';
import 'deck.dart';
import 'dialogs.dart';
import 'service_form.dart';
import 'preferences.dart';
import 'project_page.dart';
import 'project_task_history.dart';
import 'site_controls.dart';
import 'workspace_defaults.dart';
import 'direct_page.dart';
import 'server_workspace.dart';
import 'settings.dart';
import 'update_panel.dart';
import 'updates.dart';
import 'workbench.dart';
import 'work_tabs.dart';
import 'transport.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final store = DeckStore(await SharedPreferences.getInstance());
    runApp(
        ReleaseDeck(store: store, initial: store.load(), checkOnLaunch: true));
  } catch (_) {
    // 加载失败时禁止以空配置覆盖已有项目与信任过的指纹。
    runApp(const MaterialApp(
        home: Scaffold(
            body: Center(child: Text('本机配置无法读取。已保留原始数据，请检查存储空间和客户端版本。')))));
  }
}

class ReleaseDeck extends StatefulWidget {
  final DeckStore store;
  final Deck initial;
  final SshTransport transport;
  final ReleaseUpdates? updates;
  final bool checkOnLaunch;
  const ReleaseDeck(
      {super.key,
      required this.store,
      required this.initial,
      this.checkOnLaunch = false,
      this.updates,
      this.transport = const SshTransport()});
  @override
  State<ReleaseDeck> createState() => _ReleaseDeckState();
}

class _ReleaseDeckState extends State<ReleaseDeck> {
  late Preferences preferences = widget.store.preferences();
  ThemeData palette(Brightness brightness) {
    final dark = brightness == Brightness.dark;
    final background = dark ? const Color(0xff111720) : const Color(0xfff6f8fb);
    final colors = ColorScheme.fromSeed(
      seedColor: const Color(0xff235fd6),
      brightness: brightness,
    ).copyWith(
      primary: dark ? const Color(0xff94bbff) : const Color(0xff205dcc),
      onPrimary: dark ? const Color(0xff091e42) : Colors.white,
      primaryContainer:
          dark ? const Color(0xff203a60) : const Color(0xffe6efff),
      onPrimaryContainer:
          dark ? const Color(0xffc4daff) : const Color(0xff154cae),
      surface: dark ? const Color(0xff1a212c) : Colors.white,
      onSurface: dark ? const Color(0xffedf1f7) : const Color(0xff192334),
      onSurfaceVariant:
          dark ? const Color(0xffabb8ca) : const Color(0xff56657a),
      outlineVariant: dark ? const Color(0xff303c4e) : const Color(0xffdfe5ed),
      error: dark ? const Color(0xffff9d97) : const Color(0xffb32a30),
    );
    final shape =
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(7));
    return ThemeData(
      useMaterial3: true,
      colorScheme: colors,
      brightness: brightness,
      scaffoldBackgroundColor: background,
      dialogBackgroundColor: colors.surface,
      focusColor: colors.primary.withOpacity(.17),
      dividerTheme:
          DividerThemeData(color: colors.outlineVariant, thickness: 1),
      appBarTheme: AppBarTheme(
          backgroundColor: colors.surface,
          foregroundColor: colors.onSurface,
          elevation: 0,
          surfaceTintColor: Colors.transparent),
      cardTheme: CardTheme(
          elevation: 0,
          color: colors.surface,
          surfaceTintColor: Colors.transparent,
          shape: shape),
      popupMenuTheme: PopupMenuThemeData(
          shape: shape,
          color: colors.surface,
          elevation: 4,
          surfaceTintColor: Colors.transparent),
      inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(7)),
          enabledBorder: OutlineInputBorder(
              borderSide: BorderSide(color: colors.outlineVariant),
              borderRadius: BorderRadius.circular(7))),
      filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
              shape: shape,
              minimumSize: const Size(0, 40),
              padding: const EdgeInsets.symmetric(horizontal: 18))),
      textButtonTheme:
          TextButtonThemeData(style: TextButton.styleFrom(shape: shape)),
      outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
              foregroundColor: colors.onSurface,
              side: BorderSide(color: colors.outlineVariant),
              shape: shape,
              minimumSize: const Size(0, 40),
              padding: const EdgeInsets.symmetric(horizontal: 15))),
    );
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
      title: 'ReleaseDeck',
      debugShowCheckedModeBanner: false,
      theme: palette(Brightness.light),
      darkTheme: palette(Brightness.dark),
      themeMode: preferences.theme,
      builder: (context, child) {
        if (preferences.textPercent == 100) return child!;
        final original = MediaQuery.of(context);
        return MediaQuery(
            data: original.copyWith(
                textScaler:
                    _AppScaler(original.textScaler, preferences.textPercent)),
            child: child!);
      },
      home: Dashboard(widget,
          preferences: preferences,
          onSaved: (p) => setState(() => preferences = p)));
}

class _AppScaler extends TextScaler {
  const _AppScaler(this.system, this.percent);
  final TextScaler system;
  final int percent;
  @override
  double scale(double fontSize) => system.scale(fontSize) * percent / 100;
  @override
  double get textScaleFactor => scale(16) / 16;
}

class Dashboard extends StatefulWidget {
  final ReleaseDeck app;
  final Preferences preferences;
  final ValueChanged<Preferences> onSaved;
  const Dashboard(this.app,
      {super.key, required this.preferences, required this.onSaved});
  @override
  State<Dashboard> createState() => _DashboardState();
}

class _DashboardState extends State<Dashboard> with WidgetsBindingObserver {
  late Deck deck = widget.app.initial;
  int pi = 0, ei = 0, si = 0;
  Project? get project => deck.projects.isEmpty ? null : deck.projects[pi];
  Stage? get stage => project?.stages[ei];
  Target? get target => stage == null || stage!.services.isEmpty
      ? null
      : Target(project!, stage!, stage!.services[si]);
  Json? state;
  String? failure, operation, recovery;
  DateTime? refreshed;
  double? progress;
  bool get busy => operation != null;
  bool get ready =>
      state?['ok'] == true &&
      state?['revision'] is String &&
      state?['pending'] != true &&
      state?['busy'] != true;
  String get current => state?['current'] ?? '';
  String get previous => state?['previous'] ?? '';
  final credentials = <String, Auth>{};
  (String, String)? credentialScope;
  final artifacts = <(String, String), Artifact>{};
  // 同名服务可跨环境复用制品，断线核对却必须精确到目标、登录端点和目录。
  late final UpdateController updates;
  DateTime? checkedAt, probedAt;
  Timer? expiry, nextUpdate;
  DateTime? _dailySince;
  bool _foreground = true;
  bool inSettings = false;
  bool get blocked => target != null && deck.receiptFor(target!) != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final prefs = widget.preferences;
    final start = defaultProject(deck, prefs);
    final scope = defaultStage(start, prefs);
    final instance = defaultService(scope, prefs);
    if (start != null) {
      pi = deck.projects.indexOf(start);
      if (scope != null) {
        ei = start.stages.indexOf(scope);
        if (instance != null) si = scope.services.indexOf(instance);
      }
    }
    if ((prefs.projectId.isNotEmpty && start == null) ||
        ((prefs.stageId.isNotEmpty || prefs.stage.isNotEmpty) &&
            scope == null) ||
        (prefs.instanceId.isNotEmpty && instance == null)) {
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => notify('默认目标不存在或无法唯一识别，已打开项目列表中的可用目标。请核对当前环境和现场。'));
    }
    final last = widget.app.store.lastAttempt;
    checkedAt = last.at;
    updates = UpdateController(
        currentTag: comparisonTag,
        allowRestart: () => mounted && !busy && !_hasWork,
        updates: widget.app.updates,
        previousTag: checkedAt == null ? null : last.tag,
        previousFailure: checkedAt != null && last.failed)
      ..addListener(updateStatus);
    if (prefs.recovered) {
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => notify('偏好设置无法读取。已暂停自动检查与凭据缓存，请打开设置重新保存。'));
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    if (widget.app.checkOnLaunch && prefs.autoCheck) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !widget.preferences.autoCheck) return;
        _scheduleUpdate();
        if (checkedAt == null ||
            DateTime.now().difference(checkedAt!).inHours >= 24 ||
            checkedAt!.isAfter(DateTime.now())) {
          unawaited(updates.check(installOnQuit: _installOnQuit));
        }
      });
    }
  }

  bool _installOnQuit() =>
      mounted &&
      _foreground &&
      !busy &&
      !inSettings &&
      !widget.preferences.recovered &&
      widget.preferences.autoCheck &&
      widget.preferences.macInstallOnQuit &&
      ModalRoute.of(context)?.isCurrent == true;

  bool get _daily =>
      widget.app.checkOnLaunch &&
      widget.preferences.autoCheck &&
      widget.preferences.dailyCheck &&
      !widget.preferences.recovered;

  @override
  void didUpdateWidget(covariant Dashboard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preferences.dailyCheck != widget.preferences.dailyCheck ||
        oldWidget.preferences.autoCheck != widget.preferences.autoCheck ||
        oldWidget.app.checkOnLaunch != widget.app.checkOnLaunch) {
      _dailySince = DateTime.now();
      _scheduleUpdate();
    }
  }

  // 长时间打开的工作台需要显式选择复查。启动、手动和定时查询共用最后完成时间。
  // 不在后台轮询，不让自动刷新覆盖已有的下载结果或中断用户的安装决定。
  void _scheduleUpdate({Duration? defer}) {
    nextUpdate?.cancel();
    nextUpdate = null;
    if (!_daily ||
        !_foreground ||
        updates.savedPath != null ||
        updates.notice != null ||
        updates.installing) return;
    final now = DateTime.now();
    _dailySince ??= now;
    final last = checkedAt ?? _dailySince!;
    final elapsed = now.difference(last);
    const day = Duration(days: 1);
    final remaining = elapsed.isNegative ? day : day - elapsed;
    final delay = defer ?? (remaining.isNegative ? Duration.zero : remaining);
    nextUpdate = Timer(delay, _dailyCheck);
  }

  Future<void> _dailyCheck() async {
    nextUpdate = null;
    if (!mounted ||
        !_daily ||
        !_foreground ||
        updates.savedPath != null ||
        updates.notice != null ||
        updates.installing) return;
    if (updates.mac.active ||
        busy ||
        inSettings ||
        updates.downloading ||
        updates.checking ||
        updates.choosing ||
        ModalRoute.of(context)?.isCurrent != true) {
      _scheduleUpdate(defer: const Duration(minutes: 15));
      return;
    }
    final before = checkedAt;
    await updates.check(installOnQuit: _installOnQuit);
    // 限流或本地推迟不能造成零延迟重试，也不能刷新上次成功检查的时间。
    if (mounted && checkedAt == before && nextUpdate == null) {
      _scheduleUpdate(defer: const Duration(hours: 1));
    }
  }

  void updateStatus() {
    if (!mounted) return;
    final value = updates.checkedAt;
    if (value != null && checkedAt != value) {
      checkedAt = value;
      _scheduleUpdate();
      unawaited(widget.app.store
          .recordCheck(value,
              tag: updates.latestTag, failed: updates.error != null)
          .catchError((_) => notify('未能保存更新检查结果')));
    }
    if (!inSettings) setState(() {});
  }

  Future<void> projectWorkspace() async {
    if (busy || project == null || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    var scopeId = stage!.id;
    var serviceId = target?.service.instanceId;
    await Navigator.of(context).push<void>(MaterialPageRoute(
        builder: (_) => ProjectPage(
            onScope: (selected, service) {
              if (selected.id != scopeId || service != null) {
                serviceId = service?.instanceId;
              }
              scopeId = selected.id;
            },
            project: project!,
            stage: stage!,
            store: widget.app.store,
            transport: widget.app.transport)));
    if (!mounted) return;
    final latest = widget.app.store.load();
    final pos = latest.projects.indexWhere((p) => p.id == project?.id);
    if (pos < 0) return;
    // 重新读取任务期间新增的指纹和待核实记录。旧的单实例快照不能再用于确认。
    deck = latest;
    credentials.clear();
    final stages = deck.projects[pos].stages;
    final selected = stages.indexWhere((s) => s.id == scopeId);
    final index = selected < 0 ? 0 : selected;
    final service =
        stages[index].services.indexWhere((s) => s.instanceId == serviceId);
    select(pos, index, service < 0 ? 0 : service);
  }

  WorkArea _area = WorkArea.dashboard;
  bool _hasRemote = false, _hasDirect = false, _confirmingExit = false;
  Target? _openInstance;
  RemoteStatus? _sessions;
  final _transfer = ValueNotifier((label: '', attention: false));
  bool _hasFiles = false;
  final _home = GlobalKey<ScaffoldState>();

  void _switch(WorkArea next, {Target? source}) {
    if (busy ||
        inSettings ||
        ModalRoute.of(context)?.isCurrent != true ||
        (next == _area && source == null)) return;
    if (_home.currentState?.isDrawerOpen == true) {
      _home.currentState?.closeDrawer();
    }
    FocusManager.instance.primaryFocus?.unfocus();
    if (_area == WorkArea.remote && target != null) {
      // 终端中可能做过改动，离开后必须再次读取版本与修订。
      select(pi, ei, si);
    }
    setState(() {
      if (next == WorkArea.remote) {
        // 独立 SSH 与工作台的发布授权相互隔离。
        expiry?.cancel();
        credentials.clear();
        _hasRemote = true;
        if (source != null) _openInstance = source;
      }
      if (next == WorkArea.direct) _hasDirect = true;
      _area = next;
    });
  }

  Future<void> remote([Target? source]) async =>
      _switch(WorkArea.remote, source: source);
  Future<void> transferFiles() async => _switch(WorkArea.direct);
  void _goHome() => _switch(WorkArea.dashboard);

  void _closeRemote() {
    _goHome();
    setState(() {
      _hasRemote = false;
      _openInstance = null;
      _sessions = null;
    });
  }

  void _closeDirect() {
    _goHome();
    setState(() {
      _hasDirect = false;
      _hasFiles = false;
      _transfer.value = (label: '', attention: false);
    });
  }

  bool get _hasWork => (_sessions?.live ?? 0) > 0 || _hasFiles;
  Future<void> _back() async {
    if (_area != WorkArea.dashboard) {
      _goHome();
      return;
    }
    if (_confirmingExit ||
        !_hasWork ||
        busy ||
        ModalRoute.of(context)?.isCurrent != true) return;
    _confirmingExit = true;
    final exit = await confirm(context, '退出 ReleaseDeck',
        '其他标签还有会话、直传任务或本次收发内容。退出将断开会话、停止传输并清空临时记录。', '确认退出');
    _confirmingExit = false;
    if (mounted && exit && ModalRoute.of(context)?.isCurrent == true) {
      await SystemNavigator.pop();
    }
  }

  Future<void> settings() async {
    if (busy || inSettings || ModalRoute.of(context)?.isCurrent != true) return;
    inSettings = true;
    final result = await Navigator.of(context).push<Preferences>(
        MaterialPageRoute(
            builder: (_) => SettingsPage(
                initial: widget.preferences,
                deck: deck,
                store: widget.app.store,
                updates: updates)));
    inSettings = false;
    if (!mounted) return;
    final loaded = widget.app.store.load();
    // 迁移独立于偏好保存，用户返回时也要看到新增项目。原有项目只追加，不改变选择。
    if (loaded.projects.length > deck.projects.length) {
      credentials.clear();
      deck = loaded;
      select(pi, ei, si);
    } else {
      setState(() {});
    }
    if (result == null) return;
    if (result.sessionMinutes != widget.preferences.sessionMinutes) {
      expiry?.cancel();
      credentials.clear();
    }
    widget.onSaved(result);
    notify('设置已保存');
  }

  Future<void> reviewReceipt() async {
    if (!ready || busy || !blocked) return;
    final t = target!;
    if (!await confirm(
        context,
        '确认已人工核对',
        '${t.caption}\n请求编号  ${deck.receiptFor(t)}\n\n仅在已独立核对远端记录、运行版本和该请求确未执行后，才解除本机保护。此操作不会重试发布或修改服务器。',
        '已核实，解除保护')) return;
    if (await save(deck.withReceipt(t, null))) select(pi, ei, si);
  }

  int credentialGeneration = 0;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _scheduleUpdate();
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      credentialGeneration++;
      expiry?.cancel();
      setState(credentials.clear);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    updates.removeListener(updateStatus);
    nextUpdate?.cancel();
    updates.dispose();
    _transfer.dispose();
    expiry?.cancel();
    credentials.clear();
    super.dispose();
  }

  void notify(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }
  }

  // 切换任意层级后强制重新读取远端，防止把上一个环境的状态或日志沿用到新环境。
  void select(int p, [int e = 0, int s = 0]) {
    setState(() {
      pi = p;
      ei = e;
      si = s;
      // 同一个 SSH 登录端点可能服务多个客户，切换现场不沿用上一个客户的凭据。
      if (credentials.isNotEmpty &&
          credentialScope != (project?.id, stage?.siteId)) {
        credentials.clear();
      }
      state = null;
      failure = null;
      recovery = null;
      refreshed = null;
      probedAt = null;
    });
  }

  Future<bool> save(Deck change) async {
    try {
      await widget.app.store.save(change);
      if (!mounted) return false;
      deck = change;
      return true;
    } catch (_) {
      notify('本机配置保存失败，尚未应用更改');
      return false;
    }
  }

  // 编辑目标、删除配置或移除共享指纹，可能使多个环境的核对编号失效。
  Future<bool> saveConfig(Deck change, {bool Function()? stillCurrent}) async {
    final droppedTargets = change.targets.length < deck.targets.length;
    final lost = <String>[];
    if (deck.receipts.length > change.receipts.length) {
      for (final t in deck.targets) {
        final id = deck.receiptFor(t);
        final pin = deck.pins[t.service.pinKey];
        if (id != null &&
            pin != null &&
            !change.receipts.containsKey(t.receiptKey(pin))) {
          lost.add('${t.caption}\n$id');
        }
      }
    }
    if (lost.isNotEmpty &&
        !await confirm(
            context,
            '仍有请求待核对',
            '继续会移除下列本机待核对记录。请先记下编号，并独立核实远端历史和运行版本。服务器上的状态不会改变。\n\n${lost.join("\n\n")}',
            '已核实并移除记录')) return false;
    if (stillCurrent != null && !stillCurrent()) {
      notify('确认期间项目选择或配置已变化，请重新操作。');
      return false;
    }
    if (!await save(change)) return false;
    if (droppedTargets || lost.isNotEmpty) {
      credentials.clear();
      artifacts.clear();
    }
    return true;
  }

  Future<void> addProject() async {
    final v = await nameDialog(context, deck.projects.map((p) => p.name),
        project: true);
    if (v != null &&
        await save(deck.withProjects(
            [...deck.projects, Project(v.name, id: requestId())]))) {
      select(deck.projects.length - 1);
    }
  }

  Future<void> saveStages(List<Stage> changes, int e, [int s = 0]) async {
    final projects = [...deck.projects]..[pi] = project!.withStages(changes);
    if (await saveConfig(deck.withProjects(projects))) select(pi, e, s);
  }

  Future<void> addStage() async {
    final all = project!.stages;
    final v = await nameDialog(context, all.map((e) => e.name));
    if (v != null) await saveStages([...all, v], all.length);
  }

  Future<void> service({Service? edit, Service? template}) async {
    final changed = await editService(context, deck, stage!,
        original: edit, template: template);
    if (changed == null) return;
    final services = [...stage!.services];
    if (edit == null) {
      services.add(changed);
    } else {
      services[si] = changed;
      credentials.remove(edit.endpoint);
    }
    await saveStages([...project!.stages]..[ei] = stage!.withServices(services),
        ei, services.indexOf(changed));
  }

  Future<void> manage(String mode) async {
    final t = target;
    if (mode == 'stage' &&
        stage!.id == stage!.environmentId &&
        sitesIn(project!, stage!).length > 1) {
      notify('此环境仍有其他现场，请先处理其他现场，再移除原始范围。');
      return;
    }
    if (mode == 'site' || mode == 'rename-site') {
      final before = project!;
      final active = stage!;
      final add = mode == 'site';
      final next = await siteDialog(context, before, active, add: add);
      if (!mounted || next == null || project != before || stage != active) {
        return;
      }
      await saveStages(
          next.stages, add ? next.stages.length - 1 : ei, add ? 0 : si);
      return;
    }
    if (mode == 'remote') {
      await remote(t!);
      return;
    }
    if (mode == 'edit') {
      await service(edit: t!.service);
      return;
    }
    if (mode == 'new') {
      await service();
      return;
    }
    if (mode == 'forget') {
      final s = t!.service;
      if (!await confirm(
          context,
          '移除已信任的指纹',
          '${s.address}\n${deck.pins[s.pinKey]}\n请先向管理员核实密钥变更。下次连接需重新验证。',
          '移除指纹')) return;
      if (await saveConfig(deck.withPin(s.pinKey, null))) {
        clearSession(keepOtherRequests: true);
      }
      return;
    }
    final removingProject = mode == 'project' ? project : null;
    final removingIndex = pi;
    final removingDeck = deck;
    final name = mode == 'project'
        ? project!.name
        : mode == 'stage'
            ? stage!.displayName
            : t!.service.displayName;
    if (!await confirm(
        context,
        '移除「$name」',
        mode == 'project'
            ? '服务器上的发布记录保持不变。本机任务索引、观察与本机恢复证明将清理；项目包另行保留。请先导出迁移清单，并在本地版本库移除不再需要的缓存。'
            : '这将移除本机的配置及其下属项，服务器和发布记录保持不变。',
        '从本机移除')) return;
    if (mode == 'project') {
      final id = removingProject!.id;
      bool current() =>
          mounted &&
          identical(deck, removingDeck) &&
          pi == removingIndex &&
          project?.id == id;
      if (!current()) {
        notify('项目选择已变化，请重新操作。');
        return;
      }
      final change = removingDeck
          .withProjects([...removingDeck.projects]..removeAt(removingIndex));
      if (await saveConfig(change, stillCurrent: current)) {
        select(0);
        try {
          await ProjectTaskHistoryStore.eraseProject(id, widget.app.store);
        } catch (_) {
          notify('项目已移除，但本机任务记录清理未完成，请检查设备存储后核实。');
        }
      }
    } else if (mode == 'stage') {
      await saveStages([...project!.stages]..removeAt(ei), 0);
    } else {
      await saveStages(
          [...project!.stages]..[ei] =
              stage!.withServices([...stage!.services]..removeAt(si)),
          ei);
    }
  }

  void clearSession({bool keepOtherRequests = false}) {
    widget.app.store.forgetRemotePasswords();
    expiry?.cancel();
    credentials.clear();
    artifacts.clear();
    // 清除会话不删除待核对记录，除非用户在重新查询后手动确认。
    select(pi, ei, si);
    notify(keepOtherRequests ? '已移除主机指纹并清除会话凭据' : '已清除凭据和临时制品引用，保留待核对请求');
  }

  /// 每次请求重新建连，只有同一 SSH 端点可暂时复用认证材料。
  Future<void> run(String action) async {
    if (busy || inSettings || target == null) return;
    final t = target!, s = t.service;
    final key = (t.project.id, s.id);
    final outstanding = deck.receiptFor(t);
    final mutate = action == 'deploy' || action == 'rollback';
    final lookup = mutate ? null : outstanding;
    if (mutate && (!ready || outstanding != null)) return;
    final expected = current;
    final fallback = previous;
    final expectedRevision = mutate ? state!['revision'] as String : null;
    setState(() {
      operation = '准备操作';
      progress = null;
    });
    var started = false;
    var keyChanged = false;
    String? dispatched;
    try {
      Artifact? file;
      DeploymentReview? review;
      String version = '';
      if (mutate) {
        if (action == 'deploy') {
          final old = artifacts[key];
          file = await selectArtifact(
              context, old?.stage != t.stage.displayName ? old : null);
          if (file == null || !mounted) return;
          setState(() => operation = '核验本机制品 SHA-256');
          review = await DeploymentReview.inspect(file);
          if (!mounted) return;
          setState(() => operation = '请核对目标及制品');
        }
        final value =
            await confirmChange(context, t, expected, fallback, review);
        if (value == null || !mounted) return;
        version = value;
      }
      if (!mounted) return;
      final generation = credentialGeneration;
      final auth = credentials[s.endpoint] ?? await askAuth(context, s);
      if (auth == null || !mounted) return;
      setState(() {
        operation = '连接 ${s.address}';
        failure = null;
        recovery = null;
      });
      final request = t.command(action,
          expected: expected,
          expectedRevision: expectedRevision,
          lookupRequestId: lookup,
          version: version,
          file: file?.name ?? '');
      started = true;
      final result = await widget.app.transport.run(
          host: s.host,
          port: s.port,
          user: s.user,
          password: auth.password,
          privateKey: auth.privateKey,
          request: request,
          onDispatch: mutate
              ? () async {
                  final String id = request['requestId'];
                  // 提交前持久化，不把密码、私钥、制品路径或日志写入待核对记录。
                  if (!await save(deck.withReceipt(t, id))) {
                    throw const TransportFailure('无法保存待核对编号，操作未提交');
                  }
                  dispatched = id;
                }
              : null,
          localPath: file?.path,
          expectedSha256: review?.sha256,
          verify: (fp) async {
            final connectionPin = widget.app.store.connectionPin(s.pinKey);
            if (connectionPin != null && connectionPin != fp) {
              keyChanged = true;
              return false;
            }
            final pin = deck.pins[s.pinKey];
            if (pin != null) {
              keyChanged = pin != fp;
              return !keyChanged;
            }
            if (!mounted || !await confirmPin(context, s, fp)) return false;
            return save(deck.withPin(s.pinKey, fp));
          },
          progress: (v) {
            if (mounted) {
              setState(() {
                progress = v < 1 ? v : null;
                operation =
                    v < 1 ? '传输制品  ${(v * 100).floor()}%' : '等待服务器校验与切换';
              });
            }
          });
      if (!mounted) return;
      // 回执不一致时保留待核对编号，不把来源加入跨环境复用列表。
      if (review != null &&
          result['ok'] == true &&
          result['sha256'] != review.sha256) {
        throw const TransportFailure('远端回执的制品摘要与确认内容不符。');
      }
      final ttl = widget.preferences.sessionMinutes;
      if (ttl > 0 && credentialGeneration == generation) {
        credentialScope = (t.project.id, t.stage.siteId);
        credentials[s.endpoint] = auth;
        expiry?.cancel();
        expiry = Timer(Duration(minutes: ttl), () {
          credentials.clear();
          if (mounted) setState(() {});
        });
      }
      final found = result['queriedChange'];
      final reconciled = lookup != null &&
          result['ok'] == true &&
          found is Json &&
          found['requestId'] == lookup &&
          found['ok'] is bool &&
          (found['action'] == 'deploy' || found['action'] == 'rollback');
      // 仅清除已取得确定结果的操作。远端 pending 仍需人工核实。
      if ((mutate && dispatched != null && result['pending'] != true) ||
          reconciled) {
        await save(deck.withReceipt(t, null));
        if (!mounted) return;
      }
      if (file != null &&
          result['ok'] == true &&
          result['sha256'] is String &&
          (result['sha256'] as String).length == 64) {
        artifacts[key] = Artifact(file.path, file.name, version,
            t.stage.displayName, result['sha256']);
      }
      setState(() {
        // 日志不表示做过实时探测。只有同一修订才能继续展示上次探测时间。
        if (action == 'logs' &&
            result['ok'] == true &&
            state?['runtime'] != null &&
            state?['revision'] == result['revision']) {
          state = {...result, 'runtime': state!['runtime']};
        } else {
          state = result;
          probedAt = action == 'status' && result['runtime'] != null
              ? DateTime.now()
              : null;
        }
        refreshed = DateTime.now();
        failure = result['ok'] == true ? null : result['error'] ?? '远端未确认操作结果';
        if (ready && lookup != null) {
          if (reconciled) {
            final verb = found['action'] == 'rollback' ? '回退' : '发布';
            final outcome = found['ok'] ? '成功' : '失败';
            recovery = '断线前的$verb ${found["version"]} $outcome。当前版本以本次查询为准。';
          } else {
            recovery = '尚未查到断线前的请求，请核对发布历史或稍后刷新。';
          }
        }
      });
      if (mutate && result['ok'] == true) {
        notify('${t.stage.displayName} · ${s.name} 已切换至 $version');
      }
    } catch (e) {
      if (!mounted) return;
      if (!started) {
        notify(e is TransportFailure ? e.message : '无法读取所选文件，请检查权限后重试');
        return;
      }
      credentials.remove(s.endpoint);
      // 主机不匹配或断线时不得盲目重试发布，必须先核实状态。
      setState(() {
        state = null;
        refreshed = null;
        if (dispatched != null) {
          recovery = '重新查询将核对本次操作。';
        }
        failure = keyChanged
            ? '服务器指纹已改变，连接已拒绝。请通过可信渠道核实主机身份。'
            : '${e is TransportFailure ? e.message : "未能获取远端结果，请检查 SSH 和 Python 3 环境。"}${mutate ? " 请先刷新状态，切勿重复提交。" : ""}';
      });
    } finally {
      if (mounted) {
        setState(() {
          operation = null;
          progress = null;
        });
      }
    }
  }

  bool collapsed = false;

  Widget sidebar(bool drawer) {
    final c = Theme.of(context).colorScheme;
    final compact = MediaQuery.sizeOf(context).height < 530;
    final alert = Theme.of(context).brightness == Brightness.dark
        ? const Color(0xffffc580)
        : const Color(0xff965100);
    void invoke(VoidCallback action) {
      if (drawer) Navigator.pop(context);
      action();
    }

    Widget section(String title, String tooltip, VoidCallback onAdd) =>
        Row(children: [
          const SizedBox(width: 10),
          Expanded(
              child: Text(title,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: c.onSurfaceVariant,
                      fontSize: 12,
                      fontWeight: FontWeight.w600))),
          IconButton(
              tooltip: tooltip,
              onPressed: busy ? null : () => invoke(onAdd),
              icon: const Icon(Icons.add, size: 19)),
        ]);

    Widget item(String name, IconData icon, VoidCallback onTap,
        {bool active = false, bool waiting = false}) {
      final fg = active ? c.primary : c.onSurface;
      return Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Tooltip(
              message: name,
              child: Material(
                color: active ? c.primaryContainer : Colors.transparent,
                borderRadius: BorderRadius.circular(7),
                child: InkWell(
                  onTap: busy ? null : () => invoke(onTap),
                  borderRadius: BorderRadius.circular(7),
                  child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 10),
                      child: Row(children: [
                        Icon(icon,
                            size: 18, color: active ? fg : c.onSurfaceVariant),
                        const SizedBox(width: 10),
                        Expanded(
                            child: Text(name,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    color: fg,
                                    fontSize: 14,
                                    fontWeight: active
                                        ? FontWeight.w600
                                        : FontWeight.w400))),
                        if (waiting)
                          Tooltip(
                              message: '有待核对请求',
                              child: Icon(Icons.pending_actions,
                                  size: 17, color: alert)),
                      ])),
                ),
              )));
    }

    final services = stage?.services ?? const <Service>[];
    final footer =
        Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const Divider(height: 18),
      if (credentials.isNotEmpty ||
          artifacts.isNotEmpty ||
          _sessions?.remembered == true)
        item('清除会话', Icons.lock_reset_rounded, clearSession),
      Tooltip(
          message: '设置',
          child: item('设置与更新', Icons.settings_outlined, settings)),
      Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 4, 14),
          child: Text(buildLabel,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: c.onSurfaceVariant))),
    ]);
    return Material(
        color: c.surface,
        child: SafeArea(
            child: Container(
                decoration: BoxDecoration(
                    border: Border(right: BorderSide(color: c.outlineVariant))),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Column(children: [
                  SizedBox(
                      height: 62,
                      child: Row(children: [
                        const SizedBox(width: 7),
                        Icon(Icons.layers_rounded, size: 26, color: c.primary),
                        const SizedBox(width: 8),
                        const Expanded(
                            child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Text('ReleaseDeck',
                                    style: TextStyle(
                                        fontWeight: FontWeight.w700,
                                        fontSize: 17)))),
                        IconButton(
                            tooltip: drawer ? '关闭项目列表' : '收起工作区',
                            onPressed: drawer
                                ? () => Navigator.pop(context)
                                : () => setState(() => collapsed = true),
                            icon: Icon(
                                drawer ? Icons.close : Icons.menu_open_rounded,
                                size: 20,
                                color: c.onSurfaceVariant)),
                      ])),
                  Expanded(
                      child: ListView(
                          padding: EdgeInsets.zero,
                          primary: false,
                          children: [
                        if (project != null)
                          item('项目发布', Icons.rocket_launch_outlined,
                              projectWorkspace),
                        if (drawer &&
                            (MediaQuery.sizeOf(context).width < 650 ||
                                MediaQuery.textScalerOf(context).scale(14) >
                                    21)) ...[
                          item('远程连接', Icons.terminal_rounded, remote),
                          item('文件直传', Icons.swap_horiz_rounded, transferFiles)
                        ],
                        const Divider(height: 20),
                        section('项目', '新建项目', addProject),
                        for (final (i, p) in deck.projects.indexed)
                          item(
                              p.name,
                              i == pi
                                  ? Icons.folder_open_rounded
                                  : Icons.folder_outlined, () {
                            if (i != pi) select(i);
                          },
                              active: i == pi,
                              waiting: p.stages.any((e) => e.services.any((s) =>
                                  deck.receiptFor(Target(p, e, s)) != null))),
                        if (services.isNotEmpty) ...[
                          const Divider(height: 26),
                          section('服务', '添加服务', () => service()),
                          for (final (i, s) in services.indexed)
                            item(s.displayName, Icons.dns_outlined, () {
                              if (i != si) select(pi, ei, i);
                            },
                                active: i == si,
                                waiting: deck.receiptFor(
                                        Target(project!, stage!, s)) !=
                                    null),
                        ],
                        if (compact) footer,
                      ])),
                  if (!compact) footer,
                ]))));
  }

  Widget configMenu() => PopupMenuButton<String>(
      enabled: !busy,
      tooltip: '管理配置',
      onSelected: manage,
      itemBuilder: (_) => [
            if (target != null) ...[
              const PopupMenuItem(value: 'new', child: Text('添加服务')),
              const PopupMenuItem(value: 'remote', child: Text('打开此主机终端')),
              const PopupMenuItem(value: 'edit', child: Text('编辑服务')),
              if (deck.pins.containsKey(target!.service.pinKey))
                const PopupMenuItem(value: 'forget', child: Text('移除主机指纹')),
              const PopupMenuItem(value: 'service', child: Text('移除当前服务')),
            ],
            const PopupMenuItem(value: 'site', child: Text('添加客户现场')),
            PopupMenuItem(
                value: 'rename-site',
                child: Text(stage!.site.isEmpty ? '设置现场名称' : '修改现场名称')),
            if (project!.stages.length > 1)
              if (stage!.id == stage!.environmentId &&
                  sitesIn(project!, stage!).length > 1)
                const PopupMenuItem<String>(
                    enabled: false, child: Text('须先移除其他现场'))
              else
                PopupMenuItem(
                    value: 'stage',
                    child: Text(stage!.site.isEmpty &&
                            sitesIn(project!, stage!).length == 1
                        ? '移除当前环境'
                        : '移除当前现场')),
            const PopupMenuItem(value: 'project', child: Text('移除当前项目'))
          ]);

  Widget heading(
      {required bool wide, required bool expanded, required bool inline}) {
    final colors = Theme.of(context).colorScheme;
    final title = project?.name ?? '发布工作台';
    final cached = credentials.containsKey(target?.service.endpoint);
    return Material(
        color: colors.surface,
        child: SafeArea(
            bottom: false,
            child: Container(
                padding: EdgeInsets.symmetric(horizontal: expanded ? 24 : 4),
                constraints: const BoxConstraints(minHeight: 58),
                decoration: BoxDecoration(
                    border: Border(
                        bottom: BorderSide(color: colors.outlineVariant))),
                child: Row(children: [
                  if (!expanded)
                    Builder(
                        builder: (ctx) => IconButton(
                            tooltip: wide ? '展开工作区' : '项目列表',
                            onPressed: wide
                                ? () => setState(() => collapsed = false)
                                : busy
                                    ? null
                                    : () => Scaffold.of(ctx).openDrawer(),
                            icon: const Icon(Icons.menu_rounded, size: 21))),
                  if (!expanded || project == null)
                    Expanded(
                        child: Tooltip(
                            message: title,
                            child: Text(title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 17,
                                    fontWeight: FontWeight.w600)))),
                  if (inline)
                    Expanded(flex: 3, child: environments())
                  else if (expanded && project != null)
                    Expanded(
                        child: Tooltip(
                            message: target?.caption ?? title,
                            child: Text(stage!.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600)))),
                  if (updates.available && wide)
                    TextButton.icon(
                        onPressed: busy ? null : settings,
                        icon: const Icon(Icons.system_update_alt, size: 18),
                        label: const Text('有新版本')),
                  if (deck.receipts.isNotEmpty)
                    PopupMenuButton<Target>(
                        tooltip: '待核对请求',
                        enabled: !busy,
                        onSelected: (t) => select(
                            deck.projects.indexOf(t.project),
                            t.project.stages.indexOf(t.stage),
                            t.stage.services.indexOf(t.service)),
                        itemBuilder: (_) => [
                              for (final t in deck.targets)
                                if (deck.receiptFor(t) != null)
                                  PopupMenuItem(
                                      value: t, child: Text(t.caption)),
                            ],
                        child: Padding(
                            padding: const EdgeInsets.all(8),
                            child: Row(children: [
                              Icon(Icons.pending_actions,
                                  size: 18, color: colors.error),
                              Text(
                                  wide
                                      ? ' 待核对  ${deck.receipts.length}'
                                      : ' ${deck.receipts.length}',
                                  style: TextStyle(color: colors.error)),
                            ]))),
                  if (wide && target != null)
                    Tooltip(
                        message: cached ? '会话已验证' : '未缓存凭据',
                        child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            child: Icon(
                                cached
                                    ? Icons.lock_open_outlined
                                    : Icons.lock_outline,
                                size: 17,
                                color: colors.onSurfaceVariant))),
                  if (!expanded)
                    IconButton(
                        tooltip: '设置',
                        onPressed: busy ? null : settings,
                        icon: Badge(
                            isLabelVisible: !wide && updates.available,
                            child:
                                const Icon(Icons.settings_outlined, size: 21))),
                  if (project != null) configMenu(),
                ]))));
  }

  Widget environments() {
    final colors = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final caution = dark ? const Color(0xffffc580) : const Color(0xff965100);
    final phone = MediaQuery.sizeOf(context).width < 480;
    Widget option(int i, Stage e) {
      final accent = e.protected ? caution : colors.primary;
      final selected = i == ei;
      return ChoiceChip(
        labelPadding: EdgeInsets.symmetric(horizontal: phone ? 2 : 6),
        padding: EdgeInsets.symmetric(horizontal: phone ? 5 : 8, vertical: 4),
        showCheckmark: false,
        selected: selected,
        selectedColor:
            e.protected ? caution.withOpacity(.12) : colors.primaryContainer,
        backgroundColor: Colors.transparent,
        side: BorderSide.none,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        avatar: e.protected
            ? Icon(Icons.shield_outlined,
                size: 15, color: selected ? accent : colors.onSurfaceVariant)
            : null,
        label: Text(sitesIn(project!, e).length == 1 ? e.displayName : e.name,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        labelStyle: TextStyle(
            color: selected ? accent : colors.onSurfaceVariant,
            fontSize: 14,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500),
        onSelected: busy
            ? null
            : (_) {
                if (i != ei) select(pi, i);
              },
      );
    }

    return Wrap(
        spacing: phone ? 2 : 6,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final e in environmentChoices(project!, stage!))
            Tooltip(
                message:
                    e.protected ? '${e.displayName} · 操作保护' : e.displayName,
                child: option(project!.stages.indexOf(e), e)),
          if (sitesIn(project!, stage!).length > 1)
            SiteSelector(
                project: project!,
                stage: stage!,
                onSelect: busy
                    ? null
                    : (chosen) => select(pi, project!.stages.indexOf(chosen))),
          IconButton(
              tooltip: '新建环境',
              onPressed: busy ? null : addStage,
              icon: Icon(Icons.add, size: 19, color: colors.onSurfaceVariant)),
        ]);
  }

  Widget empty() {
    final c = Theme.of(context).colorScheme;
    if (project == null) {
      return GettingStarted(onCreate: addProject, onSettings: settings);
    }
    final templates =
        project!.stages.where((e) => e.services.isNotEmpty).toList();
    return Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(children: [
              Icon(Icons.dns_outlined, size: 36, color: c.primary),
              const SizedBox(height: 16),
              Text(
                  stage!.site.isEmpty
                      ? '为${stage!.name}环境添加服务'
                      : '为${stage!.displayName}添加服务',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 22, fontWeight: FontWeight.w700)),
              const SizedBox(height: 10),
              Text('指定 Linux 主机和独立部署目录。首次连接时验证主机指纹。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: c.onSurfaceVariant, height: 1.6)),
              const SizedBox(height: 20),
              FilledButton.icon(
                  onPressed: () => service(),
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('添加服务')),
              if (templates.isNotEmpty)
                PopupMenuButton<Service>(
                    onSelected: (v) => service(template: v),
                    itemBuilder: (_) => [
                          for (final e in templates)
                            for (final s in e.services)
                              PopupMenuItem(
                                  value: s,
                                  child: Text(
                                      '${e.displayName} / ${s.displayName}'))
                        ],
                    child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text('参考其他环境的服务',
                            style: TextStyle(color: c.primary)))),
            ])));
  }

  Widget overview({required bool expanded}) {
    final t = target!;
    final id = deck.receiptFor(t);
    final waiting = state?['pendingRequestId'] ?? id;
    final canChange = ready && !blocked;
    final canQuery = ready || failure != null;
    final actions = Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          OutlinedButton.icon(
              key: const ValueKey('project.open'),
              onPressed: busy ? null : projectWorkspace,
              icon: const Icon(Icons.rocket_launch_outlined, size: 18),
              label: const Text('项目发版')),
          if (canChange) ...[
            FilledButton.icon(
                onPressed: () => run('deploy'),
                icon: Icon(
                    t.stage.protected
                        ? Icons.shield_outlined
                        : Icons.upload_rounded,
                    size: 18),
                label: const Text('发布新版本')),
            OutlinedButton.icon(
                onPressed: previous.isEmpty ? null : () => run('rollback'),
                icon: const Icon(Icons.restore_rounded, size: 18),
                label: const Text('回退')),
          ] else
            FilledButton.icon(
                onPressed: () => run('status'),
                icon: const Icon(Icons.sync_rounded, size: 19),
                label: Text(canQuery ? '重新查询' : '连接并查看')),
          if (ready)
            IconButton(
                tooltip: '刷新状态',
                onPressed: () => run('status'),
                icon: const Icon(Icons.refresh_rounded, size: 21)),
          if (ready && blocked)
            TextButton(onPressed: reviewReceipt, child: const Text('人工核对')),
        ]);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      WorkbenchSummary(
          target: t,
          status: state,
          refreshed: refreshed,
          probed: probedAt,
          trusted: deck.pins.containsKey(t.service.pinKey),
          waiting: waiting,
          failed: failure,
          notice: recovery,
          operation: operation,
          progress: progress,
          actions: actions,
          onService: expanded
              ? null
              : (i) {
                  if (i != si) select(pi, ei, i);
                }),
      const SizedBox(height: 22),
      Activity(
          key: ValueKey(t.destination),
          status: state,
          service: t.service,
          onLogs: busy ? null : () => run('logs'))
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final remote = _sessions;
    final count = remote?.connected ?? 0;
    return PopScope(
        canPop: _area == WorkArea.dashboard && !_hasWork,
        onPopInvoked: (popped) {
          if (!popped) unawaited(_back());
        },
        child: WorkTabs(
            active: _area,
            open: busy ? null : _switch,
            remoteAlert: remote?.disconnected == true,
            transfer: _transfer,
            remoteLabel: _area == WorkArea.remote
                ? ''
                : remote?.disconnected == true
                    ? (count > 0 ? '$count 在线' : '已断开')
                    : count > 0
                        ? '$count 在线'
                        : remote?.connecting == true
                            ? '连接中'
                            : '',
            home: _dashboard(context),
            remote: !_hasRemote
                ? null
                : ServerWorkspace(
                    store: widget.app.store,
                    source: _openInstance,
                    active: _area == WorkArea.remote,
                    onHome: _goHome,
                    onClose: _closeRemote,
                    onStatus: (status) {
                      if (mounted && _hasRemote && status != _sessions) {
                        setState(() => _sessions = status);
                      }
                    }),
            direct: !_hasDirect
                ? null
                : DirectPage(
                    onHome: _goHome,
                    onClose: _closeDirect,
                    onStatus: (status) {
                      if (!mounted || !_hasDirect) return;
                      _transfer.value =
                          (label: status.label, attention: status.attention);
                      if (_hasFiles != status.dirty) {
                        setState(() => _hasFiles = status.dirty);
                      }
                    })));
  }

  Widget _dashboard(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
    final wide = size.width >= 960 && scale <= 1.5;
    final expanded = wide && !collapsed;
    final phone = size.width < 650;
    final padding = EdgeInsets.symmetric(horizontal: phone ? 16 : 30);
    // 长环境名和大字体随页面滚动，避免多行工具区挤占窄窗的可操作空间。
    final simple = project != null &&
        project!.stages.length <= 5 &&
        project!.stages.every((s) => s.site.isEmpty && s.name.length <= 4) &&
        scale <= 1.2;
    final inline =
        expanded && simple && size.width >= 1120 && size.height > 480;
    final sticky = simple && !inline && size.height >= 650;
    final tabs = Padding(padding: padding, child: environmentsIfNeeded(inline));
    return CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.comma, control: true):
              settings,
          const SingleActivator(LogicalKeyboardKey.comma, meta: true): settings,
          const SingleActivator(LogicalKeyboardKey.keyP,
              control: true, shift: true): projectWorkspace,
          const SingleActivator(LogicalKeyboardKey.keyF,
              control: true, shift: true): transferFiles,
          const SingleActivator(LogicalKeyboardKey.keyR,
              control: true, shift: true): remote,
          const SingleActivator(LogicalKeyboardKey.f5): () {
            if (!busy &&
                target != null &&
                ModalRoute.of(context)?.isCurrent == true) run('status');
          }
        },
        child: Focus(
            autofocus: true,
            child: Scaffold(
              key: _home,
              drawer: wide || busy ? null : Drawer(child: sidebar(true)),
              body: Row(children: [
                if (expanded) SizedBox(width: 206, child: sidebar(false)),
                Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                      heading(wide: wide, expanded: expanded, inline: inline),
                      Expanded(
                          child: SafeArea(
                              top: false,
                              child: Align(
                                  alignment: Alignment.topCenter,
                                  child: ConstrainedBox(
                                      constraints:
                                          const BoxConstraints(maxWidth: 1380),
                                      child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            if (sticky) tabs,
                                            Expanded(
                                                child: ListView(
                                                    key: ValueKey((pi, ei, si)),
                                                    padding: EdgeInsets.zero,
                                                    children: [
                                                  if (!sticky &&
                                                      !inline &&
                                                      project != null)
                                                    tabs,
                                                  Padding(
                                                      padding: padding.copyWith(
                                                          top: target == null
                                                              ? (phone
                                                                  ? 34
                                                                  : 62)
                                                              : inline
                                                                  ? 22
                                                                  : 12,
                                                          bottom: 32),
                                                      child: target == null
                                                          ? empty()
                                                          : overview(
                                                              expanded:
                                                                  expanded)),
                                                ])),
                                          ]))))),
                    ])),
              ]),
            )));
  }

  Widget environmentsIfNeeded(bool inline) =>
      inline || project == null ? const SizedBox.shrink() : environments();
}
