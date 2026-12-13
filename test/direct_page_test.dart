import 'dart:async';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_page.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:releasedeck/direct_nickname.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show FixturePicker;

class _Picker extends FixturePicker {
  List<PlatformFile>? pending;
  bool multiple = false;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    multiple = allowMultiple;
    final queue = pending;
    pending = null;
    if (queue != null) return FilePickerResult(queue);
    if (files.isEmpty) return null;
    final picked = files
        .take(allowMultiple ? files.length : 1)
        .map((f) => PlatformFile(
            name: f.uri.pathSegments.last, path: f.path, size: f.lengthSync()))
        .toList();
    files.removeRange(0, picked.length);
    return FilePickerResult(picked);
  }
}

// 页面测试只使用注入的测试会话。真实 UDP / TCP 由协议层的回环测试覆盖。
class _Session implements DirectTransfer {
  @override
  void Function(int, int)? onPrepared;
  @override
  List<DirectSourceCheck>? sourceChecks;
  final sent = Completer<void>();
  final saved = Completer<List<File>>();
  int cancellations = 0;
  File? source;
  List<File>? batch;
  String? input;
  InternetAddress? address;
  late BatchAcceptance acceptMany;
  late BatchProgress batchProgress;
  late BatchSaved onSaved;
  late TransferProgress progress;

  Future<Directory?> acceptOffer(TransferOffer offer) => acceptMany([offer]);

  @override
  Future<File> get received => throw UnsupportedError('应通过批次入口接收');

  @override
  Future<List<File>> get receivedBatch => saved.future;

  @override
  Future<String> listen(InternetAddress address,
          {required TransferAcceptance accept, TransferProgress? onProgress}) =>
      throw UnsupportedError('应通过批次入口接收');

  @override
  Future<String> listenPlanned(InternetAddress address,
          {required PlannedAcceptance accept,
          BatchProgress? onProgress,
          BatchSaved? onSaved}) =>
      listenBatch(address,
          accept: (offers) async => (await accept(offers))?.directory,
          onProgress: onProgress,
          onSaved: onSaved);

  @override
  Future<String> listenBatch(InternetAddress address,
      {required BatchAcceptance accept,
      BatchProgress? onProgress,
      BatchSaved? onSaved}) async {
    this.address = address;
    acceptMany = accept;
    this.onSaved = onSaved!;
    batchProgress = onProgress!;
    progress = (done, total) => batchProgress(0, done, total);
    return 'test-private-pairing-code';
  }

  @override
  Future<void> send(String code, File file, {TransferProgress? onProgress}) {
    input = code;
    source = file;
    progress = onProgress!;
    return sent.future;
  }

  @override
  Future<void> sendBatch(String code, List<File> files,
      {BatchProgress? onProgress, BatchSaved? onSaved}) {
    input = code;
    batch = files;
    batchProgress = onProgress!;
    this.onSaved = onSaved!;
    return sent.future;
  }

  @override
  void cancel() => cancellations++;
}

class _NearbySession extends _Session implements NearbyTransfer {
  late PairingVerification verifyCode;
  NearbyPeer? selected;
  String? advertisedName;

  @override
  Future<String> advertise(InternetAddress address,
          {required PairingVerification verify,
          required TransferAcceptance accept,
          String nickname = '',
          TransferProgress? onProgress}) =>
      throw UnsupportedError('应通过批次入口接收');

  @override
  Future<String> advertisePlanned(InternetAddress address,
          {required PairingVerification verify,
          required PlannedAcceptance accept,
          String nickname = '',
          BatchProgress? onProgress,
          BatchSaved? onSaved}) =>
      advertiseBatch(address,
          verify: verify,
          accept: (offers) async => (await accept(offers))?.directory,
          nickname: nickname,
          onProgress: onProgress,
          onSaved: onSaved);

  @override
  Future<String> advertiseBatch(InternetAddress address,
      {required PairingVerification verify,
      required BatchAcceptance accept,
      String nickname = '',
      BatchProgress? onProgress,
      BatchSaved? onSaved}) async {
    advertisedName = nickname;
    verifyCode = verify;
    await listenBatch(address,
        accept: accept, onProgress: onProgress, onSaved: onSaved);
    return '${nickname.isEmpty ? "ReleaseDeck" : nickname} · E2E0ABCD';
  }

  @override
  Future<void> sendNearby(NearbyPeer peer, File file,
      {required PairingVerification verify, TransferProgress? onProgress}) {
    selected = peer;
    verifyCode = verify;
    return send('', file, onProgress: onProgress);
  }

  @override
  Future<void> sendNearbyBatch(NearbyPeer peer, List<File> files,
      {required PairingVerification verify,
      BatchProgress? onProgress,
      BatchSaved? onSaved}) {
    selected = peer;
    verifyCode = verify;
    return sendBatch('', files, onProgress: onProgress, onSaved: onSaved);
  }
}

