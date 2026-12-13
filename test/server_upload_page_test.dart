import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/server_upload.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_entries.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _root = '/srv/orders/inbox';
const _items = ['orders-2.4.1.jar', 'routes.yaml', '交接说明.txt'];
const _sizes = [8192, 1024, 256];

class _Picker extends FilePicker {
  _Picker(this.files);
  final List<File> files;
  int picks = 0;
  Completer<void>? hold;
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
      bool readSequential = false}) async {
    expect(allowMultiple, isTrue);
    expect(withData, isFalse);
    expect(withReadStream, isFalse);
    expect(allowCompression, isFalse);
    picks++;
    await hold?.future;
    return FilePickerResult([
      for (final file in files)
        PlatformFile(
            name: file.uri.pathSegments.last,
            size: file.lengthSync(),
            path: file.path)
    ]);
  }
}

class _Session
    implements ServerSession, ServerUploadSession, ServerFileSession {
  final events = StreamController<String>();
  final end = Completer<void>();
  final writes = <String>[];
  int listings = 0, checks = 0;
  bool conflict = true, uncertain = false;
  Completer<void>? hold;
  ServerTransferCancel? lastCancel;
  @override
  Stream<String> get output => events.stream;
  @override
  Future<void> get done => end.future;
  @override
  Future<ServerDirectory> list(String path) async {
    listings++;
    return const ServerDirectory(_root,
        [ServerFile(name: 'readme.md', path: '$_root/readme.md', size: 48)]);
  }

  @override
  Future<ServerEntrySnapshot> inspectUploadDirectory(
      String directory, List<String> names,
      {required ServerTransferCancel cancel}) async {
    checks++;
    expect(directory, _root);
    expect(names, _items);
    return const ServerEntrySnapshot(
        path: _root, directory: true, mode: 16877, uid: 1, gid: 2);
  }

  @override
  Future<ServerTransferResult> uploadVerified(
      ServerUploadSource source, ServerEntrySnapshot directory,
      {required ServerTransferCancel cancel,
      ServerTransferProgress? onProgress}) async {
    expect(directory.path, _root);
    expect(directory.uid, 1);
    expect(source.sha256,
        sha256.convert(source.file.readAsBytesSync()).toString());
    writes.add(source.name);
    lastCancel = cancel;
    onProgress?.call(128, source.stat.size, '上传');
    final wait = hold;
    hold = null;
    if (wait != null) await wait.future;
    if (cancel.cancelled) {
      throw const ServerTransferFailure('已取消。', cancelled: true);
    }
    if (uncertain) throw const ServerTransferFailure('请核实目标。', uncertain: true);
    if (conflict && source.name == _items[1]) {
      throw const ServerTransferFailure('目标已存在，禁止覆盖。');
    }
    if (!await cancel.beforeSave!()) throw const ServerTransferFailure('授权已变。');
    return ServerTransferResult(
        path: '$_root/${source.name}',
        size: source.stat.size,
        sha256: source.sha256);
  }

  @override
  Future<ServerTransferResult> download(String source, File destination,
          {required ServerTransferCancel cancel,
          ServerEntrySnapshot? expected,
          ServerTransferProgress? onProgress}) async =>
      fail('不应下载');
  @override
  Future<ServerTransferResult> upload(File local, String destination,
          {required ServerTransferCancel cancel,
          ServerTransferProgress? onProgress}) async =>
      fail('不应上传');
  @override
  Future<String> read(String path) async => fail('不应预读');
  @override
  void send(String line) => fail('不应执行命令');
  @override
  void interrupt() => fail('不应发送输入');
  @override
  void close() {
    if (!end.isCompleted) end.complete();
    unawaited(events.close());
  }
}

