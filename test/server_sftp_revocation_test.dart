// Native SFTP-only handshake, then a deliberately delayed real listing.
// Every connection is to the existing temporary 127.0.0.1 fixture.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _approved = '/approved/approved.txt';
const _late = '/delayed/revoked-listing.txt';

class _DelayedSession implements ServerSession, ServerCapabilities {
  _DelayedSession(this.inner);
  final ServerSession inner;
  final lists = <String>[], reads = <String>[], commands = <String>[];
  final captured = Completer<void>(), release = Completer<void>();
  bool closed = false, delivered = false;

  @override
  bool get terminalAvailable => false;
  @override
  bool get sftpAvailable => !closed && serverHasSftp(inner);
  @override
  Stream<String> get output => inner.output;
  @override
  Future<void> get done => inner.done;

  @override
  Future<ServerDirectory> list(String path) async {
    lists.add(path);
    final result = await inner.list(path);
    if (path == '/delayed' && !captured.isCompleted) {
      captured.complete();
      // A close does not magically retract an already received response.
      // The page must reject this result using its session/authorization scope.
      await release.future;
      delivered = true;
    }
    return result;
  }

  @override
  Future<String> read(String path) {
    reads.add(path);
    return inner.read(path);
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
  void close() {
    if (closed) return;
    closed = true;
    inner.close();
  }
}

class _Transport extends ServerTransport {
  final sessions = <_DelayedSession>[];
  int opens = 0;

  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(host.host, '127.0.0.1');
    opens++;
    final native =
        await super.open(host, auth, verify, cancellation: cancellation);
    expect(serverHasTerminal(native), isFalse,
        reason: '必须协商出真正没有 shell 的 SFTP-only 会话');
    expect(serverHasSftp(native), isTrue);
    final session = _DelayedSession(native);
    sessions.add(session);
    return session;
  }
}

Finder _id(String key) => find.byKey(ValueKey(key));

Future<void> _until(WidgetTester t, String stage, bool Function() ready) async {
  final clock = Stopwatch()..start();
  while (!ready()) {
    if (clock.elapsed > const Duration(seconds: 25)) {
      fail('SFTP-only 撤权回环等待$stage超时');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 24));
    expect(t.takeException(), isNull);
  }
}

Future<void> _tap(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder);
  await t.pump();
  await t.tap(finder);
  await t.pump(const Duration(milliseconds: 80));
}

