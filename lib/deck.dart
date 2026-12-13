import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'preferences.dart';
import 'server_bookmarks.dart';
import 'ssh_endpoint.dart';

typedef Json = Map<String, dynamic>;

String requestId() {
  final random = Random.secure();
  return List.generate(
      16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

String? labelError(String label, Iterable<String> existing) {
  final value = label.trim();
  if (value.isEmpty ||
      value.length > 48 ||
      RegExp(r'[\x00-\x1f/\\]').hasMatch(value)) {
    return '请输入 1–48 个字符，不含斜线或控制字符';
  }
  if (existing.any((e) => e.toLowerCase() == value.toLowerCase())) {
    return '名称已存在';
  }
  return null;
}

String? versionError(String value) =>
    RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$').hasMatch(value) &&
            !value.contains('..')
        ? null
        : '用字母或数字开头，可含 . _ -，最长 64 位';

String _stableId(List<String> parts) =>
    sha256.convert(utf8.encode(jsonEncode(parts))).toString();

String _savedId(Json json, String key, {int minimum = 32}) {
  final value = json[key] ?? '';
  if (value is! String ||
      (value.isNotEmpty &&
          !RegExp('^[0-9a-f]{$minimum,64}\$').hasMatch(value))) {
    throw FormatException('$key 标识异常');
  }
  return value;
}

String _text(Json json, String key, [String fallback = '']) {
  final value = json[key] ?? fallback;
  if (value is! String) throw FormatException('$key 需要字符串');
  return value;
}

/// 同名服务在项目内是同一个逻辑服务；实例单独保存连接和远端绑定。
class Service {
  final String name, host, user, root, unit, healthUrl, logFile;
  final bool verifyVersion;
  final String _id, _instanceId;
  final String instanceName, template, targetIdentity;
  final int port;
  const Service(
      {required this.name,
      required this.host,
      required this.user,
      required this.root,
      String id = '',
      String instanceId = '',
      this.instanceName = '',
      this.template = 'static',
      this.targetIdentity = '',
      this.port = 22,
      this.unit = '',
      this.healthUrl = '',
      this.verifyVersion = false,
      this.logFile = ''})
      : _id = id,
        _instanceId = instanceId;

  // 确定性后备值让旧 const 配置不依赖随机迁移顺序；保存后使用显式标识。
  String get id =>
      _id.isEmpty ? _stableId(['service', name.trim().toLowerCase()]) : _id;
  String get instanceId => _instanceId.isEmpty
      ? _stableId([
          'instance',
          name.trim().toLowerCase(),
          host.toLowerCase(),
          port.toString(),
          user,
          root.replaceFirst(RegExp(r'/+$'), '')
        ])
      : _instanceId;

  factory Service.fromJson(Json j) {
    final template = _text(j, 'template', 'static');
    final healthUrl = _text(j, 'healthUrl');
    if (j.containsKey('verifyVersion') && j['verifyVersion'] is! bool) {
      throw const FormatException('版本核验开关无效');
    }
    if (j['verifyVersion'] == true && healthUrl.trim().isEmpty) {
      throw const FormatException('核验运行版本需要健康检查地址');
    }
    if (!const {'static', 'jar', 'quarkus', 'custom'}.contains(template)) {
      throw const FormatException('部署类型不支持');
    }
    return Service(
        id: _savedId(j, 'id'),
        instanceId: _savedId(j, 'instanceId'),
        instanceName: _text(j, 'instanceName'),
        template: template,
        targetIdentity: _savedId(j, 'targetIdentity', minimum: 64),
        name: j['name'],
        host: j['host'],
        user: j['user'],
        root: j['root'],
        port: j['port'] ?? 22,
        unit: _text(j, 'unit'),
        healthUrl: healthUrl,
        verifyVersion: j['verifyVersion'] == true,
        logFile: _text(j, 'logFile'));
  }
  Service _identified({required String logicalId, required String binding}) =>
      Service(
          name: name,
          host: host,
          user: user,
          root: root,
          id: logicalId,
          instanceId: instanceId,
          instanceName: instanceName,
          template: template,
          targetIdentity: binding,
          port: port,
          unit: unit,
          healthUrl: healthUrl,
          verifyVersion: verifyVersion,
          logFile: logFile);

  Json toJson() => {
        'id': id,
        'instanceId': instanceId,
        'instanceName': instanceName,
        'template': template,
        if (targetIdentity.isNotEmpty) 'targetIdentity': targetIdentity,
        'name': name,
        'host': host,
        'user': user,
        'port': port,
        'root': root,
        'unit': unit,
        'healthUrl': healthUrl,
        if (verifyVersion) 'verifyVersion': true,
        'logFile': logFile
      };
  String get address => sshAddress(host, port);
  String get displayName =>
      instanceName.isEmpty ? name : '$name · $instanceName';
  String get endpoint => '$user@$address';
  String get pinKey => sshPinKey(host, port);

  /// 在本地先阻止明显冲突。主机别名和软链等情况仍须由远端目录标记拦截。
  bool conflicts(Service other) {
    if (pinKey != other.pinKey) return false;
    if (unit.isNotEmpty &&
        unit.replaceFirst(RegExp(r'\.service$'), '') ==
            other.unit.replaceFirst(RegExp(r'\.service$'), '')) return true;
    if (root.startsWith('~/') && user != other.user) return false;
    String clean(String s) =>
        s.replaceAll(RegExp('/+'), '/').replaceFirst(RegExp(r'/$'), '');
    final a = clean(root), b = clean(other.root);
    return a == b || a.startsWith('$b/') || b.startsWith('$a/');
  }
}

final _unsafeSiteName = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff]');

// 现场只作显示与分组，不参与路径；仍拒绝控制字符、路径和疑似凭据。
void _siteLabel(String value) {
  if (value.trim() != value ||
      labelError(value, const []) != null ||
      value == '.' ||
      value == '..' ||
      _unsafeSiteName.hasMatch(value) ||
      utf8.decode(utf8.encode(value)) != value ||
      RegExp(r'(?:PRIVATE KEY|(?:password|token|secret|authorization|api[_-]?key)\s*[:=])',
              caseSensitive: false)
          .hasMatch(value)) {
    throw const FormatException('现场名称含不安全字符或疑似凭据');
  }
}

class Stage {
  final String name, _id, _environmentId, site, _siteId;
  final bool _guard;
  final List<Service> services;
  const Stage(this.name,
      {String id = '',
      String environmentId = '',
      this.site = '',
      String siteId = '',
      bool protected = false,
      this.services = const []})
      : _id = id,
        _environmentId = environmentId,
        _siteId = siteId,
        _guard = protected;
  // id 始终表示一次部署范围；environmentId 只把同环境的多个现场归为一组。
  String get id => _id.isEmpty ? _stableId(['stage', name]) : _id;
  String get environmentId => _environmentId.isEmpty ? id : _environmentId;
  String get displayName => site.isEmpty ? name : '$name · $site';
  String get siteId => site.isEmpty
      ? ''
      : _siteId.isEmpty
          ? _stableId(['site', site])
          : _siteId;
  // 重建内置环境或读取旧配置时也要保护，不能只依赖新项目的初始值。
  static bool requiresProtection(String name) =>
      const {'生产', '灰度'}.contains(name.trim());
  bool get protected => _guard || requiresProtection(name);
  Stage withServices(List<Service> updated) => Stage(name,
      id: id,
      environmentId: environmentId,
      site: site,
      siteId: siteId,
      protected: protected,
      services: updated);
  Stage withSite(String value) => Stage(name,
      id: id,
      environmentId: environmentId,
      site: value.trim(),
      siteId: value.trim().isEmpty ? '' : siteId,
      protected: protected,
      services: services);
  factory Stage.fromJson(Json j) {
    final id = _savedId(j, 'id');
    final environmentId = _savedId(j, 'environmentId');
    final site = _text(j, 'site');
    final siteId = _savedId(j, 'siteId');
    if (j.containsKey('protected') && j['protected'] is! bool) {
      throw const FormatException('环境保护开关无效');
    }
    if (site.isEmpty && siteId.isNotEmpty ||
        environmentId.isNotEmpty &&
            environmentId != id &&
            (id.isEmpty || site.isEmpty || siteId.isEmpty)) {
      throw const FormatException('额外现场需要独立范围标识及完整现场信息');
    }
    return Stage(_text(j, 'name'),
        id: id,
        environmentId: environmentId,
        site: site,
        siteId: siteId,
        protected: j['protected'] ?? false,
        services:
            (j['services'] as List).map((s) => Service.fromJson(s)).toList());
  }
  Json toJson() => {
        'id': id,
        if (environmentId != id) 'environmentId': environmentId,
        'name': name,
        'site': site,
        'siteId': siteId,
        'protected': protected,
        'services': services
      };
}

class Project {
  final String name, _id;
  final List<Stage> stages;
  const Project(this.name,
      {String id = '',
      this.stages = const [
        Stage('开发'),
        Stage('测试'),
        Stage('灰度', protected: true),
        Stage('生产', protected: true)
      ]})
      : _id = id;
  String get id => _id.isEmpty ? _stableId(['project', name]) : _id;
  Project withStages(List<Stage> updated) =>
      Project(name, id: id, stages: updated);

  /// 校验环境分组和现场的一一对应。迁移与本机读取共用，避免同名范围合并。
  void validateScopes() {
    final identifiers = RegExp(r'^[0-9a-f]{32,64}$');
    final ids = <String>{};
    final environmentNames = <String, String>{};
    final groups = <String, List<Stage>>{};
    final sites = <String, String>{}, siteNames = <String, String>{};
    for (final stage in stages) {
      if (!identifiers.hasMatch(stage.id) ||
          !identifiers.hasMatch(stage.environmentId) ||
          !ids.add(stage.id) ||
          labelError(stage.name, const []) != null ||
          stage.name != stage.name.trim() ||
          environmentNames.putIfAbsent(
                  stage.name.toLowerCase(), () => stage.environmentId) !=
              stage.environmentId) {
        throw const FormatException('环境名称、分组或部署范围标识冲突');
      }
      groups.putIfAbsent(stage.environmentId, () => []).add(stage);
      if (stage.site.isEmpty) {
        if (stage.environmentId != stage.id || stage.siteId.isNotEmpty) {
          throw const FormatException('额外现场不能缺少名称或标识');
        }
      } else {
        _siteLabel(stage.site);
        if (!identifiers.hasMatch(stage.siteId) ||
            sites.putIfAbsent(stage.site.toLowerCase(), () => stage.siteId) !=
                stage.siteId ||
            siteNames.putIfAbsent(stage.siteId, () => stage.site) !=
                stage.site) {
          throw const FormatException('现场名称与标识不一致');
        }
      }
    }
    for (final entry in groups.entries) {
      final group = entry.value;
      final original = group.where((s) => s.id == entry.key).toList();
      if (original.length != 1) {
        throw const FormatException('环境缺少原始部署范围');
      }
      final first = original.single;
      final names = <String>{}, sites = <String>{};
      for (final stage in group) {
        if (stage.name != first.name ||
            stage.protected != first.protected ||
            !names.add(stage.site.toLowerCase()) ||
            !sites.add(stage.siteId)) {
          throw const FormatException('同环境的现场重复、名称不一致或保护已变化');
        }
      }
    }
  }

  Stage _currentStage(Stage value) {
    validateScopes();
    final found = stages.where((s) => s.id == value.id).toList();
    if (found.length != 1 ||
        found.single.environmentId != value.environmentId ||
        found.single.name != value.name) {
      throw const FormatException('环境已变化，请重新选择');
    }
    return found.single;
  }

  Project withAdditionalSite(Stage from, String name) {
    final original = _currentStage(from);
    // 不把输入中的控制字符通过 trim 静默丢弃。
    if (_unsafeSiteName.hasMatch(name)) {
      throw const FormatException('现场名称含不安全字符');
    }
    final value = name.trim();
    _siteLabel(value);
    if (stages.any((s) =>
        s.environmentId == original.environmentId &&
        s.site.toLowerCase() == value.toLowerCase())) {
      throw const FormatException('当前环境已有同名现场');
    }
    final existing =
        stages.where((s) => s.site.toLowerCase() == value.toLowerCase());
    final siteId = existing.isEmpty ? requestId() : existing.first.siteId;
    final canonical = existing.isEmpty ? value : existing.first.site;
    final result = withStages([
      ...stages,
      Stage(original.name,
          id: requestId(),
          environmentId: original.environmentId,
          site: canonical,
          siteId: siteId,
          protected: original.protected)
    ]);
    result.validateScopes();
    return result;
  }

  /// 同一现场跨环境共用名称和标识；空名称只能恢复未共享的原始范围。
  Project withSiteName(Stage from, String name) {
    final original = _currentStage(from);
    if (_unsafeSiteName.hasMatch(name)) {
      throw const FormatException('现场名称含不安全字符');
    }
    var value = name.trim();
    final related = original.siteId.isEmpty
        ? [original]
        : stages.where((s) => s.siteId == original.siteId).toList();
    var siteId = original.siteId;
    if (value.isEmpty) {
      if (related.length != 1 || original.id != original.environmentId) {
        throw const FormatException('共享现场或额外现场不能清空名称');
      }
      siteId = '';
    } else {
      _siteLabel(value);
      final existing = stages
          .where((s) =>
              s.site.toLowerCase() == value.toLowerCase() &&
              s.siteId != original.siteId)
          .toList();
      if (existing.isNotEmpty && original.siteId.isNotEmpty) {
        throw const FormatException('现场名称已存在');
      }
      if (existing.isNotEmpty) {
        siteId = existing.first.siteId;
        value = existing.first.site;
      } else if (siteId.isEmpty) {
        siteId = requestId();
      }
    }
    final changed = related.map((s) => s.id).toSet();
    final result = withStages([
      for (final stage in stages)
        if (!changed.contains(stage.id))
          stage
        else
          Stage(stage.name,
              id: stage.id,
              environmentId: stage.environmentId,
              site: value,
              siteId: siteId,
              protected: stage.protected,
              services: stage.services)
    ]);
    result.validateScopes();
    return result;
  }

  factory Project.fromJson(Json j) {
    final project = Project(j['name'],
        id: _savedId(j, 'id'),
        stages: (j['stages'] as List).map((s) => Stage.fromJson(s)).toList());
    project.validateScopes();
    final logical = <String, String>{};
    for (final stage in project.stages) {
      for (final service in stage.services) {
        if (service._id.isEmpty) continue;
        final key = service.name.toLowerCase();
        if (logical.containsKey(key) && logical[key] != service.id) {
          throw const FormatException('同名逻辑服务标识不一致');
        }
        logical[key] = service.id;
      }
    }
    return project.withStages([
      for (final stage in project.stages)
        stage.withServices([
          for (final service in stage.services)
            service._identified(
                logicalId: logical.putIfAbsent(
                    service.name.toLowerCase(), () => service.id),
                binding: Target(project, stage, service).identity)
        ])
    ]);
  }
  // 每个实例首次保存时冻结远端目标；随后改显示名称也不能接管别的目录。
  Json toJson() => {
        'id': id,
        'name': name,
        'stages': [
          for (final stage in stages)
            {
              ...stage.toJson(),
              'services': [
                for (final service in stage.services)
                  {
                    ...service.toJson(),
                    'targetIdentity': Target(this, stage, service).identity
                  }
              ]
            }
        ]
      };
}

/// 旧目标保持名称摘要；具名新实例追加稳定实例标识，已保存绑定优先。
class Target {
  final Project project;
  final Stage stage;
  final Service service;
  const Target(this.project, this.stage, this.service);
  String get identity => service.targetIdentity.isNotEmpty
      ? service.targetIdentity
      : _stableId([
          project.name,
          stage.name,
          service.name,
          if (stage.environmentId != stage.id) ...['scope', stage.id],
          if (service.instanceName.isNotEmpty) ...[
            'instance',
            service.instanceId
          ]
        ]);
  String get caption =>
      '${project.name} / ${stage.displayName} / ${service.name}'
      '${service.instanceName.isEmpty ? '' : ' / ${service.instanceName}'}';
  (String, String, String) get destination =>
      (identity, service.endpoint, service.root);
  // 密钥轮换、主机变更或改址均不再沿用旧请求。磁盘上只额外存摘要与随机编号。
  String receiptKey(String pin) => sha256
      .convert(utf8
          .encode(jsonEncode([identity, service.endpoint, service.root, pin])))
      .toString();

  Json command(String action,
          {String expected = '',
          String? expectedRevision,
          String? lookupRequestId,
          String version = '',
          String file = ''}) =>
      {
        'action': action,
        'requestId': requestId(),
        'expected': expected,
        if (expectedRevision != null) 'expectedRevision': expectedRevision,
        if (lookupRequestId != null) 'lookupRequestId': lookupRequestId,
        'version': version,
        'file': file,
        'target': identity,
        'root': service.root,
        'unit': service.unit,
        'healthUrl': service.healthUrl,
        if (service.verifyVersion) 'verifyVersion': true,
        'logFile': service.logFile,
      };
}

class Deck {
  final List<Project> projects;
  final Map<String, String> pins;
  final Map<String, String> receipts;
  const Deck(
      {this.projects = const [],
      this.pins = const {},
      this.receipts = const {}});
  String? receiptFor(Target t) {
    final pin = pins[t.service.pinKey];
    return pin == null ? null : receipts[t.receiptKey(pin)];
  }

  Deck withReceipt(Target t, String? id) {
    final pin = pins[t.service.pinKey];
    if (pin == null) throw StateError('主机未验证');
    final key = t.receiptKey(pin);
    final next = {...receipts};
    if (id == null) {
      next.remove(key);
    } else {
      if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) throw StateError('请求编号无效');
      next[key] = id;
    }
    return Deck(projects: projects, pins: pins, receipts: next);
  }

  Deck _retain(Deck next) {
    if (receipts.isEmpty) return next;
    final retained = <String, String>{};
    for (final t in next.targets) {
      final pin = next.pins[t.service.pinKey];
      if (pin == null) continue;
      final key = t.receiptKey(pin);
      if (receipts.containsKey(key)) retained[key] = receipts[key]!;
    }
    return Deck(projects: next.projects, pins: next.pins, receipts: retained);
  }

  Deck withProjects(List<Project> changes) =>
      _retain(Deck(projects: changes, pins: pins));
  Deck withPin(String key, String? value) {
    final next = {...pins};
    if (value == null) {
      next.remove(key);
    } else {
      next[key] = value;
    }
    return _retain(Deck(projects: projects, pins: next));
  }

  Iterable<Target> get targets sync* {
    for (final p in projects) {
      for (final stage in p.stages) {
        for (final s in stage.services) {
          yield Target(p, stage, s);
        }
      }
    }
  }

  Json toJson() => {
        'schema': projects.any(
                (p) => p.stages.any((stage) => stage.environmentId != stage.id))
            ? 2
            : 1,
        'projects': projects,
        'pins': pins,
        if (receipts.isNotEmpty) 'receipts': receipts
      };
  factory Deck.parse(String data) {
    final Json j = jsonDecode(data);
    if (j['schema'] != 1 && j['schema'] != 2) {
      throw const FormatException('不支持的配置版本');
    }
    final projects =
        (j['projects'] as List).map((e) => Project.fromJson(e)).toList();
    final multiSite = projects
        .any((p) => p.stages.any((stage) => stage.environmentId != stage.id));
    if ((j['schema'] == 2) != multiSite) {
      throw const FormatException('配置版本与多现场范围不一致');
    }
    final bindings = <String>{};
    for (final p in projects) {
      for (final stage in p.stages) {
        for (final service in stage.services) {
          if (!bindings.add(Target(p, stage, service).identity)) {
            throw const FormatException('多个目标不能共用远端目录绑定');
          }
        }
      }
    }
    if (projects.any((p) => p.stages.isEmpty)) {
      throw const FormatException('项目缺少环境');
    }
    final receipts = Map<String, String>.from(j['receipts'] ?? {});
    if (receipts.entries.any((entry) =>
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(entry.key) ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(entry.value))) {
      throw const FormatException('待核对记录异常');
    }
    return Deck(
        projects: projects,
        pins: Map<String, String>.from(j['pins']),
        receipts: receipts);
  }
}

