import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_preview.dart';
import 'package:releasedeck/server_target.dart';

const _api = Service(
    name: 'api',
    instanceName: 'A',
    host: 'api.example.test',
    user: 'deploy',
    root: '~/apps/api',
    template: 'jar',
    unit: 'api.service',
    healthUrl: 'http://127.0.0.1:8000/health',
    verifyVersion: true,
    logFile: '/var/log/api/app.log');
const _scope = Stage('验收', site: '甲', protected: true, services: [_api]);
const _project = Project('订单', stages: [_scope]);
const _target = Target(_project, _scope, _api);
const _deck = Deck(projects: [_project]);

// 编辑或迁移后，远端绑定通常仍与旧版相同。
Service _edit(Json fields) => Service.fromJson({
      ..._api.toJson(),
      'targetIdentity': _target.identity,
      ...fields,
    });

Deck _instances(List<Service> services) => Deck(projects: [
      _project.withStages([_scope.withServices(services)])
    ]);

void main() {
  test('旧配置首次保存补齐标识与内置保护后仍指向同一实例', () {
    const old = Deck(projects: [
      Project('旧项目', stages: [
        Stage('生产', services: [
          Service(
              name: 'app', host: 'app.test', user: 'deploy', root: '/srv/app')
        ])
      ])
    ]);
    final before = ServerTarget(old.targets.single);
    final saved = Deck.parse(jsonEncode(old));
    final after = ServerTarget(saved.targets.single);
    expect(before.target.service.targetIdentity, isEmpty);
    expect(after.target.service.targetIdentity, before.target.identity);
    expect(after.target.stage.protected, isTrue);
    expect(before.matches(saved), isTrue);
    expect(after.matches(old), isTrue);
    expect(before.canOpenRoot, isTrue);
    expect(before.canOpenLog, isFalse);
  });

  test('服务或连接任一字段改变后拒绝旧入口，即使保留原绑定', () {
    final entry = ServerTarget(_target);
    expect(entry.matches(_deck), isTrue);
    expect(entry.matches(Deck.parse(jsonEncode(_deck))), isTrue);
    for (final change in <String, Object>{
      'id': 'a' * 32,
      'instanceId': 'b' * 32,
      'instanceName': 'a',
      'name': 'API',
      'host': 'API.example.test',
      'user': 'other',
      'port': 2222,
      'root': '~/apps/other',
      'unit': 'other.service',
      'template': 'static',
      'healthUrl': 'http://127.0.0.1:8010/health',
      'verifyVersion': false,
      'logFile': '/var/log/api/other.log',
      'targetIdentity': 'f' * 64,
    }.entries) {
      final edited = _edit({change.key: change.value});
      expect(entry.matches(_instances([edited])), isFalse, reason: change.key);
    }
  });

  test('同一远端绑定也不能跨项目、显示名、现场、部署范围和保护状态复用', () {
    final entry = ServerTarget(_target);
    final saved = _edit({});
    final scope = _scope.withServices([saved]);
    for (final project in [
      Project('另一个项目', id: _project.id, stages: [scope]),
      Project(_project.name, id: 'a' * 32, stages: [scope]),
      for (final change in <String, Object>{
        'name': '集成',
        'id': 'b' * 32,
        'site': '乙',
        'siteId': 'c' * 32,
        'protected': false,
      }.entries)
        _project.withStages([
          Stage.fromJson({
            ...scope.toJson(),
            'services': [saved.toJson()],
            change.key: change.value
          })
        ]),
    ]) {
      final edited = Deck(projects: [project]);
      expect(edited.targets.single.identity, _target.identity);
      expect(entry.matches(edited), isFalse);
    }
  });

  test('仅变更额外现场的环境分组即失效，其他现场增删与排序无影响', () {
    final extra = _project.withAdditionalSite(_scope, '乙').stages.last;
    final secondary = extra.withServices([
      _edit({'instanceId': 'b' * 32, 'host': 'b.test', 'targetIdentity': ''})
    ]);
    final deck = Deck(projects: [
      _project.withStages([_scope, secondary])
    ]);
    final entry = ServerTarget(deck.targets.last);
    final saved = Deck.parse(jsonEncode(deck));
    expect(entry.matches(saved), isTrue);
    expect(entry.matches(_deck), isFalse);
    final updated = _project.withStages([secondary, _scope.withServices([])]);
    expect(entry.matches(Deck(projects: [updated])), isTrue);

    final regrouped = _project.withStages([
      Stage(_scope.name, id: 'c' * 32, site: '甲', protected: true),
      Stage(secondary.name,
          id: secondary.id,
          environmentId: 'c' * 32,
          site: secondary.site,
          siteId: secondary.siteId,
          protected: true,
          services: secondary.services),
    ]);
    final other = Deck.parse(jsonEncode(Deck(projects: [regrouped])));
    expect(other.targets.single.identity, entry.target.identity);
    expect(entry.matches(other), isFalse);
  });

  test('拒绝重复标识和实例别名，不因无关实例或指纹记录更新失效', () {
    final entry = ServerTarget(_target);
    final sibling = _edit({
      'host': 'other.test',
      'instanceId': 'c' * 32,
      'instanceName': 'B',
      'targetIdentity': 'd' * 64,
    });
    final services = [sibling, _api];
    final current = _instances(services);
    expect(entry.matches(current.withPin(_api.pinKey, 'test')), isTrue);
    expect(entry.matches(const Deck()), isFalse);
    expect(entry.matches(const Deck(projects: [_project, _project])), isFalse);
    expect(
        entry.matches(Deck(projects: [
          _project.withStages([_scope, _scope])
        ])),
        isFalse);
    for (final duplicate in [
      {'instanceName': 'a'},
      {'instanceId': _api.instanceId},
      {'targetIdentity': _target.identity},
    ]) {
      final other = Service.fromJson({...sibling.toJson(), ...duplicate});
      expect(entry.matches(_instances([_api, other])), isFalse);
    }
    services.removeLast();
    expect(entry.matches(current), isFalse);
  });

  test('目录只允许明确的子目录，拒绝系统、敏感或可产生路径别名的输入', () {
    for (final path in [
      '/apps/site',
      '~/apps/site',
      '/home/deploy/apps/site',
      '/srv/客户 甲/website-v1.2',
      '/var/www/api',
      '/opt/app@blue+1',
    ]) {
      expect(serverTargetRootAllowed(path), isTrue, reason: path);
    }
    for (final path in [
      '',
      '/',
      '~',
      '~/',
      '/root',
      '/home',
      '/home/deploy',
      'app',
      '~other/app',
      '/app/',
      '/app//child',
      '~/a/./b',
      '~/a/../b',
      '//srv',
      '~//app',
      '/apps/ x',
      '/apps/x ',
      '/etc/ssh',
      '/proc/self/fd',
      '/dev/fd',
      '/sys/kernel',
      '/run/secrets',
      '/var/run/app',
      '/usr/bin',
      '~/.ssh',
      '~/.aws/data',
      '/app/.env',
      '~/apps/.git',
      '/opt/credentials',
      '~/.releasedeck-inbox',
      '/srv/.releasedeck-offline',
      '/a\tb',
      '/a\nb',
      '/a\u0000b',
      '/a\u202eb',
      r'/a\b',
      r'~/$(id)',
      '/a;cmd',
      '/a%2fb',
      '/a/${'中' * 86}',
      '/${'a/' * 64}z',
      '/${List.filled(17, 'x' * 255).join('/')}',
    ]) {
      expect(serverTargetRootAllowed(path), isFalse, reason: path);
    }
  });

  test('日志入口独立使用既有日志白名单，不能因部署目录可用而放宽', () {
    for (final log in [
      '',
      'app.log',
      '~/app.log',
      '/var/log/app.log',
      '/var/log/syslog',
      '/var/log/config.log',
      '/srv/../app.log',
      '/etc/passwd',
      '/.ssh/key.log',
    ]) {
      final entry = ServerTarget(_instances([
        _edit({'logFile': log})
      ]).targets.single);
      expect(entry.canOpenRoot, isTrue);
      expect(entry.canOpenLog, serverLogPathAllowed(log), reason: log);
    }
    final unsafe = ServerTarget(_instances([
      _edit({'root': '~/.ssh'})
    ]).targets.single);
    expect(unsafe.canOpenRoot, isFalse);
    expect(unsafe.canOpenLog, isTrue);
  });
}
