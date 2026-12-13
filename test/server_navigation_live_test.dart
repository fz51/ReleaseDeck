// Real authenticated SFTP, exclusively inside a temporary loopback chroot.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:crypto/crypto.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _folder = '/srv/orders/releases/v2';
const _file = 'release-notes.txt';
const _remoteFile = '$_folder/$_file';

class _Transport extends ServerTransport {
  final sessions = <ServerSession>[];
  int verifications = 0;

  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(host.host, '127.0.0.1', reason: '仅允许本次临时回环服务');
    final session = await super.open(host, auth, (pin) async {
      verifications++;
      return verify(pin);
    }, cancellation: cancellation);
    expect(serverHasSftp(session), isTrue);
    expect(serverHasTerminal(session), isFalse);
    sessions.add(session);
    return session;
  }
}

Finder _id(String key) => find.byKey(ValueKey(key));

Future<void> _until(WidgetTester t, String step, bool Function() ready) async {
  final clock = Stopwatch()..start();
  while (!ready()) {
    if (clock.elapsed > const Duration(seconds: 25)) {
      fail('真实隔离目录导航等待$step超时');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 24));
    expect(t.takeException(), isNull);
  }
}

Future<void> _reveal(WidgetTester t, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    await t.scrollUntilVisible(finder, 160,
        scrollable: find.byType(Scrollable).first);
  }
  await Scrollable.ensureVisible(t.element(finder), alignment: .4);
  await t.pump();
}

Future<void> _tap(WidgetTester t, Finder finder) async {
  await _reveal(t, finder);
  await t.tap(finder);
  await t.pump(const Duration(milliseconds: 80));
}

String _path(WidgetTester t) =>
    t.widget<TextField>(_id('server.path')).controller!.text;

/// Exclude access times: a read may update atime. Include ctime so writing and
/// then restoring bytes/mtime or permissions cannot silently pass this proof.
Map<String, Object?> _tree(Directory root) {
  final entries = <FileSystemEntity>[
    root,
    ...root.listSync(recursive: true, followLinks: false)
  ]..sort((a, b) => a.path.compareTo(b.path));
  return {
    for (final entry in entries)
      entry.path == root.path
          ? '.'
          : entry.path.substring(root.path.length + 1): _entry(entry)
  };
}

