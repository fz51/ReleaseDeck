import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'deck.dart';

const _limit = 1024 * 1024;
const _encoder = JsonEncoder.withIndent('  ');
final _identifier = RegExp(r'^[0-9a-f]{32,64}$');
final _digest = RegExp(r'^[0-9a-f]{64}$');
final _unsafe = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff]');

void _require(bool ok, String reason) {
  if (!ok) throw FormatException(reason);
}

void _label(String value) {
  _require(
      value.trim() == value &&
          labelError(value, const []) == null &&
          !_unsafe.hasMatch(value) &&
          utf8.decode(utf8.encode(value)) == value &&
          !RegExp(r'(?:PRIVATE KEY|(?:password|token|secret|authorization|api[_-]?key)\s*[:=])',
                  caseSensitive: false)
              .hasMatch(value),
      '名称含不安全字符或疑似凭据');
}

bool _host(String name) {
  if (name.isEmpty ||
      name.length > 253 ||
      _unsafe.hasMatch(name) ||
      name.contains('%')) return false;
  if (InternetAddress.tryParse(name) != null) return true;
  final label = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
  return !RegExp(r'^[0-9.]+$').hasMatch(name) &&
      name.split('.').every(label.hasMatch);
}

bool _validHealth(String text) {
  // 先检查原文。Uri 解析会规范化点路径，不能据此放过输入里的跳转。
  if (text.length > 2048 ||
      _unsafe.hasMatch(text) ||
      !RegExp(r'^https?://(?:[a-zA-Z0-9.-]+|\[[0-9a-fA-F:.]+\])(?::[0-9]{1,5})?(?:/[a-zA-Z0-9._~/-]*)?$')
          .hasMatch(text) ||
      text.split('/').any((p) => p == '.' || p == '..')) return false;
  final url = Uri.tryParse(text);
  return url != null && _host(url.host) && url.port > 0 && url.port <= 65535;
}

void _connection(Service s) {
  final root = s.root.startsWith('~/') ? s.root.substring(1) : s.root;
  _require(
      _host(s.host) &&
          s.port > 0 &&
          s.port <= 65535 &&
          RegExp(r'^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,63}$').hasMatch(s.user),
      '连接地址、端口或用户名无效');
  final part = RegExp(r'^[\p{L}\p{M}\p{N}_.@+ -]+$', unicode: true);
  _require(
      root.startsWith('/') &&
          utf8.encode(root).length <= 4096 &&
          s.root != '/root' &&
          s.root != '/home/${s.user}' &&
          root.substring(1).split('/').every((p) =>
              p.trim() == p &&
              p != '.' &&
              p != '..' &&
              part.hasMatch(p) &&
              utf8.encode(p).length <= 255),
      '部署目录必须是独立子目录，不得包含路径跳转或命令字符');
  _require(
      s.unit.isEmpty ||
          RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_@.:-]{0,199}$').hasMatch(s.unit),
      '系统服务单元无效');
  _require(s.healthUrl.isEmpty ? !s.verifyVersion : _validHealth(s.healthUrl),
      '健康检查地址不安全或未设置版本检查地址');
}

// 不将 Deck.toJson 直接写入文件。逐项白名单使后续新增的凭据、日志等字段默认不外流。
Json _project(Project p, bool transfer) => {
      'id': p.id,
      'name': p.name,
      'stages': [
        for (final stage in p.stages)
          {
            'id': stage.id,
            if (stage.environmentId != stage.id)
              'environmentId': stage.environmentId,
            'name': stage.name,
            'protected': stage.protected,
            'site': stage.site,
            'siteId': stage.siteId,
            'services': [
              for (final s in stage.services)
                {
                  'id': s.id,
                  'name': s.name,
                  'template': s.template,
                  'instanceId': s.instanceId,
                  'instanceName': s.instanceName,
                  'targetIdentity': Target(p, stage, s).identity,
                  if (transfer) ...{
                    'host': s.host,
                    'port': s.port,
                    'user': s.user,
                    'root': s.root,
                    'unit': s.unit,
                    'healthUrl': s.healthUrl,
                    if (s.verifyVersion) 'verifyVersion': true,
                  },
                }
            ]
          }
      ]
    };

// 统一主机字面量，并拦截同机 ~/ 与通常的绝对主目录写法。其他别名仍由远端目录标记约束。
Service _normalized(Service s) {
  final home = s.user == 'root' ? '/root' : '/home/${s.user}';
  return Service(
      name: s.name,
      host: InternetAddress.tryParse(s.host)?.address ?? s.host,
      port: s.port,
      user: s.user,
      root: s.root.startsWith('~/') ? '$home${s.root.substring(1)}' : s.root,
      unit: s.unit);
}

