// Real Flutter UI and SSH/SFTP, confined to an ephemeral 127.0.0.1 chroot.
// The tests run without capture fonts. Only PNG export is opt-in.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/private_workspace.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _folder = '/srv/orders/config';
const _name = 'orders.conf';
const _remote = '$_folder/$_name';
const _copyName = '$_name.draft';
const _copyRemote = '$_folder/$_copyName';
const _source = '''[service]
name = orders-api
environment = staging
port = 8080
workers = 2
health_path = /ready
log_level = info
banner = isolated-original-config-marker
''';
const _edited = '''[service]
name = orders-api
environment = staging
port = 8081
workers = 4
health_path = /ready
log_level = debug
banner = isolated-edited-config-marker
read_timeout_ms = 3000
''';

Finder _server(String key) => find.byKey(ValueKey('server.$key'));
Finder _draft(String key) => find.byKey(ValueKey('draft.$key'));

Future<void> _until(
    WidgetTester tester, String stage, bool Function() ready) async {
  final clock = Stopwatch()..start();
  while (!ready()) {
    if (clock.elapsed > const Duration(seconds: 30)) {
      fail('配置副本真实回环等待$stage超时；不输出认证或握手原文。');
    }
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await tester.pump(const Duration(milliseconds: 20));
    expect(tester.takeException(), isNull);
    expect(_server('error'), findsNothing, reason: stage);
  }
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await Scrollable.ensureVisible(tester.element(finder), alignment: .45);
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await _reveal(tester, finder);
  expect(finder.hitTestable(), findsOneWidget);
  await tester.tap(finder);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<Json> _fixture(String python, Directory home) async {
  final process = await Process.start(python,
      ['-I', '-B', 'test/server_capabilities_fixture.py', home.path, 'files']);
  final stderr = process.stderr.drain<void>();
  addTearDown(() async {
    await process.stdin.close();
    final code = await process.exitCode.timeout(const Duration(seconds: 8),
        onTimeout: () {
      process.kill();
      return -1;
    });
    await stderr;
    expect(code, 0, reason: '本机 SFTP 夹具未正常退出，原始诊断已抑制。');
  });
  try {
    final line = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 10));
    final config = jsonDecode(line);
    if (config is Json &&
        config['port'] is int &&
        config['port'] > 0 &&
        config['port'] <= 65535 &&
        config['password'] is String &&
        config['fingerprint'] is String) return config;
  } catch (_) {
    // Startup output contains a disposable password; never report it on failure.
  }
  fail('本机 SFTP 夹具未返回有效配置，未输出认证材料。');
}

