import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'activity.dart';
import 'auth.dart';
import 'deck.dart';
import 'dialogs.dart';
import 'service_form.dart';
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
    runApp(ReleaseDeck(store: store, initial: store.load()));
  } catch (_) {
    // 加载失败时禁止以空配置覆盖已有项目与信任过的指纹。
    runApp(const MaterialApp(
        home: Scaffold(
            body: Center(child: Text('本机配置无法读取。已保留原始数据，请检查存储空间和客户端版本。')))));
  }
}

class ReleaseDeck extends StatelessWidget {
  final DeckStore store;
  final Deck initial;
  final SshTransport transport;
  const ReleaseDeck(
      {super.key,
      required this.store,
      required this.initial,
      this.transport = const SshTransport()});
  @override
  Widget build(BuildContext context) => MaterialApp(
      title: 'ReleaseDeck',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
          useMaterial3: true,
          colorScheme:
              ColorScheme.fromSeed(seedColor: indigo).copyWith(primary: indigo),
          scaffoldBackgroundColor: const Color(0xfff4f6fb),
          dialogBackgroundColor: Colors.white,
          inputDecorationTheme: const InputDecorationTheme(
              border: OutlineInputBorder(),
              filled: true,
              fillColor: Colors.white),
          filledButtonTheme: FilledButtonThemeData(
              style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 44),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(11)))),
          outlinedButtonTheme: OutlinedButtonThemeData(
              style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 44),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(11))))),
      home: Dashboard(this));
}

class Dashboard extends StatefulWidget {
  final ReleaseDeck app;
  const Dashboard(this.app, {super.key});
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
  final unconfirmed = <(String, String, String), String>{};
  Timer? expiry;

