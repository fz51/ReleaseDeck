import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

import 'deck.dart';
import 'file_publish.dart';
import 'private_workspace.dart';
import 'project_release.dart';
import 'release_manifest.dart';
import 'transport.dart';

void _require(bool ok, String reason) {
  if (!ok) throw FormatException(reason);
}

final _id = RegExp(r'^[a-f0-9]{32,64}$');
final _digest = RegExp(r'^[a-f0-9]{64}$');
final _unsafe = RegExp(
    r'[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]|PRIVATE KEY|(?:password|token|secret|authorization|api[_-]?key)\s*[:=]',
    unicode: true,
    caseSensitive: false);

bool _label(String text) =>
    labelError(text, const []) == null &&
    text.trim() == text &&
    !_unsafe.hasMatch(text) &&
    utf8.decode(utf8.encode(text)) == text;

bool _host(String host) {
  if (host.isEmpty || host.length > 253 || host.contains('%')) return false;
  if (InternetAddress.tryParse(host) != null) return true;
  final label = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
  return !RegExp(r'^[0-9.]+$').hasMatch(host) &&
      host.split('.').every(label.hasMatch);
}

bool _root(String path) {
  if (!path.startsWith('~/') || utf8.encode(path).length > 4096) return false;
  final valid = RegExp(r'^[\p{L}\p{M}\p{N}_.@+ -]+$', unicode: true);
  const reserved = {'.', '..', '.releasedeck-inbox', '.releasedeck-offline'};
  return path.substring(2).split('/').every((part) =>
      valid.hasMatch(part) &&
      part.trim() == part &&
      !reserved.contains(part) &&
      utf8.encode(part).length <= 255);
}

bool _health(Service service) {
  final url = service.healthUrl;
  if (url.isEmpty) return !service.verifyVersion;
  // 不通过 Uri 规范化，保留并拒绝原文中的跳转、转义和查询参数。
  final match =
      RegExp(r'^http://127\.0\.0\.1:([0-9]{1,5})(?:/[A-Za-z0-9._~/-]*)?$')
          .firstMatch(url);
  if (match == null || url.length > 2048) return false;
  final port = int.parse(match[1]!);
  return port > 0 &&
      port <= 65535 &&
      !url.split('/').any((part) => part == '.' || part == '..');
}

// 在线计划摘要不包含部署账号、显示名和保护开关。安装单在本机确认前后都要
// 复核这些字段，也要发现同名服务新增、移除或改绑的实例。
bool _matches(ProjectRun run, Project project, Stage stage) {
  if (project.id != run.project.id ||
      project.name != run.project.name ||
      stage.id != run.stage.id ||
      stage.environmentId != run.stage.environmentId ||
      stage.name != run.stage.name ||
      stage.siteId != run.stage.siteId ||
      stage.site != run.stage.site ||
      stage.protected != run.stage.protected) {
    return false;
  }
  final names = run.manifest.items.map((item) => item.name).toSet();
  final services = stage.services.where((s) => names.contains(s.name)).toList();
  if (services.length != run.steps.length) return false;
  final byId = {for (final s in services) s.instanceId: s};
  return run.steps.every((step) {
    final old = step.target.service;
    final current = byId[old.instanceId];
    return current != null &&
        current.id == old.id &&
        current.name == old.name &&
        current.instanceName == old.instanceName &&
        current.endpoint == old.endpoint &&
        current.root == old.root &&
        current.template == old.template &&
        current.unit == old.unit &&
        current.healthUrl == old.healthUrl &&
        current.verifyVersion == old.verifyVersion &&
        Target(project, stage, current).identity == step.target.identity;
  });
}

/// 只读取本机配置和制品。离线任务不继承在线请求号、接力权限或任何登录凭据。
final class OfflinePlan {
  final String id, text, sha256;
  final bool _wasStored;
  OfflinePlan._(this.id, this.text, this.sha256, this._wasStored);

  static Future<OfflinePlan> fromRun(ProjectRun run) async {
    final id = requestId();
    final stored = run.link.store.load().projects.isNotEmpty;
    final text = _encode(run, id, stored);
    final bytes = utf8.encode(text);
    _require(bytes.length <= 512 * 1024, '离线安装单超过 512 KiB，请拆分项目包');
    final plan = OfflinePlan._(
        id, text, crypto.sha256.convert(bytes).toString(), stored);
    await plan.verify(run);
    return plan;
  }