String _visibleText(WidgetTester tester) => [
      for (final widget in tester.widgetList<Text>(find.byType(Text)))
        widget.data ?? widget.textSpan?.toPlainText() ?? '',
      for (final widget
          in tester.widgetList<SelectableText>(find.byType(SelectableText)))
        widget.data ?? widget.textSpan?.toPlainText() ?? '',
      for (final widget in tester.widgetList<RichText>(find.byType(RichText)))
        widget.text.toPlainText(),
    ].join('\n');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final render = Platform.environment['RELEASEDECK_CAPTURE_DRAFT'] == '1';
  if (render) {
    setUpAll(() async {
      await loadFonts();
      final windows = FontLoader('Segoe UI');
      for (final weight in ['Regular', 'Bold']) {
        final font = File('$captureDirectory/NotoSansSC-$weight.otf');
        windows.addFont(font.readAsBytes().then(ByteData.sublistView));
      }
      await windows.load();
    });
  }

  // Both layouts are regular regressions, not conditional screenshot tests.
  for (final phone in [false, true]) {
    final device = phone ? 'phone' : 'desktop';
    testWidgets('配置副本 $device · 完整UI真实SFTP另存，不改原件或持久化正文', (tester) async {
      final interpreter = python!;
      expect(File(interpreter).isAbsolute, isTrue, reason: '隔离夹具解释器必须使用绝对路径。');
      final size = phone ? const Size(390, 844) : const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final temp = privateWorkspace(Directory.systemTemp, 'rd-draft-live-');
      final root = Directory(temp.resolveSymbolicLinksSync());
      addTearDown(() => root.delete(recursive: true));
      final home = Directory.fromUri(root.uri.resolve('remote'))..createSync();
      final original = File.fromUri(home.uri.resolve(_remote.substring(1)));
      original.parent.createSync(recursive: true);
      original.writeAsStringSync(_source, flush: true);
      final before = original.statSync();
      final originalDigest = sha256.convert(utf8.encode(_source)).toString();
      final editedDigest = sha256.convert(utf8.encode(_edited)).toString();
      final destination =
          File.fromUri(home.uri.resolve(_copyRemote.substring(1)));
      final events = File.fromUri(home.uri.resolve('events'));
      final config =
          (await tester.runAsync(() => _fixture(interpreter, home)))!;
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = DeckStore(prefs);
      await store.savePreferences(Preferences(
          theme: phone ? ThemeMode.dark : ThemeMode.light,
          sessionMinutes: 0,
          autoCheck: false));
      final host = ServerHost(
          id: 'e' * 32,
          name: '订单配置 · 隔离副本验收',
          host: '127.0.0.1',
          port: config['port'],
          user: 'test');
      final repository = ServerRepository(prefs);
      await repository.save([host]);
      await repository.trust(host.service.pinKey, config['fingerprint']);
      final screen = GlobalKey();
      await tester.pumpWidget(RepaintBoundary(
          key: screen,
          child: ReleaseDeck(store: store, initial: store.load())));
      await tester.pumpAndSettle();
      if (phone) {
        await _tap(tester, find.byTooltip('项目列表'));
        await tester.pumpAndSettle();
      }
      await _tap(tester, find.text('远程连接'));
      await tester.pumpAndSettle();
      expect(events.existsSync(), isFalse);
      await _tap(tester, _server('connect'));
      await tester.enterText(
          find.byKey(const ValueKey(false)), config['password']);
      await _tap(tester, find.text('连接'));
      await _until(
          tester, 'SFTP已连接', () => _server('path').evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(find.text('仅 SFTP'), findsOneWidget);
      expect(events.readAsLinesSync(), ['connect', 'password', 'sftp']);
      await _reveal(tester, _server('path'));
      await tester.enterText(_server('path'), _folder);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      final row = _server('file.$_remote');
      await _until(tester, '原文件列表', () => row.evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(destination.existsSync(), isFalse);
      if (phone) {
        final title = find.descendant(of: row, matching: find.text(_name));
        await _reveal(tester, title);
        await tester.longPress(title);
        await tester.pumpAndSettle();
      } else {
        await _tap(tester, _server('entry-menu.$_remote'));
        await tester.pumpAndSettle();
      }
      await _tap(tester, find.text('编辑副本'));
      await _until(
          tester, '完整未脱敏文本', () => _draft('body').evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(
          tester.widget<TextField>(_draft('body')).controller!.text, _source);
      expect(
          tester.widget<TextField>(_draft('name')).controller!.text, _copyName);
      await _reveal(tester, _draft('body'));
      await tester.enterText(_draft('body'), _edited);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      expect(
          tester.widget<TextField>(_draft('body')).controller!.text, _edited);
      expect(original.readAsStringSync(), _source);
      expect(destination.existsSync(), isFalse);
      if (render) await capture(tester, screen, 'sftp-draft-edit-$device');
      await _tap(tester, _draft('review'));
      await _until(tester, '差异确认', () => _draft('save').evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      final diffScroll = find.descendant(
          of: _draft('diff'), matching: find.byType(Scrollable));
      expect(diffScroll, findsOneWidget);
      await tester.scrollUntilVisible(find.text('原件 SHA-256'), 180,
          scrollable: diffScroll);
      await tester.pumpAndSettle();
      final review = _visibleText(tester);
      expect(review, contains(originalDigest));
      expect(review, contains(editedDigest));
      tester.state<ScrollableState>(diffScroll).position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(_visibleText(tester), contains(_copyName));
      expect(tester.widget<FilledButton>(_draft('save')).onPressed, isNotNull);
      expect(destination.existsSync(), isFalse, reason: '差异核对不能提前写入副本。');
      if (render) await capture(tester, screen, 'sftp-draft-review-$device');
      await _tap(tester, _draft('save'));
      final savedRow = _server('file.$_copyRemote');
      await _until(
          tester,
          '落盘并刷新目录',
          () =>
              savedRow.evaluate().isNotEmpty &&
              _draft('body').evaluate().isEmpty &&
              _draft('save').evaluate().isEmpty);
      await tester.pumpAndSettle();
      await _reveal(tester, savedRow);
      expect(_server('error'), findsNothing);
      expect(original.readAsBytesSync(), orderedEquals(utf8.encode(_source)));
      final after = original.statSync();
      expect((after.size, after.mode, after.modified, after.changed),
          (before.size, before.mode, before.modified, before.changed));
      expect(
          destination.readAsBytesSync(), orderedEquals(utf8.encode(_edited)));
      expect(sha256.convert(destination.readAsBytesSync()).toString(),
          editedDigest);
      if (!Platform.isWindows) {
        expect(destination.statSync().mode & 0x1ff, 0x180);
      }
      expect(
          original.parent.listSync(followLinks: false).map((file) => file.path),
          unorderedEquals([original.path, destination.path]),
          reason: '远端只新增明确确认的副本，临时目录须已清理。');
      expect(events.readAsLinesSync(), ['connect', 'password', 'sftp'],
          reason: '保存不得重新认证、重连或执行shell命令。');
      await prefs.reload();
      final persisted = prefs.getKeys().map(prefs.get).join('\n');
      for (final value in [
        _source,
        _edited,
        'isolated-original-config-marker',
        'isolated-edited-config-marker',
        config['password'] as String,
        root.path
      ]) {
        expect(persisted.contains(value), isFalse,
            reason: '偏好仅保存主机定义和信任，不得保存配置正文、临时路径或口令。');
      }
      expect(store.load().projects, isEmpty);
      expect(store.load().receipts, isEmpty);
      expect(store.projectRecords, isEmpty);
      if (render) await capture(tester, screen, 'sftp-draft-saved-$device');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      stdout.writeln(jsonEncode({
        'acceptance': 'sftp-config-draft-live-v1',
        'layout': device,
        'originalUnchanged': true,
        'copyOnServer': true,
        'copyBytes': utf8.encode(_edited).length,
        'copySha256': editedDigest,
        'singleConnection': true,
        'bodyPersisted': false,
      }));
    },
        skip: python == null || python.isEmpty,
        variant: TargetPlatformVariant.only(TargetPlatform.windows),
        timeout: const Timeout(Duration(minutes: 2)));
  }
}