Finder _id(String key) => find.byKey(ValueKey('direct.$key'));
final _offer = TransferOffer(
    name: 'site-v1.zip', size: 240, sha256: 'a' * 64, peer: '192.168.1.12');

void main() {
  final screenshot = Platform.environment['RELEASEDECK_CAPTURE_BATCH'] == '1';
  final collisionScreenshot =
      Platform.environment['RELEASEDECK_CAPTURE_COLLISION'] == '1';
  if (screenshot || collisionScreenshot) setUpAll(loadFonts);
  late _Session session;
  late _NearbySession nearby;
  late StreamController<List<NearbyPeer>> browser;
  late _Picker picker;
  late Directory scratch;
  final local = InternetAddress('192.168.1.10');
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    scratch = Directory.systemTemp.createTempSync('rd-ui-receive-');
    addTearDown(() => scratch.deleteSync(recursive: true));
    final previous = FilePicker.platform;
    FilePicker.platform = picker = _Picker();
    addTearDown(() => FilePicker.platform = previous);
  });

  Future<void> mount(WidgetTester t,
      {bool receive = true, bool offline = false}) async {
    // 在 Flutter 的测试时钟内创建异步会话，确保成功与失败都由本用例接收。
    session = _Session();
    nearby = _NearbySession();
    browser = StreamController<List<NearbyPeer>>.broadcast();
    addTearDown(browser.close);
    t.view.physicalSize = const Size(360, 740);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
        home: DirectPage(
            addresses: () async => offline ? [] : [local],
            createNearby: () => nearby,
            discover: () => browser.stream,
            createTransfer: () => session)));
    if (receive) {
      await t.tap(find.widgetWithText(ChoiceChip, '接收'));
      await t.pumpAndSettle();
      if (!offline) {
        await t.tap(_id('listen'));
        await t.pumpAndSettle();
        expect(session.address, local);
        expect(_id('pairing'), findsOneWidget);
      }
    }
  }

  testWidgets('选文件后发送，进度更新，取消后迟来的回调不得覆盖状态', (t) async {
    await mount(t, receive: false);
    await t.tap(_id('send'));
    await t.pumpAndSettle();
    expect(find.textContaining('请选择文件', findRichText: true), findsOneWidget);
    final file = File('test/fixtures/site-v1.zip').absolute;
    picker.files.add(file);
    await t.tap(_id('pick'));
    await t.pumpAndSettle();
    await t.enterText(_id('code'), '  private-code  ');
    await t.tap(_id('send'));
    await t.pump();
    expect(session.input, 'private-code');
    expect(session.source!.path, file.path);
    session.progress(120, 240);
    await t.pumpAndSettle();
    expect(find.textContaining('50%'), findsOneWidget);
    await t.tap(find.text('取消传输'));
    await t.pumpAndSettle();
    expect(session.cancellations, 1);
    session.progress(240, 240);
    session.sent.complete();
    await t.pumpAndSettle();
    expect(find.textContaining('已取消传输', findRichText: true), findsOneWidget);
    expect(t.widget<TextField>(_id('code')).controller!.text, isEmpty);
    expect(find.textContaining('已发送', findRichText: true), findsNothing);
  }, skip: Platform.isMacOS);

  testWidgets('接收时先核对来源和摘要，取消选目录不授权，确认后才继续', (t) async {
    await mount(t);
    final decision = session.acceptOffer(_offer);
    await t.pumpAndSettle();
    expect(_id('pairing'), findsNothing);
    expect(find.textContaining(_offer.peer), findsOneWidget);
    expect(
        find.textContaining(_offer.sha256, findRichText: true), findsOneWidget);
    await t.tap(_id('accept'));
    await t.pumpAndSettle();
    expect(_id('accept'), findsOneWidget);
    picker.folder = scratch.resolveSymbolicLinksSync();
    await t.tap(_id('accept'));
    await t.pump();
    expect((await decision)!.path, picker.folder);
    session.progress(240, 240);
    session.saved.complete([File('${picker.folder}/site-v1.zip')]);
    await t.pumpAndSettle();
    expect(find.textContaining('接收完成，已校验', findRichText: true), findsOneWidget);
    expect(_id('pairing'), findsNothing);
  }, skip: Platform.isMacOS);

  testWidgets('拒绝或关闭页面不会许可写入，等待配对码被清理', (t) async {
    await mount(t);
    final decision = session.acceptOffer(_offer);
    await t.pumpAndSettle();
    await t.tap(find.text('拒绝'));
    await t.pump();
    expect(await decision, isNull);
    session.saved.completeError(const TransferFailure('已拒绝本次接收。'));
    await t.pumpAndSettle();
    expect(find.textContaining('已拒绝', findRichText: true), findsOneWidget);
    session = _Session();
    await t.tap(_id('listen'));
    await t.pumpAndSettle();
    final interrupted = session.acceptOffer(_offer);
    await t.pumpAndSettle();
    await t.pumpWidget(const SizedBox.shrink());
    expect(await interrupted, isNull);
    expect(session.cancellations, 1);
  }, skip: Platform.isMacOS);

  testWidgets('没有私网地址时提示刷新且不开放接收', (t) async {
    await mount(t, offline: true);
    expect(find.textContaining('未找到可用', findRichText: true), findsOneWidget);
    expect(t.widget<FilledButton>(_id('listen')).onPressed, isNull);
    expect(session.address, isNull);
  }, skip: Platform.isMacOS);

  const digits = '023 456 789 012';
  testWidgets('仅点击查找才收听公告，选设备后停止，核对不一致立即取消', (t) async {
    await mount(t, receive: false);
    expect(browser.hasListener, isFalse);
    picker.files.add(File('test/fixtures/site-v1.zip').absolute);
    await t.tap(_id('pick'));
    await t.pumpAndSettle();
    await t.tap(_id('discover'));
    await t.pumpAndSettle();
    expect(browser.hasListener, isTrue);
    final peer = NearbyPeer(address: local, port: 12345, id: 'abcd' * 8);
    browser.add([peer]);
    await t.pumpAndSettle();
    expect(find.text(peer.name), findsOneWidget);
    expect(find.text(local.address), findsOneWidget);
    await t.tap(find.text(peer.name));
    await t.pump();
    expect(browser.hasListener, isFalse);
    expect(nearby.selected, same(peer));
    expect(nearby.source!.path, endsWith('site-v1.zip'));
    final decision = nearby.verifyCode(digits);
    await t.pumpAndSettle();
    expect(find.text(digits), findsOneWidget);
    await t.tap(_id('mismatch'));
    await t.pumpAndSettle();
    expect(await decision, isFalse);
    expect(nearby.cancellations, 1);
    expect(_id('digits'), findsNothing);
    expect(_id('discover'), findsOneWidget);
  }, skip: Platform.isMacOS);

  Future<void> visible(WidgetTester t) async {
    await mount(t, receive: false);
    await t.tap(find.widgetWithText(ChoiceChip, '接收'));
    await t.pumpAndSettle();
    expect(nearby.address, isNull);
    expect(session.address, isNull);
    expect(browser.hasListener, isFalse);
    await t.tap(_id('visible'));
    await t.pumpAndSettle();
    expect(nearby.address, local);
    expect(nearby.advertisedName, isEmpty);
    expect(_id('label'), findsOneWidget);
    expect(_id('pairing'), findsNothing);
    expect(find.text('复制配对码'), findsNothing);
  }

  testWidgets('附近可见需要主动开启，确认数字不等于同意保存文件', (t) async {
    await visible(t);
    final valid = nearby.verifyCode(digits);
    await t.pumpAndSettle();
    expect(_id('accept'), findsNothing);
    expect(_id('label'), findsNothing);
    await t.tap(_id('match'));
    await t.pump();
    expect(await valid, isTrue);
    expect(_id('digits'), findsNothing);
    final save = nearby.acceptOffer(_offer);
    await t.pumpAndSettle();
    expect(_id('accept'), findsOneWidget);
    await t.tap(find.text('拒绝'));
    await t.pump();
    expect(await save, isNull);
    nearby.saved.completeError(const TransferFailure('拒绝'));
    await t.pumpAndSettle();
    expect(_id('visible'), findsOneWidget);
    expect(nearby.cancellations, 0);
  }, skip: Platform.isMacOS);

  testWidgets('离开接收页面即撤销未完成的核对，离开发送页面即取消收听', (t) async {
    await visible(t);
    final decision = nearby.verifyCode(digits);
    await t.pumpAndSettle();
    await t.pumpWidget(const SizedBox.shrink());
    expect(await decision, isFalse);
    expect(nearby.cancellations, 1);
    await mount(t, receive: false);
    await t.tap(_id('discover'));
    await t.pumpAndSettle();
    expect(browser.hasListener, isTrue);
    await t.pumpWidget(const SizedBox.shrink());
    expect(browser.hasListener, isFalse);
  }, skip: Platform.isMacOS);

  testWidgets('进入后台主动停止可见，回到前台不自动重启', (t) async {
    await visible(t);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await t.pumpAndSettle();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(nearby.cancellations, 1);
    expect(_id('label'), findsNothing);
    expect(_id('visible'), findsOneWidget);
  }, skip: Platform.isMacOS);

  testWidgets('其他路由盖住接收页时立即停止可见，返回后需重新授权', (t) async {
    await visible(t);
    final nav = Navigator.of(t.element(_id('label')));
    nav.push<void>(MaterialPageRoute(builder: (_) => const Scaffold()));
    await t.pumpAndSettle();
    expect(nearby.cancellations, 1);
    nav.pop();
    await t.pumpAndSettle();
    expect(_id('label'), findsNothing);
    expect(_id('visible'), findsOneWidget);
  }, skip: Platform.isMacOS);

  final v1 = File('test/fixtures/site-v1.zip').absolute;
  final v2 = File('test/fixtures/site-v2.zip').absolute;
  Future<void> tap(WidgetTester t, Finder target) async {
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await t.pump();
  }

  Future<void> chooseTwo(WidgetTester t) async {
    picker.files.addAll([v1, v2]);
    await tap(t, _id('pick'));
    await t.pumpAndSettle();
    expect(picker.multiple, isTrue);
    expect(find.textContaining('已选 2 个文件'), findsOneWidget);
  }

  Future<void> sendTwo(WidgetTester t) async {
    await mount(t, receive: false);
    await chooseTwo(t);
    await t.enterText(_id('code'), '  test-code  ');
    await tap(t, _id('send'));
    expect(session.input, 'test-code');
    expect(session.batch!.map((e) => e.path), [v1.path, v2.path]);
    expect(session.source, isNull);
  }

  Finder message(String text) => find.textContaining(text, findRichText: true);

  testWidgets('窄屏显示本机校验阶段，取消不会将预检当成发送或保存', (t) async {
    await sendTwo(t);
    final notify = session.onPrepared!;
    notify(0, 2);
    await t.pumpAndSettle();
    expect(message('本机校验 1 / 2'), findsOneWidget);
    expect(_id('speed'), findsNothing);
    notify(1, 2);
    notify(0, 2);
    await t.pumpAndSettle();
    expect(message('本机校验 2 / 2'), findsOneWidget);
    expect(message('已校验，等待传输'), findsOneWidget);
    notify(2, 2);
    await t.pumpAndSettle();
    expect(_id('prepared'), findsOneWidget);
    expect(_id('speed'), findsNothing);
    await t.tap(find.text('取消传输'));
    await t.pumpAndSettle();
    notify(2, 2);
    session.sent.complete();
    await t.pumpAndSettle();
    expect(message('已取消传输'), findsOneWidget);
    expect(message('对方已确认保存 0 / 2'), findsOneWidget);
    expect(message('未收到保存回执'), findsNothing);
    expect(_id('prepared'), findsNothing);
  }, skip: Platform.isMacOS);

  testWidgets('多选后逐个移除、重新追加，拒绝同名且不丢失已选队列', (t) async {
    await mount(t, receive: false);
    await chooseTwo(t);
    await tap(t, _id('remove.0'));
    await t.pumpAndSettle();
    expect(find.text('site-v1.zip'), findsNothing);
    expect(find.text('site-v2.zip'), findsOneWidget);
    picker.files.add(v1);
    await tap(t, _id('pick'));
    await t.pumpAndSettle();
    expect(find.textContaining('已选 2 个文件'), findsOneWidget);
    picker.pending = [
      PlatformFile(name: 'SITE-v1.zip', path: 'SITE-v1.zip', size: 12)
    ];
    await tap(t, _id('pick'));
    await t.pumpAndSettle();
    expect(message('同名文件'), findsOneWidget);
    expect(find.textContaining('已选 2 个文件'), findsOneWidget);
    await tap(t, _id('clear'));
    await t.pumpAndSettle();
    expect(find.textContaining('已选'), findsNothing);
    expect(_id('remove.0'), findsNothing);
  }, skip: Platform.isMacOS);

  testWidgets('选择过多、合计过大、无本地路径或空文件时不进入队列', (t) async {
    await mount(t, receive: false);
    for (final files in [
      List.generate(
          33, (i) => PlatformFile(name: '$i.zip', path: '$i.zip', size: 1)),
      List.generate(
          5,
          (i) => PlatformFile(
              name: '$i.zip', path: '$i.zip', size: directMaxFileBytes)),
      [PlatformFile(name: 'x.zip', size: 1)],
      [PlatformFile(name: 'empty.zip', path: 'empty.zip', size: 0)],
    ]) {
      picker.pending = files;
      await tap(t, _id('pick'));
      await t.pumpAndSettle();
      expect(_id('remove.0'), findsNothing);
      expect(find.byType(SelectableText), findsOneWidget);
      expect(session.batch, isNull);
    }
  }, skip: Platform.isMacOS);

  testWidgets('批次和当前项分别显示速度与进度，取消保留回执边界并提示核实最后一项', (t) async {
    await sendTwo(t);
    session.batchProgress(0, 100, 660);
    await t.pump();
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    session.batchProgress(0, 330, 660);
    await t.pumpAndSettle();
    expect(t.widget<LinearProgressIndicator>(_id('total')).value, 0.25);
    expect(t.widget<LinearProgressIndicator>(_id('item')).value, 0.5);
    expect(message('平均速度'), findsOneWidget);
    expect(message('预计剩余'), findsOneWidget);
    session.batchProgress(0, 660, 660);
    await t.pumpAndSettle();
    expect(message('等待保存回执'), findsOneWidget);
    session.onSaved(0);
    session.batchProgress(1, 660, 660);
    await t.pumpAndSettle();
    expect(message('对方已确认保存 1 / 2'), findsOneWidget);
    await tap(t, find.text('取消传输'));
    await t.pumpAndSettle();
    expect(session.cancellations, 1);
    expect(message('对方已确认保存 1 / 2'), findsOneWidget);
    expect(message('1. site-v1.zip'), findsOneWidget);
    expect(message('第 2 个文件「site-v2.zip」未收到保存回执'), findsOneWidget);
    session.onSaved(1);
    session.sent.complete();
    await t.pumpAndSettle();
    expect(message('对方已确认保存 2 / 2'), findsNothing);
    expect(message('已取消传输'), findsOneWidget);
  }, skip: Platform.isMacOS);

  testWidgets('发送失败按协议回报确定保存范围，绝不把丢失回执等同已保存', (t) async {
    await sendTwo(t);
    session.sent.completeError(
        const BatchTransferFailure('连接中断', completed: 1, uncertain: true));
    await t.pumpAndSettle();
    expect(message('对方已确认保存 1 / 2'), findsOneWidget);
    expect(message('请先在接收端核实'), findsOneWidget);
    expect(message('已选 2 个文件'), findsOneWidget);
    expect(t.widget<TextField>(_id('code')).controller!.text, isEmpty);
    await tap(t, _id('removeConfirmed'));
    await t.pumpAndSettle();
    expect(message('已选 1 个文件'), findsOneWidget);
    expect(find.text('site-v1.zip'), findsNothing);
    expect(find.text('site-v2.zip'), findsOneWidget);
    expect(message('请先在接收端核实'), findsOneWidget);
    expect(_id('removeConfirmed'), findsNothing);
    expect(v1.existsSync(), isTrue);
  }, skip: Platform.isMacOS);

  testWidgets('附近设备多选发送也须核对数字，完成后清除源文件列表及核对码', (t) async {
    await mount(t, receive: false);
    await chooseTwo(t);
    await tap(t, _id('discover'));
    final peer = NearbyPeer(address: local, port: 12345, id: 'abcd' * 8);
    browser.add([peer]);
    await t.pumpAndSettle();
    await tap(t, find.text(peer.name));
    expect(nearby.selected, peer);
    expect(nearby.batch!.map((f) => f.path), [v1.path, v2.path]);
    final decision = nearby.verifyCode(digits);
    await t.pumpAndSettle();
    expect(find.text(digits), findsOneWidget);
    expect(find.textContaining('site-v1.zip'), findsNothing);
    await tap(t, _id('match'));
    expect(await decision, isTrue);
    nearby.sent.complete();
    await t.pumpAndSettle();
    expect(message('对方已确认保存 2 / 2'), findsOneWidget);
    expect(_id('remove.0'), findsNothing);
    expect(find.text(digits), findsNothing);
  }, skip: Platform.isMacOS);

  final extra = TransferOffer(
      name: '${"项目更新" * 12}.zip',
      size: 87654,
      sha256: 'b' * 64,
      peer: _offer.peer);
  Future<void> approve(WidgetTester t) async {
    await mount(t);
    t.view.physicalSize = const Size(320, 640);
    final decision = session.acceptMany([_offer, extra]);
    await t.pumpAndSettle();
    expect(find.textContaining('共 2 个文件'), findsOneWidget);
    for (final item in [_offer, extra]) {
      expect(message(item.name), findsOneWidget);
      expect(message('${item.size} 字节'), findsOneWidget);
      expect(message(item.sha256), findsOneWidget);
    }
    expect(t.takeException(), isNull);
    picker.folder = scratch.resolveSymbolicLinksSync();
    await tap(t, _id('accept'));
    expect((await decision)!.path, picker.folder);
    session.batchProgress(0, 240, 240);
    session.onSaved(0);
    session.batchProgress(1, 1234, extra.size);
    await t.pumpAndSettle();
    expect(message('已保存 1 / 2'), findsOneWidget);
  }

  for (final cancel in [false, true]) {
    testWidgets('窄屏接收整批预览每个摘要和大小，${cancel ? "取消" : "失败"}只列出已落盘项', (t) async {
      await approve(t);
      if (cancel) {
        await tap(t, find.text('取消传输'));
      } else {
        session.saved
            .completeError(const BatchTransferFailure('空间不足', completed: 1));
      }
      await t.pumpAndSettle();
      expect(message('已保存 1 / 2'), findsOneWidget);
      expect(message('1. site-v1.zip'), findsOneWidget);
      expect(message('未完成 1 个文件'), findsOneWidget);
      expect(message('未收到保存回执'), findsNothing);
      expect(message(picker.folder!), findsNothing);
      await tap(t, _id('location'));
      await t.pumpAndSettle();
      expect(message(picker.folder!), findsOneWidget);
      expect(t.takeException(), isNull);
    }, skip: Platform.isMacOS);
  }

  testWidgets('整批接收成功逐项核对并列出完整已保存范围', (t) async {
    await approve(t);
    session.batchProgress(1, extra.size, extra.size);
    session.onSaved(1);
    session.saved.complete([File(_offer.name), File(extra.name)]);
    await t.pumpAndSettle();
    expect(message('接收完成，已逐项校验'), findsOneWidget);
    expect(message('已保存 2 / 2'), findsOneWidget);
    expect(message('2. ${extra.name}'), findsOneWidget);
    expect(message('未完成'), findsNothing);
  }, skip: Platform.isMacOS);

  Future<void> submitName(WidgetTester t, String name) async {
    await tap(t, _id('editNickname'));
    await t.pumpAndSettle();
    await t.enterText(_id('nickname'), name);
    await tap(t, _id('saveNickname'));
    await t.pumpAndSettle();
  }

  test('昵称本地存储遇损坏或非法值时默认匿名，清除只作用于本键', () async {
    SharedPreferences.setMockInitialValues({'unrelated': 42});
    expect(await DirectNickname.load(), isEmpty);
    await DirectNickname.save('书房电脑');
    final prefs = await SharedPreferences.getInstance();
    final key = prefs.getKeys().singleWhere((e) => e != 'unrelated');
    await prefs.setString(key, '藏\u202e字');
    expect(await DirectNickname.load(), isEmpty);
    await prefs.setInt(key, 42);
    expect(await DirectNickname.load(), isEmpty);
    await expectLater(
        DirectNickname.save('a/b'), throwsA(isA<TransferFailure>()));
    await DirectNickname.save('');
    expect(prefs.getKeys(), {'unrelated'});
    expect(prefs.getInt('unrelated'), 42);
  });

  testWidgets('本机昵称默认匿名，保存与生成手动码均不广播，重进页面再授权才可见', (t) async {
    Future<void> receive() async {
      await mount(t, receive: false);
      t.view.physicalSize = const Size(320, 640);
      await tap(t, find.widgetWithText(ChoiceChip, '接收'));
      await t.pumpAndSettle();
    }

    await receive();
    expect(find.text('本机昵称  匿名'), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    await submitName(t, '办公室/电脑');
    expect(_id('nickname'), findsOneWidget);
    expect(message('请用汉字'), findsOneWidget);
    expect(await DirectNickname.load(), isEmpty);
    await t.enterText(_id('nickname'), '机' * 21);
    await t.pumpAndSettle();
    expect(message('昵称最多'), findsOneWidget);
    await t.enterText(_id('nickname'), '书房电脑 A');
    await tap(t, _id('saveNickname'));
    await t.pumpAndSettle();
    expect(await DirectNickname.load(), '书房电脑 A');
    expect(message('公开昵称'), findsOneWidget);
    expect(nearby.advertisedName, isNull);
    await tap(t, _id('listen'));
    await t.pumpAndSettle();
    expect(nearby.advertisedName, isNull);
    expect(_id('pairing'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    await receive();
    expect(message('本机昵称  书房电脑 A'), findsOneWidget);
    expect(nearby.advertisedName, isNull);
    await tap(t, _id('visible'));
    await t.pumpAndSettle();
    expect(nearby.advertisedName, '书房电脑 A');
    expect(message('书房电脑 A · E2E0ABCD'), findsOneWidget);
    await tap(t, find.text('取消传输'));
    await tap(t, _id('editNickname'));
    await t.pumpAndSettle();
    await tap(t, _id('anonymous'));
    await t.pumpAndSettle();
    expect(find.text('本机昵称  匿名'), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);

  testWidgets('同名设备按昵称与编号筛选，仍需核对 12 位数字，离开后不保存对端', (t) async {
    await mount(t, receive: false);
    t.view.physicalSize = const Size(320, 640);
    picker.files.add(v1);
    await tap(t, _id('pick'));
    await tap(t, _id('discover'));
    final first =
        NearbyPeer(address: local, port: 12344, id: 'a' * 32, nickname: '书房电脑');
    final second =
        NearbyPeer(address: local, port: 12345, id: 'b' * 32, nickname: '书房电脑');
    final other =
        NearbyPeer(address: local, port: 12346, id: 'c' * 32, nickname: '大屏');
    browser.add([first, second, other]);
    await t.pumpAndSettle();
    expect(message('相同昵称'), findsOneWidget);
    expect(message('可能被冒用'), findsOneWidget);
    await t.enterText(_id('filter'), '书房');
    await t.pumpAndSettle();
    expect(find.text(other.name), findsNothing);
    expect(find.byType(ListTile), findsNWidgets(2));
    await t.enterText(_id('filter'), 'bBBB');
    await t.pumpAndSettle();
    expect(find.byType(ListTile), findsOneWidget);
    await tap(t, find.text(second.name));
    expect(nearby.selected, same(second));
    final verified = nearby.verifyCode(digits);
    await t.pumpAndSettle();
    expect(message('可能被冒用'), findsOneWidget);
    expect(_id('accept'), findsNothing);
    await tap(t, _id('mismatch'));
    expect(await verified, isFalse);
    await t.pumpWidget(const SizedBox.shrink());
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);
  testWidgets('窄屏单文件重名：预览、换目录取消和拒绝均不会擅自批准', (t) async {
    await mount(t);
    t.view.physicalSize = const Size(320, 640);
    final original = File('${scratch.path}/${_offer.name}')
      ..writeAsStringSync('原文件');
    var answered = false;
    final decision = session.acceptOffer(_offer)..then((_) => answered = true);
    await t.pumpAndSettle();
    picker.folder = scratch.path;
    await tap(t, _id('accept'));
    await t.pumpAndSettle();
    expect(_id('conflicts'), findsOneWidget);
    expect(message('site-v1 (2).zip'), findsOneWidget);
    expect(message(scratch.path), findsNothing);
    expect(scratch.listSync(), hasLength(1));
    expect(answered, isFalse);
    picker.folder = null;
    await tap(t, _id('reselect'));
    await t.pumpAndSettle();
    expect(_id('keepBoth'), findsNothing);
    expect(_id('accept'), findsOneWidget);
    expect(answered, isFalse);
    picker.folder = scratch.path;
    await tap(t, _id('accept'));
    await tap(t, find.text('拒绝'));
    expect(await decision, isNull);
    session.saved.completeError(const TransferFailure('已拒绝接收'));
    await t.pumpAndSettle();
    expect(original.readAsStringSync(), '原文件');
    expect(scratch.listSync(), hasLength(1));
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);

  testWidgets('窄屏改到空目录后按原名接收，既有文件不变', (t) async {
    await mount(t);
    t.view.physicalSize = const Size(320, 640);
    final newFolder = scratch.createTempSync('other-');
    final original = File('${scratch.path}/${_offer.name}')
      ..writeAsStringSync('原文件');
    final decision = session.acceptOffer(_offer);
    await t.pumpAndSettle();
    picker.folder = scratch.path;
    await tap(t, _id('accept'));
    picker.folder = newFolder.resolveSymbolicLinksSync();
    await tap(t, _id('reselect'));
    expect((await decision)!.path, picker.folder);
    session.saved.complete([File('${picker.folder}/${_offer.name}')]);
    await t.pumpAndSettle();
    expect(message('site-v1 (2).zip'), findsNothing);
    expect(message('site-v1.zip'), findsOneWidget);
    expect(original.readAsStringSync(), '原文件');
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);

  testWidgets('窄屏长文件名：确认保留两份后中断只展示实际已保存名', (t) async {
    await mount(t);
    t.view.physicalSize = const Size(320, 640);
    File('${scratch.path}/${extra.name}').writeAsStringSync('原文件');
    final decision = session.acceptMany([extra, _offer]);
    await t.pumpAndSettle();
    picker.folder = scratch.resolveSymbolicLinksSync();
    await tap(t, _id('accept'));
    await t.pumpAndSettle();
    final copy = extra.name.replaceFirst('.zip', ' (2).zip');
    expect(message(copy), findsOneWidget);
    expect(message('按原名保存'), findsOneWidget);
    expect(message(extra.sha256), findsOneWidget);
    await tap(t, _id('keepBoth'));
    expect((await decision)!.path, picker.folder);
    session.onSaved(0);
    session.saved
        .completeError(const BatchTransferFailure('空间不足', completed: 1));
    await t.pumpAndSettle();
    expect(message('已保存 1 / 2'), findsOneWidget);
    expect(message('1. $copy'), findsOneWidget);
    expect(message('1. ${extra.name}'), findsNothing);
    expect(message(picker.folder!), findsNothing);
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);

  Future<void> loopbackBatch(WidgetTester t, {required bool collision}) async {
    // 仅显式接入 127.0.0.1，避免任何系统网卡枚举和实际组播。
    final loopback = InternetAddress.loopbackIPv4;
    final port = (await t.runAsync(() async {
      final udp = await RawDatagramSocket.bind(loopback, 0);
      final port = udp.port;
      final closed = udp.drain<void>();
      udp.close();
      await closed;
      return port;
    }))!;
    final target = Directory.systemTemp.createTempSync('rd-ui-batch-');
    addTearDown(() => target.deleteSync(recursive: true));
    t.view.physicalSize = const Size(1260, 1000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    Widget device() => Expanded(
            child: DirectPage(
          addresses: () async => [loopback],
          discover: () => NearbyTransfer.discover(loopbackPort: port),
          createNearby: () => NearbyTransfer.loopback(port),
        ));
    Future<void> waitFor(Finder target, {int count = 1}) async {
      final elapsed = Stopwatch()..start();
      while (target.evaluate().length != count) {
        if (elapsed.elapsed > const Duration(seconds: 12)) {
          fail('未能及时显示 $target');
        }
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await t.pump(const Duration(milliseconds: 40));
      }
    }

    final key = GlobalKey();
    Future<void> snapshot(String stage, double height) async {
      if (collision
          ? !collisionScreenshot || !{'preview', 'saved'}.contains(stage)
          : !screenshot) return;
      t.view.physicalSize = Size(1260, height);
      await t.pumpAndSettle();
      expect(_id('pairing'), findsNothing);
      if (stage == 'nearby') {
        expect(_id('label'), findsOneWidget);
        expect(message('昵称不能证明身份'), findsOneWidget);
      } else {
        expect(_id('label'), findsNothing);
      }
      if (stage != 'pair') expect(_id('digits'), findsNothing);
      for (final input in t.widgetList<TextField>(_id('code'))) {
        expect(input.controller!.text, isEmpty);
      }
      for (final secret in [
        'RD1-',
        'rd-ui-batch-',
        target.path,
        Directory.current.path,
        Directory.systemTemp.path
      ]) {
        expect(message(secret), findsNothing);
      }
      final prefix = collision ? 'collision' : 'batch';
      await capture(t, key, 'tools-$prefix-$stage');
    }

    final scheme = ColorScheme.fromSeed(seedColor: const Color(0xff235fd6))
        .copyWith(
            surface: Colors.white,
            primary: const Color(0xff205dcc),
            onSurface: const Color(0xff192334),
            onSurfaceVariant: const Color(0xff56657a),
            outlineVariant: const Color(0xffdfe5ed));
    await t.pumpWidget(RepaintBoundary(
        key: key,
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(
                useMaterial3: true,
                colorScheme: scheme,
                scaffoldBackgroundColor: const Color(0xfff6f8fb),
                inputDecorationTheme:
                    const InputDecorationTheme(border: OutlineInputBorder()),
                appBarTheme: const AppBarTheme(
                    backgroundColor: Colors.white, elevation: 0)),
            home: Row(children: [
              device(),
              const VerticalDivider(width: 1),
              device()
            ]))));
    await tap(t, find.widgetWithText(ChoiceChip, '接收').last);
    await submitName(t, '书房电脑');
    expect(_id('label'), findsNothing);
    await chooseTwo(t);
    await tap(t, _id('discover'));
    await tap(t, _id('visible'));
    await waitFor(find.byType(ListTile));
    await waitFor(message('书房电脑 · '), count: 2);
    final label = t.widget<Text>(_id('label')).data!;
    expect(find.text(label), findsNWidgets(2));
    expect(find.text('127.0.0.1'), findsWidgets);
    await snapshot('nearby', 810);
    await tap(t, find.byType(ListTile));
    await waitFor(_id('digits'), count: 2);
    expect(t.widget<Text>(_id('digits').first).data,
        t.widget<Text>(_id('digits').last).data);
    expect(_id('accept'), findsNothing);
    await snapshot('pair', 460);
    await t.tap(_id('match').first);
    await t.pump();
    expect(_id('accept'), findsNothing);
    await t.tap(_id('match'));
    await t.pump();
    await waitFor(_id('accept'));
    for (final file in [v1, v2]) {
      expect(message(sha256.convert(file.readAsBytesSync()).toString()),
          findsOneWidget);
    }
    expect(target.listSync(), isEmpty);
    await snapshot('confirm', 730);
    final original = File('${target.path}/site-v1.zip');
    if (collision) original.writeAsStringSync('已有文件');
    picker.folder = target.path;
    await t.ensureVisible(_id('accept'));
    await t.tap(_id('accept'));
    await t.pump();
    if (collision) {
      await waitFor(_id('keepBoth'));
      await t.pumpAndSettle();
      expect(message('site-v1 (2).zip'), findsOneWidget);
      expect(message('按原名保存'), findsOneWidget);
      expect(target.listSync(), hasLength(1));
      expect(original.readAsStringSync(), '已有文件');
      await snapshot('preview', 915);
      await tap(t, _id('keepBoth'));
    }
    await waitFor(message('接收完成，已逐项校验'));
    await waitFor(message('发送完成。'));
    await t.pumpAndSettle();
    expect(target.listSync(), hasLength(collision ? 3 : 2));
    if (collision) {
      expect(original.readAsStringSync(), '已有文件');
      // 只有接收方显示本机另存名，发送方仍使用原始文件名。
      expect(message('1. site-v1 (2).zip'), findsOneWidget);
      expect(message('1. site-v1.zip'), findsOneWidget);
    }
    expect(_id('digits'), findsNothing);
    expect(_id('label'), findsNothing);
    for (final file in [v1, v2]) {
      final name = collision && file == v1
          ? 'site-v1 (2).zip'
          : file.uri.pathSegments.last;
      final saved = File('${target.path}/$name');
      expect(saved.readAsBytesSync(), file.readAsBytesSync());
    }
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), hasLength(1));
    expect(prefs.get(prefs.getKeys().single), '书房电脑');
    await snapshot('saved', 850);
    await t.pumpWidget(const SizedBox.shrink());
  }

  testWidgets('两个真实页面经回环发现、核对、批次预览和批准后传送两份 ZIP',
      (t) => loopbackBatch(t, collision: false),
      skip: Platform.isMacOS);
  testWidgets('双页面冲突预览与保留两份经回环安全保存', (t) => loopbackBatch(t, collision: true),
      skip: Platform.isMacOS);
}
