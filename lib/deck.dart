import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'preferences.dart';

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

/// 服务是最小的发布单元。这里只定义允许落盘的字段，认证材料不进入此模型。
class Service {
  final String name, host, user, root, unit, healthUrl, logFile;
  final int port;
  const Service(
      {required this.name,
      required this.host,
      required this.user,
      required this.root,
      this.port = 22,
      this.unit = '',
      this.healthUrl = '',
      this.logFile = ''});
  factory Service.fromJson(Json j) => Service(
      name: j['name'],
      host: j['host'],
      user: j['user'],
      root: j['root'],
      port: j['port'],
      unit: j['unit'],
      healthUrl: j['healthUrl'],
      logFile: j['logFile']);
  Json toJson() => {
        'name': name,
        'host': host,
        'user': user,
        'port': port,
        'root': root,
        'unit': unit,
        'healthUrl': healthUrl,
        'logFile': logFile
      };
  String get address => '${host.contains(':') ? '[$host]' : host}:$port';
  String get endpoint => '$user@$address';
  String get pinKey => address.toLowerCase();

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

class Stage {
  final String name;
  final bool _guard;
  final List<Service> services;
  const Stage(this.name, {bool protected = false, this.services = const []})
      : _guard = protected;
  // 重建内置环境或读取旧配置时也要保护，不能只依赖新项目的初始值。
  static bool requiresProtection(String name) =>
      const {'生产', '灰度'}.contains(name.trim());
  bool get protected => _guard || requiresProtection(name);
  Stage withServices(List<Service> updated) =>
      Stage(name, protected: protected, services: updated);
  factory Stage.fromJson(Json j) => Stage(j['name'],
      protected: j['protected'],
      services:
          (j['services'] as List).map((s) => Service.fromJson(s)).toList());
  Json toJson() => {'name': name, 'protected': protected, 'services': services};
}

class Project {
  final String name;
  final List<Stage> stages;
  const Project(this.name,
      {this.stages = const [
        Stage('开发'),
        Stage('测试'),
        Stage('灰度', protected: true),
        Stage('生产', protected: true)
      ]});
  Project withStages(List<Stage> updated) => Project(name, stages: updated);
  factory Project.fromJson(Json j) => Project(j['name'],
      stages: (j['stages'] as List).map((s) => Stage.fromJson(s)).toList());
  Json toJson() => {'name': name, 'stages': stages};
}

/// 远端绑定稳定的项目/环境/服务名称，同一用户在另一台设备重建配置也能接管。
class Target {
  final Project project;
  final Stage stage;
  final Service service;
  const Target(this.project, this.stage, this.service);
  String get identity => sha256
      .convert(
          utf8.encode(jsonEncode([project.name, stage.name, service.name])))
      .toString();
  String get caption => '${project.name} / ${stage.name} / ${service.name}';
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
        'schema': 1,
        'projects': projects,
        'pins': pins,
        if (receipts.isNotEmpty) 'receipts': receipts
      };
  factory Deck.parse(String data) {
    final Json j = jsonDecode(data);
    if (j['schema'] != 1) throw const FormatException('不支持的配置版本');
    final projects =
        (j['projects'] as List).map((e) => Project.fromJson(e)).toList();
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

  Future<void> savePreferences(Preferences value) =>
      _write(_options, jsonEncode(value));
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
  Deck load() {
    final data = _prefs.getString(_key);
    return data == null ? const Deck() : Deck.parse(data);
  }

  Future<void> save(Deck deck) => _write(_key, jsonEncode(deck));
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
