import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_page.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show FixturePicker, press, waitForUi;

Finder _id(String name) => find.byKey(ValueKey('direct.$name'));
Finder _text(String value) => find.textContaining(value, findRichText: true);
const _desktop = Size(1280, 720);
const _narrow = Size(390, 844);

ThemeData _theme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final colors = ColorScheme.fromSeed(
          seedColor: const Color(0xff235fd6), brightness: brightness)
      .copyWith(
          surface: dark ? const Color(0xff1a212c) : Colors.white,
          primary: dark ? const Color(0xff94bbff) : const Color(0xff205dcc),
          onSurface: dark ? const Color(0xffedf1f7) : const Color(0xff192334),
          primaryContainer:
              dark ? const Color(0xff203a60) : const Color(0xffe6efff),
          onPrimaryContainer:
              dark ? const Color(0xffc4daff) : const Color(0xff154cae),
          onSurfaceVariant:
              dark ? const Color(0xffabb8ca) : const Color(0xff56657a),
          outlineVariant:
              dark ? const Color(0xff303c4e) : const Color(0xffdfe5ed));
  return ThemeData(
      useMaterial3: true,
      colorScheme: colors,
      scaffoldBackgroundColor:
          dark ? const Color(0xff111720) : const Color(0xfff6f8fb),
      appBarTheme: AppBarTheme(backgroundColor: colors.surface, elevation: 0));
}

