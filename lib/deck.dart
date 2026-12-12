import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  final bool protected;
  final List<Service> services;
  const Stage(this.name, {this.protected = false, this.services = const []});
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
  const Deck({this.projects = const [], this.pins = const {}});
  Deck withProjects(List<Project> changes) =>
      Deck(projects: changes, pins: pins);
  Deck withPin(String key, String? value) {
    final next = {...pins};
    if (value == null) {
      next.remove(key);
    } else {
      next[key] = value;
    }
    return Deck(projects: projects, pins: next);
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

  Json toJson() => {'schema': 1, 'projects': projects, 'pins': pins};
  factory Deck.parse(String data) {
    final Json j = jsonDecode(data);
    if (j['schema'] != 1) throw const FormatException('不支持的配置版本');
    final projects =
        (j['projects'] as List).map((e) => Project.fromJson(e)).toList();
    if (projects.any((p) => p.stages.isEmpty)) {
      throw const FormatException('项目缺少环境');
    }
    return Deck(projects: projects, pins: Map<String, String>.from(j['pins']));
  }
}

class DeckStore {
  final SharedPreferences _prefs;
  static const _key = 'releaseDeck.v1';
  DeckStore(this._prefs);
  Deck load() {
    final data = _prefs.getString(_key);
    return data == null ? const Deck() : Deck.parse(data);
  }

  Future<void> save(Deck deck) async {
    if (!await _prefs.setString(_key, jsonEncode(deck))) {
      throw StateError('设备存储写入失败');
    }
  }
}