class _Transport extends ServerTransport {
  final session = _Session();
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    expect(await verify('pin'), isTrue);
    return session;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_SFTP_UPLOAD'] == '1';
  if (render) setUpAll(loadFonts);
  late _Picker picker;
  late ServerRepository repo;
  late FilePicker original;
  setUp(() {
    original = FilePicker.platform;

    final root = Directory.systemTemp.createTempSync('rd-up-');
    addTearDown(() => root.deleteSync(recursive: true));
    final dir = root.resolveSymbolicLinksSync();
    picker = _Picker([
      for (var i = 0; i < _items.length; i++)
        File('$dir/${_items[i]}')
          ..writeAsBytesSync(List.filled(_sizes[i], i + 1)),
    ]);
    FilePicker.platform = picker;
  });
  tearDown(() => FilePicker.platform = original);
  Finder id(String key) => find.byKey(ValueKey(key));
  Future<void> tap(WidgetTester t, Finder f) async {
    if (f.evaluate().isEmpty) {
      await t.scrollUntilVisible(f, 150,
          scrollable: find
              .byWidgetPredicate((w) =>
                  w is Scrollable && w.axisDirection == AxisDirection.down)
              .first);
    }
    await Scrollable.ensureVisible(t.element(f), alignment: .5);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  Future<_Session> open(WidgetTester t,
      {GlobalKey? screen, bool dark = false}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    repo = ServerRepository(prefs);
    await repo.save([
      ServerHost(id: 'a' * 32, name: '订单服务', host: 'orders.test', user: 'ops')
    ]);
    await repo.trust('orders.test:22', 'pin');
    final store = DeckStore(prefs);
    final transport = _Transport();
    await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
    await t.pumpAndSettle();
    final app = t.widget<MaterialApp>(find.byType(MaterialApp));
    await t.pumpWidget(RepaintBoundary(
        key: screen,
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: dark ? app.darkTheme : app.theme,
            home: ServerWorkspace(store: store, transport: transport))));
    await t.pumpAndSettle();
    await t.tap(id('server.connect'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    await t.enterText(find.byType(TextField).last, 'test-only');
    await t.tap(find.text('连接'));
    await t.pumpAndSettle();
    await tap(t, find.text('文件'));

    return transport.session;
  }

  Future<void> until(WidgetTester t, Finder f) async {
    final sw = Stopwatch()..start();
    while (f.evaluate().isEmpty) {
      if (sw.elapsed.inSeconds > 18) {
        fail(
            "未等到 $f。当前文本 ${t.widgetList<Text>(find.byType(Text)).map((x) => x.data).join('，')}");
      }
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 18)));
      await t.pump(const Duration(milliseconds: 25));
      expect(t.takeException(), isNull);
    }
    await t.pumpAndSettle();
  }

  Future<void> prepare(WidgetTester t) async {
    await tap(t, id('server.uploadBatch'));
    await until(t, id('upload.start'));
  }

  for (final phone in [false, true]) {
    final name = phone ? 'phone' : 'desktop';
    testWidgets('批量上传样图 $name 一次选文件，本机摘要逐项可查，确认后遇错停止、只重试剩余项', (t) async {
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final screen = GlobalKey();
      final session = await open(t, screen: screen, dark: phone);
      await prepare(t);
      expect(picker.picks, 1);
      expect(session.checks, 1);
      expect(session.writes, isEmpty);
      expect(find.text('将上传 3 项 · 9472 B'), findsOneWidget);
      expect(find.text('ops@orders.test:22'), findsWidgets);
      expect(find.text(_root), findsWidgets);
      for (final file in picker.files) {
        expect(find.text(file.uri.pathSegments.last), findsOneWidget);
        expect(find.text('SHA-256  ${sha256.convert(file.readAsBytesSync())}'),
            findsOneWidget);
      }
      if (render) await capture(t, screen, 'server-upload-$name');
      await tap(t, id('upload.file.${_items.first}'));
      expect(find.textContaining(picker.files.first.path), findsOneWidget);
      expect(session.writes, isEmpty);
      await tap(t, id('upload.start'));
      await until(t, id('upload.retry'));
      expect(session.writes, _items.take(2).toList());
      for (final label in ['已上传', '失败', '未开始']) {
        expect(find.text(label), findsOneWidget);
      }
      expect(find.textContaining('禁止覆盖'), findsOneWidget);
      session.conflict = false;
      await tap(t, id('upload.retry'));
      expect(find.text('将上传 2 项 · 1280 B'), findsOneWidget);
      expect(find.text(_items.first), findsNothing);
      expect(session.writes, hasLength(2));
      await tap(t, id('upload.start'));
      await until(t, find.text('已上传 3 / 3 项'));
      expect(id('upload.retry'), findsNothing);
      expect(session.writes, [_items[0], _items[1], _items[1], _items[2]]);
      expect(picker.picks, 1);
      await tap(t, id('upload.close'));
      expect(session.listings, 2);
      expect(repo.preferences.getKeys().map(repo.preferences.get).join(),
          isNot(contains('rd-up-')));
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('预检后撤销信任或更改本机内容都不发出文件', (t) async {
    final session = await open(t);
    await prepare(t);
    picker.files.first.writeAsBytesSync(List.filled(_sizes.first, 8));
    await tap(t, id('upload.start'));
    await until(t, id('upload.retry'));
    expect(session.writes, isEmpty);
    expect(find.textContaining('与已确认清单不符'), findsOneWidget);
    await tap(t, id('upload.close'));
    await prepare(t);
    final confirm = t.widget<FilledButton>(id('upload.start')).onPressed!;
    final checks = session.checks, listings = session.listings;
    await repo.forget('orders.test:22');
    expect(session.end.isCompleted, isTrue);
    // 即使确认点击已排队，撤权也应在派发前生效。
    confirm();
    await until(t, find.textContaining('授权已变化'));
    expect(session.checks, checks);
    expect(session.listings, listings);
    expect(session.writes, isEmpty);
    expect(id('upload.start'), findsNothing);
    expect(id('upload.retry'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('明确取消等待收尾，再确认时待核实项永不重发', (t) async {
    final session = await open(t);
    await prepare(t);
    final hold = session.hold = Completer<void>();
    await tap(t, id('upload.start'));
    await until(t, find.textContaining('128 / 8192 B'));
    await tap(t, id('upload.cancel'));
    expect(session.lastCancel?.cancelled, isTrue);
    expect(id('upload.retry'), findsNothing);
    hold.complete();
    await until(t, id('upload.retry'));
    expect(find.text('已取消'), findsOneWidget);
    session.uncertain = true;
    await tap(t, id('upload.retry'));
    await tap(t, id('upload.start'));
    await until(t, find.text('待核实'));
    session.uncertain = session.conflict = false;
    await tap(t, id('upload.retry'));
    expect(find.text(_items.first), findsNothing);
    await tap(t, id('upload.start'));
    await until(t, find.text('已上传 2 / 3 项 · 1 项待核实'));
    expect(session.writes, [_items[0], _items[0], _items[1], _items[2]]);
    expect(id('upload.retry'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('目录输入变化与断线后迟到的文件选择结果都无法写入', (t) async {
    final session = await open(t);
    final path = id('server.path');
    await t.ensureVisible(path);
    await t.enterText(path, '/other');
    await tap(t, id('server.uploadBatch'));
    expect(picker.picks, 0);
    await t.enterText(path, _root);
    picker.hold = Completer<void>();
    await tap(t, id('server.uploadBatch'));
    expect(picker.picks, 1);
    session.close();
    await t.pumpAndSettle();
    picker.hold!.complete();
    await t.pumpAndSettle();
    expect(find.textContaining('原会话已结束'), findsOneWidget);
    expect(id('upload.start'), findsNothing);
    expect(session.checks, 0);
    expect(session.writes, isEmpty);
    await tap(t, id('upload.close'));
    expect(find.text('重新连接'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
  test('文件数量、路径、大小写冲突和空文件预检拒绝，未经确认不访问目标', () async {
    final session = _Session();
    addTearDown(session.close);
    final base = picker.files.first;
    final other =
        File('${base.parent.path}/${base.uri.pathSegments.last.toUpperCase()}')
          ..writeAsBytesSync([1]);
    final empty = File('${base.parent.path}/empty')..createSync();
    Future<ServerUploadBatch> prepare(List<File> files,
            [String directory = _root]) =>
        ServerUploadBatch.prepare(
            session: session,
            directory: directory,
            files: files,
            cancel: ServerTransferCancel());
    final rejected = throwsA(isA<ServerTransferFailure>());
    await expectLater(prepare([]), rejected);
    await expectLater(prepare(List.filled(65, base)), rejected);
    await expectLater(prepare([base, other]), rejected);
    await expectLater(prepare([empty]), rejected);
    await expectLater(prepare([File(base.parent.path)]), rejected);
    await expectLater(prepare([base], '/srv/../inbox'), rejected);
    await expectLater(prepare([base], 'srv/inbox'), rejected);
    expect(session.checks, 0);
    expect(session.writes, isEmpty);
  });
}
