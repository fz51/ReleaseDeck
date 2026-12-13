import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/server_batch.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_entries.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _root = '/srv/orders/reports';
const _items = [
  ServerFile(name: '01-运行摘要.txt', path: '$_root/01-运行摘要.txt', size: 8192),
  ServerFile(name: '02-请求记录.csv', path: '$_root/02-请求记录.csv', size: 65536),
  ServerFile(name: '03-值班交接.md', path: '$_root/03-值班交接.md', size: 4096),
  ServerFile(name: 'alias', path: '$_root/alias', link: true),
  ServerFile(name: 'sub', path: '$_root/sub', directory: true),
  ServerFile(name: 'pipe', path: '$_root/pipe', regular: false),
  ServerFile(name: 'big', path: '$_root/big', size: 2147483649),
];

class _Picker extends FilePicker {
  int picks = 0;
  Completer<String?>? wait;
  @override
  Future<String?> getDirectoryPath(
      {String? dialogTitle,
      bool lockParentWindow = false,
      String? initialDirectory}) async {
    picks++;
    final gate = wait;
    if (gate != null) return gate.future;
    final root = Platform.isWindows ? r'C:\Downloads' : '/home/demo/Downloads';
    return '$root${Platform.pathSeparator}reports-$picks';
  }
}

class _Session implements ServerSession, ServerFileSession {
  final events = StreamController<String>();
  final end = Completer<void>();
  final downloads = <String>[];
  Completer<void>? hold;
  ServerTransferCancel? lastCancel;
  int listings = 0;
  bool conflict = true, uncertain = false;
  @override
  Stream<String> get output => events.stream;
  @override
  Future<void> get done => end.future;
  @override
  Future<ServerDirectory> list(String path) async {
    listings++;
    return const ServerDirectory(_root, _items);
  }

