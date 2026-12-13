import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart' show Deck, DeckStore;
import 'package:releasedeck/direct_page.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:releasedeck/main.dart' show Dashboard, ReleaseDeck;
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show FixturePicker, press, waitForUi;

Finder _id(String value) => find.byKey(ValueKey('direct.$value'));
Finder _text(String value) => find.textContaining(value, findRichText: true);

TransferOffer _offer(String name) =>
    TransferOffer(name: name, size: 7, sha256: 'a' * 64, peer: '127.0.0.1');

class _Pending extends DirectTransfer {
  final result = Completer<List<File>>();
  late PlannedAcceptance respond;
  @override
  Future<String> listenPlanned(InternetAddress address,
      {required PlannedAcceptance accept,
      BatchProgress? onProgress,
      BatchSaved? onSaved}) async {
    respond = accept;
    return 'test-only';
  }

  @override
  Future<List<File>> get receivedBatch => result.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final screenshots =
      Platform.environment['RELEASEDECK_CAPTURE_RECEIVE_NAMES'] == '1';
  if (screenshots) setUpAll(loadFonts);
  final loopback = InternetAddress.loopbackIPv4;
  final refused = throwsA(isA<TransferFailure>());
  late Directory home, inbox;
  File local(String name) => File('${inbox.path}/$name');
  File source(String name) => File('${home.path}/$name');
  DirectSavePlan plan(List<String> names) =>
      DirectSavePlan.preview(inbox, names.map(_offer).toList(),
          reviewNames: true);

  setUp(() {
    home = Directory.systemTemp.createTempSync('rd-save-names-');
    inbox = Directory('${home.path}/inbox')..createSync();
    addTearDown(() => home.deleteSync(recursive: true));
  });

  test('改名只改本机预览，无冲突也要确认，保留扩展名和所有原名', () {
    local('report.tar.gz').writeAsStringSync('old');
    local('existing.txt').writeAsStringSync('existing');
    Directory(local('folder.txt').path).createSync();
    final preview = plan(['report.tar.gz', 'README', 'one.txt', 'two.txt']);
    expect(preview.names.first, 'report (2).tar.gz');
    final a = preview.rename(0, '二月.tar.gz').rename(2, '说明.txt');
    expect(a.conflictCount, 1);
    expect(a.suggestedName(0), preview.names.first);
    expect(a.names, ['二月.tar.gz', 'README', '说明.txt', 'two.txt']);
    expect(a.names.clear, throwsUnsupportedError);
    expect(a.needsConfirmation, isTrue);
    expect(a.confirm().needsConfirmation, isFalse);
    expect(a.confirm().rename(1, '手册').needsConfirmation, isTrue);
    expect(DirectSavePlan.preview(inbox, [_offer('x')]).needsConfirmation,
        isFalse);
    expect(plan(['x']).needsConfirmation, isTrue);
    for (final (i, name) in [
      (-1, 'file.txt'),
      (4, 'file.txt'),
      (0, '二月.gz'),
      (0, 'report.tar.GZ'),
      (0, 'REPORT.tar.gz'),
      (1, '手册.exe'),
      (2, 'two.txt'),
      (2, 'existing.txt'),
      (2, 'folder.txt'),
      (3, 'ONE.txt'),
      (3, '说明.txt'),
    ]) {
      expect(() => a.rename(i, name), refused);
    }
    for (final item in [
      '',
      '../path.txt',
      r'..\path.txt',
      'NUL.txt',
      '.x.txt',
      'a\nb.txt',
      'a\u0000b.txt',
      'a\u202eb.txt',
      ' x.txt',
      'x.txt ',
      'x:ads.txt',
      '${'文' * 84}.txt',
      'file.txt.exe'
    ]) {
      expect(() => a.rename(2, item), refused);
    }
    expect(inbox.listSync(), hasLength(3));
    expect(local('report.tar.gz').readAsStringSync(), 'old');
  });