class DeckStore {
  final SharedPreferences _prefs;
  static const _key = 'releaseDeck.v1';
  DeckStore(this._prefs);
  // 实例排障标签观察已保存的定义，而非根据共用的 SSH 地址猜测来源。
  static final _changes = StreamController<void>.broadcast(sync: true);
  static Stream<void> get changes => _changes.stream;
  static const _options = 'releaseDeck.preferences.v1';
  static const _checked = 'releaseDeck.updateChecked';
  Preferences preferences() {
    try {
      return Preferences.parse(_prefs.getString(_options));
    } on FormatException {
      return const Preferences(
          autoCheck: false, sessionMinutes: 0, recovered: true);
    } on TypeError {
      return const Preferences(
          autoCheck: false, sessionMinutes: 0, recovered: true);
    }
  }

  // 远程连接和项目发布均不得绕过另一入口已核实的主机身份。
  String? connectionPin(String key) {
    final value = _prefs.getString('releaseDeck.serverPins.v1');
    if (value == null) return null;
    return Map<String, String>.from(jsonDecode(value))[key];
  }

  List<String> get projectRecords =>
      _prefs.getStringList('releaseDeck.projectRuns.v1') ?? [];
  Future<void> saveProjectRecords(List<String> rows) async {
    try {
      if (!await _prefs.setStringList('releaseDeck.projectRuns.v1', rows)) {
        throw StateError('项目记录写入失败');
      }
    } catch (_) {
      await _prefs.reload();
      rethrow;
    }
  }

