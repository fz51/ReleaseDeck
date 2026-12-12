import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/transport.dart';

import 'loopback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const transport = SshTransport();
  const id = '0123456789abcdef0123456789abcdef';
  const deploy = {
    'action': 'deploy',
    'version': 'v1',
    'file': 'app.jar',
    'requestId': id,
    'expected': '',
    'expectedRevision': '',
  };

  // 参数不合法时必须在打开网络连接前失败。
  Future<void> invalid(Map<String, dynamic> request, String message,
      {String? privateKey, String? path, String? digest}) async {
    await expectLater(
      transport.run(
        host: '127.0.0.1',
        port: 1,
        user: 'release',
        password: 'test',
        privateKey: privateKey,
        localPath: path,
        expectedSha256: digest,
        verify: (_) async => fail('无效参数不能触发主机认证'),
        request: request,
      ),
      throwsA(isA<TransportFailure>().having((e) => e.message, '提示', message)),
    );
  }

  test('拒绝未知动作和包含路径的上传请求编号', () async {
    await invalid({'action': 'other'}, '不支持的远程操作');
    await invalid({...deploy, 'requestId': '../other'}, '发布请求编号无效');
  });

  test('不存在的文件、空文件与非法校验值在连接前拦截', () async {
    final tmp = await Directory.systemTemp.createTemp('releasedeck-input-');
    addTearDown(() => tmp.delete(recursive: true));
    final file = File('${tmp.path}/artifact');
    await invalid(deploy, '找不到发布文件，请重新选择', path: file.path);
    await file.create();
    await invalid(deploy, '上传文件为空或超过 2 GiB', path: file.path);
    await file.writeAsString('test');
    await invalid(deploy, '预期的制品 SHA-256 格式无效',
        path: file.path, digest: 'invalid');
  });

  test('私钥解析失败不泄露密钥或口令', () async {
    await invalid({'action': 'status'}, '无法读取 SSH 私钥，请检查密钥格式和口令',
        privateKey: 'not-a-private-key');
  });

  const service = Service(
      name: 'API', host: 'demo.example.org', user: 'ops', root: '~/api');
  testWidgets('窄屏认证切换时清除原口令，粘贴的私钥不回显', (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const sample =
        '-----BEGIN OPENSSH PRIVATE KEY-----\nexample\n-----END OPENSSH PRIVATE KEY-----';
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': sample} : null);
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final auth = askAuth(tester.element(find.byType(Scaffold)), service);
    await tester.pumpAndSettle();
    expect(
        tester.widget<TextField>(find.byType(TextField)).obscureText, isTrue);
    await tester.enterText(find.byType(TextField), 'secret');
    await tester.tap(find.text('私钥'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty);
    await tester.tap(find.text('粘贴私钥'));
    await tester.pumpAndSettle();
    expect(find.textContaining('OPENSSH'), findsNothing);
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
    final result = await auth;
    expect(result?.password, isEmpty);
    expect(result?.privateKey, sample);
  });

  testWidgets('主机指纹需主动确认，取消后拒绝认证', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    for (final choice in [false, true]) {
      final answer = confirmPin(context, service, 'ssh-ed25519 MD5:sample');
      await tester.pumpAndSettle();
      expect(find.text(service.address), findsOneWidget);
      expect(find.text('ssh-ed25519 MD5:sample'), findsOneWidget);
      await tester.tap(find.text(choice ? '已核对，信任' : '取消'));
      await tester.pumpAndSettle();
      expect(await answer, choice);
    }
  });

  // 可选本地集成测试，设置此环境变量为安装了 asyncssh 和 bcrypt 的 Python 解释器。
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final skipSsh =
      python == null ? '可选集成测试需要 RELEASEDECK_SSH_TEST_PYTHON' : false;

  test('回环 SSH 指纹、私钥、SFTP、制品校验、发布、日志与回退', () async {
    final home = await newHome();
    final config = await startSsh(python!, home);
    final artifact = File('${home.path}/bundle');
    final inbox = Directory('${home.path}/.releasedeck-inbox');
    final auth = File('${home.path}/auth');
    final tracker = <double>[];
    Future<Map<String, dynamic>> send(Map<String, dynamic> data,
        {bool approve = true,
        String? key,
        String? digest,
        String? password,
        void Function()? onDispatch,
        void Function(double)? progress}) {
      return transport.run(
        host: '127.0.0.1',
        port: config['port'],
        user: 'release',
        password: password ?? (key == null ? config['password'] : ''),
        privateKey: key,
        verify: (value) async => approve && value == config['fingerprint'],
        request: {'root': "~/服务 'demo'", 'target': '订单/测试/api', ...data},
        localPath: data['action'] == 'deploy' ? artifact.path : null,
        expectedSha256: digest,
        onDispatch: onDispatch,
        progress: progress,
      );
    }

    const status = {'action': 'status'};
    await expectLater(
        send(status, approve: false), throwsA(isA<TransportFailure>()));
    expect(await auth.exists(), isFalse);
    expect((await send(status, key: config['privateKey']))['ok'], isTrue);
    final unlocked = await send(status,
        key: config['lockedKey'], password: config['password']);
    expect(unlocked['ok'], isTrue);
    expect(await auth.exists(), isFalse);
    await expectLater(
        send(status, password: 'invalid'), throwsA(isA<TransportFailure>()));

    // 超过单批的内容验证偏移与流式哈希。校验未通过时不应创建部署目录。
    final bytes = List<int>.generate(600000, (i) => i % 256);
    await artifact.writeAsBytes(bytes);
    await expectLater(
        send(deploy, digest: '0' * 64, onDispatch: () => fail('校验失败时不得提交')),
        throwsA(isA<TransportFailure>()));
    expect(await inbox.list().toList(), isEmpty);
    expect(await Directory("${home.path}/服务 'demo'").exists(), isFalse);
    // 同名上传由别的操作持有，排他打开失败时不能覆盖或清除它。
    final existing = File('${inbox.path}/$id.part');
    await existing.writeAsString('existing');
    await expectLater(send(deploy), throwsA(isA<TransportFailure>()));
    expect(await existing.readAsString(), 'existing');
    await existing.delete();

    // 上传时截断本地源文件，已写入远端的片段应在异常路径上删除。
    await expectLater(
        send(deploy, progress: (_) => artifact.writeAsBytesSync([])),
        throwsA(isA<TransportFailure>()
            .having((e) => e.message, '错误', contains('制品内容发生变化'))));
    expect(await inbox.list().toList(), isEmpty);
    await artifact.writeAsBytes(bytes);
    final hash = sha256.convert(bytes).toString();
    final result = await send(deploy, digest: hash, progress: tracker.add);
    expect(result['current'], 'v1', reason: result['error']);
    expect(result['history'].first['sha256'], hash);
    expect(tracker.length, greaterThan(1));
    expect(tracker.last, 1.0);
    expect(await inbox.list().toList(), isEmpty);

    // 同一请求重复发送时从远端读取结果，不能留下新的上传副本。
    expect((await send(deploy))['replayed'], isTrue);
    expect(await inbox.list().toList(), isEmpty);
    final second = {
      ...deploy,
      'requestId': '1' * 32,
      'version': 'v2',
      'expected': 'v1',
      'expectedRevision': result['revision'],
    };
    await artifact.writeAsString('second');
    expect((await send(second))['current'], 'v2');
    expect((await send({'action': 'logs'}))['logs'], contains('v2'));
    final firstStatus = await send(status);
    expect(firstStatus['runtime'], 'files');
    final rollback = {
      'action': 'rollback',
      'requestId': '2' * 32,
      'expected': 'v2',
      'version': 'v1',
      'expectedRevision': firstStatus['revision'],
    };
    final rolledBack = await send(rollback);
    expect(rolledBack['current'], 'v1');
    expect((await send(rollback))['replayed'], isTrue);
    final rolledForward = await send({
      ...rollback,
      'requestId': '3' * 32,
      'expected': 'v1',
      'version': 'v2',
      'expectedRevision': rolledBack['revision'],
    });
    expect(rolledForward['current'], 'v2');
    // 每次 send 都重新连接：状态绕回后仍不能提交断线前保存的确认。
    final stale = await send({...rollback, 'requestId': '4' * 32});
    expect(stale['ok'], isFalse);
    expect(stale['error'], contains('重新确认'));
    expect(stale['revision'], rolledForward['revision']);
    expect(stale['history'], rolledForward['history']);
    expect((await send(status))['current'], 'v2');

    // 远端已切换但响应丢失：重新查询得到同一条记录，重放不可再次切换。
    final lost = {
      ...rollback,
      'requestId': '5' * 32,
      'expectedRevision': rolledForward['revision'],
    };
    var dispatched = false;
    await expectLater(send(lost, onDispatch: () => dispatched = true),
        throwsA(isA<TransportFailure>()));
    expect(dispatched, isTrue);
    final recovered =
        await send({...status, 'lookupRequestId': lost['requestId']});
    expect(recovered['current'], 'v1');
    expect(recovered['revision'], lost['requestId']);
    expect(recovered['queriedChange'], {
      'requestId': lost['requestId'],
      'action': 'rollback',
      'version': 'v1',
      'ok': true
    });
    expect((await send(lost))['replayed'], isTrue);
    expect((await send(status))['history'], recovered['history']);

    // 强制远端在响应前断开，不能把中断当成执行成功。
    await expectLater(send({...status, 'requestId': '0' * 32}),
        throwsA(isA<TransportFailure>()));
  }, skip: skipSsh, timeout: const Timeout(Duration(minutes: 2)));

  test('双环境 ZIP 经 SSH 发布，HTTP 就绪失败时验证并发锁、恢复、旧确认和日志隔离', () async {
    final (:home, :dev, :stage, :config, :development, :testing) =
        await startTrial(python!);
    expect(development.identity, isNot(testing.identity));

    // 两个客户端分别用口令和私钥认证，所有操作均通过独立 SSH 连接执行。
    Future<Json> send(Target t, String action,
        {Json? confirmed,
        String version = '',
        String file = '',
        String? digest,
        bool otherDevice = false,
        String? lookup}) {
      final s = t.service;
      return transport.run(
          host: s.host,
          port: s.port,
          user: s.user,
          password: otherDevice ? '' : config['password'],
          privateKey: otherDevice ? config['privateKey'] : null,
          verify: (v) async => v == config['fingerprint'],
          request: t.command(action,
              expected: confirmed?['current'] ?? '',
              expectedRevision: confirmed?['revision'],
              lookupRequestId: lookup,
              version: version,
              file: file),
          localPath: file.isEmpty ? null : 'test/fixtures/$file',
          expectedSha256: digest);
    }

    final blank = await send(development, 'status');
    expect(blank['current'], '');
    expect(blank['runtime'], 'unverified');
    final first = await send(development, 'deploy',
        confirmed: blank, version: 'v1', file: 'site-v1.zip');
    expect(first['ok'], isTrue, reason: first['error']);
    expect(first['history'].first['verified'], 'http');
    expect(await dev.page(), contains('<h1>v1</h1>'));
    final second = await send(development, 'deploy',
        confirmed: first, version: 'v2', file: 'site-v2.zip');
    expect(second['ok'], isTrue, reason: second['error']);
    expect(await dev.page(), contains('<h1>v2</h1>'));
    final old = await send(development, 'status', otherDevice: true);
    expect(old['current'], 'v2');
    expect(old['previous'], 'v1');
    expect(old['runtime'], 'http_ok');
    final testBlank = await send(testing, 'status', otherDevice: true);
    expect(testBlank['history'], isEmpty);
    expect(testBlank['current'], '');

    // 故意让 v3 带着 v1 的版本标记。第一次真实 503 表明已切换且仍持锁，
    // 此时另一设备对同一目标的回退应被拒绝，但能独立发布到测试环境。
    Future<Json> whileBusy() async {
      await dev.unhealthy.future.timeout(const Duration(seconds: 30));
      final busy = await send(development, 'rollback',
          confirmed: old, version: 'v1', otherDevice: true);
      expect(busy['ok'], isFalse);
      expect(busy['busy'], isTrue);
      final published = await send(testing, 'deploy',
          confirmed: testBlank,
          version: 'v2',
          file: 'site-v2.zip',
          digest: second['sha256'],
          otherDevice: true);
      expect(published['ok'], isTrue, reason: published['error']);
      expect(published['sha256'], second['sha256']);
      expect(await stage.page(), contains('<h1>v2</h1>'));
      return published;
    }

    final results = await Future.wait([
      send(development, 'deploy',
          confirmed: second, version: 'v3', file: 'site-v1.zip'),
      whileBusy(),
    ]);
    final failure = results.first;
    expect(failure['ok'], isFalse);
    expect(failure['error'], contains('就绪检查'));
    expect(failure['pending'], isFalse);
    expect(failure['history'].first['restored'], isTrue);
    expect(failure['history'].first['version'], 'v3');
    expect(failure['current'], 'v2');
    expect(failure['previous'], 'v1');
    expect(failure['revision'], isNot(old['revision']));
    // 补偿后必须先验证旧版本，再结束原请求。
    expect(
        (await dev.log.readAsLines()).last, contains('dev GET /health 200 v2'));
    expect(await dev.page(), contains('<h1>v2</h1>'));

    final stale = await send(development, 'rollback',
        confirmed: old, version: 'v1', otherDevice: true);
    expect(stale['ok'], isFalse);
    expect(stale['error'], contains('重新确认'));
    expect(stale['history'], failure['history']);
    final fresh = await send(development, 'status',
        otherDevice: true, lookup: failure['revision']);
    expect(fresh['queriedChange']['ok'], isFalse);
    expect(fresh['runtime'], 'http_ok');
    final rolledBack = await send(development, 'rollback',
        confirmed: fresh, version: 'v1', otherDevice: true);
    expect(rolledBack['ok'], isTrue, reason: rolledBack['error']);
    expect(rolledBack['sha256'], first['sha256']);
    expect(rolledBack['history'].first['verified'], 'http');
    expect(await dev.page(), contains('<h1>v1</h1>'));
    expect(await stage.page(), contains('<h1>v2</h1>'));

    // 查询期间短暂不可用，只应影响本次运行状态，不改变版本、历史和另一环境。
    dev.maintenance = true;
    final offline = await send(development, 'status');
    expect(offline['ok'], isTrue);
    expect(offline['runtime'], 'unhealthy');
    expect(offline['current'], 'v1');
    expect(offline['history'], rolledBack['history']);
    final testStatus = await send(testing, 'status');
    expect(testStatus['runtime'], 'http_ok');
    dev.maintenance = false;
    final back = await send(development, 'status');
    expect(back['runtime'], 'http_ok');
    expect(back['revision'], rolledBack['revision']);

    final devLog = await send(development, 'logs');
    final testLog = await send(testing, 'logs', lookup: failure['revision']);
    expect(testLog['queriedChange'], isNull);
    expect(testLog['history'], results.last['history']);
    expect(testLog['current'], 'v2');
    expect(devLog['logs'], contains('dev GET /health 503 v1'));
    expect(testLog['logs'], contains('test GET /health 200 v2'));
    expect(devLog['logs'], isNot(contains('test GET /')));
    expect(testLog['logs'], isNot(contains('dev GET /')));
    for (final log in [devLog, testLog]) {
      expect(log['logs'], contains('token=***'));
      expect(log['logs'], isNot(contains('fixture-secret')));
    }
    expect(await Directory('${home.path}/.releasedeck-inbox').list().toList(),
        isEmpty);

    // 手动截图时才导出测试结果。固定输出位置，不允许环境变量指定任意文件。
    const output = 'build/workbench-captures/acceptance.json';
    if (Platform.environment['RELEASEDECK_ACCEPTANCE_OUTPUT'] == output) {
      final data = {
        'project': development.project.name,
        'stage': development.stage.name,
        'service': development.service.name,
        'success': _snapshot(old),
        'restored': _snapshot(failure),
        'afterRestore': _snapshot(fresh),
        'logs': _snapshot(devLog),
        'rollback': _snapshot(back),
        'testing': _snapshot(testStatus),
      };
      final file = File(output);
      await file.parent.create(recursive: true);
      await file
          .writeAsString(const JsonEncoder.withIndent('  ').convert(data));
    }
  }, skip: skipSsh, timeout: const Timeout(Duration(minutes: 3)));
}

// 只保留工作台需要的公开状态。请求、签名、配置、凭据和文件路径都不导出。
Json _snapshot(Json status) {
  Json select(Json row, List<String> keys) => {
        for (final key in keys)
          if (row.containsKey(key)) key: row[key],
        if (row['error'] == '服务未通过就绪检查，已恢复至 v2') 'error': row['error'],
      };

  final logs = status['logs'] as String?;
  if (logs != null) {
    // 即使日志格式或脱敏规则发生变化，也不能把未知文本写入截图数据。
    final safe =
        RegExp(r'^dev GET /(health|index\.html) (200|503) v[12] token=\*\*\*$');
    if (!logs.split('\n').every(safe.hasMatch)) {
      throw StateError('验收日志包含非预期内容，已停止导出');
    }
  }
  return {
    ...select(status, const [
      'ok',
      'busy',
      'pending',
      'runtime',
      'current',
      'previous',
      'revision',
      'sha256',
      'previousSha256'
    ]),
    'history': [
      for (final row in status['history'] as List)
        select(row, const [
          'at',
          'action',
          'version',
          'from',
          'ok',
          'verified',
          'restored',
          'requestId',
          'sha256'
        ]),
    ],
    if (logs != null) 'logs': logs,
  };
}
