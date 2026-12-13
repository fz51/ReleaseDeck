import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_page.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show FixturePicker, press, waitForUi;

Finder _id(String key) => find.byKey(ValueKey('direct.$key'));
Finder _message(String value) => find.textContaining(value, findRichText: true);

class _NoDirectory extends FixturePicker {
  int calls = 0;
  @override
  Future<String?> getDirectoryPath(
      {String? dialogTitle,
      bool lockParentWindow = false,
      String? initialDirectory}) async {
    calls++;
    return null;
  }
}

void main() {
  final screenshots =
      Platform.environment['RELEASEDECK_CAPTURE_DIRECT_TEXT'] == '1';
  if (screenshots) setUpAll(loadFonts);
  final loopback = InternetAddress.loopbackIPv4;
  const desktop = Size(1280, 720);
  const narrow = Size(390, 844);
  const text = '交接提醒\n\n测试环境已更新。请在发布前核对版本清单，完成后再通知同事。';
  late GlobalKey key;
  late _NoDirectory picker;
  late List<String> copies;
  late int reads;

  setUp(() {
    key = GlobalKey();
    SharedPreferences.setMockInitialValues({});
    final previous = FilePicker.platform;
    FilePicker.platform = picker = _NoDirectory();
    addTearDown(() => FilePicker.platform = previous);
    copies = [];
    reads = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copies.add(call.arguments['text'] as String);
      }
      if (call.method == 'Clipboard.getData') reads++;
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
  });

  Future<void> tap(WidgetTester t, Finder target) async {
    await press(t, target);
    await t.pumpAndSettle();
  }

  Future<void> mount(WidgetTester t, {int? port}) async {
    t.view.physicalSize = desktop;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    Widget device() => DirectPage(
        addresses: () async => [loopback],
        discover: () => port == null
            ? const Stream.empty()
            : NearbyTransfer.discover(loopbackPort: port),
        createNearby: () => NearbyTransfer.loopback(port!));
    final sender = device(), receiver = device();
    await t.pumpWidget(RepaintBoundary(
        key: key,
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            home: LayoutBuilder(builder: (context, box) {
              final compact = box.maxWidth < 720;
              final width = compact ? box.maxWidth : box.maxWidth / 2 - 1;
              final colors = ColorScheme.fromSeed(
                      seedColor: const Color(0xff235fd6),
                      brightness: compact ? Brightness.dark : Brightness.light)
                  .copyWith(
                      surface: compact ? const Color(0xff1a212c) : Colors.white,
                      primary: compact
                          ? const Color(0xff94bbff)
                          : const Color(0xff205dcc),
                      onSurface: compact
                          ? const Color(0xffedf1f7)
                          : const Color(0xff192334),
                      onSurfaceVariant: compact
                          ? const Color(0xffabb8ca)
                          : const Color(0xff56657a),
                      primaryContainer: compact
                          ? const Color(0xff203a60)
                          : const Color(0xffe6efff),
                      onPrimaryContainer: compact
                          ? const Color(0xffc4daff)
                          : const Color(0xff154cae));
              return Theme(
                  data: ThemeData(
                      useMaterial3: true,
                      colorScheme: colors,
                      appBarTheme: AppBarTheme(
                          backgroundColor: colors.surface, elevation: 0),
                      scaffoldBackgroundColor: compact
                          ? const Color(0xff111720)
                          : const Color(0xfff6f8fb),
                      inputDecorationTheme: const InputDecorationTheme(
                          border: OutlineInputBorder())),
                  child: Stack(children: [
                    Positioned(
                        left: 0,
                        top: 0,
                        bottom: 0,
                        width: width,
                        child: Offstage(offstage: compact, child: sender)),
                    Positioned(
                        right: 0,
                        top: 0,
                        bottom: 0,
                        width: width,
                        child: receiver),
                  ]));
            }))));
    await tap(t, find.widgetWithText(ChoiceChip, '接收').last);
    await tap(t, _id('textMode').last);
    await tap(t, _id('textMode').first);
    expect(_id('textInput'), findsOneWidget);
    expect(_id('pick'), findsNothing);
    await t.enterText(_id('textInput'), text);
    await t.pumpAndSettle();
  }

  Future<void> snapshot(WidgetTester t, String suffix) async {
    expect(_id('pairing'), findsNothing);
    expect(_id('digits'), findsNothing);
    for (final secret in [
      'RD1-',
      Directory.current.path,
      Directory.systemTemp.path
    ]) {
      expect(_message(secret), findsNothing);
    }
    for (final input in t.widgetList<TextField>(_id('code'))) {
      expect(input.controller!.text, isEmpty);
    }
    expect(copies, isEmpty);
    expect(t.takeException(), isNull);
    if (screenshots) await capture(t, key, 'direct-text-$suffix');
  }

  testWidgets('真实双页文字直传：确认前无正文，接收后手动复制及清除', (t) async {
    await mount(t);
    await tap(t, _id('listen'));
    await waitForUi(t, () => _id('pairing').evaluate().isNotEmpty);
    final code = t.widget<SelectableText>(_id('pairing')).data!;
    await t.enterText(_id('code'), code);
    await tap(t, _id('send'));
    await waitForUi(t, () => _id('acceptText').evaluate().isNotEmpty);
    expect(_message(text), findsNothing);
    expect(_id('receivedText'), findsNothing);
    expect(_id('copyText'), findsNothing);
    expect(_message(sha256.convert(utf8.encode(text)).toString()),
        findsNWidgets(2));
    expect(_id('accept'), findsNothing);
    await snapshot(t, 'review');
    await tap(t, _id('acceptText'));
    await waitForUi(
        t,
        () =>
            _id('receivedText').evaluate().isNotEmpty &&
            _message('对方已确认接收并校验文字').evaluate().isNotEmpty);
    expect(t.widget<Text>(_id('receivedText')).data, text);
    expect(t.widget<TextField>(_id('textInput')).controller!.text, isEmpty);
    expect(_message('已保存'), findsNothing);
    expect(_id('location'), findsNothing);
    expect(picker.calls, 0);
    expect(reads, 0);
    await snapshot(t, 'desktop');
    t.view.physicalSize = narrow;
    await t.pumpAndSettle();
    await snapshot(t, 'phone');
    await tap(t, _id('copyText'));
    expect(copies, [text]);
    await tap(t, _id('clearText'));
    expect(_id('receivedText'), findsNothing);
    expect(_message(text), findsNothing);
    expect(_id('listen'), findsOneWidget);
    expect(copies, [text]);
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);

  for (final agree in [false, true]) {
    testWidgets('真实附近文字：双方核对再显示请求，${agree ? "同意后只显示不自动复制" : "拒绝后无正文和文件"}',
        (t) async {
      final port = await t.runAsync(() async {
        final socket = await RawDatagramSocket.bind(loopback, 0);
        final value = socket.port;
        final closed = socket.drain<void>();
        socket.close();
        await closed;
        return value;
      });
      await mount(t, port: port!);
      await tap(t, _id('discover'));
      await tap(t, _id('visible'));
      await waitForUi(t, () => find.byType(ListTile).evaluate().isNotEmpty);
      await tap(t, find.byType(ListTile));
      await waitForUi(t, () => _id('digits').evaluate().length == 2);
      expect(t.widget<Text>(_id('digits').first).data,
          t.widget<Text>(_id('digits').last).data);
      expect(_id('textHash'), findsNothing);
      expect(_message(text), findsNothing);
      await tap(t, _id('match').last);
      expect(_id('acceptText'), findsNothing);
      await tap(t, _id('match'));
      await waitForUi(t, () => _id('declineText').evaluate().isNotEmpty);
      expect(_id('receivedText'), findsNothing);
      if (agree) {
        await tap(t, _id('acceptText'));
        await waitForUi(
            t,
            () =>
                _id('receivedText').evaluate().isNotEmpty &&
                _message('对方已确认接收并校验文字').evaluate().isNotEmpty);
        expect(t.widget<Text>(_id('receivedText')).data, text);
        await tap(t, _id('textMode').last);
        await tap(t, _id('textMode').last);
        expect(_message(text), findsNothing);
      } else {
        await tap(t, _id('declineText'));
        await waitForUi(t, () => _message('接收方未同意接收文字').evaluate().isNotEmpty);
      }
      expect(_id('copyText'), findsNothing);
      expect(_id('receivedText'), findsNothing);
      expect(_id('location'), findsNothing);
      expect(picker.calls, 0);
      expect(copies, isEmpty);
      expect(reads, 0);
      expect(t.takeException(), isNull);
    }, skip: Platform.isMacOS);
  }
  testWidgets('窄屏文字模式不挪用文件队列，非法输入与过长粘贴禁止发送，切回时忘记草稿', (t) async {
    t.view.physicalSize = const Size(320, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
        home: DirectPage(
            addresses: () async => [loopback],
            discover: () => const Stream.empty())));
    final source = File('test/fixtures/site-v1.zip').absolute;
    picker.files.add(source);
    await tap(t, _id('pick'));
    await tap(t, _id('textMode'));
    expect(find.text('site-v1.zip'), findsNothing);
    expect(_id('folder'), findsNothing);
    for (final value in [
      ' ',
      'hello\u202e.txt',
      'ok\u0000',
      'a' * (directMaxTextBytes + 1)
    ]) {
      await t.enterText(_id('textInput'), value);
      await t.pumpAndSettle();
      expect(t.widget<FilledButton>(_id('send')).onPressed, isNull);
    }
    await t.enterText(_id('textInput'), text);
    await t.pumpAndSettle();
    expect(t.widget<FilledButton>(_id('send')).onPressed, isNotNull);
    await t.enterText(_id('textInput'), 'a' * (directMaxTextBytes + 1));
    await t.pumpAndSettle();
    expect(t.widget<FilledButton>(_id('send')).onPressed, isNull);
    expect(t.widget<TextField>(_id('textInput')).controller!.text, text);
    await tap(t, _id('textMode'));
    expect(find.text('site-v1.zip'), findsOneWidget);
    await tap(t, _id('textMode'));
    expect(t.widget<TextField>(_id('textInput')).controller!.text, isEmpty);
    expect(t.widget<FilledButton>(_id('send')).onPressed, isNull);
    expect(copies, isEmpty);
    expect(reads, 0);
    expect(t.takeException(), isNull);
  }, skip: Platform.isMacOS);
}