Map<String, Object?> _entry(FileSystemEntity entry) {
  final type = FileSystemEntity.typeSync(entry.path, followLinks: false);
  if (type != FileSystemEntityType.file &&
      type != FileSystemEntityType.directory) {
    return {'kind': type.toString()};
  }
  final stat = entry.statSync();
  return {
    'kind': type.toString(),
    'mode': stat.mode,
    'modified': stat.modified.microsecondsSinceEpoch,
    'changed': stat.changed.microsecondsSinceEpoch,
    if (type == FileSystemEntityType.file) ...{
      'size': stat.size,
      'sha256': sha256.convert(File(entry.path).readAsBytesSync()).toString()
    }
  };
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final render = Platform.environment['RELEASEDECK_CAPTURE_NAVIGATION'] == '1';
  if (render) setUpAll(loadFonts);
  testWidgets('目录导航真实回环 · 右键路径复制、面包屑、键盘历史与显式刷新', (t) async {
    t.view.physicalSize = const Size(1440, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final home = Directory.systemTemp.createTempSync('rd-navigation-live-');
    addTearDown(() => home.deleteSync(recursive: true));
    final folder = Directory('${home.path}$_folder')
      ..createSync(recursive: true);
    File('${folder.path}/$_file').writeAsStringSync(
        'Release v2.4.1\nService: orders-api\nSource: isolated acceptance fixture\n');
    File('${folder.path}/deploy-report.txt').writeAsStringSync(
        'HTTP readiness: passed\nArtifact SHA-256: verified\nNo database changes\n');
    File('${folder.path}/orders-api.jar')
        .writeAsBytesSync(List<int>.generate(64 * 1024, (i) => i % 251));
    File('${home.path}/srv/orders/README.txt')
        .writeAsStringSync('Isolated file navigation sample.\n');
    final root = Directory('${home.path}/srv');
    final original = _tree(root);
    final events = File('${home.path}/events');
    final config = (await t.runAsync(() async {
      final process = await Process.start(python!,
          ['-I', 'test/server_capabilities_fixture.py', home.path, 'files']);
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
    await store.savePreferences(
        const Preferences(autoCheck: false, theme: ThemeMode.light));
    final host = ServerHost(
        id: 'e' * 32,
        name: '演示服务器 · 文件导航',
        host: '127.0.0.1',
        user: 'test',
        port: config['port']);
    final repository = ServerRepository(prefs);
    await repository.save([host]);
    await repository.trust(host.service.pinKey, config['fingerprint']);
    expect(store.load().projects, isEmpty);
    final transport = _Transport();
    addTearDown(() {
      for (final session in transport.sessions) {
        session.close();
      }
    });

    final copied = <String>[];
    int clipboardReads = 0;
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add(call.arguments['text'] as String);
      } else if (call.method == 'Clipboard.getData') {
        clipboardReads++;
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    ThemeData? theme, darkTheme;
    if (render) {
      await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
      await t.pumpAndSettle();
      final app = t.widget<MaterialApp>(find.byType(MaterialApp));
      theme = app.theme;
      darkTheme = app.darkTheme;
    }
    final screen = GlobalKey();
    Widget workspace({bool dark = false}) => RepaintBoundary(
        key: screen,
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: dark ? darkTheme : theme,
            home: ServerWorkspace(store: store, transport: transport)));
    await t.pumpWidget(workspace());
    await t.pumpAndSettle();
    expect(transport.sessions, isEmpty);
    expect(events.existsSync(), isFalse);
    expect(copied, isEmpty);
    await _tap(t, _id('server.connect'));
    await t.pump(const Duration(milliseconds: 360));
    await t.enterText(find.byType(TextField).last, config['password']);
    await _tap(t, find.text('连接'));
    await _until(
        t,
        '独立 SFTP 文件页面',
        () =>
            transport.sessions.length == 1 &&
            _id('server.path').evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(_id('server.file.$_remoteFile'), findsNothing);
    expect(events.readAsLinesSync(), ['connect', 'password', 'sftp']);
    expect(transport.verifications, 1);
    expect(store.load().projects, isEmpty);

    await _reveal(t, _id('server.path'));
    await t.enterText(_id('server.path'), _folder);
    await t.testTextInput.receiveAction(TextInputAction.done);
    final row = _id('server.file.$_remoteFile');
    await _until(t, '已读取的四层目录', () => row.evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(_path(t), _folder);
    expect(_id('server.crumb.0'), findsOneWidget);
    expect(_id('server.crumb.1'), findsOneWidget);
    expect(_tree(root), original);

    // Use a real secondary mouse button on the row, not its overflow button.
    await _reveal(t, row);
    final mouse = await t.startGesture(t.getCenter(row),
        kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await mouse.up();
    await t.pumpAndSettle();
    final copyPath = find.text('复制完整路径');
    expect(copyPath, findsOneWidget);
    expect(copied, isEmpty);
    expect(_tree(root), original);
    if (render) await capture(t, screen, 'navigation-live-menu');
    await _tap(t, copyPath);
    await _until(t, '显式复制完整远端路径', () => copied.length == 1);
    await t.pumpAndSettle();
    expect(copied, [_remoteFile]);
    expect(clipboardReads, 0);
    expect(_tree(root), original);

    await _tap(t, _id('server.crumb.1'));
    await _until(
        t,
        '首层目录面包屑',
        () =>
            _path(t) == '/srv' &&
            _id('server.file./srv/orders').evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(row, findsNothing);
    expect(copied, [_remoteFile]);
    await _tap(t, _id('server.path'));
    await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await _until(t, 'Alt+Left 返回原嵌套目录',
        () => _path(t) == _folder && row.evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(_tree(root), original);

    await _tap(t, _id('server.directory-forward'));
    await _until(
        t,
        '前进恢复首层目录',
        () =>
            _path(t) == '/srv' &&
            _id('server.file./srv/orders').evaluate().isNotEmpty);
    await _tap(t, _id('server.directory-back'));
    await _until(t, '后退恢复同一已认证目录',
        () => _path(t) == _folder && row.evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(_tree(root), original);

    // Only the test itself introduces this known local fixture file. The app
    // must not poll it into view until the user explicitly requests refresh.
    final probe = File('${folder.path}/refresh-proof.txt')
      ..writeAsStringSync('Created by the isolated test fixture before F5.\n');
    final refreshed = _tree(root);
    final probeRow = _id('server.file.$_folder/refresh-proof.txt');
    await t.pump(const Duration(seconds: 2));
    expect(probeRow, findsNothing);
    await _tap(t, _id('server.path'));
    await t.sendKeyEvent(LogicalKeyboardKey.f5);
    await _until(t, 'F5 实际重新读取 SFTP 目录', () => probeRow.evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(_path(t), _folder);
    expect(row, findsOneWidget);
    expect(probe.readAsStringSync(),
        'Created by the isolated test fixture before F5.\n');
    expect(_tree(root), refreshed);
    expect(copied, [_remoteFile]);
    expect(clipboardReads, 0);
    expect(transport.sessions, hasLength(1));
    expect(transport.verifications, 1);
    expect(events.readAsLinesSync(), ['connect', 'password', 'sftp']);
    expect(
        home
            .listSync()
            .map((e) => e.uri.pathSegments.where((p) => p.isNotEmpty).last)
            .toSet(),
        {'srv', 'events', 'test.log'});
    expect(store.load().projects, isEmpty);
    expect(store.projectRecords, isEmpty);
    expect(store.load().receipts, isEmpty);
    final persisted = prefs.getKeys().map(prefs.get).join();
    expect(persisted.contains(config['password'] as String), isFalse,
        reason: '临时认证材料不可保存到本机偏好');
    expect(persisted.contains(home.path), isFalse);
    await _reveal(t, _id('server.crumb.1'));
    await t.pumpAndSettle();
    expect(_id('server.table-header'), findsOneWidget);
    if (render) await capture(t, screen, 'navigation-live-path');
    for (final (size, dpr, layout) in const [
      (Size(1280, 720), 1.0, 'compact'),
      (Size(1920, 1080), 1.5, 'scaled'),
      (Size(780, 1688), 2.0, 'phone'),
    ]) {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = dpr;
      await t.pumpWidget(workspace(dark: layout != 'scaled'));
      await t.pumpAndSettle();
      await _reveal(t, _id('server.path'));
      expect(_path(t), _folder);
      expect(_id('server.table-header'),
          layout == 'phone' ? findsNothing : findsOneWidget);
      expect(t.takeException(), isNull);
      if (render) await capture(t, screen, 'navigation-live-$layout');
      if (layout == 'phone') {
        await _tap(t, _id('server.toggle-file-tools'));
        await t.pumpAndSettle();
        expect(_id('server.path'), findsNothing);
        expect(_id('server.file-filter'), findsOneWidget);
        expect(_id('server.refresh-directory'), findsOneWidget);
        await _reveal(t, _id('server.crumb.0'));
        expect(row, findsOneWidget);
        if (render) await capture(t, screen, 'navigation-live-files');
        await _tap(t, _id('server.toggle-file-tools'));
        await t.pumpAndSettle();
        expect(_path(t), _folder);
      }
    }
    expect(transport.sessions, hasLength(1));
    expect(events.readAsLinesSync(), ['connect', 'password', 'sftp']);
    expect(_tree(root), refreshed);
    stdout.writeln(jsonEncode({
      'serverNavigationLive': true,
      'projectRequired': false,
      'copiedRemotePath': _remoteFile,
      'breadcrumbPath': '/srv',
      'keyboardBackPath': _folder,
      'forwardAndBack': true,
      'f5ObservedNewFile': true,
      'remoteTreeUnchanged': true,
      'fixtureAddedOnlyRefreshProbe': true,
      'clipboardWrites': copied.length,
      'clipboardReads': clipboardReads,
      'sshAuthentications': 1,
      'sftpConnections': transport.sessions.length,
      'fixtureEvents': events.readAsLinesSync(),
    }));
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
  }, skip: python == null, timeout: const Timeout(Duration(minutes: 2)));
}
