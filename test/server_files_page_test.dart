import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/server_entries.dart';
import 'package:releasedeck/server_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Picker extends FilePicker {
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
          bool readSequential = false}) async =>
      FilePickerResult([
        PlatformFile(name: 'picked.bin', size: 10, path: '/tmp/picked.bin')
      ]);
  @override
  Future<String?> getDirectoryPath(
          {String? dialogTitle,
          bool lockParentWindow = false,
          String? initialDirectory}) async =>
      '/tmp/downloads';
}

class _FileSession implements ServerSession, ServerFileSession {
  final stream = StreamController<String>();
  final ended = Completer<void>();
  Completer<void> release = Completer<void>();
  ServerTransferCancel? active, downloadCancel;
  ServerEntrySnapshot? downloadExpected;
  String? uploadTarget, downloadSource, downloadTarget;
  bool closed = false;
  bool incorrectDownload = false;
  int uploads = 0, downloads = 0;
  @override
  Stream<String> get output => stream.stream;
  @override
  Future<void> get done => ended.future;
  @override
  Future<ServerDirectory> list(String path) async =>
      const ServerDirectory('/home/test', [
        ServerFile(
            name: 'app.log',
            path: '/home/test/app.log',
            size: 10,
            modified: 1700000000,
            mode: 0x81a4,
            uid: 1001,
            gid: 1002),
        ServerFile(name: 'config.txt', path: '/home/test/config.txt', size: 4),
      ]);
  @override
  Future<String> read(String path) async => 'alpha\nbeta\nerror';
  @override
  void send(String line) {}
  @override
  void interrupt() {}
  @override
  void close() {
    if (closed) return;
    closed = true;
    ended.complete();
    unawaited(stream.close());
  }

  @override
  Future<ServerTransferResult> upload(File source, String destination,
      {required ServerTransferCancel cancel,
      ServerTransferProgress? onProgress}) async {
    uploads++;
    uploadTarget = destination;
    active = cancel;
    onProgress?.call(4, 10, '上传');
    await release.future;
    if (cancel.cancelled) {
      throw const ServerTransferFailure('传输已取消。', cancelled: true);
    }
    return ServerTransferResult(path: destination, size: 10, sha256: 'a' * 64);
  }

  @override
  Future<ServerTransferResult> download(String source, File destination,
      {required ServerTransferCancel cancel,
      ServerEntrySnapshot? expected,
      ServerTransferProgress? onProgress}) async {
    downloads++;
    downloadSource = source;
    downloadTarget = destination.path;
    downloadExpected = expected;
    downloadCancel = cancel;
    final beforeSave = cancel.beforeSave;
    if (beforeSave != null && !await beforeSave()) {
      throw const ServerTransferFailure('保存前授权已失效。');
    }
    return ServerTransferResult(
        path: destination.path,
        size: 10,
        sha256: (incorrectDownload ? 'e' : 'b') * 64);
  }
}

class _Transport extends ServerTransport {
  var session = _FileSession();
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(await verify('known-pin'), isTrue);
    if (session.closed) session = _FileSession();
    return session;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FilePicker original;
  setUp(() {
    original = FilePicker.platform;
    FilePicker.platform = _Picker();
  });
  tearDown(() => FilePicker.platform = original);
  Future<_Transport> open(WidgetTester tester) async {
    const first = ServerHost(
        id: '11111111111111111111111111111111',
        name: '第一台',
        host: 'first.test',
        user: 'test');
    const second = ServerHost(
        id: '22222222222222222222222222222222',
        name: '第二台',
        host: 'second.test',
        user: 'test');
    SharedPreferences.setMockInitialValues({
      ServerRepository.hostKey: jsonEncode([first, second]),
      ServerRepository.pinKey: jsonEncode({'first.test:22': 'known-pin'})
    });
    final prefs = await SharedPreferences.getInstance();
    final transport = _Transport();
    await tester.pumpWidget(MaterialApp(
        home: ServerPage(store: DeckStore(prefs), transport: transport)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('server.connect')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, 'not-persisted');
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('文件'), 180,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('文件'));
    await tester.pumpAndSettle();
    return transport;
  }

  Future<void> upload(WidgetTester tester) async {
    await tester.scrollUntilVisible(
        find.byKey(const ValueKey('server.upload')), 180,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.byKey(const ValueKey('server.upload')));
    await tester.pumpAndSettle();
  }

