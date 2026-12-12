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
import 'settings.dart';
import 'update_panel.dart';
import 'updates.dart';
import 'workbench.dart';
import 'transport.dart';

const ink = Color(0xff172641);
const indigo = Color(0xff4056d5);
const muted = Color(0xff62708c);
const teal = Color(0xff147762);
const amber = Color(0xffae5017);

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
    final colors = ColorScheme.fromSeed(
            seedColor: indigo, brightness: brightness)
        .copyWith(
            primary: dark ? const Color(0xffb4c4ff) : const Color(0xff3356d4),
            surface: dark ? const Color(0xff182234) : Colors.white,
            onSurface: dark ? const Color(0xffedf2fc) : ink,
            onSurfaceVariant:
                dark ? const Color(0xffacbad1) : const Color(0xff576881),
            outlineVariant:
                dark ? const Color(0xff324058) : const Color(0xffdfe5ef));
    final shape =
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(10));
    return ThemeData(
        useMaterial3: true,
        colorScheme: colors,
        brightness: brightness,
        scaffoldBackgroundColor:
            dark ? const Color(0xff0f1726) : const Color(0xfff3f6fb),
        dialogBackgroundColor: colors.surface,
        appBarTheme: AppBarTheme(
            backgroundColor: colors.surface,
            foregroundColor: colors.onSurface,
            elevation: 0,
            surfaceTintColor: Colors.transparent),
        cardTheme: CardTheme(
            elevation: 0,
            color: colors.surface,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(color: colors.outlineVariant))),
        inputDecorationTheme: InputDecorationTheme(
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            enabledBorder: OutlineInputBorder(
                borderSide: BorderSide(color: colors.outlineVariant),
                borderRadius: BorderRadius.circular(10))),
        filledButtonTheme: FilledButtonThemeData(
            style: FilledButton.styleFrom(
                shape: shape, minimumSize: const Size(0, 44))),
        outlinedButtonTheme: OutlinedButtonThemeData(
            style: OutlinedButton.styleFrom(
                foregroundColor: colors.onSurface,
                side: BorderSide(color: colors.outlineVariant),
                shape: shape,
                minimumSize: const Size(0, 44))));
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
      title: 'ReleaseDeck',
      debugShowCheckedModeBanner: false,
      theme: palette(Brightness.light),
      darkTheme: palette(Brightness.dark),
      themeMode: preferences.theme,
      home: Dashboard(widget,
          preferences: preferences,
          onSaved: (p) => setState(() => preferences = p)));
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

class _DashboardState extends State<Dashboard> {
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
  final artifacts = <(String, String), Artifact>{};
  // 同名服务可跨环境复用制品，断线核对却必须精确到目标、登录端点和目录。
  late final UpdateController updates;
  DateTime? checkedAt, probedAt;
  Timer? expiry;
  bool inSettings = false;
  bool get blocked => target != null && deck.receiptFor(target!) != null;

