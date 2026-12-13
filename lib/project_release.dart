import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:pinenacl/ed25519.dart' show SigningKey, VerifyKey, Signature;
import 'auth.dart';
import 'core_engine.dart';
import 'deck.dart';
import 'release_manifest.dart';
import 'project_storage.dart';
import 'transport.dart';

String _digest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

void _require(bool condition, String message) {
  if (!condition) throw TransportFailure(message);
}

String releaseFailure(Object e) => switch (e) {
      TransportFailure() => e.message,
      FormatException() => e.message,
      FileSystemException() => '无法读写版本文件，请检查文件、权限和磁盘空间',
      _ => '无法核实操作，请检查设备存储和目标状态后重新核对',
    };

String runtimeLabel(String? runtime) => switch (runtime) {
      'version_ok' => '运行版本匹配',
      'version_mismatch' => '运行版本缺失或不匹配',
      'version_required' => '请启用运行版本核验',
      'http_ok' => 'HTTP 正常',
      'systemd_active' => '进程运行中',
      'files' => '仅核实文件',
      'unhealthy' => '就绪检查失败',
      _ => '未核实运行状态',
    };

/// 密码与密钥只在当前页面会话内使用。每次 SSH 握手仍须检查主机密钥。
class ProjectLink {
  final DeckStore store;
  final SshTransport transport;
  final Future<Auth?> Function(Service) auth;
  final Future<bool> Function(Service, String) confirm;
  final _sessions = <(String, String), (Auth, Timer)>{};
  bool _closed = false;
  int _sessionGeneration = 0;
  ProjectLink(
      {required this.store,
      required this.transport,
      required this.auth,
      required this.confirm});

  void clear() {
    // 不撤销已在途请求，但迟到响应不能恢复清除前的凭据缓存。
    _sessionGeneration++;
    for (final session in _sessions.values) {
      session.$2.cancel();
    }
    _sessions.clear();
  }

  bool _cachingDisabled = false;
  void _syncCachePolicy() {
    final disabled = store.preferences().sessionMinutes == 0;
    if (disabled && !_cachingDisabled) clear();
    _cachingDisabled = disabled;
  }

  void dispose() {
    _closed = true;
    clear();
  }

  String? pin(Target t) => store.load().pins[t.service.pinKey];
  String? pending(Target t) => store.load().receiptFor(t);
  // 只读并行检查不能触发密码框、信任新主机或跨账号借用授权。
  String? _cachedPin(Target target) {
    final policy = store.preferences();
    if (_closed || policy.sessionMinutes <= 0) return null;
    final service = target.service;
    final fp = pin(target);
    if (fp == null || _sessions[(service.endpoint, fp)]?.$2.isActive != true) {
      return null;
    }
    final connection = store.connectionPin(service.pinKey);
    if (connection != null && connection != fp) return null;
    return fp;
  }

  Future<void> acknowledge(Target t, String id) async {
    final deck = store.load();
    if (deck.receiptFor(t) == id) await store.save(deck.withReceipt(t, null));
  }

  Future<Json> send(Target t, Json command,
      {File? file,
      String? expectedSha256,
      String? pinned,
      bool cachedStatusOnly = false,
      Future<void> Function()? beforeConnect,
      Future<void> Function()? beforeDispatch,
      void Function()? verifyDispatch,
      void Function(double)? progress}) async {
    final service = t.service;
    _syncCachePolicy();
    final cacheAllowed = !_cachingDisabled;
    String? verifiedFingerprint;
    final generation = _sessionGeneration;
    final mutate =
        command['action'] == 'deploy' || command['action'] == 'rollback';
    var active = true;
    void guard() {
      _require(!_closed && active, '会话已结束');
      if (cachedStatusOnly) {
        _require(
            command['action'] == 'status' &&
                !mutate &&
                file == null &&
                generation == _sessionGeneration &&
                pinned != null &&
                _cachedPin(t) == pinned,
            '只读授权已失效，请重新预检');
      }
      if (pinned != null) _require(pin(t) == pinned, '主机信任已变化，请重新核对');
      if (mutate) {
        _require(pinned != null && pending(t) == null, '该实例仍有待核对请求，已停止');
        verifyDispatch?.call();
      }
    }

    guard();
    final initialPin = pin(t);
    final key = (service.endpoint, initialPin ?? '');
    final saved = _sessions[key]?.$1;
    final grant = saved ?? (cachedStatusOnly ? null : await auth(service));
    if (grant == null) throw const TransportFailure('已取消连接');
    guard();
    if (beforeConnect != null) {
      await beforeConnect();
      guard();
    }
    try {
      final result = await transport.run(
          host: service.host,
          port: service.port,
          user: service.user,
          password: grant.password,
          privateKey: grant.privateKey,
          localPath: file?.path,
          expectedSha256: expectedSha256,
          request: command,
          progress: progress,
          verify: (fp) async {
            if (_closed || !active) return false;
            if (cachedStatusOnly) guard();
            if (initialPin != null && (initialPin != fp || pin(t) != fp)) {
              return false;
            }
            final other = store.connectionPin(service.pinKey);
            if (other != null && other != fp) return false;
            if (pin(t) == null) {
              if (pinned != null ||
                  mutate ||
                  !await confirm(service, fp) ||
                  _closed ||
                  !active) return false;
              final latest = store.load();
              final known = store.connectionPin(service.pinKey);
              if (known != null && known != fp) return false;
              if (!latest.pins.containsKey(service.pinKey)) {
                await store.save(latest.withPin(service.pinKey, fp));
              }
            }
            final peer = store.connectionPin(service.pinKey);
            if (_closed ||
                !active ||
                pin(t) != fp ||
                (pinned != null && fp != pinned) ||
                (peer != null && peer != fp)) return false;
            if (mutate) guard();
            verifiedFingerprint = fp;
            return true;
          },
          onDispatch: mutate
              ? () async {
                  guard();
                  if (beforeDispatch != null) {
                    await beforeDispatch();
                    guard();
                  }
                  await store
                      .save(store.load().withReceipt(t, command['requestId']));
                  // 写回执也会让出执行权。保留待核对编号，禁止按过期确认提交。
                  _require(!_closed && active, '会话已结束');
                  final peer = store.connectionPin(service.pinKey);
                  _require(pin(t) == pinned && (peer == null || peer == pinned),
                      '主机信任已变化，请重新核对');
                  _require(
                      pending(t) == command['requestId'], '待核对请求已变化，请重新核对');
                  verifyDispatch?.call();
                }
              : null);
      if (cachedStatusOnly) guard();
      _syncCachePolicy();
      final ttl = store.preferences().sessionMinutes;
      // 迟到的响应只属于本次 SSH 连接。不能借用此时存储中的新指纹。
      final fp = verifiedFingerprint;
      if (fp != null) {
        final peer = store.connectionPin(service.pinKey);
        _require(pin(t) == fp && (peer == null || peer == fp), '主机信任已变化，请重新核对');
      }
      if (cacheAllowed &&
          !_closed &&
          generation == _sessionGeneration &&
          ttl > 0 &&
          fp != null) {
        final next = (service.endpoint, fp);
        _sessions.remove(next)?.$2.cancel();
        _sessions[next] = (
          grant,
          Timer(Duration(minutes: ttl), () => _sessions.remove(next))
        );
      }
      return result;
    } catch (_) {
      // 旧请求失败也不能清除 clear() 后独立授权建立的新会话。
      if (generation == _sessionGeneration) {
        _sessions.remove(key)?.$2.cancel();
      }
      rethrow;
    } finally {
      // SSH 可能在等待上游核对时断开。迟到的核对结果不能留下未提交的回执。
      active = false;
    }
  }
}

enum StepState {
  waiting('未执行'),
  checking('正在预检'),
  ready('待发布'),
  skipped('内容一致'),
  sending('正在执行'),
  changed('已切换'),
  restored('失败，已恢复'),
  failed('失败'),
  unknown('待核实'),
  rolledBack('已回退'),
  absent('无本批记录'),
  superseded('已有后续操作');