  test('悬空链接也算占用，移动目录后不能在新目录延续编辑', () {
    Link(local('link.txt').path).createSync(source('missing').path);
    local('a.txt').writeAsStringSync('old');
    final p = plan(['a.txt']);
    expect(() => p.rename(0, 'link.txt'), refused);
    inbox.renameSync('${home.path}/moved');
    inbox.createSync();
    expect(() => p.rename(0, 'new.txt'), refused);
    expect(inbox.listSync(), isEmpty);
  }, skip: Platform.isWindows);

  for (final scenario in ['preview', 'replay', 'moved', 'lateConflict']) {
    test('加密回环 · 改名计划的确认、请求、目录和排他落盘 $scenario', () async {
      const localName = 'receiver-private.txt';
      local('two.txt').writeAsStringSync('old');
      final a = source('one.txt')..writeAsStringSync('first');
      final b = source('two.txt')..writeAsStringSync('second');
      final receiver = DirectTransfer(), sender = DirectTransfer();
      addTearDown(receiver.cancel);
      addTearDown(sender.cancel);
      var written = 0;
      final code =
          await receiver.listenPlanned(loopback, accept: (offers) async {
        final items = scenario == 'replay'
            ? [
                for (final o in offers)
                  TransferOffer(
                      name: o.name,
                      size: o.size,
                      peer: o.peer,
                      sha256: o.sha256)
              ]
            : offers;
        final preview =
            DirectSavePlan.preview(inbox, items).rename(1, localName);
        if (scenario == 'preview') return preview;
        if (scenario == 'moved') {
          inbox.renameSync('${home.path}/moved');
          inbox.createSync();
        }
        return preview.confirm();
      }, onProgress: (i, n, size) {
        written += n;
        if (scenario == 'lateConflict' && i == 1 && n == size) {
          local(localName).writeAsStringSync('raced');
        }
      });
      final count = scenario == 'lateConflict' ? 1 : 0;
      final failed = isA<BatchTransferFailure>()
          .having((e) => e.completed, '已保存', count)
          .having((e) => e.uncertain, '无不明回执', isFalse);
      await Future.wait([
        expectLater(receiver.receivedBatch, throwsA(failed)),
        expectLater(
            sender.sendBatch(code, [a, b]),
            throwsA(failed
                .having((e) => e.message, '不泄露本机名', isNot(contains(localName)))
                .having(
                    (e) => e.message, '不泄露本机路径', isNot(contains(home.path))))),
      ]).timeout(const Duration(seconds: 30));
      if (count == 1) {
        expect(local('one.txt').readAsStringSync(), 'first');
        expect(local(localName).readAsStringSync(), 'raced');
        expect(inbox.listSync(), hasLength(3));
      } else {
        expect(written, 0);
        expect(inbox.listSync(), hasLength(scenario == 'moved' ? 0 : 1));
      }
      final old =
          scenario == 'moved' ? source('moved/two.txt') : local('two.txt');
      expect(old.readAsStringSync(), 'old');
    }, timeout: const Timeout(Duration(minutes: 1)));
  }