  @override
  Future<ServerTransferResult> download(String source, File destination,
      {required ServerTransferCancel cancel,
      ServerEntrySnapshot? expected,
      ServerTransferProgress? onProgress}) async {
    final file = _items.firstWhere((e) => e.path == source);
    expect(expected?.path, file.path);
    expect(expected?.size, file.size);
    expect(destination.uri.pathSegments.last, file.name);
    downloads.add(source);
    lastCancel = cancel;
    onProgress?.call(512, file.size, '下载');
    final gate = hold;
    hold = null;
    if (gate != null) await gate.future;
    if (cancel.cancelled) {
      throw const ServerTransferFailure('已取消。', cancelled: true);
    }
    if (uncertain) {
      throw const ServerTransferFailure('本机文件须核实。', uncertain: true);
    }
    if (conflict && source == _items[1].path) {
      throw const ServerTransferFailure('本机目标已存在，禁止覆盖。');
    }
    return ServerTransferResult(
        path: destination.path, size: file.size, sha256: 'ab' * 32);
  }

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
  final render = Platform.environment['RELEASEDECK_CAPTURE_SFTP_BATCH'] == '1';
  if (render) setUpAll(loadFonts);
  late _Picker picker;
  late ServerRepository repo;
  late FilePicker original;
  setUp(() {
    original = FilePicker.platform;
    picker = _Picker();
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
    await tap(t, id('server.batch'));
    return transport.session;
  }

  for (final phone in [false, true]) {
    final name = phone ? 'phone' : 'desktop';
    testWidgets('批量下载样图 $name 按次选目录，失败停止、换目录只重试未完成项', (t) async {
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final screen = GlobalKey();
      final session = await open(t, screen: screen, dark: phone);
      expect(t.widget<FilledButton>(id('batch.choose')).onPressed, isNull);
      for (final entry in _items.skip(3)) {
        expect(id('batch.item.${entry.name}'), findsNothing);
      }
      await tap(t, id('batch.item.${_items.first.name}'));
      expect(find.text('已选 1 项 · 8192 B'), findsOneWidget);
      await tap(t, id('batch.all'));
      expect(find.text('已选 3 项 · 77824 B'), findsOneWidget);
      await tap(t, id('batch.choose'));
      expect(find.textContaining('reports-1'), findsOneWidget);
      expect(session.downloads, isEmpty);
      await tap(t, id('batch.start'));
      expect(session.downloads, [_items[0].path, _items[1].path]);
      expect(picker.picks, 1);
      for (final status in ['已保存', '失败', '未开始']) {
        expect(find.text(status), findsOneWidget);
      }
      expect(find.textContaining('禁止覆盖'), findsOneWidget);
      if (render) await capture(t, screen, 'server-batch-$name');
      await tap(t, id('batch.result.${_items.first.name}'));
      expect(find.text('SHA-256  ${'ab' * 32}'), findsOneWidget);
      session.conflict = false;
      await tap(t, id('batch.retry'));
      expect(picker.picks, 2);
      expect(find.textContaining('reports-2'), findsOneWidget);
      expect(find.text('将下载 2 项 · 69632 B'), findsOneWidget);
      await tap(t, id('batch.start'));
      expect(session.downloads,
          [_items[0].path, _items[1].path, _items[1].path, _items[2].path]);
      expect(id('batch.retry'), findsNothing);
      expect(find.text('已保存 3 / 3 项'), findsOneWidget);
      await tap(t, id('batch.close'));
      expect(session.listings, 1);
      expect(repo.preferences.getKeys().map(repo.preferences.get).join(),
          isNot(contains('reports-')));
      await t.pumpWidget(const SizedBox());
    }, skip: Platform.isMacOS);
  }

  testWidgets('取消先等当前项收尾，重试跳过待核实，未发出项仍可单独确认', (t) async {
    final session = await open(t);
    final hold = session.hold = Completer<void>();
    await tap(t, id('batch.all'));
    await tap(t, id('batch.choose'));
    await tap(t, id('batch.start'));
    expect(find.textContaining('512 / 8192 B'), findsOneWidget);
    await tap(t, id('batch.cancel'));
    expect(session.lastCancel?.cancelled, isTrue);
    expect(id('batch.retry'), findsNothing);
    hold.complete();
    await t.pumpAndSettle();
    expect(find.text('已取消'), findsOneWidget);
    session.uncertain = true;
    await tap(t, id('batch.retry'));
    await tap(t, id('batch.start'));
    expect(find.text('待核实'), findsOneWidget);
    session.uncertain = session.conflict = false;
    await tap(t, id('batch.retry'));
    await tap(t, id('batch.start'));
    expect(find.text('已保存 2 / 3 项 · 1 项待核实'), findsOneWidget);
    expect(session.downloads,
        [_items[0].path, _items[0].path, _items[1].path, _items[2].path]);
    expect(id('batch.retry'), findsNothing);
    await t.pumpWidget(const SizedBox());
  }, skip: Platform.isMacOS);

  testWidgets('选择本地目录时断线，晚到选择不发起下载', (t) async {
    final session = await open(t);
    picker.wait = Completer<String?>();
    await tap(t, id('batch.all'));
    await tap(t, id('batch.choose'));
    session.close();
    await t.pumpAndSettle();
    picker.wait!.complete('/tmp/late');
    await t.pumpAndSettle();
    expect(id('batch.start'), findsNothing);
    expect(find.textContaining('原会话已结束'), findsOneWidget);
    expect(session.downloads, isEmpty);
    await tap(t, id('batch.close'));
    expect(find.text('重新连接'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  }, skip: Platform.isMacOS);

  testWidgets('确认前撤销信任，不下载任何文件', (t) async {
    final session = await open(t);
    await tap(t, id('batch.all'));
    await tap(t, id('batch.choose'));
    await repo.forget('orders.test:22');
    await tap(t, id('batch.start'));
    expect(session.downloads, isEmpty);
    expect(id('batch.retry'), findsNothing);
    expect(find.textContaining('授权已变化'), findsWidgets);
    await t.pumpWidget(const SizedBox());
  }, skip: Platform.isMacOS);

  testWidgets('目录输入变更后不能继续使用旧快照，筛选后全选只含可见项', (t) async {
    final session = await open(t);
    await tap(t, id('batch.close'));
    final path = id('server.path');
    await t.ensureVisible(path);
    await t.enterText(path, '/other');
    await t.pumpAndSettle();
    await tap(t, id('server.batch'));
    expect(id('batch.all'), findsNothing);
    expect(picker.picks, 0);
    await t.enterText(path, _root);
    await tap(t, id('server.file-filter'));
    await t.enterText(id('server.file-filter'), '.csv');
    await t.pumpAndSettle();
    await tap(t, id('server.batch'));
    await tap(t, id('batch.all'));
    expect(find.text('已选 1 项 · 65536 B'), findsOneWidget);
    expect(session.downloads, isEmpty);
    await t.pumpWidget(const SizedBox());
  }, skip: Platform.isMacOS);

  test('阻止上级路径、混入其他目录、名称冲突与非普通文件', () {
    for (final files in [
      for (final f in _items.skip(3)) [f],
      [_items.first, _items.first],
      [const ServerFile(name: 'x', path: '/usr/x')],
      [const ServerFile(name: '../x', path: '$_root/../x')],
      [
        const ServerFile(name: 'x', path: '$_root/x'),
        const ServerFile(name: 'X', path: '$_root/X')
      ],
    ]) {
      expect(
          () => ServerDownloadBatch(
              session: _Session(), directory: _root, files: files),
          throwsA(isA<ServerTransferFailure>()));
    }
  });
}