  final String title;
  const StepState(this.title);

  // 正在写入或回执不明确时，内存里可能仍是预检快照。不得把它当成
  // 此次操作后的现场状态展示，也不能在本机任务历史中留下成功观察。
  bool get awaitingVerification =>
      this == unknown || this == sending || this == checking;
}

class ProjectStep {
  final Target target;
  final ReleaseItem item;
  final int index;
  ProjectStep(this.target, this.item, this.index);
  StepState state = StepState.waiting;
  String current = '',
      before = '',
      beforeSha = '',
      revision = '',
      detail = '',
      runtime = '';
  String? pinned;
  String? _confirmed;
  StorageSnapshot? _storage;
  List<VolumeEstimate> _volumes = const [];
  List<VolumeEstimate> get volumes => _volumes;
  CoreArchive? _archive;
  CoreArchive? get archive => _archive;
  List<Json> checks = const [];
  double? progress;
  bool get canRollback =>
      state == StepState.changed &&
      before.isNotEmpty &&
      RegExp(r'^[a-f0-9]{64}$').hasMatch(beforeSha);
  String get label => [
        target.service.name,
        if (target.service.instanceName.isNotEmpty) target.service.instanceName
      ].join(' / ');
  bool get healthy =>
      runtime ==
      (target.service.verifyVersion
          ? 'version_ok'
          : target.service.healthUrl.isNotEmpty
              ? 'http_ok'
              : target.service.unit.isNotEmpty
                  ? 'systemd_active'
                  : 'files');

  // 仅在升级前或首次升级失败已恢复原服务时，按远端明确返回的旧规则核实旧版本。
  bool originalHealthy(Json snapshot) =>
      healthy ||
      (target.service.verifyVersion &&
          snapshot['versionBound'] == false &&
          runtime == 'http_ok');
}

/// 在提交前保存本机索引。清单和请求号只用于找回记录，不能直接授权写入。
class ProjectRecord {
  final String id, stageId, plan;
  final ReleaseManifest manifest;
  final DateTime at;
  // 本机恢复只存原始计划签名。它不包含签名私钥、目标地址、主机指纹或登录授权。
  final String? recoveryProof;
  ProjectRecord(this.id, this.stageId, this.plan, this.manifest, this.at,
      {this.recoveryProof});
  String encode() => jsonEncode({
        'id': id,
        'stage': stageId,
        'plan': plan,
        'manifest': manifest.toJson(),
        'at': at.toUtc().toIso8601String(),
        if (recoveryProof != null) 'recoveryV1': recoveryProof
      });
  factory ProjectRecord.decode(String line) {
    final Json row = jsonDecode(line);
    return ProjectRecord(row['id'], row['stage'], row['plan'],
        ReleaseManifest.fromJson(row['manifest']), DateTime.parse(row['at']),
        recoveryProof: row['recoveryV1'] is String ? row['recoveryV1'] : null);
  }
  static List<ProjectRecord> read(DeckStore store, Project p, Stage stage) {
    final rows = <ProjectRecord>[];
    for (final raw in store.projectRecords) {
      try {
        final entry = ProjectRecord.decode(raw);
        if (entry.stageId == stage.id && entry.manifest.projectId == p.id) {
          rows.add(entry);
        }
      } catch (_) {
        continue;
      }
    }
    return rows;
  }
}

/// 只在当前运行实例的本次只读核验后有效，不能跨任务、跨操作或跨会话复用。
final class ProjectRollbackReview {
  final ProjectRun _run;
  final int _action, _generation;
  final String _snapshot;
  final List<ProjectStep> targets;
  const ProjectRollbackReview._(
      this._run, this._action, this._generation, this._snapshot, this.targets);
}

/// 普通任务编号只能查证和精确回退。仅原客户端主动停止时签发一次接力凭据。
class ProjectRun {
  final Project project;
  final Stage stage;
  final ReleaseManifest manifest;
  final Map<String, File> files;
  final ProjectLink link;
  late final String id;
  SigningKey? _signer;
  String? _resumeCode;
  bool _resumeReady = false;
  String? _recoveryReview;
  bool get canRecover =>
      !_active &&
      _recoveryReview != null &&
      hasStorageReview &&
      storagePolicyCurrent;

  // 缺少本机原始凭据的任务只能查证或精确回退，不能凭编号发起续发。
  String? get _localProof {
    final rows = ProjectRecord.read(link.store, project, stage)
        .where((row) => row.id == id);
    if (rows.length != 1) return null;
    final row = rows.single;
    return row.plan == plan && row.manifest.digest == manifest.digest
        ? row.recoveryProof
        : null;
  }

  bool get mayRecover {
    if (_active || !_started || canRecover || _resumeCode != null) return false;
    final cut = steps
        .takeWhile((s) => s.state == StepState.changed && s.healthy)
        .length;
    return cut > 0 &&
        cut < steps.length &&
        steps.skip(cut).every((s) => s.state == StepState.absent) &&
        _localProof != null;
  }

  String? get resumeCode => _resumeCode;
  bool get canResume =>
      !_active &&
      _resumeReady &&
      _resumeCode != null &&
      hasStorageReview &&
      storagePolicyCurrent;
  final void Function()? changed;
  late final List<ProjectStep> steps;
  late final String plan;
  bool _started, _active = false, _stop = false;
  bool get started => _started;
  bool get active => _active;
  Completer<void>? _fileCancellation;
  bool _filesVerified = false;
  int _peakReads = 0;
  Duration? _preflightElapsed;
  bool get checkingFiles => _fileCancellation != null;
  bool get filesVerified => _filesVerified;
  int get preflightPeak => _peakReads;
  Duration? get preflightElapsed => _preflightElapsed;
  bool get ready =>
      hasStorageReview &&
      storagePolicyCurrent &&
      _filesVerified &&
      !_active &&
      !_started &&
      steps.any((s) => s.state == StepState.ready) &&
      steps.every(
          (s) => s.state == StepState.ready || s.state == StepState.skipped);
  bool get canRollback =>
      !_active &&
      _started &&
      steps.any((s) => s.canRollback) &&
      !steps.any((s) =>
          s.state == StepState.unknown ||
          s.state == StepState.superseded ||
          (s.state == StepState.changed && !s.canRollback));
  ProjectRun(
      {required this.project,
      required this.stage,
      required this.manifest,
      required Map<String, File> files,
      required this.link,
      String? id,
      String? expectedPlan,
      this.changed})
      : files = Map.unmodifiable(files),
        _started = id != null {
    if (id == null) _signer = SigningKey.generate();
    this.id = id ?? _keyId(_signer!.verifyKey);
    _require(RegExp(r'^[a-f0-9]{32}$').hasMatch(this.id), '请输入 32 位任务编号');
    _require(
        project.id == manifest.projectId &&
            project.stages.any((s) => s.id == stage.id),
        '清单与当前项目或环境不符');
    final targets = <ProjectStep>[];
    for (final item in manifest.ordered) {
      final services = stage.services.where((s) => s.name == item.name).toList()
        ..sort((a, b) => a.instanceId.compareTo(b.instanceId));
      _require(services.isNotEmpty, '当前环境缺少服务 ${item.name}');
      for (final service in services) {
        _require(
            service.template == item.template, '${service.name} 的部署类型与清单不一致');
        final t = Target(project, stage, service);
        _require(
            !targets.any((s) =>
                s.target.identity == t.identity ||
                service.conflicts(s.target.service)),
            '存在重复实例、目录或服务单元');
        targets.add(ProjectStep(t, item, targets.length));
      }
    }
    steps = List.unmodifiable(targets);
    plan = _digest([
      manifest.digest,
      stage.id,
      stage.siteId,
      for (final s in steps)
        [
          s.target.identity,
          s.target.service.address,
          s.target.service.root,
          s.target.service.unit,
          s.target.service.healthUrl,
          if (s.target.service.verifyVersion) true,
        ]
    ]);
    _require(
        expectedPlan == null || expectedPlan == plan, '实例、目标或清单已经变化，无法复用原任务');
  }