  // 确认对话框和本机文件选择器都可能长时间停留，交付前重新核对。
  Future<void> verify(ProjectRun run) async {
    await run.manifest.executionPlan();
    final items = run.manifest.items;
    _require(run.files.length == items.length, '制品数量与清单不符，请重新导入项目包');
    for (final item in items) {
      final file = run.files[item.name];
      if (file == null) throw const FormatException('缺少制品，请重新导入项目包');
      // 与创建项目包共用普通文件、大小上限、读取期间变更和流式摘要检查。
      final checked = await ReleaseItem.fromFile(item.name, item.version, file);
      _require(checked.size == item.size && checked.sha256 == item.sha256,
          '制品长度或 SHA-256 不符，请重新导入项目包');
    }
    _require(_encode(run, id, _wasStored) == text, '项目包或部署范围已变化，请重新生成安装单');
  }

  static String _encode(ProjectRun run, String id, bool wasStored) {
    _require(!run.started && !run.active, '已开始的任务不能导出离线安装单');
    final project = run.project, stage = run.stage;
    project.validateScopes();
    _require(
        project.id == run.manifest.projectId &&
            project.name == run.manifest.project &&
            _id.hasMatch(project.id) &&
            _label(project.name) &&
            _label(stage.name) &&
            (stage.site.isEmpty || _label(stage.site)) &&
            project.stages.any((s) => _matches(run, project, s)),
        '项目包、环境或客户现场与当前配置不符');
    _require(run.steps.isNotEmpty && run.steps.length <= 128,
        '单份安装单需要 1–128 个实例，请拆分项目包');
    final first = run.steps.first.target.service;
    _require(
        _host(first.host) &&
            first.port > 0 &&
            first.port <= 65535 &&
            RegExp(r'^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,63}$').hasMatch(first.user),
        '请核对部署主机、端口和账号');
    final deck = run.link.store.load();
    if (wasStored || deck.projects.isNotEmpty) {
      final saved = deck.projects.where((p) => p.id == project.id).singleOrNull;
      _require(
          saved != null && saved.stages.any((s) => _matches(run, saved, s)),
          '本机项目、现场或服务配置已变化，请重新打开项目包');
    }
    final instances = <String>{};
    final aliases = <(String, String)>{};
    final steps = <Json>[];
    for (final step in run.steps) {
      final service = step.target.service;
      final item = step.item;
      _require(service.endpoint == first.endpoint,
          '离线安装单仅支持单机，请确保所有实例的主机、端口和部署账号相同');
      _require(deck.receiptFor(step.target) == null, '存在待核对请求，请先在工作台核对原任务');
      _require(
          _label(item.name) &&
              item.name == service.name &&
              item.template == service.template &&
              const {'static', 'jar', 'quarkus', 'custom'}
                  .contains(item.template) &&
              (service.instanceName.isEmpty || _label(service.instanceName)) &&
              aliases.add((item.name, service.instanceName.toLowerCase())) &&
              _id.hasMatch(service.instanceId) &&
              instances.add(service.instanceId) &&
              _digest.hasMatch(step.target.identity),
          '请检查服务名称、部署类型、实例名称和目录绑定');
      _require(_root(service.root),
          '部署目录必须是 ~/ 下的独立子目录，不能含空段、路径跳转、命令字符或 ReleaseDeck 保留目录');
      _require(
          service.unit.isEmpty ||
              RegExp(r'^[a-zA-Z0-9_][a-zA-Z0-9_@.:-]{0,199}$')
                  .hasMatch(service.unit),
          'systemd 单元名称无效');
      _require(
          _health(service), '离线健康检查仅支持 http://127.0.0.1:端口/路径，启用运行版本核验时不能为空');
      // 不序列化 Service 或 Target。日志、主机信任和在线会话不属于安装单。
      steps.add({
        'name': item.name,
        'instance': service.instanceName,
        'instanceId': service.instanceId,
        'target': step.target.identity,
        'template': item.template,
        'root': service.root,
        'unit': service.unit,
        'healthUrl': service.healthUrl,
        'verifyVersion': service.verifyVersion,
      });
    }
    return jsonEncode({
      'schema': 'ReleaseDeck.offline.v1',
      'id': id,
      'project': project.name,
      'projectId': project.id,
      'stage': stage.name,
      'stageId': stage.id,
      'site': stage.site,
      'siteId': stage.siteId,
      'protected': stage.protected,
      'user': first.user,
      'address': first.address,
      'manifest': run.manifest.digest,
      'plan': run.plan,
      'steps': steps,
    });
  }

  Future<void> save(File destination) async {
    final work = privateWorkspace(destination.parent, '.releasedeck-plan-');
    try {
      final part = File('${work.path}/plan.json');
      await part.writeAsBytes(utf8.encode(text), flush: true);
      try {
        publishReceivedFile(part, destination);
      } on TransportFailure {
        if (FileSystemEntity.typeSync(destination.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw PathExistsException(destination.path, const OSError('文件已存在'));
        }
        throw const FormatException('无法安全保存安装单，请更换本机目录或文件名');
      }
    } finally {
      await work.delete(recursive: true);
    }
  }
}
