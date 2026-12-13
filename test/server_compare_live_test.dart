import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/server_compare_dialog.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_preview.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _leftPath = '/active.ini', _rightPath = '/candidate.ini';
const _left = '''[service]
name = orders-api
version = v2.8.0
port = 8080
password = LEFT-CANARY-0001
database_url = postgres://orders:LEFT-URL-CANARY@db.example.test/orders
request_timeout_ms = 3000
retry_count = 2
worker_threads = 4
log_level = info
health_path = /health
''';
const _right = '''[service]
name = orders-api
version = v2.8.1
port = 8081
password = RIGHT-CANARY-0001
database_url = postgres://orders:RIGHT-URL-CANARY@db.example.test/orders
request_timeout_ms = 5000
retry_count = 3
worker_threads = 8
log_level = info
health_path = /health
''';

/// Observe calls only. Both listing objects and every preview response are
/// delegated unchanged to the real authenticated loopback SFTP session.
class _ObservedSession
    implements ServerSession, ServerCapabilities, ServerPreviewSession {
  _ObservedSession(this.inner);
  final ServerSession inner;
  final previews = <String>[];
  final displayed = <String>[];
  final logReads = <String>[];
  final commands = <String>[];
  @override
  bool get terminalAvailable => serverHasTerminal(inner);
  @override
  bool get sftpAvailable => serverHasSftp(inner);
  @override
  Stream<String> get output => inner.output;
  @override
  Future<void> get done => inner.done;
  @override
  Future<ServerDirectory> list(String path) => inner.list(path);
  @override
  Future<String> read(String path) {
    logReads.add(path);
    return inner.read(path);
  }

  @override
  Future<String> preview(ServerFile file, {bool Function()? isCurrent}) async {
    previews.add(file.path);
    final text = await (inner as ServerPreviewSession)
        .preview(file, isCurrent: isCurrent);
    displayed.add(text);
    return text;
  }

  @override
  void send(String line) {
    commands.add(line);
    inner.send(line);
  }

  @override
  void interrupt() {
    commands.add('interrupt');
    inner.interrupt();
  }

  @override
  void close() => inner.close();
}

class _Transport extends ServerTransport {
  final sessions = <_ObservedSession>[];
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    if (host.host != '127.0.0.1') fail('仅限本次隔离回环账号');
    final inner =
        await super.open(host, auth, verify, cancellation: cancellation);
    expect(serverHasSftp(inner), isTrue);
    expect(serverHasTerminal(inner), isFalse);
    final session = _ObservedSession(inner);
    sessions.add(session);
    return session;
  }
}

/// Return only a user-selected path; no bytes or substitute preview result.
class _LocalPicker extends FilePicker {
  _LocalPicker(this.file);
  final File file;
  final selection = Completer<FilePickerResult?>();
  int picks = 0;

  @override
  Future<FilePickerResult?> pickFiles(
      {String? dialogTitle,
      String? initialDirectory,
      FileType type = FileType.any,
      List<String>? allowedExtensions,
      Function(FilePickerStatus)? onFileLoading,
      bool allowCompression = true,
      int compressionQuality = 30,
      bool allowMultiple = false,
      bool withData = false,
      bool withReadStream = false,
      bool lockParentWindow = false,
      bool readSequential = false}) {
    expect(dialogTitle, '选择本机对照文件');
    expect(allowMultiple, isFalse);
    expect(withData, isFalse);
    expect(withReadStream, isFalse);
    picks++;
    return selection.future;
  }

  void choose() => selection.complete(FilePickerResult([
        PlatformFile(
            name: file.uri.pathSegments.last,
            size: file.lengthSync(),
            path: file.path)
      ]));
}

Finder _id(String key) => find.byKey(ValueKey(key));

Future<void> _until(
    WidgetTester tester, String step, bool Function() ready) async {
  final clock = Stopwatch()..start();
  while (!ready()) {
    if (clock.elapsed > const Duration(seconds: 25)) {
      fail('隔离文件对比等待$step超时');
    }
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 24));
    expect(tester.takeException(), isNull);
  }
}

Future<void> _press(WidgetTester tester, Finder finder) async {
  await Scrollable.ensureVisible(tester.element(finder), alignment: .5);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump(const Duration(milliseconds: 80));
}