  String requestFor(ProjectStep s, String action) =>
      _digest([id, plan, s.target.identity, action]).substring(0, 32);

  // 公钥摘要随原任务写入服务器。接力码不携带私钥、主机信息或凭证，
  // 只证明原客户端在哪一步主动停止，不替代目标授权和用户再次确认。
  static String _keyId(VerifyKey key) =>
      sha256.convert(key).toString().substring(0, 32);

  List<Object> _checkpoint(int cut) => [
        'ReleaseDeck/project-resume/v1',
        id,
        plan,
        cut,
        project.id,
        project.name,
        stage.name,
        stage.site,
        stage.protected,
        for (final s in steps)
          [
            s.target.service.id,
            s.target.service.instanceId,
            s.target.service.endpoint,
            s.pinned,
            s.before,
            s.beforeSha,
            s.current,
            s.revision,
            s.runtime,
          ]
      ];

  void _sealStop(SigningKey signer) {
    final cut = steps.indexWhere((s) => s.state == StepState.ready);
    if (!_stop ||
        cut <= 0 ||
        steps
            .take(cut)
            .any((s) => s.state != StepState.changed || !s.healthy) ||
        steps.skip(cut).any((s) => s.state != StepState.ready) ||
        steps.any((s) =>
            link.pending(s.target) != null || s.pinned != link.pin(s.target))) {
      return;
    }
    final bytes = utf8.encode(jsonEncode(_checkpoint(cut)));
    final proof = base64Url
        .encode([...signer.verifyKey, ...signer.sign(bytes).signature]);
    _resumeCode = '$id.$plan.$cut.$proof';
  }

  void _clearResume() {
    _recoveryReview = null;
    _resumeReady = false;
    _resumeCode = null;
  }

  Json _batch(ProjectStep s) =>
      {'id': id, 'manifest': manifest.digest, 'index': s.index};
  void stopAfterCurrent() {
    _stop = true;
    final fileCheck = _fileCancellation;
    if (fileCheck != null && !fileCheck.isCompleted) fileCheck.complete();
    changed?.call();
  }

  bool get stopping => _stop;
  void _set(ProjectStep s, StepState state, [String detail = '']) {
    s.state = state;
    s.detail = detail;
    s.progress = null;
    changed?.call();
  }

  Future<void> _withLock(Future<void> Function() body) async {
    _require(!_active, '任务正在运行');
    _action++;
    _active = true;
    _stop = false;
    changed?.call();
    try {
      await body();
    } finally {
      _active = false;
      changed?.call();
    }
  }

  Future<void> _remember({String? initialProof}) async {
    final current = ProjectRecord(id, stage.id, plan, manifest, DateTime.now(),
            recoveryProof: initialProof ?? _localProof)
        .encode();
    final rows = link.store.projectRecords.where((raw) {
      try {
        return ProjectRecord.decode(raw).id != id;
      } catch (_) {
        return true;
      }
    });
    await link.store.saveProjectRecords([current, ...rows.take(39)]);
  }

  Future<Json> _status(ProjectStep s,
      {bool check = false,
      bool rollback = false,
      bool verifyRollback = false,
      bool cachedOnly = false}) async {
    final cmd = s.target.command('status',
        lookupRequestId: requestFor(s, rollback ? 'rollback' : 'deploy'),
        version: check ? s.item.version : '');
    if (verifyRollback) cmd['verifyRollback'] = true;
    if (check) {
      cmd.addAll({
        'preflight': true,
        if (_reserve > 0) 'storageReserveBytes': _reserve,
        'artifactBytes': s.item.size,
        if (s.archive != null) ...{
          'artifactKind': 'zip',
          'expandedBytes': s.archive!.expandedBytes,
        } else if (!s.item.fileName.toLowerCase().endsWith('.zip'))
          'artifactKind': 'file',
        'artifactSha256': s.item.sha256
      });
    }
    final snapshot = await link.send(s.target, cmd,
        pinned: s.pinned, cachedStatusOnly: cachedOnly);
    _require(
        snapshot['ok'] == true &&
            snapshot['busy'] != true &&
            snapshot['pending'] != true &&
            snapshot['revision'] is String &&
            snapshot['current'] is String,
        snapshot['error'] ?? '实例忙碌或操作未完成，请稍后核对');
    s.pinned ??= link.pin(s.target);
    _require(s.pinned != null, '无法确认主机指纹');
    s.current = snapshot['current'];
    s.runtime = snapshot['runtime'] ?? '';
    s.revision = snapshot['revision'];
    // 只保留按原发布请求查到的证据。另查回退请求时不能覆盖它。
    // 运行状态单独判断，服务异常时仍可人工回退。
    if (!rollback) {
      s._confirmed = _digest([
        s.current,
        s.revision,
        snapshot['sha256'],
        snapshot['previous'],
        snapshot['previousSha256'],
        snapshot['versionBound'],
        snapshot['queriedChange'],
      ]);
    }
    return snapshot;
  }

  Future<void> _recheck(ProjectStep s,
      {bool dependency = false, bool verifyRollback = false}) async {
    final probe = ProjectStep(s.target, s.item, s.index)
      ..pinned = s.pinned
      .._archive = s.archive;
    try {
      _require(s.pinned != null && link.pending(s.target) == null, '存在待核对请求');
      // 跳过的实例没有本批次记录，须用预检复验文件。已切换实例按原请求查证时
      // 执行器会直接核实当前目录的文件摘要。
      final skipped = s.state == StepState.skipped;
      final snap = await _status(probe,
          check: dependency && skipped, verifyRollback: verifyRollback);
      _require(
          s._confirmed != null &&
              probe._confirmed == s._confirmed &&
              probe.revision == s.revision &&
              snap['busy'] == false &&
              snap['pending'] == false &&
              !snap.containsKey('pendingRequestId') &&
              !snap.containsKey('pendingVersion') &&
              link.pending(s.target) == null &&
              link.pin(s.target) == s.pinned,
          '目标状态或批次记录已变化');
      if (verifyRollback) {
        final proof = snap['rollbackReview'];
        _require(
            s.canRollback &&
                probe.current == s.item.version &&
                probe.revision == requestFor(s, 'deploy') &&
                snap['sha256'] == s.item.sha256 &&
                snap['previous'] == s.before &&
                snap['previousSha256'] == s.beforeSha &&
                proof is Json &&
                proof.length == 3 &&
                proof['version'] == s.before &&
                proof['sha256'] == s.beforeSha &&
                proof['revision'] == probe.revision,
            '未核实旧版文件或回退目标已变化，已停止整批回退');
      }
      if (dependency) {
        if (skipped) _checkPreflight(probe, snap);
        final deployed = s.state == StepState.changed &&
            probe.revision == requestFor(s, 'deploy');
        _require(
            (skipped || deployed) &&
                probe.current == s.item.version &&
                snap['sha256'] == s.item.sha256 &&
                (!s.target.service.verifyVersion ||
                    snap['versionBound'] == true),
            '依赖版本、文件或核验方式已变化');
      }
    } catch (e) {
      _set(s, StepState.unknown, releaseFailure(e));
      throw TransportFailure('${s.label} · ${releaseFailure(e)}，请重新核对批次');
    }
    s.runtime = probe.runtime;
    if (dependency && !s.healthy) {
      _set(s, s.state, '依赖运行异常，已停止后续步骤');
      throw TransportFailure('${s.label} · ${runtimeLabel(s.runtime)}，已停止发布');
    }
  }