  // 只通知各标签丢弃自己的临时密码，不传递任何认证材料。
  final _forgetRemote = StreamController<void>.broadcast(sync: true);
  Stream<void> get remotePasswordResets => _forgetRemote.stream;
  void forgetRemotePasswords() => _forgetRemote.add(null);

  Future<void> savePreferences(Preferences value) async {
    final changed = preferences().sessionMinutes != value.sessionMinutes;
    await _write(_options, jsonEncode(value));
    if (changed) forgetRemotePasswords();
  }

  // 只缓存时间、公开标签和失败标记。下载时必须再次从 GitHub 取回元数据。
  ({DateTime? at, String? tag, bool failed}) get lastAttempt {
    final raw = _prefs.get(_checked);
    if (raw is String) {
      if (!raw.startsWith('{')) {
        return (at: DateTime.tryParse(raw), tag: null, failed: false);
      }
      try {
        final data = jsonDecode(raw);
        if (data is Json && data['at'] is String) {
          return (
            at: DateTime.tryParse(data['at']),
            tag: data['tag'] is String ? data['tag'] as String : null,
            failed: data['failed'] == true
          );
        }
      } on FormatException {
        // 损坏的检查缓存不影响项目配置和下次查询。
      }
    }
    return (at: null, tag: null, failed: false);
  }

