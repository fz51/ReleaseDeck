import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/static_site.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只替换网络，保留真实授权、主机核验、依赖排序、本地摘要和预检判定。
class ReadProbe extends SshTransport {
  final calls = <String>[];
  final active = <String>{};
  var peak = 0;
  final denied = <String>{};
  final matching = <String, String>{};
  final storageByUser = <String, Object?>{};
  String? fingerprint;
  bool overlap = false;
  FutureOr<void> Function(String)? arrived;
  @override
  Future<Json> run(
      {required String host,
      required int port,
      required String user,
      required String password,
      required Future<bool> Function(String fingerprint) verify,
      required Json request,
      String? privateKey,
      String? localPath,
      String? expectedSha256,
      void Function(double)? progress,
      FutureOr<void> Function()? onDispatch}) async {
    expect(request['action'], 'status');
    expect(localPath, isNull);
    expect(onDispatch, isNull);
    final address = '${host.toLowerCase()}:$port';
    expect(password, 'local-$user@$address');
    expect(await verify(fingerprint ?? 'pin-$address'), isTrue);
    calls.add(address);
    if (!active.add(address)) overlap = true;
    if (active.length > peak) peak = active.length;
    try {
      await arrived?.call(address);
      final fail = denied.contains(address);
      return {
        'ok': true,
        'pending': false,
        'current': matching.containsKey(address) ? 'v2' : 'v1',
        'revision': '1' * 32,
        'sha256': matching[address] ?? 'a' * 64,
        'runtime': 'files',
        'preflight': {
          'ready': !fail,
          if (storageByUser.containsKey(user)) 'storage': storageByUser[user],
          'checks': [
            {
              'label': '部署目录',
              'state': fail ? 'fail' : 'ok',
              'detail': fail ? '目录无权限' : '可写'
            }
          ]
        }
      };
    } finally {
      active.remove(address);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DeckStore store;
  late ProjectLink link;
  late ProjectRun task;
  late Directory dir;
  late Map<String, File> files;
  late ReadProbe probe;
  int prompts = 0;
  void Function()? changed;

  var sourceSerial = 0;
  Future<List<int>> zipBytes(String content) async {
    // Reuse the real deterministic STORE writer, including both CRC records.
    final source =
        await Directory('${dir.path}/zip-source-${sourceSerial++}').create();
    await File('${source.path}/index.html').writeAsString(content);
    final workspace = await StaticSite.createWorkspace();
    try {
      final site = await StaticSite.scan(source);
      return await (await site.build(workspace)).readAsBytes();
    } finally {
      await workspace.delete(recursive: true);
    }
  }

  Future<void> setup(
      {int limit = 4,
      int ttl = 10,
      List<String>? hosts,
      List<String>? contents,
      bool archives = true}) async {
    prompts = 0;
    changed = null;
    dir = await Directory.systemTemp.createTemp('rd-batch-files-');
    addTearDown(() => dir.delete(recursive: true));
    final stage = Stage('测试', services: [
      for (final (i, host)
          in (hosts ?? ['a.test', 'b.test', 'c.test', 'd.test', 'e.test'])
              .indexed)
        Service(name: 's$i', host: host, user: 'deploy$i', root: '~/apps/s$i')
    ]);
    final project = Project('预检', stages: [stage]);
    SharedPreferences.setMockInitialValues({});
    store = DeckStore(await SharedPreferences.getInstance());
    await store.savePreferences(
        Preferences(preflightParallelism: limit, sessionMinutes: ttl));
    await store.save(Deck(projects: [
      project
    ], pins: {
      for (final svc in stage.services) svc.pinKey: 'pin-${svc.pinKey}'
    }));
    files = {
      for (final (i, service) in stage.services.indexed)
        service.name: archives
            ? await File('${dir.path}/${service.name}.zip')
                .writeAsBytes(await zipBytes(contents?[i] ?? service.name))
            : await File('${dir.path}/${service.name}.bin')
                .writeAsString(contents?[i] ?? service.name)
    };
    final manifest = ReleaseManifest(
        project: project.name,
        projectId: project.id,
        version: 'v2',
        items: [
          for (final (i, service) in stage.services.indexed.toList().reversed)
            await ReleaseItem.fromFile(service.name, 'v2', files[service.name]!,
                dependsOn: i == 0 ? [] : ['s${i - 1}']),
        ]);
    probe = ReadProbe();
    link = ProjectLink(
        store: store,
        transport: probe,
        auth: (service) async {
          prompts++;
          return Auth('local-${service.user}@${service.pinKey}');
        },
        confirm: (_, __) async => false);
    addTearDown(link.dispose);
    task = ProjectRun(
        project: project,
        stage: stage,
        manifest: manifest,
        files: files,
        link: link,
        changed: () => changed?.call());
  }

  for (final limit in [1, 2, 4]) {
    test('首次按清单顺序逐台认证，再次只读预检的上限为 $limit', () async {
      await setup(limit: limit);
      await task.preflight();
      expect(task.ready, isTrue);
      expect(task.filesVerified, isTrue);
      expect(task.preflightPeak, 1);
      expect(probe.peak, 1);
      expect(prompts, 5);
      final order = task.steps.map((s) => s.target.service.pinKey).toList();
      expect(probe.calls, order);
      probe.calls.clear();
      await task.preflight();
      expect(prompts, 5);
      expect(task.preflightPeak, limit);
      expect(probe.peak, limit);
      expect(probe.calls, order);
      expect(probe.overlap, isFalse);
      expect(task.ready, isTrue);
      expect(store.projectRecords, isEmpty);
      expect(store.load().receipts, isEmpty);
    });
  }
  test('同一 SSH 地址的不同账号不并发，也不互借授权', () async {
    await setup(hosts: ['a.test', 'A.test', 'b.test', 'a.test']);
    await task.preflight();
    await task.preflight();
    expect(prompts, 4);
    expect(probe.overlap, isFalse);
    expect(probe.peak, 2);
    expect(task.ready, isTrue);
  });
  test('设置为不留授权时禁用并发，之前的密钥缓存不再被使用', () async {
    await setup();
    await task.preflight();
    await store.savePreferences(
        const Preferences(sessionMinutes: 0, preflightParallelism: 4));
    await task.preflight();
    expect(prompts, 10);
    expect(probe.peak, 1);
    await store.savePreferences(
        const Preferences(sessionMinutes: 10, preflightParallelism: 2));
    await task.preflight();
    expect(prompts, 15);
    expect(probe.peak, 1);
  });
  test('在途时停止，只完成这一组，不再请求后续实例或启用发版', () async {
    await setup(limit: 2);
    await task.preflight();
    probe.calls.clear();
    probe.arrived = (address) {
      if (probe.active.length == 2) task.stopAfterCurrent();
    };
    await task.preflight();
    expect(probe.calls, hasLength(2));
    expect(probe.active, isEmpty);
    expect(task.ready, isFalse);
    expect(task.steps.skip(2).map((s) => s.state),
        everyElement(StepState.waiting));
    expect(() => task.deploy(), throwsA(isA<TransportFailure>()));
    probe.arrived = null;
    await task.preflight();
    expect(task.ready, isTrue);
  });
  test('并行授权失效后拒绝迟到结果，不为剩余实例触发密码框', () async {
    await setup(limit: 2);
    await task.preflight();
    probe.calls.clear();
    probe.arrived = (address) {
      if (probe.active.length == 2) link.clear();
    };
    await task.preflight();
    expect(probe.calls, hasLength(2));
    expect(prompts, 5);
    expect(task.ready, isFalse);
    expect(
        task.steps.take(2).map((s) => s.state), everyElement(StepState.failed));
    expect(task.steps.skip(2).map((s) => s.state),
        everyElement(StepState.waiting));
    probe.arrived = null;
    await task.preflight();
    expect(prompts, 10);
    expect(task.ready, isTrue);
  });
  test('一个目标拒绝，仍收集其他只读检查，零提交', () async {
    await setup();
    await task.preflight();
    probe.denied.add('b.test:22');
    await task.preflight();
    expect(task.steps[1].state, StepState.failed);
    expect(task.steps[1].detail, contains('目录无权限'));
    expect(task.steps.where((s) => s.state == StepState.ready), hasLength(4));
    expect(task.ready, isFalse);
    expect(store.projectRecords, isEmpty);
  });
  test('本机摘要核对可取消，取消不连接或留下回执', () async {
    await setup();
    changed = () {
      if (task.checkingFiles && !task.stopping) task.stopAfterCurrent();
    };
    await expectLater(task.preflight(), throwsA(isA<TransportFailure>()));
    expect(probe.calls, isEmpty);
    expect(task.ready, isFalse);
    expect(task.checkingFiles, isFalse);
    expect(task.filesVerified, isFalse);
    expect(prompts, 0);
    expect(store.projectRecords, isEmpty);
    changed = null;
    await task.preflight();
    expect(task.ready, isTrue);
  });
  test('提交前同长度修改多个服务，对应的实例都标错，重新预检之前不能再发', () async {
    await setup();
    await task.preflight();
    final original0 = await files['s0']!.readAsBytes();
    final original4 = await files['s4']!.readAsBytes();
    final changed0 = await zipBytes('XX');
    final changed4 = await zipBytes('YY');
    expect(changed0.length, original0.length);
    expect(changed4.length, original4.length);
    expect(changed0, isNot(orderedEquals(original0)));
    expect(changed4, isNot(orderedEquals(original4)));
    await files['s0']!.writeAsBytes(changed0, flush: true);
    await files['s4']!.writeAsBytes(changed4, flush: true);
    probe.calls.clear();
    await expectLater(task.deploy(), throwsA(isA<TransportFailure>()));
    expect(
        task.steps
            .where((s) => s.state == StepState.failed)
            .map((s) => s.item.name),
        ['s0', 's4']);
    expect(task.ready, isFalse);
    expect(task.started, isFalse);
    expect(probe.calls, isEmpty);
    expect(store.projectRecords, isEmpty);
    expect(store.load().receipts, isEmpty);
    await files['s0']!.writeAsBytes(original0, flush: true);
    await files['s4']!.writeAsBytes(original4, flush: true);
    expect(() => task.deploy(), throwsA(isA<TransportFailure>()));
    await task.preflight();
    expect(task.ready, isTrue);
  });
  test('有目标缺少制品时连第一台也不联系', () async {
    await setup();
    await files['s3']!.delete();
    await expectLater(task.preflight(), throwsA(isA<TransportFailure>()));
    expect(prompts, 0);
    expect(probe.calls, isEmpty);
    expect(task.steps[3].state, StepState.failed);
  });
  Json disk(int target, int inbox, int targetFree, int inboxFree) => {
        'target': target,
        'inbox': inbox,
        'targetFree': targetFree,
        'inboxFree': inboxFree,
      };

  for (final archives in [true, false]) {
    final kind = archives ? 'ZIP 展开内容' : '普通文件';
    test('同卷跨账号连续部署累计$kind，第二实例缺口阻断后可重新预检', () async {
      await setup(hosts: ['a.test', 'A.test'], archives: archives);
      final first = task.steps.first, second = task.steps.last;
      expect(first.target.service.pinKey, second.target.service.pinKey);
      expect(first.target.service.user, isNot(second.target.service.user));
      expect(first.target.service.root, isNot(second.target.service.root));
      final size = await files['s0']!.length();
      expect(await files['s1']!.length(), size);
      final retained = archives ? 2 : size;
      final peak = size * 2;
      final free = peak + retained - 1;
      probe.storageByUser['deploy0'] = disk(7, 7, free, free);
      probe.storageByUser['deploy1'] = disk(7, 7, free, free);
      await task.preflight();
      expect(task.filesVerified, isTrue);
      expect(first.archive?.expandedBytes, archives ? 2 : null);
      expect(first.state, StepState.ready);
      expect(second.state, StepState.failed);
      expect(second.detail, contains('批次'));
      expect(second.detail, contains('缺口 1 字节'));
      expect(task.ready, isFalse);
      expect(probe.calls, ['a.test:22', 'a.test:22']);
      expect(prompts, 2);
      expect(() => task.deploy(), throwsA(isA<TransportFailure>()));
      expect(store.projectRecords, isEmpty);
      expect(store.load().receipts, isEmpty);

      final enough = peak + retained;
      probe.storageByUser['deploy0'] = disk(7, 7, enough, enough);
      probe.storageByUser['deploy1'] = disk(7, 7, enough, enough);
      await task.preflight();
      expect(task.steps.map((s) => s.state), everyElement(StepState.ready));
      expect(task.ready, isTrue);
      expect(prompts, 2, reason: '空间修正不复用其他账号的认证，也不额外申请认证');
      expect(store.projectRecords, isEmpty);
      expect(store.load().receipts, isEmpty);
    });

    test('异卷收件箱会扣除先前目标保留的$kind，不能只看当前上传量', () async {
      await setup(
          hosts: ['a.test', 'a.test'],
          contents: ['aa', 'b' * 20],
          archives: archives);
      final first = task.steps.first, second = task.steps.last;
      final firstSize = await files['s0']!.length();
      final secondSize = await files['s1']!.length();
      final retained = archives ? 2 : firstSize;
      final sharedFree = secondSize + retained - 1;
      final firstPeak = firstSize + (archives ? 2 : 0);
      expect(sharedFree, greaterThanOrEqualTo(firstPeak),
          reason: '前一个目标自己有空间，只有累计后的收件箱不足');
      expect(sharedFree, greaterThanOrEqualTo(secondSize));
      final roomy = (firstSize + secondSize) * 10;
      // Volume 12 is the first target, then the second account's inbox.
      probe.storageByUser['deploy0'] = disk(12, 11, sharedFree, roomy);
      probe.storageByUser['deploy1'] = disk(13, 12, roomy, sharedFree);
      await task.preflight();
      expect(task.filesVerified, isTrue);
      expect(first.state, StepState.ready);
      expect(second.state, StepState.failed);
      expect(second.detail, contains('收件箱'));
      expect(second.detail, contains('批次'));
      expect(second.detail, contains('缺口 1 字节'));
      expect(task.ready, isFalse);
      expect(() => task.deploy(), throwsA(isA<TransportFailure>()));
      expect(store.projectRecords, isEmpty);
      expect(store.load().receipts, isEmpty);

      final enough = secondSize + retained;
      probe.storageByUser['deploy0'] = disk(12, 11, enough, roomy);
      probe.storageByUser['deploy1'] = disk(13, 12, roomy, enough);
      await task.preflight();
      expect(task.ready, isTrue);
      expect(task.steps.map((s) => s.state), everyElement(StepState.ready));
      expect(store.projectRecords, isEmpty);
    });
  }

  test('跨主机即使指纹和设备号相同也不能累计磁盘保留量', () async {
    await setup(hosts: ['a.test', 'b.test']);
    const sharedPin = 'same-fixture-key';
    var config = store.load();
    for (final step in task.steps) {
      config = config.withPin(step.target.service.pinKey, sharedPin);
    }
    await store.save(config);
    probe.fingerprint = sharedPin;
    final size = await files['s0']!.length();
    final free = size * 2;
    probe.storageByUser['deploy0'] = disk(7, 7, free, free);
    probe.storageByUser['deploy1'] = disk(7, 7, free, free);
    await task.preflight();
    expect(task.steps.map((s) => s.pinned), everyElement(sharedPin));
    expect(task.steps.first.target.service.pinKey,
        isNot(task.steps.last.target.service.pinKey));
    expect(task.steps.map((s) => s.state), everyElement(StepState.ready));
    expect(task.ready, isTrue);
    expect(probe.calls, ['a.test:22', 'b.test:22']);
    expect(store.projectRecords, isEmpty);
    expect(store.load().receipts, isEmpty);
  });

  final invalidStorage = <String, Object?>{
    '显式 null': null,
    '字符串': 'untrusted storage',
    '数组': <Object?>[],
    '缺少整个映射': <String, Object?>{},
    '缺少收件箱可用量': {
      'target': 7,
      'inbox': 8,
      'targetFree': 100000,
    },
    '设备号为字符串': {
      'target': '7',
      'inbox': 8,
      'targetFree': 100000,
      'inboxFree': 100000,
    },
    '设备号为小数': {
      'target': 7.0,
      'inbox': 8,
      'targetFree': 100000,
      'inboxFree': 100000,
    },
    '容量为布尔值': {
      'target': 7,
      'inbox': 8,
      'targetFree': true,
      'inboxFree': 100000,
    },
    '容量为小数': {
      'target': 7,
      'inbox': 8,
      'targetFree': 100000.0,
      'inboxFree': 100000,
    },
    '容量为负数': {
      'target': 7,
      'inbox': 8,
      'targetFree': -1,
      'inboxFree': 100000,
    },
    '同卷可用量矛盾': {
      'target': 7,
      'inbox': 7,
      'targetFree': 100000,
      'inboxFree': 99999,
    },
  };
  for (final bad in invalidStorage.entries) {
    test('storage ${bad.key} 不得成为发布授权', () async {
      await setup(hosts: ['a.test']);
      probe.storageByUser['deploy0'] = bad.value;
      await task.preflight();
      expect(task.filesVerified, isTrue);
      expect(task.steps.single.state, StepState.failed);
      expect(task.steps.single.detail, contains('容量'));
      expect(task.ready, isFalse);
      expect(probe.calls, ['a.test:22']);
      expect(() => task.deploy(), throwsA(isA<TransportFailure>()));
      expect(store.projectRecords, isEmpty);
      expect(store.load().receipts, isEmpty);
    });
  }
}