  @override
  void dispose() {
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
    });
  }

  Future<bool> save(Deck change) async {
    try {
      await widget.app.store.save(change);
      if (!mounted) return false;
      // 保存成功后才丢弃已移除、改址或不再受信任的目标，其他环境仍可核对。
      if (unconfirmed.isNotEmpty) {
        final retained = change.targets
            .where((t) =>
                change.pins[t.service.pinKey] == deck.pins[t.service.pinKey])
            .map((t) => t.destination)
            .toSet();
        unconfirmed.removeWhere((key, _) => !retained.contains(key));
      }
      deck = change;
      return true;
    } catch (_) {
      notify('本机配置保存失败，尚未应用更改');
      return false;
    }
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
    if (await save(deck.withProjects(projects))) select(pi, e, s);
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
      if (await save(deck.withPin(s.pinKey, null))) {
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
    credentials.clear();
    artifacts.clear();
    if (mode == 'project') {
      if (await save(deck.withProjects([...deck.projects]..removeAt(pi)))) {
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
    if (!keepOtherRequests) unconfirmed.clear();
    select(pi, ei, si);
    notify(keepOtherRequests ? '已移除主机指纹并清除会话凭据' : '已清除会话凭据、临时制品引用和待核对编号');
  }

  /// 每次请求重新建连，只有同一 SSH 端点可暂时复用认证材料。
  Future<void> run(String action) async {
    if (busy || target == null) return;
    final t = target!, s = t.service;
    final key = (t.project.name, s.name);
    final destination = t.destination;
    final mutate = action == 'deploy' || action == 'rollback';
    final lookup = mutate ? null : unconfirmed[destination];
    if (mutate && !ready) return;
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
          onDispatch: mutate ? () => dispatched = request['requestId'] : null,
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
      credentials[s.endpoint] = auth;
      expiry?.cancel();
      expiry = Timer(const Duration(minutes: 10), () {
        credentials.clear();
        if (mounted) setState(() {});
      });
      if (file != null &&
          result['ok'] == true &&
          result['sha256'] is String &&
          (result['sha256'] as String).length == 64) {
        artifacts[key] = Artifact(
            file.path, file.name, version, t.stage.name, result['sha256']);
      }
      setState(() {
        state = result;
        refreshed = DateTime.now();
        failure = result['ok'] == true ? null : result['error'] ?? '远端未确认操作结果';
        if (ready && lookup != null) {
          final found = result['queriedChange'];
          if (found is Json &&
              found['requestId'] == lookup &&
              found['ok'] is bool) {
            final verb = found['action'] == 'rollback' ? '回退' : '发布';
            final outcome = found['ok'] ? '成功' : '失败';
            recovery = '断线前的$verb ${found["version"]} $outcome。当前版本以本次查询为准。';
            unconfirmed.remove(destination);
          } else {
            recovery = '尚未查到断线前的请求，请核对发布历史或稍后刷新。\n请求编号  $lookup';
          }
        } else if (mutate && dispatched != null && result['ok'] == true) {
          unconfirmed.remove(destination);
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
          unconfirmed[destination] = dispatched!;
          recovery = '重新查询将核对本次操作。\n请求编号  $dispatched';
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

  Widget sidebar(bool drawer) => ColoredBox(
      color: ink,
      child: SafeArea(
          child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 26, 14, 18),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Row(children: [
                      SizedBox(width: 8),
                      Icon(Icons.layers_rounded,
                          color: Color(0xff5ae2c1), size: 32),
                      SizedBox(width: 9),
                      Expanded(
                          child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text('ReleaseDeck',
                                  style: TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w800,
                                      fontSize: 21))))
                    ]),
                    const SizedBox(height: 26),
                    Row(children: [
                      const SizedBox(width: 10),
                      const Expanded(
                          child: Text('我的项目',
                              style: TextStyle(color: Colors.white70))),
                      IconButton(
                          tooltip: '新建项目',
                          onPressed: busy
                              ? null
                              : () {
                                  if (drawer) Navigator.pop(context);
                                  addProject();
                                },
                          icon: const Icon(Icons.add, color: Colors.white))
                    ]),
                    Expanded(
                        child: ListView.builder(
                            itemCount: deck.projects.length,
                            itemBuilder: (ctx, i) => Padding(
                                padding: const EdgeInsets.only(bottom: 5),
                                child: Material(
                                    color: i == pi
                                        ? const Color(0xff334a70)
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(10),
                                    child: ListTile(
                                        enabled: !busy,
                                        leading: Icon(Icons.folder_outlined,
                                            color: i == pi
                                                ? const Color(0xff70e4c3)
                                                : Colors.white60),
                                        title: Text(deck.projects[i].name,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                                color: Colors.white)),
                                        onTap: () {
                                          if (drawer) Navigator.pop(context);
                                          select(i);
                                        }))))),
                    if (credentials.isNotEmpty ||
                        artifacts.isNotEmpty ||
                        unconfirmed.isNotEmpty)
                      TextButton.icon(
                          style: TextButton.styleFrom(
                              foregroundColor: Colors.white),
                          onPressed: busy ? null : clearSession,
                          icon: const Icon(Icons.lock_outline),
                          label: const Text('清除会话')),
                    const Padding(
                        padding: EdgeInsets.all(10),
                        child: Text('本机工作区   ·   0.1 预览',
                            style: TextStyle(
                                color: Colors.white60, fontSize: 12))),
                  ]))));

  Widget panel(Widget child) => Container(
      decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0xffe1e6f1))),
      padding: const EdgeInsets.all(20),
      child: child);

  Widget empty() {
    final initial = project == null;
    final templates = initial
        ? <Stage>[]
        : project!.stages.where((e) => e.services.isNotEmpty).toList();
    return panel(Column(children: [
      const SizedBox(height: 26),
      DecoratedBox(
          decoration: BoxDecoration(
              color: const Color(0xffebefff),
              borderRadius: BorderRadius.circular(20)),
          child: Padding(
              padding: const EdgeInsets.all(18),
              child: Icon(initial ? Icons.layers_rounded : Icons.dns_outlined,
                  color: indigo, size: 42))),
      const SizedBox(height: 22),
      Text(initial ? '创建第一个发布项目' : '为${stage!.name}环境添加服务',
          textAlign: TextAlign.center,
          style: const TextStyle(
              fontSize: 22, fontWeight: FontWeight.bold, color: ink)),
      const SizedBox(height: 10),
      Text(
          initial
              ? '按环境管理版本，在电脑和手机上发布、查日志和回退。'
              : '指定 Linux 服务器和独立部署目录。首次连接时验证主机指纹。',
          textAlign: TextAlign.center,
          style: const TextStyle(color: muted, height: 1.6)),
      const SizedBox(height: 24),
      FilledButton.icon(
          onPressed: initial ? addProject : () => service(),
          icon: const Icon(Icons.add),
          label: Text(initial ? '新建项目' : '添加服务')),
      if (templates.isNotEmpty)
        PopupMenuButton<Service>(
            onSelected: (v) => service(template: v),
            itemBuilder: (_) => [
                  for (final e in templates)
                    for (final s in e.services)
                      PopupMenuItem(
                          value: s, child: Text('${e.name} / ${s.name}'))
                ],
            child: const Padding(
                padding: EdgeInsets.all(16),
                child: Text('参考其他环境的服务', style: TextStyle(color: indigo)))),
      const SizedBox(height: 28),
    ]));
  }

  Widget heading() => Row(children: [
        Expanded(
            child: Text(project?.name ?? '项目发布',
                style: const TextStyle(
                    color: ink, fontSize: 26, fontWeight: FontWeight.bold),
                overflow: TextOverflow.ellipsis)),
        if (project != null)
          PopupMenuButton<String>(
              enabled: !busy,
              tooltip: '管理配置',
              onSelected: manage,
              itemBuilder: (_) => [
                    if (target != null) ...[
                      const PopupMenuItem(value: 'new', child: Text('添加服务')),
                      const PopupMenuItem(value: 'edit', child: Text('编辑服务')),
                      if (deck.pins.containsKey(target!.service.pinKey))
                        const PopupMenuItem(
                            value: 'forget', child: Text('移除主机指纹')),
                      const PopupMenuItem(
                          value: 'service', child: Text('移除当前服务')),
                    ],
                    if (project!.stages.length > 1)
                      const PopupMenuItem(
                          value: 'stage', child: Text('移除当前环境')),
                    const PopupMenuItem(value: 'project', child: Text('移除当前项目'))
                  ])
      ]);

  Widget environments() => Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final (i, e) in project!.stages.indexed)
              ChoiceChip(
                  showCheckmark: false,
                  selected: i == ei,
                  selectedColor: e.protected
                      ? const Color(0xffffe8d2)
                      : const Color(0xffe1e7ff),
                  avatar: e.protected
                      ? const Icon(Icons.shield_outlined,
                          size: 16, color: amber)
                      : null,
                  label: Text(e.name, overflow: TextOverflow.ellipsis),
                  labelStyle: TextStyle(
                      color: e.protected ? amber : ink,
                      fontWeight:
                          i == ei ? FontWeight.bold : FontWeight.normal),
                  onSelected: busy ? null : (_) => select(pi, i)),
            IconButton(
                tooltip: '新建环境',
                onPressed: busy ? null : addStage,
                icon: const Icon(Icons.add_circle_outline, color: indigo))
          ]);

  Widget overview() {
    final s = target!.service;
    final at = refreshed == null
        ? ''
        : TimeOfDay.fromDateTime(refreshed!).format(context);
    return panel(
        Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(
            child: DropdownButtonHideUnderline(
                child: DropdownButton<int>(
                    isExpanded: true,
                    value: si,
                    style: const TextStyle(
                        color: ink, fontSize: 19, fontWeight: FontWeight.bold),
                    items: [
                      for (final (i, v) in stage!.services.indexed)
                        DropdownMenuItem(
                            value: i,
                            child:
                                Text(v.name, overflow: TextOverflow.ellipsis))
                    ],
                    onChanged: busy ? null : (v) => select(pi, ei, v!)))),
        IconButton(
            tooltip: '编辑服务',
            onPressed: busy ? null : () => service(edit: s),
            icon: const Icon(Icons.tune, color: muted)),
        IconButton(
            tooltip: '添加服务',
            onPressed: busy ? null : () => service(),
            icon: const Icon(Icons.add, color: muted))
      ]),
      SelectableText('${s.endpoint}  ·  ${s.root}',
          style: const TextStyle(color: muted)),
      const Divider(height: 32),
      Wrap(spacing: 32, runSpacing: 14, children: [
        for (final (label, v) in [('当前版本', current), ('可回退版本', previous)])
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label, style: const TextStyle(color: muted, fontSize: 13)),
            SelectableText(v.isEmpty ? (ready ? '暂无' : '待核实') : v,
                style: TextStyle(
                    color: v.isNotEmpty && ready ? teal : ink,
                    fontWeight: FontWeight.w700,
                    fontSize: 21)),
          ]),
      ]),
      const SizedBox(height: 16),
      Text(
          [
            if (stage!.protected) '受保护环境',
            s.healthUrl.isNotEmpty
                ? 'HTTP 健康检查'
                : s.unit.isNotEmpty
                    ? 'systemd 状态检查'
                    : '仅校验文件',
            if (at.isNotEmpty) '上次查询 $at'
          ].join('   ·   '),
          style:
              TextStyle(color: stage!.protected ? amber : muted, fontSize: 13)),
      if (failure != null)
        Padding(
            padding: const EdgeInsets.only(top: 14),
            child: SelectableText(failure!,
                style: const TextStyle(color: Color(0xffb32932)))),
      if (state?['pendingRequestId'] != null)
        SelectableText('待核实请求  ${state!["pendingRequestId"]}',
            style: const TextStyle(color: amber)),
      if (recovery != null)
        Padding(
            padding: const EdgeInsets.only(top: 12),
            child:
                SelectableText(recovery!, style: const TextStyle(color: ink))),
      const SizedBox(height: 20),
      if (busy) ...[
        Text(operation!),
        const SizedBox(height: 10),
        if (ModalRoute.of(context)?.isCurrent == true)
          LinearProgressIndicator(value: progress)
      ] else
        Wrap(spacing: 10, runSpacing: 10, children: [
          FilledButton.icon(
              onPressed: () => run(ready ? 'deploy' : 'status'),
              icon: Icon(ready ? Icons.arrow_upward : Icons.sync, size: 19),
              label: Text(ready
                  ? '发布新版本'
                  : failure == null
                      ? '连接并查看'
                      : '重新查询')),
          if (ready) ...[
            OutlinedButton.icon(
                onPressed: previous.isEmpty ? null : () => run('rollback'),
                icon: const Icon(Icons.restore, size: 19),
                label: const Text('回退')),
            IconButton(
                tooltip: '刷新状态',
                onPressed: () => run('status'),
                icon: const Icon(Icons.sync, color: indigo))
          ],
        ])
    ]));
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 840;
    return Scaffold(
        appBar: wide
            ? null
            : AppBar(
                title: const Text('ReleaseDeck',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                backgroundColor: ink,
                foregroundColor: Colors.white),
        drawer: wide || busy ? null : Drawer(child: sidebar(true)),
        body: Row(children: [
          if (wide) SizedBox(width: 235, child: sidebar(false)),
          Expanded(
              child: SafeArea(
                  child: Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 1120),
                          child: ListView(
                              padding: EdgeInsets.all(wide ? 32 : 16),
                              children: [
                                heading(),
                                const SizedBox(height: 16),
                                if (project != null) ...[
                                  environments(),
                                  const SizedBox(height: 18)
                                ],
                                if (target == null)
                                  empty()
                                else ...[
                                  overview(),
                                  const SizedBox(height: 18),
                                  Activity(
                                      key: ValueKey(target!.identity),
                                      status: state,
                                      service: target!.service,
                                      onLogs: busy ? null : () => run('logs')),
                                ],
                              ])))))
        ]));
  }
}