  // 下标和传递依赖由 Go 根据本次清单计算，真实主机和凭据留在本地会话中。
  Map<String, Set<String>> _upstream = const {};
  Future<void> _checkDependencies(ProjectStep s) async {
    final required = _upstream[s.item.name];
    if (required == null) throw const TransportFailure('未取得执行计划，请重新预检');
    for (final previous in steps.take(s.index)) {
      if (required.contains(previous.item.name)) {
        await _recheck(previous, dependency: true);
      }
    }
  }

  // 仅复用已完整校验的 ZIP 元数据。每次提交或续发都重新读取文件并
  // 比对清单 SHA-256。绝不根据路径、长度或最后修改时间跳过摘要核对。
  final Map<String, CoreArchive> _archives = {};

  static String _zipFailure(String code) => switch (code) {
        'path' => 'ZIP 路径或文件名不安全，请改用 UTF-8 相对路径重新打包',
        'conflict' => 'ZIP 内存在同名文件或目录冲突，请清理后重新打包',
        'link' => 'ZIP 包含链接或特殊文件，请只打包普通文件和目录',
        'limit' => 'ZIP 超出限制，请检查条目数、路径深度和解压体积',
        'unsupported' => 'ZIP 格式不支持，请使用未加密的单卷 Store 或 Deflate 包',
        'crc' => 'ZIP 内容校验失败，请重新构建或取得完整制品',
        _ => 'ZIP 结构损坏或没有可部署的文件，请重新打包'
      };

  Future<void> _checkFiles() async {
    for (final s in steps) {
      s._archive = null;
    }
    _upstream = const {};
    _filesVerified = false;
    final cancellation = _fileCancellation = Completer<void>();
    void checkActive() {
      _require(!_stop, '已取消制品核验，未提交发布。');
    }

    void reject(List<ReleaseItem> bad) {
      final names = bad.map((item) => item.name).toSet();
      if (!_started) {
        for (final step in steps) {
          if (names.contains(step.item.name)) {
            _set(step, StepState.failed, '本机制品缺失或摘要不符，请重新导入。');
          }
        }
      }
      final text = names.take(3).join('、');
      throw TransportFailure(
          '$text${names.length > 3 ? " 等 ${names.length} 个服务" : ""} 制品缺失或摘要不符，请重新导入');
    }

    try {
      changed?.call();
      checkActive();
      final verified = await manifest.executionPlan();
      final ordered = [for (final i in verified.order) manifest.items[i]];
      final missing = <ReleaseItem>[];
      for (final item in ordered) {
        checkActive();
        final file = files[item.name];
        if (file == null ||
            await FileSystemEntity.type(file.path, followLinks: false) !=
                FileSystemEntityType.file ||
            await file.length() != item.size) {
          missing.add(item);
        }
      }
      checkActive();
      if (missing.isNotEmpty) reject(missing);
      bool zip(ReleaseItem item) =>
          item.fileName.toLowerCase().endsWith('.zip');
      final values = await ReleaseCore.instance.deployment([
        for (final item in ordered)
          (
            file: files[item.name]!,
            size: item.size,
            archive: zip(item) && !_archives.containsKey(item.sha256)
          )
      ], cancel: cancellation.future);
      checkActive();
      final bad = [
        for (final (i, item) in ordered.indexed)
          if (values[i].sha256 != item.sha256) item
      ];
      if (bad.isNotEmpty) reject(bad);
      final errors = <String, String>{};
      final verifiedZips = <String, CoreArchive>{};
      for (final (i, item) in ordered.indexed) {
        if (!zip(item)) continue;
        final info = values[i].archive ?? _archives[item.sha256]!;
        if (info.problem.isNotEmpty) {
          errors[item.name] = _zipFailure(info.problem);
        } else {
          verifiedZips[item.sha256] = info;
        }
      }
      if (errors.isNotEmpty) {
        if (!_started) {
          for (final step in steps) {
            final reason = errors[step.item.name];
            if (reason != null) _set(step, StepState.failed, reason);
          }
        }
        final first = errors.entries.first;
        throw TransportFailure('${first.key} · ${first.value}');
      }
      _archives.addAll(verifiedZips);
      for (final s in steps) {
        if (zip(s.item)) s._archive = _archives[s.item.sha256];
      }
      _upstream = {
        for (final i in verified.order)
          manifest.items[i].name: {
            for (final j in verified.dependencies[i]) manifest.items[j].name
          }
      };
      _filesVerified = true;
    } catch (_) {
      checkActive();
      rethrow;
    } finally {
      _fileCancellation = null;
      changed?.call();
    }
  }

  void _checkPreflight(ProjectStep s, Json snapshot) {
    final Json result = snapshot['preflight'];
    s._storage = StorageSnapshot.parse(result, _reserve);
    s.checks = (result['checks'] as List).cast<Json>();
    final failed = s.checks.where((c) => c['state'] == 'fail');
    _require(
        s.checks.isNotEmpty &&
            result['ready'] == true &&
            s.checks.every((c) => c['state'] == 'ok' || c['state'] == 'warn'),
        failed.isEmpty
            ? '未取得完整预检结果'
            : failed.map((c) => c['detail']).join(' · '));
  }

  void _checkOriginal(ProjectStep s, Json snapshot) {
    s.before = s.current;
    s.beforeSha = snapshot['sha256'] ?? '';
    _require(
        s.before.isEmpty ||
            (s.originalHealthy(snapshot) &&
                RegExp(r'^[a-f0-9]{64}$').hasMatch(s.beforeSha)),
        '发布前运行状态或原始摘要无法验证');
  }

  // 文字兼容说明不参与判定。仅核实为目标版本、相同制品且健康时允许跳过。
  void _checkOrigin(ProjectStep s, {bool unchanged = false}) {
    final allowed = s.item.allowedFrom;
    if (allowed.isEmpty) return;
    final valid = unchanged || allowed.contains(s.before);
    final detail = unchanged
        ? '已核实目标版本、摘要与运行状态，无需升级'
        : valid
            ? '当前版本 ${s.before} 符合升级起点'
            : '${s.before.isEmpty ? "首次部署" : "当前版本 ${s.before}"} 不符合升级起点，仅允许从 ${allowed.join("、")} 升级';
    s.checks = [
      ...s.checks,
      {'label': '升级起点', 'state': valid ? 'ok' : 'fail', 'detail': detail}
    ];
    _require(valid, detail);
  }

  // 操作员核对清单期间，后续实例可能已被其他客户端升级或回退。
  // 第一台上传前只读复核所有设限实例。逐机提交时执行器仍在锁内
  // 核对 expected 和 expectedRevision，跨主机不存在全局事务。
  String? _originProgress;
  String? get originProgress => _originProgress;

  Future<void> _reviewOrigins(Iterable<ProjectStep> remaining) async {
    final generation = link._sessionGeneration;
    final limited =
        remaining.where((step) => step.item.allowedFrom.isNotEmpty).toList();
    for (final (i, s) in limited.indexed) {
      _require(!_stop, '已取消升级起点复核');
      _originProgress = '复核升级起点  ${i + 1}/${limited.length} · ${s.label}';
      try {
        changed?.call();
        _require(!_stop, '已取消升级起点复核');
        final probe = ProjectStep(s.target, s.item, s.index)
          ..pinned = s.pinned
          .._archive = s.archive;
        _require(s.pinned != null && link.pending(s.target) == null, '有请求待核实');
        final snapshot = await _status(probe, check: true);
        _checkPreflight(probe, snapshot);
        _checkOriginal(probe, snapshot);
        final skipped = s.state == StepState.skipped;
        _checkOrigin(probe,
            unchanged: skipped &&
                probe.current == s.item.version &&
                probe.beforeSha == s.item.sha256 &&
                probe.healthy);
        _require(
            probe._confirmed == s._confirmed &&
                probe.before == s.before &&
                probe.beforeSha == s.beforeSha &&
                probe.revision == s.revision &&
                (!skipped || probe.healthy) &&
                snapshot['busy'] == false &&
                snapshot['pending'] == false &&
                !snapshot.containsKey('pendingRequestId') &&
                !snapshot.containsKey('pendingVersion') &&
                link.pending(s.target) == null &&
                link.pin(s.target) == s.pinned &&
                generation == link._sessionGeneration,
            '实例版本、修订或授权已变化');
      } catch (e) {
        if (_stop) rethrow;
        _rejectOriginReview(s, releaseFailure(e));
      } finally {
        _originProgress = null;
      }
    }
    for (final s in steps) {
      final other = link.store.connectionPin(s.target.service.pinKey);
      if (s.pinned == null ||
          link.pin(s.target) != s.pinned ||
          (other != null && other != s.pinned) ||
          link.pending(s.target) != null) {
        _rejectOriginReview(s, '复核期间主机授权或待核实状态已变化');
      }
    }
  }

