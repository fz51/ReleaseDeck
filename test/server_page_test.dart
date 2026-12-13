import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_page.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

const host = ServerHost(
    id: '11111111111111111111111111111111',
    name: '测试主机',
    host: 'host.test',
    user: 'test');
const second = ServerHost(
    id: '22222222222222222222222222222222',
    name: '另一主机',
    host: 'second.test',
    user: 'test');
const fingerprint = 'ssh-ed25519 MD5:test';

class _Session implements ServerSession {
  final stream = StreamController<String>();
  final ended = Completer<void>();
  bool closed = false;
  final commands = <String>[];
  @override
  Stream<String> get output => stream.stream;
  @override
  Future<void> get done => ended.future;
  @override
  Future<ServerDirectory> list(String path) async =>
      const ServerDirectory('/', [
        ServerFile(name: 'app.log', path: '/app.log', size: 12),
        ServerFile(name: 'link.log', path: '/link.log', link: true),
      ]);
  @override
  Future<String> read(String path) async => 'safe output\n';
  @override
  void send(String line) {
    commands.add(line);
    stream.add('result\n');
  }

  @override
  void interrupt() => stream.add('^C');
  @override
  void close() {
    if (closed) return;
    closed = true;
    unawaited(stream.close());
    ended.complete();
  }
}

