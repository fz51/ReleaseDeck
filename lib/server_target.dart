import 'dart:convert';

import 'deck.dart';
import 'server_preview.dart' show serverLogPathAllowed;

final _component = RegExp(r'^[\p{L}\p{M}\p{N}_.@+ -]+$', unicode: true);

/// 入口与 SFTP 共用的字面检查。不规范化不可信输入，也不执行 shell 展开。
/// SFTP 展开 ~/ 后仍应复核绝对路径、逐段拒绝链接并检查真实路径。
bool serverTargetRootAllowed(String path) {
  final home = path.startsWith('~/');
  if ((!home && !path.startsWith('/')) ||
      path.length > 4096 ||
      utf8.encode(path).length > 4096) {
    return false;
  }
  final parts = path.substring(home ? 2 : 1).split('/');
  if (parts.length > 64 ||
      parts.any((part) =>
          part.isEmpty ||
          part.startsWith('.') ||
          part.trim() != part ||
          !_component.hasMatch(part) ||
          utf8.encode(part).length > 255 ||
          const {'secrets', 'credentials', 'private-keys'}
              .contains(part.toLowerCase()))) {
    return false;
  }
  if (home) return true;
  const system = {
    'bin',
    'boot',
    'dev',
    'etc',
    'lib',
    'lib32',
    'lib64',
    'proc',
    'run',
    'sbin',
    'sys'
  };
  final first = parts.first;
  if (system.contains(first) ||
      first == 'home' && parts.length <= 2 ||
      parts.length == 1 &&
          const {'root', 'usr', 'var', 'tmp'}.contains(first)) {
    return false;
  }
  return !(first == 'var' && parts[1] == 'run') &&
      !(first == 'usr' && system.contains(parts[1]));
}

/// 只捕获所选实例的值，不引用可变的兄弟列表或主机信任记录。
/// 首次保存会补齐旧标识，因此比较实际生效的各层 ID 和最终远端绑定。
Record _snapshot(Target target) {
  final p = target.project, stage = target.stage, s = target.service;
  return (
    p.id,
    p.name,
    stage.id,
    stage.environmentId,
    stage.name,
    stage.siteId,
    stage.site,
    stage.protected,
    s.id,
    s.name,
    s.instanceId,
    s.instanceName,
    s.host,
    s.port,
    s.user,
    s.root,
    s.template,
    s.unit,
    s.healthUrl,
    s.verifyVersion,
    s.logFile,
    target.identity,
  );
}

final class ServerTarget {
  ServerTarget(this.target) : _binding = _snapshot(target);

  final Target target;
  final Record _binding;

  bool sameInstance(Target other) => _binding == _snapshot(other);

  bool get canOpenRoot => serverTargetRootAllowed(target.service.root);
  bool get canOpenLog => serverLogPathAllowed(target.service.logFile);

  /// 身份摘要仅标记部署目录。即使摘要未变，也不能把入口转给改址、
  /// 改名或改过权限的实例。SSH 授权与指纹由连接层独立核实。
  bool matches(Deck deck) {
    final project = deck.projects
        .where((p) =>
            p.id == target.project.id ||
            p.name.toLowerCase() == target.project.name.toLowerCase())
        .singleOrNull;
    if (project == null || project.id != target.project.id) return false;
    try {
      project.validateScopes();
    } on FormatException {
      return false;
    }
    final stage =
        project.stages.where((s) => s.id == target.stage.id).singleOrNull;
    if (stage == null) return false;

    final old = target.service;
    final service = stage.services
        .where((s) =>
            s.instanceId == old.instanceId ||
            (s.id == old.id ||
                    s.name.toLowerCase() == old.name.toLowerCase()) &&
                s.instanceName.toLowerCase() == old.instanceName.toLowerCase())
        .singleOrNull;
    if (service == null ||
        _snapshot(Target(project, stage, service)) != _binding) {
      return false;
    }
    // 内存中也可能出现尚未经过 Deck.parse 的重复绑定。
    final identity = target.identity;
    return deck.targets.where((t) => t.identity == identity).singleOrNull !=
        null;
  }
}