void main() {
  if (Platform.isMacOS) return;
  final screenshots =
      Platform.environment['RELEASEDECK_CAPTURE_HISTORY'] == '1';
  if (screenshots) setUpAll(loadFonts);
  final local = InternetAddress.loopbackIPv4;
  late Directory root;
  late List<File> files;
  late FixturePicker picker;
  late GlobalKey key;
  setUp(() {
    key = GlobalKey();
    SharedPreferences.setMockInitialValues({});
    root = Directory.systemTemp.createTempSync('rd-local-history-');
    addTearDown(() => root.deleteSync(recursive: true));
    final previous = FilePicker.platform;
    FilePicker.platform = picker = FixturePicker();
    addTearDown(() => FilePicker.platform = previous);
    files = [
      for (final (index, name)
          in ['发布草案.md', '交付说明.md', '验收报告.csv', '资源清单.csv', '测试反馈.txt'].indexed)
        File.fromUri(root.uri.resolve(name))
          ..writeAsBytesSync(List.filled((index + 1) * 1024, 65 + index))
    ];
  });

  Future<void> mount(WidgetTester t, {Size size = _desktop}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.platformDispatcher.clearPlatformBrightnessTestValue);
    await t.pumpWidget(RepaintBoundary(
        key: key,
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _theme(Brightness.light),
            darkTheme: _theme(Brightness.dark),
            home: DirectPage(
                addresses: () async => [local],
                discover: () => const Stream.empty()))));
  }

  Future<void> tap(WidgetTester t, Finder target) async {
    await press(t, target);
    await t.pumpAndSettle();
  }

  Future<void> pick(WidgetTester t, int i) async {
    picker.files.add(files[i]);
    await tap(t, _id('pick'));
  }

  // 每次使用新的真实会话和独立接收目录。在第二件落盘后、回执前可控地断线。
  Future<Directory> send(WidgetTester t, List<int> expected,
      {bool decline = false, bool loseReceipt = false}) async {
    final rx = DirectTransfer();
    addTearDown(rx.cancel);
    final target = root.createTempSync('peer-');
    final offered = <String>[];
    final code =
        await t.runAsync(() => rx.listenBatch(local, accept: (offers) async {
              offered.addAll(offers.map((item) => item.name));
              return decline ? null : target;
            }, onSaved: (index) {
              if (loseReceipt && index == 1) rx.cancel();
            }));
    await t.enterText(_id('code'), code!);
    await press(t, _id('send'));
    await waitForUi(t, () => _id('send').evaluate().isNotEmpty);
    final count = await t.runAsync(() async {
      try {
        return (await rx.receivedBatch.timeout(const Duration(seconds: 5)))
            .length;
      } on BatchTransferFailure catch (e) {
        return e.completed;
      }
    });
    expect(offered, [for (final i in expected) files[i].uri.pathSegments.last]);
    expect(
        count,
        decline
            ? 0
            : loseReceipt
                ? 2
                : expected.length);
    expect(target.listSync(), hasLength(count!));
    return target;
  }

  Future<Directory> receive(WidgetTester t, {bool refuse = false}) async {
    final inbox = root.createTempSync('inbox-');
    File.fromUri(inbox.uri.resolve('验收报告.csv')).writeAsStringSync('old');
    picker.folder = inbox.path;
    await tap(t, find.widgetWithText(ChoiceChip, '接收'));
    await tap(t, _id('listen'));
    await waitForUi(t, () => _id('pairing').evaluate().isNotEmpty);
    final code = t.widget<SelectableText>(_id('pairing')).data!;
    final tx = DirectTransfer();
    addTearDown(tx.cancel);
    late Future<void> sent;
    await t.runAsync(() async {
      sent = tx.send(code, files[2]);
      sent.ignore();
    });
    await waitForUi(t, () => _id('accept').evaluate().isNotEmpty);
    if (refuse) {
      await tap(t, find.text('拒绝'));
      await waitForUi(t, () => _id('listen').evaluate().isNotEmpty);
      final rejected = await t.runAsync(() async {
        try {
          await sent.timeout(const Duration(seconds: 5));
          return false;
        } on TransferFailure {
          return true;
        }
      });
      expect(rejected, isTrue);
      expect(inbox.listSync(), hasLength(1));
      return inbox;
    }
    await tap(t, _id('accept'));
    await tap(t, _id('keepBoth'));
    await waitForUi(t, () => _id('location').evaluate().isNotEmpty);
    await t.runAsync(() => sent.timeout(const Duration(seconds: 5)));
    expect(
        File.fromUri(inbox.uri.resolve('验收报告.csv')).readAsStringSync(), 'old');
    expect(File.fromUri(inbox.uri.resolve('验收报告 (2).csv')).readAsBytesSync(),
        files[2].readAsBytesSync());
    return inbox;
  }

  Future<void> snapshot(WidgetTester t, String layout) async {
    for (final private in [
      'RD1-',
      local.address,
      root.path,
      Directory.current.path,
      Directory.systemTemp.path,
      'SHA-256',
      for (final file in files)
        sha256.convert(file.readAsBytesSync()).toString()
    ]) {
      expect(_text(private), findsNothing);
    }
    expect(t.takeException(), isNull);
    if (screenshots) await capture(t, key, 'direct-history-$layout');
  }

  testWidgets('本页收发记录：真实多轮回环、拒收、改名、回执丢失、查看位置和清空', (t) async {
    await mount(t);
    await pick(t, 0);
    await send(t, [0], decline: true);
    await tap(t, _id('clear'));
    await pick(t, 1);
    await send(t, [1]);
    final inbox = await receive(t);
    await tap(t, find.widgetWithText(ChoiceChip, '发送'));
    await pick(t, 3);
    await pick(t, 4);
    await send(t, [3, 4], loseReceipt: true);
    expect(_id('review.1'), findsOneWidget);
    await tap(t, _id('history'));
    expect(t.widget<Text>(_id('history.outcome.4')).data, '待核实');
    expect(t.widget<Text>(_id('history.status.4.0')).data, contains('对方已确认保存'));
    expect(t.widget<Text>(_id('history.status.4.1')).data, contains('回执不明'));
    expect(_id('history.add.4.1'), findsNothing);
    expect(t.widget<Text>(_id('history.outcome.3')).data, '成功');
    expect(find.text('验收报告 (2).csv'), findsOneWidget);
    expect(_id('history.add.3.0'), findsNothing);
    await snapshot(t, 'desktop');
    t.view.physicalSize = _narrow;
    t.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await t.pumpAndSettle();
    await snapshot(t, 'phone');
    await tap(t, _id('history.location.3'));
    expect(_text(inbox.path), findsOneWidget);
    await tap(t, find.text('关闭'));
    await t.scrollUntilVisible(_id('history.outcome.1'), 180);
    await t.pumpAndSettle();
    expect(t.widget<Text>(_id('history.outcome.1')).data, '失败');
    expect(_id('history.add.1.0'), findsNothing);
    expect(_id('history.add.2.0'), findsOneWidget);
    await tap(t, _id('history.clear'));
    await tap(t, find.text('取消'));
    expect(_id('history.outcome.1'), findsOneWidget);
    await tap(t, _id('history.clear'));
    await tap(t, _id('history.confirmClear'));
    expect(_id('review.1'), findsOneWidget);
    expect(inbox.listSync(), hasLength(2));
    await tap(t, _id('history'));
    expect(find.text('本页暂无文件收发记录'), findsOneWidget);
    expect(_id('history.clear'), findsNothing);
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('早先已确认文件可逐件回到待发，配对码不复用，替换同长度原件在连接前阻断', (t) async {
    await mount(t, size: _narrow);
    await pick(t, 0);
    await send(t, [0]);
    await pick(t, 1);
    await send(t, [1]);
    await t.enterText(_id('code'), 'stale-test-only');
    await tap(t, _id('history'));
    await tap(t, _id('history.add.1.0'));
    await waitForUi(t, () => _id('remove.0').evaluate().isNotEmpty);
    expect(t.widget<TextField>(_id('code')).controller!.text, isEmpty);
    expect(_id('replace.0'), findsOneWidget);
    await tap(t, _id('history'));
    expect(_id('history.add.1.0'), findsNothing);
    await tap(t, _id('history.add.2.0'));
    await waitForUi(t, () => _id('remove.1').evaluate().isNotEmpty);
    final delivered = await send(t, [0, 1]);
    for (final file in files.take(2)) {
      expect(
          File.fromUri(delivered.uri.resolve(file.uri.pathSegments.last))
              .readAsBytesSync(),
          file.readAsBytesSync());
    }
    await tap(t, _id('forget'));
    await tap(t, _id('history'));
    expect(_id('history.outcome.3'), findsNothing);
    await tap(t, _id('history.add.1.0'));
    await waitForUi(t, () => _id('remove.0').evaluate().isNotEmpty);
    files[0].writeAsBytesSync(List.filled(files[0].lengthSync(), 9));
    final rx = DirectTransfer();
    addTearDown(rx.cancel);
    var offered = false;
    final code = await t.runAsync(() => rx.listen(local, accept: (_) async {
          offered = true;
          return null;
        }));
    await t.enterText(_id('code'), code!);
    await press(t, _id('send'));
    await waitForUi(t, () => _text('第 1 个文件已变化').evaluate().isNotEmpty);
    expect(offered, isFalse);
    expect(t.widget<FilledButton>(_id('send')).onPressed, isNull);
    await tap(t, _id('clear'));
    await tap(t, _id('history'));
    expect(_id('history.add.1.0'), findsNothing);
    expect(_text('请重新选择'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('文字和未同意的请求不进文件记录，离开页面后忘记旧批次', (t) async {
    await mount(t);
    const message = '仅本页文字内容';
    final rx = DirectTransfer();
    addTearDown(rx.cancel);
    final code =
        await t.runAsync(() => rx.listenText(local, accept: (_) async => true));
    await tap(t, _id('textMode'));
    await t.enterText(_id('textInput'), message);
    await t.enterText(_id('code'), code!);
    await press(t, _id('send'));
    await waitForUi(t, () => _text('对方已确认接收并校验文字').evaluate().isNotEmpty);
    expect(
        await t.runAsync(
            () => rx.receivedText.timeout(const Duration(seconds: 5))),
        message);
    await tap(t, _id('textMode'));
    await receive(t, refuse: true);
    await tap(t, _id('history'));
    expect(_text('验收报告.csv'), findsNothing);
    expect(_text(message), findsNothing);
    expect(find.text('本页暂无文件收发记录'), findsOneWidget);
    await t.pageBack();
    await t.pumpAndSettle();
    await tap(t, find.widgetWithText(ChoiceChip, '发送'));
    await pick(t, 2);
    await send(t, [2]);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
    await mount(t);
    await tap(t, _id('history'));
    expect(find.text('本页暂无文件收发记录'), findsOneWidget);
  });

  testWidgets('原件缺失时不清空已选文件，也不能加入不可用文件', (t) async {
    await mount(t);
    await pick(t, 1);
    await send(t, [1]);
    await pick(t, 2);
    files[1].renameSync(File.fromUri(root.uri.resolve('moved.md')).path);
    await tap(t, _id('history'));
    await tap(t, _id('history.add.1.0'));
    await waitForUi(t, () => _text('原文件已变化或不可用').evaluate().isNotEmpty);
    expect(find.text('验收报告.csv'), findsOneWidget);
    expect(_id('remove.1'), findsNothing);
    expect(_text(root.path), findsNothing);
  });

  testWidgets('上限 20 次，失败记录不允许重发也不保留输入码', (t) async {
    await mount(t);
    await pick(t, 0);
    for (var i = 0; i < 21; i++) {
      await t.enterText(_id('code'), 'not-pairing-$i');
      await tap(t, _id('send'));
    }
    await tap(t, _id('history'));
    expect(_id('history.batch.21'), findsOneWidget);
    expect(_text('not-pairing-'), findsNothing);
    await t.scrollUntilVisible(_id('history.batch.2'), 300);
    await t.pumpAndSettle();
    expect(_id('history.batch.1'), findsNothing);
    expect(_id('history.add.2.0'), findsNothing);
  });
}