class _Transport extends ServerTransport {
  final sessions = <_Session>[];
  int connections = 0;
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    connections++;
    if (!await verify(fingerprint)) throw const TransportFailure('主机指纹未通过确认');
    final session = _Session();
    sessions.add(session);
    return session;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('主机管理保存独立定义，配置无效不覆盖，输出控制序列不执行', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final repository = ServerRepository(preferences);
    await repository.save([host]);
    await repository.trust(host.service.pinKey, fingerprint);
    expect(repository.load().single.toJson().keys.toSet(),
        {'id', 'name', 'host', 'user', 'port'});
    expect(repository.pins[host.service.pinKey], fingerprint);
    expect(
        () => repository.save([
              const ServerHost(
                  id: 'bad', name: '坏配置', host: 'host.test', user: 'test')
            ]),
        throwsFormatException);
    expect(repository.load().single.id, host.id);
    await repository.forget(host.service.pinKey);
    expect(repository.pins, isEmpty);
    expect(serverDisplayText('\x1b[31mred\x1b[0m\x1b]0;title\x07\n'), 'red\n');
    expect(
        const ServerHost(id: 'a', name: 'bad', host: 'ssh://host', user: 'test')
            .error,
        isNotNull);
    expect(
        preferences
            .getKeys()
            .any((key) => key.contains('command') || key.contains('password')),
        isFalse);
  });

  Future<SharedPreferences> render(WidgetTester tester, _Transport transport,
      {List<ServerHost> hosts = const [host], bool trusted = true}) async {
    SharedPreferences.setMockInitialValues({
      ServerRepository.hostKey: jsonEncode(hosts),
      if (trusted)
        ServerRepository.pinKey: jsonEncode({host.service.pinKey: fingerprint}),
    });
    final preferences = await SharedPreferences.getInstance();
    await tester.pumpWidget(MaterialApp(
        home: ServerPage(store: DeckStore(preferences), transport: transport)));
    await tester.pumpAndSettle();
    return preferences;
  }

  Future<void> connect(WidgetTester tester, {bool trust = false}) async {
    await tester.tap(find.byKey(const ValueKey('server.connect')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, 'secret-not-saved');
    await tester.tap(find.text('连接'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    if (trust) {
      await tester.tap(find.text('已核对，信任'));
    }
    await tester.pumpAndSettle();
  }

  testWidgets('不同环境复用实例编号时按 SSH 端点区分主机，服务入口选中正确地址', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    const old =
        Service(name: 'API', host: 'a.test', user: 'ops', root: '~/app');
    final moved = Service(
        name: 'API',
        host: 'b.test',
        user: 'ops',
        root: '~/app',
        instanceId: old.instanceId);
    await store.save(Deck(projects: [
      Project('测试项目', stages: [
        Stage('开发', services: [moved]),
        const Stage('测试', services: [old])
      ])
    ]));
    await tester.pumpWidget(MaterialApp(
        home: ServerPage(store: store, initial: old, transport: _Transport())));
    await tester.pumpAndSettle();
    final menu = tester.widget<DropdownButton<String>>(
        find.byKey(const ValueKey('server.host')));
    expect(menu.value, 'project-${old.endpoint}');
    expect(menu.items!.map((item) => item.value).toSet(), hasLength(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('筛选主机只选择端点，回车不发起连接', (tester) async {
    final transport = _Transport();
    await render(tester, transport, hosts: [host, second]);
    await tester.tap(find.byKey(const ValueKey('server.search')));
    await tester.pumpAndSettle();
    final filter = find.byKey(const ValueKey('server.search.input'));
    await tester.enterText(filter, 'nowhere');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的服务器'), findsOneWidget);
    await tester.enterText(filter, 'SEcond.te');
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<DropdownButton<String>>(
                find.byKey(const ValueKey('server.host')))
            .value,
        second.id);
    expect(transport.connections, 0);
  });

  testWidgets('其他会话更改主机后须重新确认列表，不能沿用旧地址发起认证', (tester) async {
    final transport = _Transport();
    final preferences = await render(tester, transport);
    await ServerRepository(preferences).save([second]);
    await tester.tap(find.byKey(const ValueKey('server.connect')));
    await tester.pumpAndSettle();
    expect(find.textContaining('主机配置已变更'), findsOneWidget);
    expect(transport.connections, 0);
    expect(
        tester
            .widget<DropdownButton<String>>(
                find.byKey(const ValueKey('server.host')))
            .value,
        second.id);
  });

  testWidgets('无项目可添加服务器；认证和指纹拒绝前不创建终端', (tester) async {
    final transport = _Transport();
    await render(tester, transport, hosts: [], trusted: false);
    await tester.tap(find.text('添加主机'));
    await tester.pumpAndSettle();
    for (final row in {
      'name': '独立测试机',
      'host': 'standalone.test',
      'user': 'test'
    }.entries) {
      await tester.enterText(
          find.byKey(ValueKey('server.edit.${row.key}')), row.value);
    }
    await tester.tap(find.text('保存主机'));
    await tester.pumpAndSettle();
    expect(find.textContaining('standalone.test'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('server.connect')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, 'secret');
    await tester.tap(find.text('连接'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('核对主机指纹'), findsOneWidget);
    expect(transport.sessions, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(transport.sessions, isEmpty);
    expect(find.byKey(const ValueKey('server.command')), findsNothing);
  });

  testWidgets('文本终端、只读文件和日志可用，切换主机关闭并清空旧会话', (tester) async {
    final transport = _Transport();
    final preferences = await render(tester, transport, hosts: [host, second]);
    await connect(tester);
    final session = transport.sessions.single;
    await tester.scrollUntilVisible(
        find.byKey(const ValueKey('server.command')), 200,
        scrollable: find.byType(Scrollable).first);
    await tester.enterText(
        find.byKey(const ValueKey('server.command')), 'echo demo');
    await tester.ensureVisible(find.text('发送'));
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(session.commands, ['echo demo']);
    expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('server.command')))
            .controller!
            .text,
        isEmpty);
    expect(find.textContaining('result', findRichText: true), findsOneWidget);
    await tester.ensureVisible(find.text('文件'));
    await tester.tap(find.text('文件'));
    await tester.pumpAndSettle();
    // The outer page builds the file list lazily below the navigation controls.
    await tester.scrollUntilVisible(find.text('app.log'), 180,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('app.log'));
    await tester.pumpAndSettle();
    expect(
        find.textContaining('safe output', findRichText: true), findsOneWidget);
    await tester.scrollUntilVisible(
        find.byKey(const ValueKey('server.host')), -200,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.byKey(const ValueKey('server.host')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('另一主机').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    final picker = find.byKey(const ValueKey('server.host'));
    expect(tester.widget<DropdownButton<String>>(picker).value, host.id);
    expect(session.closed, isFalse);
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('另一主机').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('断开并切换'));
    await tester.pumpAndSettle();
    expect(session.closed, isTrue);
    expect(
        find.textContaining('safe output', findRichText: true), findsNothing);
    expect(find.byKey(const ValueKey('server.command')), findsNothing);
    final persisted = preferences
        .getKeys()
        .map((key) => preferences.get(key).toString())
        .join();
    expect(persisted, isNot(contains('secret-not-saved')));
    expect(persisted, isNot(contains('echo demo')));
    expect(persisted, isNot(contains('safe output')));
    await connect(tester, trust: true);
    expect(transport.sessions.length, 2);
    expect(transport.connections, 2);
  });

  testWidgets('已有项目指纹与独立信任记录冲突时拒绝，关闭路由释放连接', (tester) async {
    final transport = _Transport();
    final preferences = await render(tester, transport);
    const service =
        Service(name: 'API', host: 'host.test', user: 'test', root: '~/api');
    await DeckStore(preferences).save(const Deck(projects: [
      Project('项目', stages: [
        Stage('开发', services: [service])
      ])
    ], pins: {
      'host.test:22': 'different'
    }));
    await connect(tester);
    expect(transport.sessions, isEmpty);
    expect(find.textContaining('信任记录不一致', findRichText: true), findsOneWidget);
    await DeckStore(preferences).save(const Deck());
    await connect(tester);
    final session = transport.sessions.single;
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    await tester.pumpAndSettle();
    expect(session.closed, isTrue);
  });

  test('连接取消先于网络和认证，私钥格式错误不泄漏原文', () async {
    final cancellation = ServerCancellation()..cancel();
    await expectLater(
        const ServerTransport().open(
            host, const Auth('secret'), (_) async => fail('取消后不得核对或认证'),
            cancellation: cancellation),
        throwsA(isA<TransportFailure>()
            .having((e) => e.message, '提示', contains('取消'))));
    await expectLater(
        const ServerTransport().open(
            host,
            const Auth('private-password',
                privateKey: 'secret-private-key-body'),
            (_) async => fail('无效私钥不得连接')),
        throwsA(isA<TransportFailure>().having(
            (e) => e.message,
            '提示',
            isNot(anyOf(contains('private-password'),
                contains('secret-private-key-body'))))));
  });

  testWidgets('服务跳转只预选对应端点，仍须主动输入认证', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final transport = _Transport();
    const initial =
        Service(name: 'API', host: 'initial.test', user: 'ops', root: '~/api');
    await tester.pumpWidget(MaterialApp(
        home: ServerPage(
            store: DeckStore(preferences),
            transport: transport,
            initial: initial)));
    await tester.pumpAndSettle();
    expect(find.textContaining('ops@initial.test'), findsOneWidget);
    expect(transport.connections, 0);
    expect(find.byKey(const ValueKey('server.command')), findsNothing);
  });

  for (final size in const [Size(360, 640), Size(1280, 720), Size(1440, 900)]) {
    testWidgets('$size 高 DPI、深浅主题与大字体下连接及文件界面无溢出', (tester) async {
      tester.view.physicalSize = size * 2;
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        ServerRepository.hostKey: jsonEncode([host]),
        ServerRepository.pinKey: jsonEncode({host.service.pinKey: fingerprint})
      });
      final preferences = await SharedPreferences.getInstance();
      for (final brightness in Brightness.values) {
        final transport = _Transport();
        await tester.pumpWidget(MaterialApp(
            theme: ThemeData(brightness: brightness),
            builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: const TextScaler.linear(1.6)),
                child: child!),
            home: ServerPage(
                key: UniqueKey(),
                store: DeckStore(preferences),
                transport: transport)));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
            find.byKey(const ValueKey('server.connect')), 100,
            scrollable: find.byType(Scrollable).first);
        await connect(tester);
        await tester.scrollUntilVisible(find.text('文件'), 180,
            scrollable: find.byType(Scrollable).first);
        await tester.tap(find.text('文件'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    });
  }

  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('真实 SSH 回环：指纹、私钥、交互 shell、Ctrl+C、只读 SFTP 和日志边界', () async {
    final directory =
        await Directory.systemTemp.createTemp('releasedeck-server-');
    addTearDown(() => directory.delete(recursive: true));
    final process = await Process.start(
        python!, ['test/server_fixture.py', directory.path]);
    final errors = process.stderr.transform(utf8.decoder).join();
    addTearDown(() async {
      await process.stdin.close();
      final exit = await process.exitCode.timeout(const Duration(seconds: 5),
          onTimeout: () {
        process.kill();
        return -1;
      });
      if (exit != 0) fail(await errors);
    });
    final line = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    final config = jsonDecode(line) as Json;
    final endpoint = ServerHost(
        id: 'a' * 32,
        name: '回环测试',
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    const transport = ServerTransport();
    await expectLater(
        transport.open(endpoint, Auth(config['password']), (_) async => false),
        throwsA(isA<TransportFailure>()));
    expect(await File('${directory.path}/auth').exists(), isFalse);
    await expectLater(
        transport.open(
            endpoint, const Auth('wrong-password'), (_) async => true),
        throwsA(isA<TransportFailure>()));
    final cancellation = ServerCancellation();
    final session = await transport.open(
        endpoint,
        Auth('', privateKey: config['privateKey']),
        (value) async => value == config['fingerprint'],
        cancellation: cancellation);
    addTearDown(session.close);
    var output = '';
    final stream = session.output.listen((value) => output += value);
    addTearDown(stream.cancel);
    Future<void> waitFor(String text) async {
      final timer = DateTime.now().add(const Duration(seconds: 5));
      while (!output.contains(text) && DateTime.now().isBefore(timer)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(output, contains(text));
    }

    await waitFor('connected xterm-256color');
    final tty = session as TerminalChannel;
    tty.resize(94, 27, 940, 540);
    await waitFor('resized 94x27');
    tty.input('echo ');
    tty.input('interactive');
    tty.input('\r');
    await waitFor('interactive');
    expect(() => tty.input('pwd\nnext'), throwsA(isA<TransportFailure>()));
    session.send('cd sub');
    session.send('pwd');
    await waitFor('/sub');
    session.interrupt();
    await waitFor('^C');
    final listing = await session.list('.');
    expect(listing.files.map((f) => f.name),
        containsAll(['sub', 'app.log', 'link.log']));
    expect(listing.files.singleWhere((f) => f.name == 'link.log').link, isTrue);
    final text = await session.read('/app.log');
    expect(text, 'last-line-only\n');
    final edge = File('${directory.path}/edge.log');
    await edge.writeAsString('line\n${'x' * 65536}');
    expect((await session.read('/edge.log')).length, 65536);
    await edge.writeAsString('token=${'x' * 65536}');
    expect(await session.read('/edge.log'), isNot(contains('xxx')));
    expect(text, endsWith('last-line-only\n'));
    expect(text, isNot(contains('first-marker')));
    await expectLater(
        session.read('/link.log'), throwsA(isA<TransportFailure>()));
    expect(() => session.send('echo injected\nnext'),
        throwsA(isA<TransportFailure>()));
    cancellation.cancel();
    await session.done;
    expect(() => session.send('pwd'), throwsA(isA<TransportFailure>()));
  },
      skip: python == null ? '需要隔离回环 Python 环境' : false,
      timeout: const Timeout(Duration(minutes: 2)));
}