  Never _rejectOriginReview(ProjectStep s, String why) {
    final reason = '升级起点复核未通过，$why。请重新预检';
    // 失去上游授权不能抹去已变更实例的历史，也不能继续展示旧版通过标记。
    _budgetChecked = false;
    s.checks = [];
    s.current = s.runtime = '';
    s._volumes = const [];
    _set(s, _started ? StepState.unknown : StepState.failed, reason);
    throw TransportFailure('${s.label} · $reason');
  }

  Future<void> _checkStep(ProjectStep s, {required bool cachedOnly}) async {
    _set(s, StepState.checking);
    try {
      _require(link.pending(s.target) == null, '有其他请求待核实，请先在工作台核对');
      if (cachedOnly) {
        s.pinned = link._cachedPin(s.target);
        _require(s.pinned != null, '只读授权已失效，请重新预检');
      }
      final snapshot = await _status(s, check: true, cachedOnly: cachedOnly);
      _require(link.pending(s.target) == null && s.pinned == link.pin(s.target),
          '预检期间主机授权或待核实状态已改变，请重新核对');
      _checkPreflight(s, snapshot);
      _checkOriginal(s, snapshot);
      if (s.current == s.item.version) {
        _require(s.beforeSha == s.item.sha256 && s.healthy, '当前版本同名但摘要或运行状态不符');
        _checkOrigin(s, unchanged: true);
        _set(s, StepState.skipped, '同一版本与摘要，不重复写入');
      } else {
        _checkOrigin(s);
        _set(s, StepState.ready, s.before.isEmpty ? '首次发布，无旧版本可回退' : '');
      }
    } catch (e) {
      _set(s, StepState.failed, releaseFailure(e));
    }
  }

  // 此设置仅约束当前设备主动发出的在线项目发布。旧任务的查证与回退
  // 不受它影响，接力和续发必须按接手设备的本次预检重新确认。
  int _reserve = 0;
  int get storageReserveBytes => _reserve;
  bool _budgetChecked = false;
  bool get hasStorageReview => _budgetChecked && !_stop;
  bool get storagePolicyCurrent {
    final prefs = link.store.preferences();
    return !prefs.storageReserveInvalid &&
        _reserve == prefs.storageReserveMiB * 1024 * 1024;
  }

  void _beginStorage({bool confirmed = false}) {
    _budgetChecked = false;
    for (final s in steps) {
      s._storage = null;
      s._volumes = const [];
    }
    final prefs = link.store.preferences();
    _require(!prefs.storageReserveInvalid, '请先在设置中确认每卷最低余量，然后重新预检');
    if (confirmed) _checkPolicy();
    _reserve = prefs.storageReserveMiB * 1024 * 1024;
  }

  void _checkPolicy() {
    _require(storagePolicyCurrent, '磁盘余量设置已变化，请重新预检');
  }

  Future<void> _checkBatchStorage() async {
    _checkPolicy();
    final writing = steps.where((s) => s.state == StepState.ready).toList();
    final rows = <StorageOperation>[];
    final measured = <ProjectStep>[];
    for (final step in writing) {
      final volume = step._storage;
      if (volume == null) {
        if (_reserve > 0) {
          const detail = '未取得卷容量，不能确认最低余量，请重新预检';
          _set(step, StepState.failed, detail);
          if (_started) throw TransportFailure('${step.label} · $detail');
        }
        continue;
      }
      rows.add((
        host: step.target.service.pinKey,
        pin: step.pinned!,
        volume: volume,
        size: step.item.size,
        expanded: step.archive?.expandedBytes ?? -1
      ));
      measured.add(step);
    }
    final List<List<VolumeEstimate>> estimates;
    try {
      estimates = await estimateVolumes(rows, _reserve, cancelled: () => _stop);
    } catch (e) {
      if (!_started && !_stop) {
        for (final step in measured) {
          _set(step, StepState.failed, releaseFailure(e));
        }
      }
      rethrow;
    }
    _checkPolicy();
    // 本机核心是异步边界。其间撤销的授权或新增的待定操作不能沿用。
    _require(
        !_stop &&
            steps.every((s) =>
                s.state == StepState.failed ||
                (s.pinned != null &&
                    link.pin(s.target) == s.pinned &&
                    link.pending(s.target) == null)),
        '主机信任或待核对状态已变化，请重新核对');
    for (final (i, list) in estimates.indexed) {
      final s = measured[i];
      s._volumes = List.unmodifiable(list);
      final failures = list.where((v) => v.failed);
      s.checks = [
        ...s.checks,
        for (final v in list)
          if (v.reserve > 0 || v.prior != 0 || v.failed)
            {
              'label': '批次空间',
              'state': v.failed ? 'fail' : 'ok',
              'detail': v.detail
            },
      ];
      if (failures.isEmpty) continue;
      final detail = failures.map((v) => v.detail).join(' · ');
      _set(s, StepState.failed, detail);
      if (_started) throw TransportFailure('${s.label} · $detail');
    }
    _budgetChecked = true;
  }

  Future<void> preflight() {
    _require(!_started, '已提交的批次不能重新发布');
    return _withLock(() async {
      final clock = Stopwatch()..start();
      link._syncCachePolicy();
      final generation = link._sessionGeneration;
      _filesVerified = false;
      _preflightElapsed = null;
      _peakReads = 0;
      for (final s in steps) {
        s.pinned = null;
        s.current = s.runtime = s.before = s.beforeSha = s.revision = '';
        s.checks = [];
        _set(s, StepState.waiting);
      }
      try {
        _beginStorage();
        await _checkFiles();
        // 仅在新的只读预检中合并相邻的已授权目标。主机身份按 SSH
        // 地址去重，即使账号不同也串行。任何需交互的请求独占一轮。
        // 后续确认、接力、逐机提交、核对和逆序回退始终按原序执行。
        final limit = link.store.preferences().effectivePreflightParallelism;
        int next = 0;
        while (next < steps.length && !_stop) {
          if (link._sessionGeneration != generation) {
            _stop = true;
            break;
          }
          final endpoints = <String>{};
          if (limit > 1) {
            for (int i = next;
                i < steps.length && endpoints.length < limit;
                i++) {
              final target = steps[i].target;
              if (link._cachedPin(target) == null ||
                  link.pending(target) != null ||
                  !endpoints.add(target.service.pinKey)) break;
            }
          }
          final cachedOnly = endpoints.length > 1;
          final end = next + (cachedOnly ? endpoints.length : 1);
          final pending = <Future<void>>[];
          while (next < end && !_stop) {
            pending.add(_checkStep(steps[next++], cachedOnly: cachedOnly));
          }
          if (pending.length > _peakReads) _peakReads = pending.length;
          await Future.wait(pending);
          if (link._sessionGeneration != generation) _stop = true;
        }
        if (!_stop) await _checkBatchStorage();
      } finally {
        _preflightElapsed = clock.elapsed;
      }
    });
  }

