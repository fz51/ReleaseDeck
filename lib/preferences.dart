import 'dart:convert';
import 'package:flutter/material.dart';

// 预览包的原生版本在历史发行中均为 0.1.0+1，比较时必须使用实际发布标签。
const releaseTag = String.fromEnvironment('RELEASEDECK_TAG');
const comparisonTag = releaseTag == '' ? 'v0.1.0-preview-4' : releaseTag;
const nativeVersion = '0.1.0+2';
const terminalFontSizes = [12, 14, 16, 18, 20];
const storageReserveOptionsMiB = [0, 256, 512, 1024, 2048, 5120, 10240, 51200];
const buildRef = String.fromEnvironment('RELEASEDECK_BUILD');
const versionLabel = releaseTag == '' ? '开发版 · $nativeVersion' : releaseTag;
const buildLabel = buildRef == '' ? versionLabel : '$versionLabel · $buildRef';

class Preferences {
  final ThemeMode theme;
  final String project, projectId, stage, stageId, service, instanceId;
  final int textPercent, terminalFontSize;
  final bool showHiddenRemote,
      autoCheck,
      dailyCheck,
      macInstallOnQuit,
      recovered;
  final int sessionMinutes, preflightParallelism;
  final int _storageReserveMiB;

  // 旧配置没有此字段。损坏的配置必须经用户确认，不能当作从未设置过。
  bool get storageReserveInvalid =>
      recovered || !storageReserveOptionsMiB.contains(_storageReserveMiB);
  int get storageReserveMiB => storageReserveInvalid ? 0 : _storageReserveMiB;

  int get effectivePreflightParallelism =>
      sessionMinutes > 0 ? preflightParallelism : 1;

  const Preferences({
    this.theme = ThemeMode.system,
    this.project = '',
    this.projectId = '',
    this.stage = '',
    this.stageId = '',
    this.service = '',
    this.instanceId = '',
    this.textPercent = 100,
    this.terminalFontSize = 14,
    this.showHiddenRemote = true,
    this.autoCheck = true,
    this.dailyCheck = false,
    this.macInstallOnQuit = false,
    this.recovered = false,
    this.sessionMinutes = 10,
    int preflightParallelism = 1,
    int storageReserveMiB = 0,
  })  : _storageReserveMiB = storageReserveMiB,
        preflightParallelism =
            preflightParallelism == 2 || preflightParallelism == 4
                ? preflightParallelism
                : 1;

  Map<String, dynamic> toJson() {
    if (storageReserveInvalid) {
      throw const FormatException('请先在设置中确认每卷最低余量。');
    }
    return {
      'theme': theme.name,
      'project': project,
      if (projectId.isNotEmpty) 'projectId': projectId,
      'stage': stage,
      if (stageId.isNotEmpty) 'stageId': stageId,
      'service': service,
      'instanceId': instanceId,
      'textPercent': textPercent,
      'terminalFontSize': terminalFontSize,
      if (!showHiddenRemote) 'showHiddenRemote': false,
      'autoCheck': autoCheck,
      if (autoCheck && macInstallOnQuit) 'macInstallOnQuit': true,
      if (autoCheck && dailyCheck) 'dailyCheck': true,
      'sessionMinutes': sessionMinutes,
      if (preflightParallelism != 1)
        'preflightParallelism': preflightParallelism,
      if (storageReserveMiB != 0) 'storageReserveMiB': storageReserveMiB,
    };
  }

  factory Preferences.parse(String? value) {
    if (value == null) return const Preferences();
    final Map<String, dynamic> json = jsonDecode(value);
    final minutes = json['sessionMinutes'];
    final parallelism = json['preflightParallelism'];
    final reserve =
        json.containsKey('storageReserveMiB') ? json['storageReserveMiB'] : 0;
    return Preferences(
      theme: ThemeMode.values.firstWhere((v) => v.name == json['theme'],
          orElse: () => ThemeMode.system),
      project: json['project'] ?? '',
      projectId: json['projectId'] ?? '',
      stage: json['stage'] ?? '',
      stageId: json['stageId'] ?? '',
      service: json['service'] ?? '',
      instanceId: json['instanceId'] ?? '',
      textPercent: const [90, 100, 110, 120].contains(json['textPercent']) &&
              json['textPercent'] is int
          ? json['textPercent']
          : 100,
      terminalFontSize: json['terminalFontSize'] is int &&
              terminalFontSizes.contains(json['terminalFontSize'])
          ? json['terminalFontSize']
          : 14,
      // 旧版本默认显示全部条目。仅显式保存的布尔值 false 隐藏点文件。
      showHiddenRemote: json['showHiddenRemote'] != false,
      autoCheck: json['autoCheck'] == true,
      macInstallOnQuit:
          json['autoCheck'] == true && json['macInstallOnQuit'] == true,
      dailyCheck: json['autoCheck'] == true && json['dailyCheck'] == true,
      sessionMinutes: const [0, 2, 5, 10].contains(minutes) ? minutes : 0,
      preflightParallelism: parallelism is int ? parallelism : 1,
      storageReserveMiB: reserve is int ? reserve : -1,
    );
  }
}
