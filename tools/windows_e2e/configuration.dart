// 仅供独立 Windows 验收入口使用，不参与正式应用启动。
import 'dart:convert';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/workspace_defaults.dart';

// 工作台异步保存检查结果。拒绝降级等短流程不能在偏好文件写完前退出。
class AcceptanceStore extends DeckStore {
  AcceptanceStore(super.preferences);
  Future<void>? _writing;

  @override
  Future<void> recordCheck(DateTime when, {String? tag, bool failed = false}) =>
      _writing = super.recordCheck(when, tag: tag, failed: failed);

  Future<void> waitForCheck(DateTime? when, String? tag) async {
    final pending = _writing;
    if (pending == null || when == null || tag == null) {
      throw StateError('missing check');
    }
    await pending;
    final saved = lastAttempt;
    if (saved.at?.isAtSameMomentAs(when) != true ||
        saved.tag != tag ||
        saved.failed) {
      throw StateError('check changed');
    }
  }
}

// 选第二个现场的第二个实例。仅按环境名、服务名或列表首项恢复都会选错。
({Deck deck, Preferences preferences}) createConfigurationFixture() {
  final nonce = requestId();
  Service instance(String node) => Service(
      name: '离线服务-${nonce.substring(0, 8)}',
      instanceName: '验收实例-$node',
      instanceId: requestId(),
      host: 'isolated-$node-${nonce.substring(0, 8)}.invalid',
      user: 'isolated',
      root: '~/releasedeck-e2e-$nonce-$node',
      healthUrl: 'http://127.0.0.1:8080/health',
      verifyVersion: true);
  final primary = Stage('验收环境',
      id: requestId(),
      site: '初始现场',
      protected: true,
      services: [instance('a')]);
  final service = instance('c');
  final stage = Stage(primary.name,
      id: requestId(),
      environmentId: primary.id,
      site: '隔离现场',
      protected: true,
      services: [instance('b'), service]);
  final project =
      Project('离线验收-$nonce', id: requestId(), stages: [primary, stage]);
  final deck = Deck(
          projects: [project],
          pins: {service.pinKey: 'isolated-fingerprint-$nonce'})
      .withReceipt(Target(project, stage, service), requestId());
  final preferences = Preferences(
      theme: ThemeMode.dark,
      project: project.name,
      projectId: project.id,
      stage: stage.name,
      stageId: stage.id,
      service: service.name,
      instanceId: service.instanceId,
      textPercent: 110,
      terminalFontSize: 18,
      showHiddenRemote: false,
      autoCheck: true,
      dailyCheck: true,
      preflightParallelism: 4,
      storageReserveMiB: 1024,
      sessionMinutes: 0);
  return (deck: deck, preferences: preferences);
}

Target configurationTarget(Deck deck, Preferences options) {
  final project = defaultProject(deck, options);
  final stage = defaultStage(project, options);
  final service = defaultService(stage, options);
  if (project == null ||
      stage == null ||
      service == null ||
      !RegExp(r'^离线验收-[0-9a-f]{32}$').hasMatch(project.name) ||
      project.stages.length != 2 ||
      stage != project.stages.last ||
      stage.environmentId != project.stages.first.id ||
      !stage.protected ||
      !service.verifyVersion ||
      stage.services.length != 2 ||
      service != stage.services.last ||
      options.recovered ||
      options.theme != ThemeMode.dark ||
      !options.autoCheck ||
      options.sessionMinutes != 0 ||
      options.textPercent != 110 ||
      options.terminalFontSize != 18 ||
      options.showHiddenRemote ||
      !options.dailyCheck ||
      options.preflightParallelism != 4 ||
      options.storageReserveMiB != 1024 ||
      options.storageReserveInvalid ||
      options.project != project.name ||
      options.projectId != project.id ||
      options.stage != stage.name ||
      options.stageId != stage.id ||
      options.service != service.name ||
      options.instanceId != service.instanceId) {
    throw StateError('fixture');
  }
  final target = Target(project, stage, service);
  if (deck.pins.length != 1 ||
      deck.receipts.length != 1 ||
      deck.receiptFor(target) == null) throw StateError('binding');
  return target;
}

Object? _ordered(Object? value) {
  if (value is Map<String, dynamic>) {
    final keys = value.keys.toList()..sort();
    return {for (final key in keys) key: _ordered(value[key])};
  }
  if (value is List) return value.map(_ordered).toList();
  return value;
}

// 首次保存会冻结实例远端绑定，读取后字段顺序可以改变；值、数组次序和类型不可改变。
// 磁盘上的原始字符串仍由入口另行严格核对，不能用此比较掩盖实际写入或丢失。
bool matchesConfigurationSnapshot({
  required Deck deck,
  required Preferences preferences,
  required String deckJSON,
  required String preferencesJSON,
}) {
  try {
    return jsonEncode(_ordered(jsonDecode(jsonEncode(deck)))) ==
            jsonEncode(_ordered(jsonDecode(deckJSON))) &&
        jsonEncode(_ordered(preferences.toJson())) ==
            jsonEncode(_ordered(jsonDecode(preferencesJSON)));
  } on FormatException {
    return false;
  }
}