  bool _matches(ProjectStep s, Json row, String action) {
    final b = row['batch'];
    return b is Json &&
        b['id'] == id &&
        b['manifest'] == manifest.digest &&
        b['index'] == s.index &&
        row['requestId'] == requestFor(s, action) &&
        row['action'] == action &&
        row['ok'] is bool &&
        (row['verifyVersion'] == true) == s.target.service.verifyVersion &&
        (row['ok'] == false ||
            row['verified'] ==
                (s.target.service.verifyVersion
                    ? 'http_version'
                    : s.target.service.healthUrl.isNotEmpty
                        ? 'http'
                        : s.target.service.unit.isNotEmpty
                            ? 'systemd'
                            : 'files'));
  }

  Future<void> _readResult(ProjectStep s,
      {bool afterWrite = false, bool undo = false, Json? snapshot}) async {
    final status = snapshot ?? await _status(s);
    final record = status['queriedChange'];
    final receipt = link.pending(s.target);
    if (record == null) {
      _require(!afterWrite && receipt == null, '未查到原操作记录，请保留请求编号并核对');
      _set(s, StepState.absent, '该实例没有此批记录，不能推断发布成功');
      return;
    }
    _require(
        record is Json &&
            _matches(s, record, 'deploy') &&
            record['version'] == s.item.version &&
            record['sha256'] == s.item.sha256 &&
            record['from'] is String,
        '记录与原任务、服务、版本或摘要不符');
    final deployId = requestFor(s, 'deploy'),
        undoId = requestFor(s, 'rollback');
    _require(receipt == null || receipt == deployId || receipt == undoId,
        '该实例另有请求待核实');
    // 先核对批次、修订和实际版本，再清理回执。损坏或矛盾的记录必须保留为待核实。
    Future<void> accept() async {
      if (receipt != null) await link.acknowledge(s.target, receipt);
    }

    final old = record['from'] as String;
    if (s.revision == undoId || receipt == undoId || undo) {
      final back = await _status(s, rollback: true);
      final restored = back['queriedChange'];
      _require(
          restored is Json &&
              _matches(s, restored, 'rollback') &&
              record['ok'] == true &&
              restored['version'] == old &&
              restored['from'] == s.item.version,
          '未找到与该批次匹配的回退结果');
      _require(
          s.revision == undoId &&
              restored['ok'] == true &&
              s.current == old &&
              s.healthy &&
              restored['sha256'] == back['sha256'] &&
              (s.beforeSha.isEmpty || back['sha256'] == s.beforeSha),
          restored['error'] ?? '回退状态或摘要未确认，请人工核实');
      await accept();
      s.before = old;
      _set(s, StepState.rolledBack, '已核对旧版文件与运行状态');
      return;
    }
    if (s.revision != deployId) {
      await accept();
      _set(s, StepState.superseded, '该目标已有后续操作，不能沿用本批回退');
      return;
    }
    if (record['ok'] != true) {
      final restored = record['restored'] == true &&
          s.current == old &&
          (old.isEmpty || s.originalHealthy(status)) &&
          (s.beforeSha.isEmpty || s.beforeSha == status['sha256']);
      final failed = record['restored'] == null &&
          s.current == old &&
          (s.beforeSha.isEmpty || s.beforeSha == status['sha256']);
      if (restored || failed) await accept();
      _set(
          s,
          restored
              ? StepState.restored
              : failed
                  ? StepState.failed
                  : StepState.unknown,
          record['error'] ?? '未完成发布，请检查执行记录');
      return;
    }
    _require(
        s.current == s.item.version &&
            status['sha256'] == s.item.sha256 &&
            status['previous'] == old &&
            (s.beforeSha.isEmpty || s.beforeSha == status['previousSha256']),
        '远端版本、上一版本或摘要不匹配');
    await accept();
    s.before = old;
    s.beforeSha = status['previousSha256'] ?? '';
    _set(
        s,
        StepState.changed,
        !s.healthy
            ? '已切换但运行异常，已停止后续步骤'
            : old.isEmpty
                ? '首次发布，暂无旧版可回退'
                : '已核对版本和制品摘要');
  }

  Future<void> reconcile() => _withLock(() async {
        _require(_started, '请先选择原任务');
        _clearResume();
        for (final s in steps) {
          s.current = s.runtime = '';
          _set(s, StepState.unknown, '等待核对');
        }
        for (final s in steps) {
          if (_stop) break;
          try {
            await _readResult(s);
          } catch (e) {
            _set(s, StepState.unknown, releaseFailure(e));
          }
        }
        if (steps.any((s) =>
            s.state == StepState.changed ||
            s.state == StepState.rolledBack ||
            s.state == StepState.restored)) {
          await _remember();
        }
      });

  // 完整历史由执行器按原请求号查询，近期历史另用于交叉核实。
  // 只凭「没有该条记录」或「版本相同」都不能证明可继续。
  Future<String> _verifyStep(ProjectStep s, bool? completed) async {
    _require(link.pending(s.target) == null, '有请求待核实，不能接力');
    final snap = await _status(s, check: true);
    _checkPreflight(s, snap);
    final back = await _status(s, rollback: true);
    String evidence(Json data) => _digest([
          for (final k in const [
            'current',
            'previous',
            'sha256',
            'previousSha256',
            'revision',
            'runtime',
            'versionBound',
            'history',
            'pending',
            'busy',
          ])
            data[k],
        ]);
    _require(
        snap['busy'] == false &&
            snap['pending'] == false &&
            !snap.containsKey('pendingRequestId') &&
            !back.containsKey('pendingRequestId') &&
            !snap.containsKey('pendingVersion') &&
            !back.containsKey('pendingVersion') &&
            snap['history'] is List &&
            evidence(snap) == evidence(back) &&
            back['queriedChange'] == null &&
            link.pending(s.target) == null,
        '该实例存在回退、待定请求或相互矛盾的记录');
    final raw = snap['history'] as List;
    if (completed == null) {
      // 允许执行器原有的十六进制及 UUID 请求号，但不接受重复、空白或缺失的修订。
      final token = RegExp(
          r'^(?:[0-9a-fA-F]{16,64}|[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})$');
      final seen = <String>{};
      _require(
          raw.length <= 50 &&
              raw.every((entry) {
                if (entry is! Json) return false;
                final revision = entry['requestId'];
                return revision is String &&
                    token.hasMatch(revision) &&
                    seen.add(revision.toLowerCase());
              }),
          '实例历史缺少可验证的唯一修订');
    }
    final history = raw.cast<Json>();
    final deploy = requestFor(s, 'deploy');
    final undo = requestFor(s, 'rollback');
    final matches = history.where((row) =>
        row['requestId'] == deploy ||
        row['requestId'] == undo ||
        row['batch']?['id']?.toString().toLowerCase() == id);
    final row = snap['queriedChange'];
    // 接力码明确指定切点。本机异常退出后，按远端原请求记录重建切点。
    if (completed ?? (row != null)) {
      _require(
          row is Json &&
              row['ok'] == true &&
              row['restored'] == null &&
              row['error'] == null &&
              s.revision == deploy &&
              s.healthy &&
              (!s.target.service.verifyVersion ||
                  snap['versionBound'] == true) &&
              matches.length == 1 &&
              identical(history.first, matches.first) &&
              _matches(s, history.first, 'deploy') &&
              history.first['ok'] == true &&
              history.first['from'] == row['from'] &&
              history.first['at'] == row['at'] &&
              history.first['version'] == row['version'] &&
              history.first['sha256'] == row['sha256'] &&
              history.first['restored'] == null &&
              history.first['error'] == null,
          '已发布实例缺少原任务成功记录，或已发生其他操作');
      await _readResult(s, snapshot: snap);
      _require(s.state == StepState.changed, '未能核实已发布实例');
      if (completed == null) {
        // 执行器按倒序返回最近 50 条记录。首条必须是本次变更，第二条还原变更前的修订。
        _require(history.length > 1 || s.before.isEmpty, '已发布实例缺少原修订记录');
        return history.length > 1 ? history[1]['requestId'] as String : '';
      }
    } else {
      _require(
          row == null &&
              matches.isEmpty &&
              s.current != s.item.version &&
              (history.isEmpty
                  ? s.revision.isEmpty && s.current.isEmpty
                  : s.revision.isNotEmpty &&
                      history.first['requestId'] == s.revision),
          '后续实例已有执行记录或修订不一致，不能接力');
      _checkOriginal(s, snap);
      _checkOrigin(s);
      _set(s, StepState.ready,
          completed == null ? '原任务尚未执行，等待确认续发' : '接力预检通过，等待再次确认');
    }
    return s.revision;
  }