void _validate(List<Project> projects,
    {Deck existing = const Deck(), DeckStore? store, required bool transfer}) {
  _require(projects.isNotEmpty && projects.length <= 64, '每份清单需要包含 1–64 个项目');
  final names = {for (final p in existing.projects) p.name.toLowerCase()};
  final ids = {for (final p in existing.projects) p.id};
  final targets = {for (final t in existing.targets) t.identity};
  final instances = {for (final t in existing.targets) t.service.instanceId};
  final hosts = [for (final t in existing.targets) _normalized(t.service)];
  var count = 0;
  for (final p in projects) {
    _label(p.name);
    _require(
        _identifier.hasMatch(p.id) &&
            ids.add(p.id) &&
            names.add(p.name.toLowerCase()),
        '项目名称或标识冲突，不能覆盖已有项目');
    _require(p.stages.isNotEmpty && p.stages.length <= 64, '项目需包含 1–64 个环境');
    p.validateScopes();
    final stageIds = <String>{};
    final sites = <String, String>{}, siteIds = <String, String>{};
    final logical = <String, String>{}, serviceIds = <String, String>{};
    for (final stage in p.stages) {
      _label(stage.name);
      _require(
          _identifier.hasMatch(stage.id) &&
              _identifier.hasMatch(stage.environmentId) &&
              stageIds.add(stage.id),
          '环境名称或标识冲突');
      if (stage.site.isNotEmpty) {
        _label(stage.site);
        _require(
            _identifier.hasMatch(stage.siteId) &&
                sites.putIfAbsent(
                        stage.site.toLowerCase(), () => stage.siteId) ==
                    stage.siteId &&
                siteIds.putIfAbsent(stage.siteId, () => stage.site) ==
                    stage.site,
            '现场名称与标识不一致');
      }
      final aliases = <(String, String)>{};
      for (final s in stage.services) {
        _require(++count <= 512, '单份清单最多包含 512 个服务实例');
        _label(s.name);
        if (s.instanceName.isNotEmpty) _label(s.instanceName);
        _require(
            _identifier.hasMatch(s.id) &&
                logical.putIfAbsent(s.name.toLowerCase(), () => s.id) == s.id &&
                serviceIds.putIfAbsent(s.id, () => s.name) == s.name &&
                const {'static', 'jar', 'quarkus', 'custom'}
                    .contains(s.template),
            '逻辑服务名称、标识或部署类型不一致');
        final binding = Target(p, stage, s).identity;
        _require(
            _identifier.hasMatch(s.instanceId) &&
                instances.add(s.instanceId) &&
                aliases.add((s.id, s.instanceName.toLowerCase())) &&
                _digest.hasMatch(binding) &&
                targets.add(binding),
            '实例名称、标识或目录绑定冲突');
        if (!transfer) continue;
        _connection(s);
        final normal = _normalized(s);
        _require(!hosts.any(normal.conflicts), '部署目录或系统服务单元与其他目标冲突');
        _require(
            !existing.pins.containsKey(s.pinKey) &&
                store?.connectionPin(s.pinKey) == null,
            '本机已信任同一主机，导入不能复用或更改已有信任，请单独配置');
        hosts.add(normal);
      }
    }
  }
}

/// 仅清单。校验码用于与发送方通过独立渠道比对，不能代替 SSH 主机验证。
final class WorkspaceExchange {
  final String text, code;
  final bool includeConnections;
  final List<Project> projects;
  const WorkspaceExchange._(
      this.text, this.code, this.includeConnections, this.projects);

  factory WorkspaceExchange.export(Iterable<Project> selection,
      {bool includeConnections = false}) {
    final projects = List<Project>.unmodifiable(selection);
    _validate(projects, transfer: includeConnections);
    final body = {
      'format':
          projects.any((p) => p.stages.any((s) => s.environmentId != s.id))
              ? 'ReleaseDeck.workspace.v2'
              : 'ReleaseDeck.workspace.v1',
      'mode': includeConnections ? 'transfer' : 'review',
      'projects': [for (final p in projects) _project(p, includeConnections)],
    };
    final digest = sha256.convert(utf8.encode(jsonEncode(body))).toString();
    final text = _encoder.convert({...body, 'sha256': digest});
    _require(utf8.encode(text).length <= _limit, '清单超过 1 MiB，请分项目导出');
    final code =
        [for (var i = 0; i < 16; i += 4) digest.substring(i, i + 4)].join(' ');
    return WorkspaceExchange._(text, code, includeConnections, projects);
  }

  static Future<String> read(File file) async {
    _require(
        await FileSystemEntity.type(file.path, followLinks: false) ==
            FileSystemEntityType.file,
        '请选择普通清单文件');
    final size = await file.length();
    _require(size > 0 && size <= _limit, '清单不能为空或超过 1 MiB');
    final data =
        await file.openRead(0, size + 1).transform(utf8.decoder).join();
    _require(utf8.encode(data).length == size, '读取期间文件发生变化');
    return data;
  }

  /// 解析后重新按唯一格式生成并逐字核对，拒绝重复键、未授权字段和隐式默认值。
  static WorkspaceExchange preview(String source, DeckStore store) {
    _require(source.length <= _limit && utf8.encode(source).length <= _limit,
        '清单超过 1 MiB');
    final text = source.replaceAll('\r\n', '\n').trim();
    try {
      Object? raw;
      try {
        raw = jsonDecode(text);
      } on FormatException {
        throw const FormatException('无法解析清单，请使用完整导出的 JSON');
      }
      _require(
          raw is Json &&
              const {'ReleaseDeck.workspace.v1', 'ReleaseDeck.workspace.v2'}
                  .contains(raw['format']),
          '不支持此清单格式或版本');
      final data = raw as Json;
      _require(data['mode'] == 'transfer', '这是脱敏审阅清单，迁移需要发送方明确导出连接配置');
      final rows = data['projects'];
      _require(
          rows is List && rows.isNotEmpty && rows.length <= 64, '清单项目数量无效');
      final projects = [
        for (final row in rows as List) Project.fromJson(row as Json)
      ];
      final result =
          WorkspaceExchange.export(projects, includeConnections: true);
      _require(text == result.text, '清单摘要、字段或格式已变化，请重新获取原始文件');
      _validate(projects, existing: store.load(), store: store, transfer: true);
      return result;
    } on TypeError {
      throw const FormatException('清单缺少必需字段或字段类型错误');
    }
  }

  Future<void> apply(DeckStore store) async {
    // 始终以已预览的文本重新解析，且在保存前读取最新配置，不能覆盖预览期间新增的项目。
    final fresh = preview(text, store);
    final deck = store.load();
    await store.save(Deck(
        projects: [...deck.projects, ...fresh.projects],
        pins: deck.pins,
        receipts: deck.receipts));
  }
}
