import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/service_form.dart';

const source = Service(
    name: 'API',
    host: 'demo.example.org',
    user: 'ops',
    port: 2222,
    root: '~/test/api',
    unit: 'orders.service',
    healthUrl: 'https://demo.example.org/check',
    logFile: '/var/log/orders.log');
const testStage = Stage('测试', services: [source]);
const production = Stage('生产', protected: true);
const deck = Deck(projects: [
  Project('订单', stages: [testStage, production])
]);

Finder field(String name) => find.byKey(ValueKey('service.$name'));
String value(WidgetTester tester, String name) =>
    tester.widget<TextField>(field(name)).controller!.text;

Future<void> enter(WidgetTester tester, String name, String text) async {
  await tester.ensureVisible(field(name));
  await tester.enterText(field(name), text);
  await tester.pumpAndSettle();
}

Future<void> save(WidgetTester tester) async {
  await tester.tap(find.text('保存服务'));
  await tester.pumpAndSettle();
}

Future<void> open(WidgetTester tester, ValueChanged<Service?> result,
    {Stage stage = production, Service? original, Service? template}) async {
  await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: Builder(
    builder: (context) => TextButton(
      onPressed: () async => result(await editService(context, deck, stage,
          original: original, template: template)),
      child: const Text('打开'),
    ),
  ))));
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

void main() {
  test('旧配置默认不传版本开关，损坏的核验策略不能静默关闭', () {
    expect(Service.fromJson(source.toJson()).verifyVersion, isFalse);
    expect(deck.targets.single.command('status'),
        isNot(contains('verifyVersion')));
    for (final field in [null, 1, 'false']) {
      expect(
          () => Service.fromJson({...source.toJson(), 'verifyVersion': field}),
          throwsFormatException);
    }
    expect(
        () => Service.fromJson(
            {...source.toJson(), 'verifyVersion': true, 'healthUrl': ''}),
        throwsFormatException);
  });

  testWidgets('手机启用运行版本核验需有效地址，告知兼容限制后保存并用于所有请求', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Service? saved;
    await open(tester, (s) => saved = s, template: source);
    await enter(tester, 'root', '~/prod/api');
    await tester.ensureVisible(field('verifyVersion'));
    await tester.pumpAndSettle();
    expect(
        tester.widget<SwitchListTile>(field('verifyVersion')).value, isFalse);
    expect(find.textContaining('X-Release-Version'), findsOneWidget);
    expect(find.textContaining('升级客户端'), findsOneWidget);
    await tester.tap(field('verifyVersion'));
    await tester.pumpAndSettle();
    await save(tester);
    expect(saved, isNull);
    expect(find.text('核验运行版本需要健康检查地址'), findsOneWidget);
    await enter(tester, 'healthUrl', 'https://localhost/check');
    await save(tester);
    expect(saved?.verifyVersion, isTrue);
    final roundTrip = Service.fromJson(saved!.toJson());
    final target = Target(deck.projects.first, production, roundTrip);
    for (final action in ['status', 'deploy', 'rollback', 'logs']) {
      expect(target.command(action)['verifyVersion'], isTrue);
    }
  });

  testWidgets('手机参考其他环境时只复用服务名与连接信息', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Service? saved;
    await open(tester, (s) => saved = s, template: source);
    expect(value(tester, 'name'), source.name);
    expect(value(tester, 'port'), '2222');
    for (final name in ['root', 'unit', 'healthUrl', 'logFile']) {
      expect(value(tester, name), isEmpty);
    }
    await enter(tester, 'root', '~/production/api/');
    await enter(tester, 'healthUrl', 'https://localhost:9090/check');
    await save(tester);
    expect(saved?.host, source.host);
    expect(saved?.user, source.user);
    expect(saved?.root, '~/production/api');
    expect(saved?.healthUrl, 'https://localhost:9090/check');
  });

  testWidgets('编辑时锁定名称，保存原目录不会与自己冲突', (tester) async {
    Service? saved;
    await open(tester, (s) => saved = s, stage: testStage, original: source);
    expect(tester.widget<TextField>(field('name')).enabled, isFalse);
    await save(tester);
    expect(saved?.toJson(), source.toJson());
  });

  testWidgets('同环境拦截重复名称，跨环境拦截同机目录嵌套与服务冲突', (tester) async {
    await open(tester, (_) => fail('发生冲突时不能保存'),
        stage: testStage, template: source);
    await enter(tester, 'root', '~/test/api/child');
    await save(tester);
    expect(find.text('名称已存在'), findsOneWidget);
    await enter(tester, 'name', 'gateway');
    await save(tester);
    expect(find.textContaining('目录或服务单元'), findsOneWidget);
    await enter(tester, 'root', '~/gateway');
    await enter(tester, 'unit', 'orders');
    await save(tester);
    expect(find.textContaining('目录或服务单元'), findsOneWidget);
  });

  testWidgets('拒绝危险路径、非法主机和含敏感信息的 URL，接受 IPv6', (tester) async {
    Service? saved;
    await open(tester, (s) => saved = s);
    await enter(tester, 'name', 'worker');
    await enter(tester, 'host', 'ssh://bad');
    await enter(tester, 'user', 'user:secret');
    await enter(tester, 'port', '65536');
    await enter(tester, 'root', '/srv/../tmp');
    await enter(tester, 'logFile', '../log');
    await enter(tester, 'unit', '--wrong');
    await save(tester);
    expect(saved, isNull);
    for (final text in [
      'IP 地址或域名',
      'SSH 用户名',
      '1–65535',
      '路径段',
      '绝对路径',
      '服务名称，不含空格'
    ]) {
      expect(find.textContaining(text), findsWidgets);
    }
    await enter(tester, 'host', '[::1]');
    await enter(tester, 'port', '22');
    await enter(tester, 'user', 'ops');
    await enter(tester, 'root', '/srv/app');
    await enter(tester, 'logFile', '');
    await enter(tester, 'unit', 'worker.service');
    for (final url in [
      'http://a:123@example.org',
      'http://host/x?token=a',
      'http://host/#secret',
      'ftp://host'
    ]) {
      await enter(tester, 'healthUrl', url);
      await save(tester);
      expect(find.textContaining('仅接受 HTTP(S)'), findsOneWidget);
      expect(saved, isNull);
    }
    await enter(tester, 'healthUrl', 'http://[::1]:80/health');
    await save(tester);
    expect(saved?.host, '::1');
    expect(saved?.address, '[::1]:22');
  });
}