  // 使用与跨端接力不同的签名域。签名保留的是首次确认时的原始状态；
  // 必须有同一公钥所对应的远端成功记录，不能从一份本地记录凭空重建发布。
  Uint8List _initialPlan(List<String> revisions) => utf8.encode(jsonEncode([
        'ReleaseDeck/local-recovery/v1',
        id,
        plan,
        project.id,
        project.name,
        stage.name,
        stage.site,
        stage.protected,
        for (final s in steps)
          [
            s.target.service.id,
            s.target.service.instanceId,
            s.target.service.instanceName,
            s.target.service.endpoint,
            s.pinned,
            s.before,
            s.beforeSha,
            revisions[s.index]
          ]
      ]));

  String? _signRecovery(SigningKey key) {
    if (steps.length < 2 || steps.any((s) => s.state != StepState.ready)) {
      return null;
    }
    final bytes = _initialPlan([for (final s in steps) s.revision]);
    return base64Url.encode([...key.verifyKey, ...key.sign(bytes).signature]);
  }

  Future<int> _verifyRecovery({String? approved}) async {
    _clearResume();
    final proof = _localProof;
    _require(
        _started &&
            proof != null &&
            RegExp(r'^[A-Za-z0-9_-]{128}$').hasMatch(proof),
        '本机缺少原发布计划签名，只能核对或回退');
    final bytes = base64Url.decode(proof!);
    final key = VerifyKey(bytes.sublist(0, 32));
    _require(_keyId(key) == id, '本机记录与原任务不符');
    for (final s in steps) {
      s.checks = [];
      _set(s, StepState.unknown, '等待复核原任务');
    }
    try {
      _require(
          steps.every((s) =>
              link.pending(s.target) == null && link.pin(s.target) != null),
          '有请求待核实或主机尚未信任，请先重新核对');
      _beginStorage(confirmed: approved != null);
      await _checkFiles();
      var cut = 0;
      final revisions = <String>[];
      for (final s in steps) {
        _require(!_stop, '已取消续发预检');
        _set(s, StepState.checking);
        try {
          revisions.add(await _verifyStep(s, null));
          if (s.state == StepState.changed) {
            _require(s.index == cut, '成功记录不连续，不能跳过中间实例');
            cut++;
          }
        } catch (e) {
          _set(s, StepState.unknown, releaseFailure(e));
          rethrow;
        }
      }
      _require(cut > 0 && cut < steps.length, '未核实连续成功且有剩余实例的原任务');
      var valid = false;
      try {
        valid = key.verify(
            signature: Signature(bytes.sublist(32)),
            message: _initialPlan(revisions));
      } catch (_) {
        valid = false;
      }
      _require(valid, '原计划签名、主机身份、版本或操作修订已变化，请重新核对');
      _require(
          !_stop &&
              _localProof == proof &&
              steps.every((s) =>
                  link.pin(s.target) == s.pinned &&
                  link.pending(s.target) == null),
          '本机记录、授权或待核对状态变化，已停止');
      await _checkBatchStorage();
      final review = _digest([
        _reserve,
        proof,
        cut,
        for (final s in steps) [s._confirmed, s.runtime, s.pinned]
      ]);
      if (approved == null) {
        _recoveryReview = review;
      } else {
        _require(review == approved, '确认期间原任务已经变化，请重新核对');
      }
      return cut;
    } catch (_) {
      for (final s in steps) {
        if (s.state != StepState.unknown) {
          _set(s, StepState.unknown, '续发未通过，请重新核对原任务');
        }
      }
      rethrow;
    }
  }

  Future<void> preflightRecovery() => _withLock(() async {
        await _verifyRecovery();
      });

  Future<void> recoverRemaining() {
    _require(canRecover, '请先核对原任务并完成本机续发预检');
    final approved = _recoveryReview!;
    return _withLock(() async {
      final cut = await _verifyRecovery(approved: approved);
      await _submit(steps.skip(cut), recovery: true);
    });
  }

  Future<int> _verifyStop(String code, {bool confirmed = false}) async {
    _clearResume();
    _beginStorage(confirmed: confirmed);
    final parts = code.split('.');
    _require(
        _started &&
            parts.length == 4 &&
            parts[0] == id &&
            parts[1] == plan &&
            RegExp(r'^[a-zA-Z0-9_-]{128}$').hasMatch(parts[3]),
        '接力码与任务或计划不符');
    final cut = int.tryParse(parts[2]) ?? -1;
    final proof = base64Url.decode(parts[3]);
    final key = VerifyKey(proof.sublist(0, 32));
    _require(
        cut > 0 &&
            cut < steps.length &&
            '$cut' == parts[2] &&
            _keyId(key) == id,
        '接力码与原任务不符');
    for (final s in steps) {
      s.checks = [];
      _set(s, StepState.unknown, '等待接力核对');
    }
    await _checkFiles();
    for (final s in steps) {
      _require(!_stop, '已取消接力核对');
      _set(s, StepState.checking);
      try {
        await _verifyStep(s, s.index < cut);
      } catch (e) {
        _set(s, StepState.unknown, releaseFailure(e));
        rethrow;
      }
    }
    try {
      final valid = key.verify(
          signature: Signature(proof.sublist(32)),
          message: utf8.encode(jsonEncode(_checkpoint(cut))));
      _require(valid, '接力签名无效');
    } catch (_) {
      for (final s in steps) {
        _set(s, StepState.unknown, '与原设备停止时的状态不符');
      }
      throw const TransportFailure('接力签名、目标、主机指纹或修订已变化，已停止');
    }
    _require(!_stop, '已取消接力核对');
    _require(
        steps.every((s) =>
            s.pinned == link.pin(s.target) && link.pending(s.target) == null),
        '主机信任变化或出现待核对请求，不能接力');
    await _checkBatchStorage();
    return cut;
  }

  Future<void> preflightResume(String code) => _withLock(() async {
        await _verifyStop(code);
        _resumeCode = code;
        _resumeReady = true;
      });

  Future<void> resume() {
    _require(canResume, '请用原项目包和接力码完成接力预检');
    return _withLock(() async {
      final cut = await _verifyStop(_resumeCode!, confirmed: true);
      await _remember();
      await _submit(steps.skip(cut));
    });
  }

