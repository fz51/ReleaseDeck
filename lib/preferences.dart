import 'dart:convert';
import 'package:flutter/material.dart';

// 预览包的原生版本在历史发行中均为 0.1.0+1，比较时必须使用实际发布标签。
const releaseTag = String.fromEnvironment('RELEASEDECK_TAG');
const comparisonTag = releaseTag == '' ? 'v0.1.0-preview-3' : releaseTag;
const nativeVersion = '0.1.0+2';
const buildRef = String.fromEnvironment('RELEASEDECK_BUILD');
const versionLabel = releaseTag == '' ? '开发版 · $nativeVersion' : releaseTag;
const buildLabel = buildRef == '' ? versionLabel : '$versionLabel · $buildRef';

class Preferences {
  final ThemeMode theme;
  final String project, stage, service;
  final bool autoCheck, recovered;
  final int sessionMinutes;

  const Preferences({
    this.theme = ThemeMode.system,
    this.project = '',
    this.stage = '',
    this.service = '',
    this.autoCheck = true,
    this.recovered = false,
    this.sessionMinutes = 10,
  });

  Map<String, dynamic> toJson() => {
        'theme': theme.name,
        'project': project,
        'stage': stage,
        'service': service,
        'autoCheck': autoCheck,
        'sessionMinutes': sessionMinutes
      };

  factory Preferences.parse(String? value) {
    if (value == null) return const Preferences();
    final Map<String, dynamic> json = jsonDecode(value);
    final minutes = json['sessionMinutes'];
    return Preferences(
      theme: ThemeMode.values.firstWhere((v) => v.name == json['theme'],
          orElse: () => ThemeMode.system),
      project: json['project'] ?? '',
      stage: json['stage'] ?? '',
      service: json['service'] ?? '',
      autoCheck: json['autoCheck'] == true,
      sessionMinutes: const [0, 2, 5, 10].contains(minutes) ? minutes : 0,
    );
  }
}