bool _enabled(Widget widget) {
  if (widget is ListTile) return widget.enabled && widget.onTap != null;
  if (widget is ButtonStyleButton) return widget.onPressed != null;
  if (widget is IconButton) return widget.onPressed != null;
  return true;
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final render = Platform.environment['RELEASEDECK_CAPTURE_COMPARE'] == '1';
  if (render) setUpAll(loadFonts);
  testWidgets('远端文本差异真实回环 · 两侧脱敏、只读快照与同长秘密变化复查', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final home = Directory.systemTemp.createTempSync('rd-compare-live-');
    addTearDown(() => home.deleteSync(recursive: true));
    final left = File('${home.path}$_leftPath')..writeAsStringSync(_left);
    final right = File('${home.path}$_rightPath')..writeAsStringSync(_right);
    final stamp = DateTime.utc(2026, 12, 12, 10, 24);
    left.setLastModifiedSync(stamp);
    right.setLastModifiedSync(stamp);
    final leftBefore = left.statSync(), rightBefore = right.statSync();
    final leftBytes = left.readAsBytesSync(),
        rightBytes = right.readAsBytesSync();
    final events = File('${home.path}/events');

    final config = (await tester.runAsync(() async {
      final process = await Process.start(python!, [
        '-I',
        'test/server_capabilities_fixture.py',
        home.path,
        'files',
      ]);
      final errors = process.stderr.transform(utf8.decoder).join();
      addTearDown(() async {
        await process.stdin.close();
        final code = await process.exitCode.timeout(const Duration(seconds: 8),
            onTimeout: () {
          process.kill();
          return -1;
        });
        if (code != 0) fail(await errors);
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
    final host = ServerHost(
        id: 'c' * 32,
        name: '订单 API · 预发布配置',
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    final repository = ServerRepository(prefs);
    await repository.save([host]);
    await repository.trust(host.service.pinKey, config['fingerprint']);
    final transport = _Transport();
    addTearDown(() {
      for (final session in transport.sessions) {
        session.close();
      }
    });
    final copied = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add(call.arguments['text'] as String);
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    ThemeData? theme;
    if (render) {
      await tester.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
      await tester.pumpAndSettle();
      theme = tester.widget<MaterialApp>(find.byType(MaterialApp)).theme;
    }
    final screen = GlobalKey();
    await tester.pumpWidget(RepaintBoundary(
        key: screen,
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: theme,
            home: ServerWorkspace(store: store, transport: transport))));
    await tester.pumpAndSettle();
    expect(transport.sessions, isEmpty);
    expect(events.existsSync(), isFalse);
    await _press(tester, _id('server.connect'));
    await tester.pump(const Duration(milliseconds: 360));
    await tester.enterText(find.byType(TextField).last, config['password']);
    await _press(tester, find.text('连接'));
    final path = _id('server.path');
    await _until(tester, 'SFTP 文件界面',
        () => transport.sessions.isNotEmpty && path.evaluate().isNotEmpty);
    final session = transport.sessions.single;
    expect(session.previews, isEmpty);
    await Scrollable.ensureVisible(tester.element(path), alignment: .5);
    await tester.pump();
    await tester.enterText(path, '/');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    final menu = _id('server.entry-menu.$_leftPath');
    await _until(tester, '本次目录快照', () => menu.evaluate().isNotEmpty);
    await _press(tester, menu);
    await tester.pumpAndSettle();
    await _press(tester, find.text('对比文本'));
    final candidate = _id('server.compare.other.$_rightPath');
    await _until(tester, '同目录候选', () => candidate.evaluate().isNotEmpty);
    await Scrollable.ensureVisible(tester.element(candidate), alignment: .5);
    await tester.pump();
    await _until(tester, '候选可选择', () => _enabled(tester.widget(candidate)));
    await _press(tester, candidate);
    final result = _id('server.compare.result');
    await _until(tester, '两侧快照复核结果', () => result.evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await _press(tester, _id('server.compare.all'));
    await tester.pumpAndSettle();
    expect(session.previews, [
      _leftPath,
      _rightPath,
      _leftPath,
      _rightPath,
    ]);
    expect(session.displayed, hasLength(4));
    for (final (i, text) in session.displayed.indexed) {
      expect(text, contains(i.isEven ? 'port = 8080' : 'port = 8081'));
      expect(text, contains('[REDACTED]'));
      expect(text, isNot(contains('CANARY')));
    }
    Finder value(String text) =>
        find.descendant(of: result, matching: find.text(text));
    for (final pair in [
      ('version = v2.8.0', 'version = v2.8.1'),
      ('port = 8080', 'port = 8081'),
      ('request_timeout_ms = 3000', 'request_timeout_ms = 5000'),
    ]) {
      expect(value(pair.$1), findsOneWidget);
      expect(value(pair.$2), findsOneWidget);
      expect(tester.widget<Text>(value(pair.$1)).data, pair.$1);
      expect(tester.widget<Text>(value(pair.$2)).data, pair.$2);
      expect(tester.getCenter(value(pair.$1)).dx,
          lessThan(tester.getCenter(value(pair.$2)).dx),
          reason: '主文件始终在左，所选对照文件始终在右');
    }
    expect(find.textContaining('CANARY', findRichText: true), findsNothing);
    expect(
        find.descendant(
            of: result, matching: find.textContaining('[REDACTED]')),
        findsWidgets);
    expect(left.readAsBytesSync(), leftBytes);
    expect(right.readAsBytesSync(), rightBytes);
    expect(left.statSync().modified, leftBefore.modified);
    expect(right.statSync().modified, rightBefore.modified);
    expect(left.statSync().mode, leftBefore.mode);
    expect(right.statSync().mode, rightBefore.mode);
    expect(session.logReads, isEmpty);
    expect(session.commands, isEmpty);
    expect(events.readAsLinesSync(), ['connect', 'password', 'sftp']);
    expect(copied, isEmpty);
    if (render) await capture(tester, screen, 'compare-live');

    // Preserve size, mtime, mode and even the complete redacted display.
    // Recheck must use the raw SFTP snapshot digest rather than those values.
    final changed =
        _right.replaceFirst('RIGHT-CANARY-0001', 'RIGHT-CANARY-0002');
    expect(utf8.encode(changed).length, rightBytes.length);
    expect(serverPreviewDisplay(changed), serverPreviewDisplay(_right));
    right.writeAsStringSync(changed, flush: true);
    right.setLastModifiedSync(rightBefore.modified);
    expect(right.lengthSync(), rightBytes.length);
    expect(right.statSync().modified, rightBefore.modified);
    expect(right.statSync().mode, rightBefore.mode);
    await _press(tester, _id('server.compare.recheck'));
    final error = _id('server.compare.error');
    await _until(tester, '变化后撤下旧差异', () => error.evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(result, findsNothing);
    expect(session.previews, [
      _leftPath,
      _rightPath,
      _leftPath,
      _rightPath,
      _leftPath,
      _rightPath,
    ]);
    expect(find.textContaining('CANARY', findRichText: true), findsNothing);
    expect(left.readAsBytesSync(), leftBytes);
    expect(right.readAsStringSync(), changed);
    expect(right.statSync().modified, rightBefore.modified);
    expect(session.logReads, isEmpty);
    expect(session.commands, isEmpty);
    expect(copied, isEmpty);
    expect(events.readAsLinesSync(), ['connect', 'password', 'sftp']);
    final persisted = prefs.getKeys().map(prefs.get).join();
    expect(persisted, isNot(contains(config['password'] as String)));
    expect(persisted, isNot(contains('CANARY')));

    // Native local-file comparison is exposed on Windows and Linux. Keep the
    // chosen file outside the SFTP chroot, so a remote read cannot substitute it.
    if (Platform.isWindows || Platform.isLinux) {
      final localHome =
          Directory.systemTemp.createTempSync('rd-compare-workstation-');
      addTearDown(() => localHome.deleteSync(recursive: true));
      expect(localHome.path, isNot(startsWith(home.path)));
      final local =
          File('${localHome.path}${Platform.pathSeparator}workstation.ini');
      final localText = _right
          .replaceFirst('version = v2.8.1', 'version = v2.8.2')
          .replaceFirst('port = 8081', 'port = 8181')
          .replaceAll('RIGHT', 'LOCAL');
      local.writeAsStringSync(localText, flush: true);
      local.setLastModifiedSync(stamp);
      final localBefore = local.statSync();
      final localBytes = local.readAsBytesSync();
      final originalPicker = FilePicker.platform;
      final picker = _LocalPicker(local);
      FilePicker.platform = picker;
      addTearDown(() => FilePicker.platform = originalPicker);
      addTearDown(() => tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.resumed));

      await _press(tester, _id('server.compare.choose'));
      await tester.pumpAndSettle();
      expect(error, findsNothing);
      expect(result, findsNothing);
      expect(picker.picks, 0);
      final beforeLocal = List<String>.of(session.previews);
      await _press(tester, _id('server.compare.local'));
      await _until(tester, '显式本机文件选择', () => picker.picks == 1);
      expect(session.previews, beforeLocal);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(ServerCompareDialog), findsOneWidget);
      expect(result, findsNothing);
      expect(session.previews, beforeLocal);
      // A native picker may finish just before the resumed event arrives.
      picker.choose();
      await tester.pump(const Duration(milliseconds: 24));
      expect(result, findsNothing);
      expect(session.previews, beforeLocal);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _until(tester, '授权恢复后的本机与远端复核', () => result.evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      await _press(tester, _id('server.compare.all'));
      await tester.pumpAndSettle();

      // The two real remote reads surround the actual local-file reads in
      // CompareSelection (A / local / A / local); no preview or Go mock is used.
      expect(session.previews, [...beforeLocal, _leftPath, _leftPath]);
      expect(picker.picks, 1);
      expect(error, findsNothing);
      for (final pair in [
        ('version = v2.8.0', 'version = v2.8.2'),
        ('port = 8080', 'port = 8181'),
        ('request_timeout_ms = 3000', 'request_timeout_ms = 5000'),
      ]) {
        expect(value(pair.$1), findsOneWidget);
        expect(value(pair.$2), findsOneWidget);
        expect(tester.widget<Text>(value(pair.$1)).data, pair.$1);
        expect(tester.widget<Text>(value(pair.$2)).data, pair.$2);
        expect(tester.getCenter(value(pair.$1)).dx,
            lessThan(tester.getCenter(value(pair.$2)).dx));
      }
      expect(find.descendant(of: result, matching: find.text('port = 8081')),
          findsNothing);
      expect(find.textContaining('CANARY', findRichText: true), findsNothing);
      expect(
          find.descendant(
              of: result, matching: find.textContaining('[REDACTED]')),
          findsWidgets);
      expect(left.readAsBytesSync(), leftBytes);
      expect(right.readAsStringSync(), changed);
      expect(local.readAsBytesSync(), localBytes);
      expect(left.statSync().modified, leftBefore.modified);
      expect(right.statSync().modified, rightBefore.modified);
      expect(local.statSync().modified, localBefore.modified);
      expect(local.statSync().mode, localBefore.mode);
      expect(session.logReads, isEmpty);
      expect(session.commands, isEmpty);
      expect(copied, isEmpty);
      expect(events.readAsLinesSync(), ['connect', 'password', 'sftp']);
      final localPersisted = prefs.getKeys().map(prefs.get).join();
      expect(localPersisted, isNot(contains(local.path)));
      expect(localPersisted, isNot(contains(localHome.path)));
      expect(localPersisted, isNot(contains(config['password'] as String)));
      expect(localPersisted, isNot(contains('CANARY')));
      if (render) await capture(tester, screen, 'compare-local-live');

      final afterLocal = List<String>.of(session.previews);
      final comparison =
          ModalRoute.of(tester.element(find.byType(ServerCompareDialog)))!;
      expect(comparison.isCurrent, isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      // Flutter suspends frame delivery while paused. Check route detachment
      // synchronously and inspect the widget tree on the first resumed frame.
      expect(comparison.isActive, isFalse);
      expect(session.previews, afterLocal);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.byType(ServerCompareDialog), findsNothing);
      expect(result, findsNothing);
      expect(find.text('port = 8181'), findsNothing);
      await tester.pumpAndSettle();
      expect(find.byType(ServerCompareDialog), findsNothing);
      expect(result, findsNothing);
      expect(session.previews, afterLocal);
      expect(local.readAsBytesSync(), localBytes);
      expect(left.readAsBytesSync(), leftBytes);
      expect(right.readAsStringSync(), changed);
      expect(copied, isEmpty);
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  }, skip: python == null, timeout: const Timeout(Duration(minutes: 2)));
}