Future<void> _visit(WidgetTester t, String path) async {
  final input = _id('server.path');
  await t.ensureVisible(input);
  await t.pump();
  await t.enterText(input, path);
  await t.testTextInput.receiveAction(TextInputAction.done);
  await t.pump();
}

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  for (final mode in [
    'forget-and-retrust',
    'remove-host',
    'change-user',
    'change-endpoint'
  ]) {
    testWidgets('独立 SFTP-only 真实回环 · $mode 撤下旧列表并拒绝迟到结果和F5', (t) async {
      t.view.physicalSize = const Size(1440, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final home = Directory.systemTemp.createTempSync('rd-sftp-revocation-');
      addTearDown(() => home.deleteSync(recursive: true));
      Directory('${home.path}/approved').createSync();
      Directory('${home.path}/delayed').createSync();
      final approved = File('${home.path}$_approved')
        ..writeAsStringSync('approved fixture contents\n');
      final delayed = File('${home.path}$_late')
        ..writeAsStringSync('delayed fixture contents\n');
      final before = [approved.readAsBytesSync(), delayed.readAsBytesSync()];
      final events = File('${home.path}/events');
      final config = (await t.runAsync(() async {
        final process = await Process.start(python!,
            ['-I', 'test/server_capabilities_fixture.py', home.path, 'files']);
        final errors = process.stderr.transform(utf8.decoder).join();
        addTearDown(() async {
          await process.stdin.close();
          final code = await process.exitCode
              .timeout(const Duration(seconds: 8), onTimeout: () {
            process.kill();
            return -1;
          });
          if (code != 0) fail(await errors);
        });
        return jsonDecode(await process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(seconds: 10))) as Json;
      }))!;
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = DeckStore(prefs);
      final host = ServerHost(
          id: 'd' * 32,
          name: '隔离 SFTP 撤权验收',
          host: '127.0.0.1',
          user: 'test',
          port: config['port']);
      final repository = ServerRepository(prefs);
      await repository.save([host]);
      await repository.trust(host.service.pinKey, config['fingerprint']);
      final transport = _Transport();
      addTearDown(() {
        for (final session in transport.sessions) {
          if (!session.release.isCompleted) session.release.complete();
          session.close();
        }
      });
      await t.pumpWidget(MaterialApp(
          home: ServerWorkspace(store: store, transport: transport)));
      await t.pumpAndSettle();
      expect(store.load().projects, isEmpty);
      expect(transport.opens, 0);
      await _tap(t, _id('server.connect'));
      await t.pump(const Duration(milliseconds: 360));
      await t.enterText(find.byType(TextField).last, config['password']);
      await _tap(t, find.text('连接'));
      await _until(
          t,
          '主动认证后的 SFTP 页面',
          () =>
              transport.sessions.length == 1 &&
              _id('server.path').evaluate().isNotEmpty);
      await t.pumpAndSettle();
      final session = transport.sessions.single;
      expect(session.terminalAvailable, isFalse);
      expect(session.sftpAvailable, isTrue);
      expect(session.lists, isEmpty);
      await _visit(t, '/approved');
      final approvedRow = _id('server.file.$_approved');
      final lateRow = _id('server.file.$_late');
      await _until(t, '授权时原始目录', () => approvedRow.evaluate().isNotEmpty);
      await t.pumpAndSettle();
      expect(approvedRow, findsOneWidget);
      await _visit(t, '/delayed');
      await _until(t, '真实列表已收到但尚未交付', () => session.captured.isCompleted);
      expect(session.delivered, isFalse);
      expect(session.lists, ['/approved', '/delayed']);
      expect(session.closed, isFalse);

      if (mode == 'forget-and-retrust') {
        await repository.forget(host.service.pinKey);
        await repository.trust(host.service.pinKey, config['fingerprint']);
      } else if (mode == 'remove-host') {
        await repository.save([]);
      } else {
        await repository.save([
          ServerHost(
              id: host.id,
              name: host.name,
              host: host.host,
              user: mode == 'change-user' ? 'other' : host.user,
              port: mode == 'change-endpoint'
                  ? (host.port == 65535 ? 65534 : host.port + 1)
                  : host.port)
        ]);
      }
      // An unpatched session still has a pending read and a progress indicator.
      // Sample the state without waiting for an animation that cannot settle.
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      final closedAtRevocation = session.closed;
      session.release.complete();
      await _until(t, '关闭后故意交付的旧响应', () => session.delivered);
      await t.pumpAndSettle();
      final disclosed = lateRow.evaluate().isNotEmpty;
      final oldStillVisible = approvedRow.evaluate().isNotEmpty;
      final callsBeforeKey = List<String>.of(session.lists);
      await t.sendKeyEvent(LogicalKeyboardKey.f5);
      await t.pump();
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump(const Duration(milliseconds: 100));
      final callsAfterKey = List<String>.of(session.lists);
      stdout.writeln(jsonEncode({
        'serverSftpRevocation': mode,
        'nativeSftpOnly': true,
        'closedAtRevocation': closedAtRevocation,
        'lateListingDisclosed': disclosed,
        'originalListingStillVisible': oldStillVisible,
        'f5StartedRead': callsAfterKey.length != callsBeforeKey.length,
        'authenticatedConnections': transport.opens
      }));
      expect(closedAtRevocation, isTrue,
          reason: '独立 SFTP-only 连接也必须在撤权或定义变更时立即关闭。');
      expect(disclosed, isFalse, reason: '已经收到的旧列表也不能在撤权后回填界面。');
      expect(oldStillVisible, isFalse);
      expect(callsAfterKey, callsBeforeKey);
      expect(session.lists, ['/approved', '/delayed']);
      expect(transport.opens, 1, reason: '不得自动认证到已改变的账号、端点或同指纹新信任代次。');
      expect(find.byWidgetPredicate((w) => w is TextField && w.obscureText),
          findsNothing);
      expect(session.reads, isEmpty);
      expect(session.commands, isEmpty);
      expect(events.readAsLinesSync(), ['connect', 'password', 'sftp']);
      expect(approved.readAsBytesSync(), before[0]);
      expect(delayed.readAsBytesSync(), before[1]);
      expect(store.load().receipts, isEmpty);
      expect(store.projectRecords, isEmpty);
      final persisted = prefs.getKeys().map(prefs.get).join();
      expect(persisted.contains(config['password'] as String), isFalse);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
      await t.sendKeyEvent(LogicalKeyboardKey.f5);
      await t.pump();
      expect(session.closed, isTrue);
      expect(session.lists, callsBeforeKey);
      expect(transport.opens, 1);
    }, skip: python == null, timeout: const Timeout(Duration(minutes: 2)));
  }
}