  testWidgets('上传须确认目标，可取消并反馈进度；筛选和日志检索可用', (tester) async {
    final transport = await open(tester);
    final session = transport.session;
    try {
      await upload(tester);
      expect(find.text('确认上传文件'), findsOneWidget);
      expect(
          find.textContaining('test@first.test:22:/home/test',
              findRichText: true),
          findsOneWidget);
      expect(session.uploads, 0);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(session.uploads, 0);
      await upload(tester);
      await tester.enterText(
          find.byKey(const ValueKey('server.transfer-name')), '../escape');
      await tester.tap(find.byKey(const ValueKey('server.transfer-confirm')));
      await tester.pumpAndSettle();
      expect(session.uploads, 0);
      expect(find.textContaining('单一文件名'), findsOneWidget);
      await tester.enterText(
          find.byKey(const ValueKey('server.transfer-name')), 'new.bin');
      await tester.tap(find.byKey(const ValueKey('server.transfer-confirm')));
      await tester.pump();
      expect(session.uploadTarget, '/home/test/new.bin');
      await tester.scrollUntilVisible(
          find.byKey(const ValueKey('server.transfer-progress')), -100,
          scrollable: find.byType(Scrollable).first);
      await tester.pump();
      expect(
          tester
              .widget<Text>(
                  find.byKey(const ValueKey('server.transfer-progress')))
              .data,
          contains('4 / 10 B'));
      await tester
          .ensureVisible(find.byKey(const ValueKey('server.transfer-cancel')));
      await tester.tap(find.byKey(const ValueKey('server.transfer-cancel')));
      expect(session.active?.cancelled, isTrue);
      session.release.complete();
      await tester.pumpAndSettle();
      expect(find.text('传输已取消。', findRichText: true), findsOneWidget);
      await tester.scrollUntilVisible(
          find.byKey(const ValueKey('server.file-filter')), 150,
          scrollable: find.byType(Scrollable).first);
      await tester.enterText(
          find.byKey(const ValueKey('server.file-filter')), 'app');
      await tester.pumpAndSettle();
      expect(find.text('config.txt'), findsNothing);
      await tester.scrollUntilVisible(find.text('app.log'), 120,
          scrollable: find.byType(Scrollable).first);
      await tester.tap(find.text('app.log'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
          find.byKey(const ValueKey('server.log-filter')), 100,
          scrollable: find.byType(Scrollable).first);
      await tester.enterText(
          find.byKey(const ValueKey('server.log-filter')), 'beta');
      await tester.pumpAndSettle();
      expect(find.text('beta', findRichText: true), findsWidgets);
      expect(find.textContaining('alpha', findRichText: true), findsNothing);
    } finally {
      if (!session.release.isCompleted) {
        session.active?.cancel();
        session.release.complete();
      }
      await tester.pumpAndSettle();
    }
  });

  Future<void> download(WidgetTester tester) async {
    final button =
        find.byKey(const ValueKey('server.download./home/test/app.log'));
    await tester.scrollUntilVisible(button, 200,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(button);
    await tester.pumpAndSettle();
  }

  testWidgets('下载确认时切入后台后恢复，旧确认失效且不会派发', (t) async {
    final session = (await open(t)).session;
    await download(t);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    final button = find.byKey(const ValueKey('server.transfer-confirm'));
    if (button.evaluate().isNotEmpty) await t.tap(button);
    await t.pumpAndSettle();
    expect(session.downloads, 0);
    expect(find.byKey(const ValueKey('server.transfer-result')), findsNothing);
  }, skip: Platform.isMacOS);

  testWidgets('下载回执摘要与本次确认不一致，页面禁止显示成功', (t) async {
    final session = (await open(t)).session;
    session.incorrectDownload = true;
    await download(t);
    final field = find.byKey(const ValueKey('server.transfer-sha256'));
    await t.ensureVisible(field);
    await t.enterText(field, 'b' * 64);
    await t.tap(find.byKey(const ValueKey('server.transfer-confirm')));
    await t.pumpAndSettle();
    expect(session.downloads, 1);
    expect(find.byKey(const ValueKey('server.transfer-result')), findsNothing);
    expect(find.textContaining('传输未确认完成'), findsOneWidget);
    expect(find.textContaining('文件传输完成', findRichText: true), findsNothing);
  }, skip: Platform.isMacOS);

  testWidgets('单文件下载将预期摘要绑定至原条目，保存后显示实际目标和完整摘要', (tester) async {
    final session = (await open(tester)).session;
    await download(tester);
    await tester.enterText(
        find.byKey(const ValueKey('server.transfer-name')), 'checked.log');
    final digest = find.byKey(const ValueKey('server.transfer-sha256'));
    await tester.ensureVisible(digest);
    await tester.enterText(digest, 'B' * 64);
    expect(session.downloads, 0);
    await tester.tap(find.byKey(const ValueKey('server.transfer-confirm')));
    await tester.pumpAndSettle();

    final target = '/tmp/downloads${Platform.pathSeparator}checked.log';
    expect(session.downloads, 1);
    expect(session.downloadSource, '/home/test/app.log');
    expect(session.downloadTarget, target);
    final snapshot = session.downloadExpected!;
    expect(snapshot.path, '/home/test/app.log');
    expect(snapshot.directory, isFalse);
    expect(snapshot.size, 10);
    expect(snapshot.modified, 1700000000);
    expect(snapshot.mode, 0x81a4);
    expect(snapshot.uid, 1001);
    expect(snapshot.gid, 1002);
    expect(snapshot.sha256, 'b' * 64);
    expect(session.downloadCancel?.beforeSave, isNotNull);

    final result = find.byKey(const ValueKey('server.transfer-result'));
    await tester.scrollUntilVisible(result, -180,
        scrollable: find.byType(Scrollable).first);
    final notice = tester.widget<SelectableText>(result).data;
    expect(notice, contains('文件传输完成'));
    expect(notice, contains(target));
    expect(notice, contains('b' * 64));
  }, skip: Platform.isMacOS);

  testWidgets('单文件下载摘要含非十六进制字符时保留确认框，不派发下载', (tester) async {
    final session = (await open(tester)).session;
    await download(tester);
    final digest = find.byKey(const ValueKey('server.transfer-sha256'));
    await tester.ensureVisible(digest);
    await tester.enterText(digest, '${'b' * 63}g');
    await tester.tap(find.byKey(const ValueKey('server.transfer-confirm')));
    await tester.pumpAndSettle();
    expect(digest, findsOneWidget);
    expect(session.downloads, 0);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(session.downloads, 0);
  }, skip: Platform.isMacOS);

  testWidgets('目录输入已改变时不能从旧列表发起单文件下载', (tester) async {
    final session = (await open(tester)).session;
    final path = find.byKey(const ValueKey('server.path'));
    await tester.scrollUntilVisible(path, 150,
        scrollable: find.byType(Scrollable).first);
    await tester.enterText(path, '/other');
    await tester.pumpAndSettle();
    await download(tester);
    expect(find.byKey(const ValueKey('server.transfer-confirm')), findsNothing);
    expect(session.downloads, 0);
    final error = find.byKey(const ValueKey('server.error'));
    await tester.scrollUntilVisible(error, -180,
        scrollable: find.byType(Scrollable).first);
    expect(
        tester.widget<SelectableText>(error).data, '目录输入或文件列表已变化，请先读取目录再下载。');
  }, skip: Platform.isMacOS);

  testWidgets('下载先选本机目录并确认，不自动覆盖；切换等待传输取消清理', (tester) async {
    final transport = await open(tester);
    final session = transport.session;
    try {
      await download(tester);
      expect(session.downloadSource, isNull);
      expect(find.text('/tmp/downloads', findRichText: true), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('server.transfer-confirm')));
      await tester.pumpAndSettle();
      expect(session.downloadSource, '/home/test/app.log');
      expect(session.downloadTarget, '/tmp/downloads/app.log');
      await upload(tester);
      await tester.tap(find.byKey(const ValueKey('server.transfer-confirm')));
      await tester.pump();
      await tester.scrollUntilVisible(
          find.byKey(const ValueKey('server.host')), -250,
          scrollable: find.byType(Scrollable).first);
      await tester.tap(find.byKey(const ValueKey('server.host')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('第二台').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('断开并切换'));
      await tester.pump();
      expect(session.active?.cancelled, isTrue);
      expect(session.closed, isFalse);
      session.release.complete();
      await tester.pumpAndSettle();
      expect(session.closed, isTrue);
      expect(
          find.byKey(const ValueKey('server.transfer-progress')), findsNothing);
      expect(find.textContaining('test@second.test'), findsOneWidget);
    } finally {
      if (!session.release.isCompleted) {
        session.active?.cancel();
        session.release.complete();
      }
      await tester.pumpAndSettle();
    }
  });

  testWidgets('等待旧传输取消清理时远端已断开，清理完成不能再断开新会话', (tester) async {
    final transport = await open(tester);
    final old = transport.session;
    addTearDown(() {
      if (!old.release.isCompleted) old.release.complete();
    });
    await upload(tester);
    await tester.tap(find.byKey(const ValueKey('server.transfer-confirm')));
    await tester.pump();
    final button = find.byKey(const ValueKey('server.connect'));
    await tester.scrollUntilVisible(button, -250,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消传输并断开').last);
    await tester.pump();
    expect(old.active?.cancelled, isTrue);
    old.close();
    await tester.pumpAndSettle();
    expect(find.text('重新连接'), findsOneWidget);
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.enterText(find.byType(TextField).last, 'fresh');
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
    expect(transport.session, isNot(same(old)));
    old.release.complete();
    await tester.pumpAndSettle();
    expect(transport.session.closed, isFalse);
    expect(find.text('断开连接'), findsOneWidget);
    expect(
        find.byKey(const ValueKey('server.transfer-progress')), findsNothing);
  });
}