  Future<void> _write(ProjectStep s, bool undo,
      {bool recovery = false,
      ProjectRollbackReview? review,
      Future<void> Function()? beforeUpload}) async {
    final action = undo ? 'rollback' : 'deploy';
    final expected = undo ? s.item.version : s.before;
    final revision = undo ? requestFor(s, 'deploy') : s.revision;
    final req = s.target.command(action,
        expected: expected,
        expectedRevision: revision,
        version: undo ? s.before : s.item.version,
        file: undo ? '' : s.item.fileName)
      ..['batch'] = _batch(s)
      ..['requestId'] = requestFor(s, action);
    if (!undo && _reserve > 0) {
      req['storageReserveBytes'] = _reserve;
      req['artifactBytes'] = s.item.size;
      if (s.archive != null) req['expandedBytes'] = s.archive!.expandedBytes;
    }
    // 在第一次回退凭据输入结束后再查全批。不能先打开写通道，
    // 否则等其他主机复核、独立认证的时间也会消耗写请求的超时。
    var awaitingReview =
        undo ? s == review!.targets.first : beforeUpload != null;
    void sending() => _set(s, StepState.sending, undo ? '恢复原版本' : '上传并核对制品');
    if (!awaitingReview) sending();
    var submitted = false;
    try {
      if (!undo) {
        _checkPolicy();
        _require(
            s.item.allowedFrom.isEmpty || s.item.allowedFrom.contains(expected),
            '升级起点已变化，请重新预检');
      }
      final result = await link.send(s.target, req,
          pinned: s.pinned,
          file: undo ? null : files[s.item.name],
          beforeConnect: awaitingReview
              ? () async {
                  if (undo) {
                    await _reviewRollback(review!);
                  } else {
                    await beforeUpload!();
                  }
                  _require(!_stop, '已停止批次复核');
                  awaitingReview = false;
                  sending();
                }
              : null,
          // 上传耗时可能很长。发送变更参数和保存回执前，再核实上游。
          verifyDispatch: undo
              ? () => _checkRollbackTrust(review!._generation, writing: s)
              : _checkPolicy,
          beforeDispatch: undo
              ? null
              : () async {
                  if (recovery) {
                    // 上传期间另一台设备可能回退任一已完成实例，即使它并非直接依赖。
                    for (final prior in steps.take(s.index)) {
                      await _recheck(prior, dependency: true);
                    }
                  } else if (s.item.dependsOn.isNotEmpty) {
                    await _checkDependencies(s);
                  }
                },
          expectedSha256: undo ? null : s.item.sha256, progress: (v) {
        s.progress = v;
        changed?.call();
      });
      submitted = true;
      // 两台客户端可能同时通过预检。服务端按请求号去重后，
      // 本机必须停下核对，不能把另一台的提交当作继续操作的依据。
      _require(result['replayed'] != true, '该请求已由其他操作提交，请重新核对原任务');
      if (result['ok'] == false &&
          result['revision'] is String &&
          result['pending'] != true &&
          result['busy'] != true &&
          result['revision'] != req['requestId']) {
        await link.acknowledge(s.target, req['requestId']);
        _set(s, undo ? StepState.unknown : StepState.failed,
            result['error'] ?? '服务器拒绝变更');
        return;
      }
      await _readResult(s, afterWrite: true, undo: undo);
    } catch (e) {
      if (awaitingReview) {
        if (_stop && undo) return;
        rethrow;
      }
      _set(
          s,
          !undo && !submitted && link.pending(s.target) == null
              ? StepState.failed
              : StepState.unknown,
          releaseFailure(e));
    }
  }

  Future<void> deploy() {
    _require(ready, '请先完成全部实例预检');
    return _withLock(() async {
      await _checkFiles();
      _require(!_stop, '已取消本次发布');
      _checkPolicy();
      final signer = _signer!;
      Future<void> rememberPlan() async {
        await _remember(initialProof: _signRecovery(signer));
        _started = true;
        _signer = null;
      }

      final restricted =
          manifest.items.any((item) => item.allowedFrom.isNotEmpty);
      if (!restricted) await rememberPlan();
      await _submit(steps,
          signer: signer, startAfterReview: restricted ? rememberPlan : null);
    });
  }

  Future<void> _submit(Iterable<ProjectStep> remaining,
      {SigningKey? signer,
      bool recovery = false,
      Future<void> Function()? startAfterReview}) async {
    // 等第一台写入所需的认证完成再查，避免把操作员输入凭据的时间留在复核之后。
    // 两种续发也复查尚未完成的实例，不给已经切换的实例重套升级起点。
    Future<void> review() async {
      await _reviewOrigins(remaining);
      _require(!_stop, '已取消升级起点复核');
      _checkPolicy();
      if (startAfterReview != null) await startAfterReview();
    }

    var needsReview = remaining.any((s) => s.item.allowedFrom.isNotEmpty);
    for (final s in remaining) {
      if (_stop) break;
      if (s.state == StepState.skipped) {
        try {
          await _recheck(s, dependency: true);
        } catch (e) {
          _set(s, StepState.failed, releaseFailure(e));
          break;
        }
        continue;
      }
      await _write(s, false,
          recovery: recovery, beforeUpload: needsReview ? review : null);
      needsReview = false;
      if (s.state != StepState.changed || !s.healthy) break;
    }
    if (signer != null) _sealStop(signer);
    for (final s in steps) {
      if (s.state == StepState.ready) _set(s, StepState.waiting, '后续步骤已停止');
    }
  }

  // 不能只比较版本名。另一台设备可能先回退、再切回同名版本。
  // 核对范围也包含无记录和后续未执行的目标，避免漏掉已被接力的实例。
  String _rollbackIdentity() => _digest([
        id,
        plan,
        stage.displayName,
        stage.protected,
        for (final s in steps)
          [
            s.target.identity,
            s.pinned,
            s.index,
            s.state.name,
            s._confirmed,
            s.current,
            s.before,
            s.beforeSha,
            s.revision
          ],
      ]);

  int _action = 0;
  String? _reviewProgress;
  String? get rollbackProgress => _reviewProgress;

  void _checkRollbackTrust(int generation, {ProjectStep? writing}) {
    _require(!link._closed && generation == link._sessionGeneration,
        '会话已变化，请重新核对批次');
    final deck = link.store.load();
    for (final s in steps) {
      final pinKey = s.target.service.pinKey;
      final other = link.store.connectionPin(pinKey);
      if (s.pinned == null ||
          deck.pins[pinKey] != s.pinned ||
          (other != null && other != s.pinned) ||
          (s != writing && deck.receiptFor(s.target) != null)) {
        _set(s, StepState.unknown, '主机信任或待核对请求已变化');
        throw TransportFailure('${s.label} · ${s.detail}，请重新核对批次');
      }
    }
  }

  Future<void> _reviewRollback(ProjectRollbackReview review) async {
    try {
      _checkRollbackTrust(review._generation);
      final targets = review.targets.toSet();
      for (final s in steps) {
        if (_stop) return;
        final verify = targets.contains(s);
        _reviewProgress = '${verify ? "核验旧版文件" : "复查批次范围"}  '
            '${s.index + 1}/${steps.length}  ·  ${s.label}';
        changed?.call();
        if (_stop) return;
        await _recheck(s, verifyRollback: verify);
      }
      _checkRollbackTrust(review._generation);
      _require(_rollbackIdentity() == review._snapshot, '回退范围或版本已变化，请重新核对批次');
    } finally {
      _reviewProgress = null;
      changed?.call();
    }
  }

  ProjectRollbackReview _rollbackSelection() {
    link._syncCachePolicy();
    return ProjectRollbackReview._(
        this,
        _action,
        link._sessionGeneration,
        _rollbackIdentity(),
        List.unmodifiable(steps.reversed.where((s) => s.canRollback)));
  }

  /// 仅查看本次可退的版本。取消确认不会清除尚可使用的接力信息。
  Future<ProjectRollbackReview?> reviewRollback() async {
    _require(canRollback, '请先核实所有待定目标及回退版本');
    ProjectRollbackReview? result;
    await _withLock(() async {
      final review = _rollbackSelection();
      await _reviewRollback(review);
      if (!_stop) result = review;
    });
    return result;
  }

  Future<void> rollback({ProjectRollbackReview? approved}) {
    _require(canRollback, '请先核实所有待定目标及回退版本');
    final review = approved ?? _rollbackSelection();
    _require(
        identical(review._run, this) &&
            review._action == _action &&
            review._snapshot == _rollbackIdentity(),
        '回退确认已过期，请重新核对批次');
    return _withLock(() async {
      _clearResume();
      // 第一个 _write 在输入凭据后复查整个批次。实际切换时执行器还须持锁复查本机。
      for (final s in review.targets) {
        if (_stop) break;
        _checkRollbackTrust(review._generation);
        await _write(s, true, review: review);
        if (s.state != StepState.rolledBack) break;
      }
    });
  }
}
