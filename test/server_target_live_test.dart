import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'capture_helpers.dart';
import 'package:releasedeck/project_overview.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

Finder _key(String key) => find.byKey(ValueKey(key));

Future<void> _until(WidgetTester t, String step, Finder target) async {
  final started = Stopwatch()..start();
  while (target.evaluate().isEmpty) {
    if (started.elapsed > const Duration(seconds: 22)) {
      final errors = t.widgetList<SelectableText>(_key('server.error'));
      fail('等待$step超时 ${errors.map((e) => e.data).join()}');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 24));
    expect(t.takeException(), isNull);
  }
}

Future<void> _press(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder);
  await t.pump();
  await t.tap(finder);
  await t.pump(const Duration(milliseconds: 80));
}

Future<void> _reviewPermissions(WidgetTester t, Directory first, File events,
    Finder menu, GlobalKey screen, bool render) async {
  final file = File('${first.path}/ops.txt');
  final before = file.statSync();
  final bytes = file.readAsBytesSync();
  final other = File('${first.path}/readme.txt');
  expect(before.mode & 0x1ff, 0x1b4);
  expect(other.statSync().mode & 0x1ff, 0x1a4);
  final readme = _key('server.entry-menu./east/readme.txt');
  expect(readme, findsOneWidget);
  final chip = _key('server.listing-shared-write');
  await _press(t, chip);
  await t.pumpAndSettle();
  expect(menu, findsOneWidget);
  expect(readme, findsNothing);
  await _press(t, menu);
  await t.pumpAndSettle();
  await _press(t, find.text('收紧权限'));
  await t.pumpAndSettle();
  await _press(t, _key('server.permissions.removeWrite'));
  final confirm = _key('server.permissions.confirm');
  expect(t.widget<FilledButton>(confirm).onPressed, isNull);
  await t.enterText(_key('server.permissions.name'), 'ops.txt');
  await t.pumpAndSettle();
  expect(find.text('0664 → 0644'), findsOneWidget);
  expect(events.readAsLinesSync(), ['connect', 'password', 'sftp']);
  await _press(t, confirm);
  await _until(t, '权限已核验并重新读取目录', find.text('0 / 2 项 · 已隐藏 0 项'));
  expect(_key('server.entry-review'), findsNothing);
  expect(find.textContaining('权限已收紧', findRichText: true), findsWidgets);
  expect(menu, findsNothing);
  await _press(t, chip);
  await _until(t, '关闭筛选后核对原文件', menu);
  expect(readme, findsOneWidget);
  expect(
      find.descendant(
          of: _key('server.file./east/ops.txt'), matching: find.text('0644')),
      findsOneWidget);
  final after = file.statSync();
  expect(after.mode & 0x1ff, 0x1a4);
  expect(after.modified, before.modified);
  expect(file.readAsBytesSync(), bytes);
  expect(other.statSync().mode & 0x1ff, 0x1a4);
  expect(events.readAsLinesSync(), [
    'connect',
    'password',
    'sftp',
    'open-read /east/ops.txt',
    'fsetstat /east/ops.txt 0644'
  ]);
  if (render) {
    await t.pump(const Duration(seconds: 5));
    await t.pumpAndSettle();
    await Scrollable.ensureVisible(t.element(_key('server.target.root')),
        alignment: 0.15);
    await t.pumpAndSettle();
    await capture(t, screen, 'permissions-live');
  }
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final render = Platform.environment['RELEASEDECK_CAPTURE_TARGET'] == '1';
  final capturePermissions =
      Platform.environment['RELEASEDECK_CAPTURE_PERMISSIONS'] == '1';
  if (render || capturePermissions) setUpAll(loadFonts);
  Future<void> exercise(WidgetTester t, {required bool permissions}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1440, 900);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final root = Directory.systemTemp.createTempSync('rd-live-target-');
    addTearDown(() => root.deleteSync(recursive: true));
    final first = Directory('${root.path}/east');
    final package = File('${first.path}/web.zip');
    final bytes = File('test/fixtures/site-v2.zip').readAsBytesSync();
    final digest = sha256.convert(bytes).toString();
    if (!permissions) {
      first.createSync();
      package.writeAsBytesSync(bytes);
      final other = Directory('${root.path}/west')..createSync();
      File('${other.path}/wrong-site.txt').writeAsStringSync('WEST-CANARY');
      File('${first.path}/app.log')
          .writeAsStringSync('ready east v2\npassword=EAST-PRIVATE-TEST\n');
    }
    final events = File('${root.path}/events');
    final config = (await t.runAsync(() async {
      final process = await Process.start(
          python!,
          permissions
              ? ['-I', 'test/server_permissions_fixture.py', root.path, 'page']
              : [
                  '-I',
                  'test/server_capabilities_fixture.py',
                  root.path,
                  'files'
                ]);
      final drained = process.stderr.drain<void>();
      addTearDown(() async {
        await process.stdin.close();
        final exit = await process.exitCode.timeout(const Duration(seconds: 8),
            onTimeout: () {
          process.kill();
          return -1;
        });
        await drained;
        expect(exit, 0);
      });
      return jsonDecode(await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 10))) as Map<String, dynamic>;
    }))!;
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = DeckStore(prefs);
    Service service(String site) => Service(
        name: 'web',
        user: 'test',
        host: '127.0.0.1',
        port: config['port'],
        root: '~/$site',
        logFile: '/$site/app.log');
    final west = Stage('生产', site: '西区', services: [service('west')]);
    final scopes = Project('商城', stages: [west]).withAdditionalSite(west, '东区');
    final project = scopes.withStages([
      west,
      scopes.stages.last.withServices([service('east')])
    ]);
    final deck = Deck(
        projects: [project],
        pins: {service('east').pinKey: config['fingerprint']});
    await store.save(deck);
    final target = deck.targets.last;
    final link = ProjectLink(
      store: store,
      transport: const SshTransport(),
      auth: (_) async => fail('不可自动获得发版凭据'),
      confirm: (_, __) async => fail('不能通过发版授权入口'),
    );
    addTearDown(link.dispose);
    final screen = GlobalKey();
    ThemeData? theme;
    if (permissions ? capturePermissions : render) {
      await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
      await t.pumpAndSettle();
      theme = t.widget<MaterialApp>(find.byType(MaterialApp)).theme;
    }
    await t.pumpWidget(RepaintBoundary(
        key: screen,
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: theme,
            home: ProjectOverview(project: project, link: link))));
    await t.pumpAndSettle();
    await _press(
        t,
        _key(
            'overview.remote.${target.stage.id}.${target.service.instanceId}'));
    await t.pumpAndSettle();
    expect(find.text(target.caption), findsOneWidget);
    expect(events.existsSync(), isFalse);
    await _press(t, _key('server.connect'));
    await t.pump(const Duration(milliseconds: 360));
    await t.enterText(find.byType(TextField).last, config['password']);
    await _press(t, find.text('连接'));
    final openRoot = _key('server.target.root');
    await _until(t, '独立文件会话', openRoot);
    await t.pumpAndSettle();
    await _press(t, openRoot);
    final menu = _key(permissions
        ? 'server.entry-menu./east/ops.txt'
        : 'server.entry-menu./east/web.zip');
    await _until(t, '部署目录', menu);
    if (permissions) {
      await _reviewPermissions(
          t, first, events, menu, screen, capturePermissions);
    } else {
      expect(find.textContaining('wrong-site.txt'), findsNothing);
      await _press(t, menu);
      await t.pumpAndSettle();
      await _press(t, find.text('核对 SHA-256'));
      await t.pumpAndSettle();
      await t.enterText(_key('server.checksum.expect'), digest.toUpperCase());
      await _press(t, _key('server.checksum.start'));
      await _until(t, '制品校验', find.text('摘要一致'));
      expect(find.text(digest), findsOneWidget);
      if (render) await capture(t, screen, 'target-sftp-live');
      await _press(t, _key('server.checksum.close'));
      await t.pumpAndSettle();
      if (_key('server.target.log').evaluate().isEmpty) {
        await t.scrollUntilVisible(_key('server.target.log'), -180,
            scrollable: find.byType(Scrollable).first);
      }
      await _press(t, _key('server.target.log'));
      final ready = find.textContaining('ready east v2', findRichText: true);
      await _until(t, '服务日志', ready);
      expect(find.textContaining('EAST-PRIVATE-TEST', findRichText: true),
          findsNothing);
      expect(events.readAsLinesSync(), ['connect', 'password', 'sftp']);
      expect(package.readAsBytesSync(), bytes);
      if (render) {
        await t.ensureVisible(ready.first);
        await capture(t, screen, 'target-log-live');
      }
    }
    final activity = events.readAsLinesSync();
    expect(store.projectRecords, isEmpty);
    final persisted = prefs.getKeys().map(prefs.get).join();
    expect(persisted.contains(config['password']), isFalse);
    expect(persisted.contains('EAST-PRIVATE-TEST'), isFalse);
    await store.save(Deck(projects: [project]));
    await t.pumpAndSettle();
    expect(
        find.textContaining('ready east v2', findRichText: true), findsNothing);
    expect(menu, findsNothing);
    expect(openRoot, findsNothing);
    expect(find.text(target.caption), findsNothing);
    expect(events.readAsLinesSync(), activity);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  }

  testWidgets('实例排障联测 · 从总览进入真实 SFTP，核对部署制品和脱敏服务日志，撤权清除',
      (t) => exercise(t, permissions: false),
      skip: python == null, timeout: const Timeout(Duration(minutes: 2)));
  testWidgets('权限收紧联测 · 实际 SSH 仅一次句柄改权，刷新后复核列表与磁盘',
      (t) => exercise(t, permissions: true),
      skip: python == null || !Platform.isLinux,
      timeout: const Timeout(Duration(minutes: 2)));
}