  DateTime? get lastCheck => lastAttempt.at;
  Future<void> recordCheck(DateTime when, {String? tag, bool failed = false}) =>
      _write(
          _checked,
          jsonEncode({
            'at': when.toUtc().toIso8601String(),
            if (tag != null) 'tag': tag,
            'failed': failed
          }));
  // 仅比较当前内存配置，无需为每个 SFTP 响应重新解析所有项目。
  // 不能用它代替偏好刷新、主机授权、目录复核或远端修订检查。
  bool Function() configurationGuard() {
    final snapshot = _prefs.getString(_key);
    return () => _prefs.getString(_key) == snapshot;
  }

  Deck load() {
    final data = _prefs.getString(_key);
    return data == null ? const Deck() : Deck.parse(data);
  }

  Future<void> save(Deck deck) async {
    final encoded = jsonEncode(deck);
    // 写入前完整校验，不能让删除原始范围或重复绑定在下次启动才暴露。
    Deck.parse(encoded);
    Map<String, String>? before;
    try {
      before = load().pins;
    } on FormatException {
      await ServerBookmarkRepository(_prefs).clearAll();
    } on TypeError {
      await ServerBookmarkRepository(_prefs).clearAll();
    }
    if (before != null) {
      for (final endpoint in {...before.keys, ...deck.pins.keys}) {
        if (before[endpoint] != deck.pins[endpoint]) {
          await ServerBookmarkRepository(_prefs).clearEndpoint(endpoint);
        }
      }
    }
    await _write(_key, encoded);
    _changes.add(null);
  }

  Future<void> _write(String key, String value) async {
    try {
      if (!await _prefs.setString(key, value)) throw StateError('设备存储写入失败');
    } catch (_) {
      // SharedPreferences 在异步持久化之前更新内存缓存。失败后重新读取。
      await _prefs.reload();
      rethrow;
    }
  }
}