  @override
  void initState() {
    super.initState();
    final prefs = widget.preferences;
    final index = deck.projects.indexWhere((p) => p.name == prefs.project);
    if (index >= 0) {
      pi = index;
      final environment =
          project!.stages.indexWhere((e) => e.name == prefs.stage);
      if (environment >= 0) {
        ei = environment;
        final service =
            stage!.services.indexWhere((s) => s.name == prefs.service);
        if (service >= 0) si = service;
      }
    }
    final last = widget.app.store.lastAttempt;
    checkedAt = last.at;
    updates = UpdateController(
        currentTag: comparisonTag,
        updates: widget.app.updates,
        previousTag: checkedAt == null ? null : last.tag,
        previousFailure: checkedAt != null && last.failed)
      ..addListener(updateStatus);
    if (prefs.recovered) {
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => notify('偏好设置无法读取。已暂停自动检查与凭据缓存，请打开设置重新保存。'));
    }
    if (widget.app.checkOnLaunch && prefs.autoCheck) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            (checkedAt == null ||
                DateTime.now().difference(checkedAt!).inHours >= 24 ||
                checkedAt!.isAfter(DateTime.now()))) {
          unawaited(updates.check());
        }
      });
    }
  }

  void updateStatus() {
    if (!mounted) return;
    final value = updates.checkedAt;
    if (value != null && checkedAt != value) {
      checkedAt = value;
      unawaited(widget.app.store
          .recordCheck(value,
              tag: updates.latestTag, failed: updates.error != null)
          .catchError((_) => notify('未能保存更新检查结果')));
    }
    if (!inSettings) setState(() {});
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
    setState(() {});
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

  @override
  void dispose() {
    updates.removeListener(updateStatus);
    updates.dispose();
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
  Future<bool> saveConfig(Deck change) async {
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
        await save(deck.withProjects([...deck.projects, Project(v.name)]))) {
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
    final name = mode == 'project'
        ? project!.name
        : mode == 'stage'
            ? stage!.name
            : t!.service.name;
    if (!await confirm(
        context, '移除「$name」', '这将移除本机的配置及其下属项，服务器和发布记录保持不变。', '从本机移除')) return;
    if (mode == 'project') {
      if (await saveConfig(
          deck.withProjects([...deck.projects]..removeAt(pi)))) {
        select(0);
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
    final key = (t.project.name, s.name);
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
      String version = '';
      if (mutate) {
        if (action == 'deploy') {
          final old = artifacts[key];
          file = await selectArtifact(
              context, old?.stage != t.stage.name ? old : null);
          if (file == null || !mounted) return;
        }
        final value = await confirmChange(context, t, expected, fallback, file);
        if (value == null || !mounted) return;
        version = value;
      }
      if (!mounted) return;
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
          expectedSha256: file?.digest,
          verify: (fp) async {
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
      final ttl = widget.preferences.sessionMinutes;
      if (ttl > 0) {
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
        artifacts[key] = Artifact(
            file.path, file.name, version, t.stage.name, result['sha256']);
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
        notify('${t.stage.name} · ${s.name} 已切换至 $version');
      }
    } catch (e) {
      if (!mounted) return;
      if (!started) {
        notify('无法读取所选文件，请检查权限后重试');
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

  Widget sidebar(bool drawer) {
    final compact = MediaQuery.sizeOf(context).height < 600;
    return ColoredBox(
        color: const Color(0xff111e34),
        child: SafeArea(
            child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(height: compact ? 14 : 26),
                      Row(children: [
                        const SizedBox(width: 6),
                        Container(
                            width: 35,
                            height: 35,
                            decoration: BoxDecoration(
                                color: const Color(0xff5ce0c2),
                                borderRadius: BorderRadius.circular(10)),
                            child: const Icon(Icons.layers_rounded,
                                size: 24, color: Color(0xff102944))),
                        const SizedBox(width: 11),
                        const Expanded(
                            child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Text('ReleaseDeck',
                                    style: TextStyle(
                                        fontSize: 21,
                                        fontWeight: FontWeight.w800,
                                        color: Colors.white)))),
                      ]),
                      SizedBox(height: compact ? 10 : 30),
                      Row(children: [
                        const SizedBox(width: 9),
                        const Expanded(
                            child: Text('项目工作区',
                                style: TextStyle(
                                    color: Color(0xffadbed8), fontSize: 13))),
                        IconButton(
                            tooltip: '新建项目',
                            onPressed: busy
                                ? null
                                : () {
                                    if (drawer) {
                                      Navigator.pop(context);
                                    }
                                    addProject();
                                  },
                            icon: const Icon(Icons.add_rounded,
                                color: Colors.white, size: 20)),
                      ]),
                      Expanded(
                          child: ListView.builder(
                              itemCount: deck.projects.length,
                              itemBuilder: (ctx, i) {
                                final p = deck.projects[i];
                                final active = i == pi;
                                final waiting = p.stages.any((e) => e.services
                                    .any((s) =>
                                        deck.receiptFor(Target(p, e, s)) !=
                                        null));
                                return Padding(
                                    padding:
                                        const EdgeInsets.symmetric(vertical: 3),
                                    child: Material(
                                        color: active
                                            ? const Color(0xff263e61)
                                            : Colors.transparent,
                                        borderRadius: BorderRadius.circular(10),
                                        child: ListTile(
                                            enabled: !busy,
                                            selected: active,
                                            contentPadding:
                                                const EdgeInsets.symmetric(
                                                    horizontal: 12),
                                            leading: Icon(
                                                active
                                                    ? Icons.folder_open_rounded
                                                    : Icons.folder_outlined,
                                                size: 21,
                                                color: active
                                                    ? const Color(0xff67e3c3)
                                                    : Colors.white60),
                                            minLeadingWidth: 20,
                                            horizontalTitleGap: 10,
                                            title: Text(p.name,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                    color: Colors.white,
                                                    fontSize: 14,
                                                    fontWeight: active
                                                        ? FontWeight.w700
                                                        : FontWeight.w400)),
                                            trailing: waiting
                                                ? const Tooltip(
                                                    message: '有待核对请求',
                                                    child: Icon(
                                                        Icons.pending_actions,
                                                        color:
                                                            Color(0xffffc27a),
                                                        size: 18))
                                                : null,
                                            onTap: () {
                                              if (drawer) {
                                                Navigator.pop(context);
                                              }
                                              select(i);
                                            })));
                              })),
                      const Divider(color: Color(0xff2b3c54)),
                      if (credentials.isNotEmpty || artifacts.isNotEmpty)
                        TextButton.icon(
                            style: TextButton.styleFrom(
                                foregroundColor: Colors.white,
                                alignment: Alignment.centerLeft),
                            onPressed: busy ? null : clearSession,
                            icon: const Icon(Icons.lock_outline, size: 19),
                            label: const Text('清除会话')),
                      ListTile(
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 10),
                          minLeadingWidth: 18,
                          leading: const Icon(Icons.settings_outlined,
                              color: Colors.white70, size: 21),
                          title: const Text('设置与更新',
                              style:
                                  TextStyle(color: Colors.white, fontSize: 14)),
                          trailing: updates.available
                              ? const Icon(Icons.fiber_new,
                                  color: Color(0xff65e4c3))
                              : null,
                          onTap: busy
                              ? null
                              : () {
                                  if (drawer) {
                                    Navigator.pop(context);
                                  }
                                  settings();
                                }),
                      const Padding(
                          padding: EdgeInsets.fromLTRB(10, 0, 4, 16),
                          child: Text(buildLabel,
                              style: TextStyle(
                                  fontSize: 12, color: Color(0xffa6b9d3)))),
                    ]))));
  }

  Widget configMenu() => PopupMenuButton<String>(
      enabled: !busy,
      tooltip: '管理配置',
      onSelected: manage,
      itemBuilder: (_) => [
            if (target != null) ...[
              const PopupMenuItem(value: 'new', child: Text('添加服务')),
              const PopupMenuItem(value: 'edit', child: Text('编辑服务')),
              if (deck.pins.containsKey(target!.service.pinKey))
                const PopupMenuItem(value: 'forget', child: Text('移除主机指纹')),
              const PopupMenuItem(value: 'service', child: Text('移除当前服务')),
            ],
            if (project!.stages.length > 1)
              const PopupMenuItem(value: 'stage', child: Text('移除当前环境')),
            const PopupMenuItem(value: 'project', child: Text('移除当前项目'))
          ]);

  Widget heading(bool wide) {
    final colors = Theme.of(context).colorScheme;
    final projectName = project?.name ?? '发布工作台';
    return Material(
        color: colors.surface,
        child: SafeArea(
            bottom: false,
            child: Container(
                height: wide ? 72 : 58,
                padding: EdgeInsets.symmetric(horizontal: wide ? 30 : 4),
                decoration: BoxDecoration(
                    border: Border(
                        bottom: BorderSide(color: colors.outlineVariant))),
                child: Row(children: [
                  if (!wide)
                    Builder(
                        builder: (ctx) => IconButton(
                            tooltip: '项目列表',
                            onPressed: busy
                                ? null
                                : () => Scaffold.of(ctx).openDrawer(),
                            icon: const Icon(Icons.menu))),
                  if (wide) ...[
                    Icon(Icons.space_dashboard_outlined,
                        size: 20, color: colors.primary),
                    const SizedBox(width: 10),
                    Text('发布工作台',
                        style: TextStyle(
                            color: colors.onSurfaceVariant,
                            fontWeight: FontWeight.w500)),
                    if (project != null)
                      const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 8),
                          child: Icon(Icons.chevron_right, size: 18)),
                  ],
                  Expanded(
                      child: Tooltip(
                          message: target?.caption ?? projectName,
                          child: Text(
                              !wide || project != null
                                  ? ((project?.stages.length ?? 0) > 5 ||
                                          MediaQuery.sizeOf(context).height <
                                              610
                                      ? target?.caption ?? projectName
                                      : projectName)
                                  : '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: wide ? 20 : 17,
                                  fontWeight: FontWeight.w700)))),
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
                                      value: t, child: Text(t.caption))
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
                  if (wide && target != null) ...[
                    const SizedBox(width: 16),
                    Icon(
                        credentials.containsKey(target!.service.endpoint)
                            ? Icons.lock_open_outlined
                            : Icons.lock_outline,
                        size: 16,
                        color: colors.onSurfaceVariant),
                    const SizedBox(width: 6),
                    Text(
                        credentials.containsKey(target!.service.endpoint)
                            ? '会话已验证'
                            : '未缓存凭据',
                        style: TextStyle(
                            fontSize: 12, color: colors.onSurfaceVariant)),
                    const SizedBox(width: 12)
                  ],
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
    final phone = MediaQuery.sizeOf(context).width < 460;
    final colors = Theme.of(context).colorScheme;
    return Wrap(
        spacing: phone ? 4 : 8,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final (i, e) in project!.stages.indexed)
            ChoiceChip(
                labelPadding:
                    phone ? const EdgeInsets.symmetric(horizontal: 4) : null,
                visualDensity:
                    phone ? VisualDensity.compact : VisualDensity.standard,
                showCheckmark: false,
                selected: i == ei,
                selectedColor:
                    e.protected ? colors.tertiaryContainer : colors.primary,
                backgroundColor: colors.surface,
                side: BorderSide(
                    color:
                        i == ei ? Colors.transparent : colors.outlineVariant),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(9)),
                avatar: e.protected
                    ? Icon(Icons.shield_outlined,
                        size: 15,
                        color: i == ei
                            ? colors.onTertiaryContainer
                            : colors.onSurfaceVariant)
                    : null,
                label: Text(e.name, overflow: TextOverflow.ellipsis),
                labelStyle: TextStyle(
                    color: i != ei
                        ? colors.onSurface
                        : i == ei && e.protected
                            ? colors.onTertiaryContainer
                            : colors.onPrimary,
                    fontWeight: i == ei ? FontWeight.w700 : FontWeight.w500),
                onSelected: busy ? null : (_) => select(pi, i)),
          IconButton(
              tooltip: '新建环境',
              onPressed: busy ? null : addStage,
              icon: Icon(Icons.add_circle_outline,
                  size: 20, color: colors.primary)),
        ]);
  }

  Widget serviceSelector() {
    final s = target!.service;
    final colors = Theme.of(context).colorScheme;
    return Row(children: [
      Icon(Icons.dns_outlined, color: colors.primary, size: 22),
      const SizedBox(width: 10),
      Expanded(
          child: DropdownButtonHideUnderline(
              child: DropdownButton<int>(
                  isExpanded: true,
                  value: si,
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w700, color: colors.onSurface),
                  items: [
                    for (final (i, v) in stage!.services.indexed)
                      DropdownMenuItem(
                          value: i,
                          child: Text(v.name, overflow: TextOverflow.ellipsis))
                  ],
                  onChanged: busy ? null : (v) => select(pi, ei, v!)))),
      IconButton(
          tooltip: '编辑服务',
          onPressed: busy ? null : () => service(edit: s),
          icon: const Icon(Icons.tune, size: 20)),
      IconButton(
          tooltip: '添加服务',
          onPressed: busy ? null : () => service(),
          icon: const Icon(Icons.add, size: 21)),
    ]);
  }

  Widget empty() {
    final colors = Theme.of(context).colorScheme;
    if (project == null) {
      return GettingStarted(onCreate: addProject, onSettings: settings);
    }
    final templates =
        project!.stages.where((e) => e.services.isNotEmpty).toList();
    return Card(
        margin: EdgeInsets.zero,
        child: Padding(
            padding: const EdgeInsets.all(22),
            child: Column(children: [
              const SizedBox(height: 26),
              DecoratedBox(
                  decoration: BoxDecoration(
                      color: colors.primaryContainer,
                      borderRadius: BorderRadius.circular(20)),
                  child: Padding(
                      padding: const EdgeInsets.all(18),
                      child: Icon(Icons.dns_outlined,
                          color: colors.onPrimaryContainer, size: 42))),
              const SizedBox(height: 22),
              Text('为${stage!.name}环境添加服务',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                      color: colors.onSurface)),
              const SizedBox(height: 10),
              Text('指定 Linux 服务器和独立部署目录。首次连接时验证主机指纹。',
                  textAlign: TextAlign.center,
                  style:
                      TextStyle(color: colors.onSurfaceVariant, height: 1.6)),
              const SizedBox(height: 24),
              FilledButton.icon(
                  onPressed: () => service(),
                  icon: const Icon(Icons.add),
                  label: const Text('添加服务')),
              if (templates.isNotEmpty)
                PopupMenuButton<Service>(
                    onSelected: (v) => service(template: v),
                    itemBuilder: (_) => [
                          for (final e in templates)
                            for (final s in e.services)
                              PopupMenuItem(
                                  value: s,
                                  child: Text('${e.name} / ${s.name}'))
                        ],
                    child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text('参考其他环境的服务',
                            style: TextStyle(color: colors.primary)))),
              const SizedBox(height: 28),
            ])));
  }

  Widget overview() {
    final t = target!;
    final pin = t.service.pinKey;
    final id = deck.receiptFor(t);
    final waiting = state?['pendingRequestId'] ?? id;
    final protected = t.stage.protected;
    final colors = Theme.of(context).colorScheme;
    final canChange = ready && !blocked;
    final canQuery = ready || failure != null;
    final actions = Wrap(
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (canChange) ...[
            FilledButton.icon(
                onPressed: () => run('deploy'),
                style: protected
                    ? FilledButton.styleFrom(
                        backgroundColor: colors.error,
                        foregroundColor: colors.onError)
                    : null,
                icon: Icon(
                    protected ? Icons.shield_outlined : Icons.upload_rounded,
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
                icon: const Icon(Icons.refresh_rounded)),
          if (ready && blocked)
            TextButton(onPressed: reviewReceipt, child: const Text('人工核对')),
        ]);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      WorkbenchSummary(
          target: t,
          status: state,
          refreshed: refreshed,
          probed: probedAt,
          trusted: deck.pins.containsKey(pin),
          waiting: waiting,
          failed: failure,
          notice: recovery,
          operation: operation,
          progress: progress,
          actions: actions),
      const SizedBox(height: 16),
      Activity(
          key: ValueKey(t.destination),
          status: state,
          service: t.service,
          onLogs: busy ? null : () => run('logs'))
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 930;
    final compact = MediaQuery.sizeOf(context).width < 700;
    return CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.comma, control: true):
              settings,
          const SingleActivator(LogicalKeyboardKey.comma, meta: true): settings,
          const SingleActivator(LogicalKeyboardKey.f5): () {
            if (!busy &&
                target != null &&
                ModalRoute.of(context)?.isCurrent == true) run('status');
          }
        },
        child: Focus(
            autofocus: true,
            child: Scaffold(
                drawer: wide || busy ? null : Drawer(child: sidebar(true)),
                body: Row(children: [
                  if (wide) SizedBox(width: 228, child: sidebar(false)),
                  Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                        heading(wide),
                        Expanded(
                            child: SafeArea(
                                top: false,
                                child: LayoutBuilder(builder: (context, slot) {
                                  final padding = EdgeInsets.symmetric(
                                      horizontal: compact ? 14 : 30);
                                  final tools = Padding(
                                      padding: padding.copyWith(
                                          top: compact ? 6 : 16,
                                          bottom: compact ? 4 : 14),
                                      child: LayoutBuilder(builder: (ctx, box) {
                                        if (project == null) {
                                          return const SizedBox.shrink();
                                        }
                                        if (target == null) {
                                          return environments();
                                        }
                                        if (box.maxWidth < 790 ||
                                            project!.stages.length > 5) {
                                          return Column(
                                              mainAxisSize: MainAxisSize.min,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: [
                                                environments(),
                                                serviceSelector()
                                              ]);
                                        }
                                        return Row(children: [
                                          Expanded(
                                              flex: 6, child: environments()),
                                          const SizedBox(width: 22),
                                          Expanded(
                                              flex: 4, child: serviceSelector())
                                        ]);
                                      }));
                                  final sticky = slot.maxHeight >= 525 &&
                                      (project?.stages.length ?? 0) <= 5 &&
                                      MediaQuery.textScalerOf(context)
                                              .scale(16) <=
                                          19;
                                  return Align(
                                      alignment: Alignment.topCenter,
                                      child: ConstrainedBox(
                                          constraints: const BoxConstraints(
                                              maxWidth: 1320),
                                          child: Column(children: [
                                            if (sticky) tools,
                                            Expanded(
                                                child: ListView(
                                                    key: ValueKey((pi, ei, si)),
                                                    padding: EdgeInsets.zero,
                                                    children: [
                                                  if (!sticky) tools,
                                                  Padding(
                                                      padding: padding.copyWith(
                                                          bottom: 32,
                                                          top: project == null
                                                              ? 20
                                                              : 0),
                                                      child: target == null
                                                          ? empty()
                                                          : overview())
                                                ])),
                                          ])));
                                })))
                      ]))
                ]))));
  }
}