  FixturePicker setup(WidgetTester t, Size size) {
    SharedPreferences.setMockInitialValues({});
    final original = FilePicker.platform;
    final picker = FixturePicker()..folder = inbox.path;
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = original);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    return picker;
  }

  testWidgets('窄屏改名 · 换目录重新核对，超时旧回调不能代替下一批确认，拒收不落盘', (t) async {
    final picker = setup(t, const Size(360, 740));
    late _Pending active;
    await t.pumpWidget(MaterialApp(
        home: DirectPage(
      addresses: () async => [loopback],
      createTransfer: () => active = _Pending(),
      discover: () => const Stream.empty(),
    )));
    await press(t, find.widgetWithText(ChoiceChip, '接收'));
    await t.pumpAndSettle();
    await press(t, _id('listen'));
    await t.pumpAndSettle();
    final incoming = [_offer('doc.txt')];
    final first = active.respond(incoming);
    await t.pumpAndSettle();
    await press(t, _id('customNames'));
    await t.pumpAndSettle();
    expect(t.widget<FilledButton>(_id('confirmNames')).onPressed, isNull);
    expect(
        t
            .widget<TextField>(_id('receiveFileName'))
            .enableIMEPersonalizedLearning,
        isFalse);
    await t.enterText(_id('receiveFileName'), 'doc.exe');
    await press(t, _id('applyName'));
    await t.pumpAndSettle();
    expect(_text('请保留原扩展名'), findsOneWidget);
    await t.enterText(_id('receiveFileName'), 'private.txt');
    await press(t, _id('applyName'));
    await t.pumpAndSettle();
    final stale = t.widget<FilledButton>(_id('confirmNames')).onPressed!;
    expect(find.text('另存为  private.txt'), findsOneWidget);
    await press(t, _id('rename.0'));
    await t.pumpAndSettle();
    await press(t, _id('resetName'));
    expect(t.widget<TextField>(_id('receiveFileName')).controller!.text,
        'doc.txt');
    await press(t, _id('cancelRename'));
    await t.pumpAndSettle();
    expect(find.text('另存为  private.txt'), findsOneWidget);
    final secondDirectory = Directory('${home.path}/other')..createSync();
    picker.folder = secondDirectory.path;
    await press(t, _id('reselect'));
    await t.pumpAndSettle();
    expect(_text('private.txt'), findsNothing);
    expect(t.widget<TextField>(_id('receiveFileName')).controller!.text,
        'doc.txt');
    await t.enterText(_id('receiveFileName'), 'pending.txt');
    final oldApply = t.widget<FilledButton>(_id('applyName')).onPressed!;
    active.result.completeError(const TransferFailure('配对超时'));
    await t.pumpAndSettle();
    expect(await first, isNull);
    expect(_id('receiveFileName'), findsNothing);
    await press(t, _id('listen'));
    await t.pumpAndSettle();
    final next = active.respond(incoming);
    await t.pumpAndSettle();
    await press(t, _id('customNames'));
    await t.pumpAndSettle();
    oldApply();
    await press(t, _id('cancelRename'));
    await t.pumpAndSettle();
    stale();
    await t.pumpAndSettle();
    expect(_id('confirmNames'), findsOneWidget);
    expect(_text('private.txt'), findsNothing);
    expect(_text('pending.txt'), findsNothing);
    await press(t, find.text('拒绝'));
    await t.pumpAndSettle();
    expect(await next, isNull);
    active.result.completeError(const TransferFailure('已拒绝接收'));
    await t.pumpAndSettle();
    expect(inbox.listSync(), isEmpty);
    expect(secondDirectory.listSync(), isEmpty);
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);

  testWidgets('桌面双页真加密回环 · 冲突和普通件分别改名，对方只收到原名回执', (t) async {
    final picker = setup(t, const Size(1440, 900));
    final first = source('logs.tar.gz')
      ..writeAsBytesSync(Uint8List(65553)..last = 17);
    final second = source('note.txt')..writeAsStringSync('text');
    final old = local('logs.tar.gz')..writeAsStringSync('untouched');
    const send = ValueKey('sender');
    const receive = ValueKey('receiver');
    Widget device(Key key) => DirectPage(
        key: key,
        addresses: () async => [loopback],
        discover: () => const Stream.empty());
    final sender = device(send), receiver = device(receive);
    final screen = GlobalKey();
    final store = DeckStore(await SharedPreferences.getInstance());
    await t.pumpWidget(RepaintBoundary(
        key: screen, child: ReleaseDeck(store: store, initial: const Deck())));
    await t.pumpAndSettle();
    // 同一对真实会话。收窄窗口时仅隐藏发送页，保留配对与待确认清单。
    Navigator.of(t.element(find.byType(Dashboard)))
        .push(MaterialPageRoute<void>(
            builder: (_) => LayoutBuilder(builder: (ctx, box) {
                  final narrow = box.maxWidth < 720;
                  final width = narrow ? box.maxWidth : box.maxWidth / 2 - 1;
                  return Stack(children: [
                    Positioned(
                        left: 0,
                        top: 0,
                        bottom: 0,
                        width: width,
                        child: Offstage(offstage: narrow, child: sender)),
                    Positioned(
                        right: 0,
                        top: 0,
                        bottom: 0,
                        width: width,
                        child: receiver),
                  ]);
                })));
    await t.pumpAndSettle();
    await press(t, find.widgetWithText(ChoiceChip, '接收').last);
    await t.pumpAndSettle();
    picker.nextBatch = [first, second];
    await press(t, _id('pick'));
    await t.pumpAndSettle();
    await press(t, _id('listen'));
    await waitForUi(t, () => _id('pairing').evaluate().isNotEmpty);
    final code = t.widget<SelectableText>(_id('pairing')).data!;
    await t.enterText(_id('code'), code);
    await press(t, _id('send'));
    await waitForUi(t, () => _id('accept').evaluate().isNotEmpty);
    await press(t, _id('accept'));
    await t.pumpAndSettle();
    expect(_id('conflicts'), findsOneWidget);
    expect(_text('logs (2).tar.gz'), findsOneWidget);
    await press(t, _id('rename.1'));
    await t.pumpAndSettle();
    await t.enterText(_id('receiveFileName'), '发布交接-现场A.txt');
    await press(t, _id('applyName'));
    await t.pumpAndSettle();
    await press(t, _id('rename.0'));
    await t.pumpAndSettle();
    await t.enterText(_id('receiveFileName'), '测试区日志-12月.tar.gz');
    await press(t, _id('applyName'));
    await t.pumpAndSettle();
    expect(inbox.listSync(), hasLength(1));
    for (final name in ['测试区日志-12月.tar.gz', '发布交接-现场A.txt']) {
      expect(find.descendant(of: find.byKey(send), matching: _text(name)),
          findsNothing);
      expect(find.descendant(of: find.byKey(receive), matching: _text(name)),
          findsOneWidget);
    }
    if (screenshots) {
      for (final secret in [home.path, code, 'RD1-', 'rd-save-names-']) {
        expect(_text(secret), findsNothing);
      }
      expect(_id('pairing'), findsNothing);
      expect(_id('digits'), findsNothing);
      await capture(t, screen, 'receive-names-desktop');
      t.view.physicalSize = const Size(390, 844);
      await t.pumpAndSettle();
      expect(find.byKey(send), findsNothing);
      expect(_text('测试区日志-12月.tar.gz'), findsOneWidget);
      expect(inbox.listSync(), hasLength(1));
      await capture(t, screen, 'receive-names-phone');
      t.view.physicalSize = const Size(1440, 900);
      await t.pumpAndSettle();
    }
    await press(t, _id('confirmNames'));
    await waitForUi(
        t,
        () =>
            _text('发送完成。').evaluate().isNotEmpty &&
            _text('接收完成，已逐项校验').evaluate().isNotEmpty);
    expect(inbox.listSync(), hasLength(3));
    expect(old.readAsStringSync(), 'untouched');
    for (final (file, name) in [
      (first, '测试区日志-12月.tar.gz'),
      (second, '发布交接-现场A.txt')
    ]) {
      expect(sha256.convert(local(name).readAsBytesSync()),
          sha256.convert(file.readAsBytesSync()));
      expect(find.descendant(of: find.byKey(send), matching: _text(name)),
          findsNothing);
      expect(
          find.descendant(
              of: find.byKey(send),
              matching: _text(file.uri.pathSegments.last)),
          findsWidgets);
      expect(find.descendant(of: find.byKey(receive), matching: _text(name)),
          findsOneWidget);
    }
    for (final secret in [home.path, code]) {
      expect(_text(secret), findsNothing);
    }
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(t.takeException(), isNull);
    stdout.writeln(jsonEncode({
      'acceptance': 'direct-local-names-v1',
      'received': 2,
      'beforeConfirm': 0,
      'existingPreserved': true,
      'allHashesMatch': true,
      'senderKeptOriginalNames': true,
    }));
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: Platform.isMacOS, timeout: const Timeout(Duration(minutes: 2)));
}
