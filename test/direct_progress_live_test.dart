import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/direct_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show FixturePicker, press;

Finder _id(String key) => find.byKey(ValueKey('direct.$key'));
Finder _text(String value) => find.textContaining(value, findRichText: true);

Future<void> _until(
    WidgetTester t, String step, bool Function() condition) async {
  final elapsed = Stopwatch()..start();
  while (!condition()) {
    if (elapsed.elapsed > const Duration(seconds: 45)) fail('等待$step超时');
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await t.pump(const Duration(milliseconds: 16));
  }
}

ThemeData _theme(bool compact) {
  final colors = ColorScheme.fromSeed(
    seedColor: const Color(0xff235fd6),
    brightness: compact ? Brightness.dark : Brightness.light,
  ).copyWith(
    primary: compact ? const Color(0xff94bbff) : const Color(0xff205dcc),
    primaryContainer:
        compact ? const Color(0xff203a60) : const Color(0xffe6efff),
    onPrimaryContainer:
        compact ? const Color(0xffc4daff) : const Color(0xff154cae),
    surface: compact ? const Color(0xff1a212c) : Colors.white,
    onSurface: compact ? const Color(0xffedf1f7) : const Color(0xff192334),
    onSurfaceVariant:
        compact ? const Color(0xffabb8ca) : const Color(0xff56657a),
    outlineVariant: compact ? const Color(0xff303c4e) : const Color(0xffdfe5ed),
  );
  return ThemeData(
      useMaterial3: true,
      colorScheme: colors,
      scaffoldBackgroundColor:
          compact ? const Color(0xff111720) : const Color(0xfff6f8fb),
      appBarTheme: AppBarTheme(backgroundColor: colors.surface, elevation: 0));
}

void main() {
  final screenshots =
      Platform.environment['RELEASEDECK_CAPTURE_PROGRESS'] == '1';
  if (screenshots) setUpAll(loadFonts);

  testWidgets('真实双页进度：手动确认后加密回环、实测速率与剩余时间、窄屏及保存回执', (t) async {
    final key = GlobalKey();
    final loopback = InternetAddress.loopbackIPv4;
    final root = Directory.systemTemp.createTempSync('rd-progress-');
    addTearDown(() => root.deleteSync(recursive: true));
    final inbox = Directory.fromUri(root.uri.resolve('receive'))..createSync();
    final previous = FilePicker.platform;
    final picker = FixturePicker()..folder = inbox.path;
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = previous);
    SharedPreferences.setMockInitialValues({});
    final files = <File>[];
    for (final (name, size) in [
      ('预览数据.bin', 512 * 1024),
      ('素材数据.bin', 4 * 1024 * 1024),
      ('索引数据.bin', 1536 * 1024)
    ]) {
      final bytes = Uint8List(size)
        ..first = 0x41
        ..last = 0x42;
      files.add(File.fromUri(root.uri.resolve(name))..writeAsBytesSync(bytes));
    }
    const desktop = Size(1280, 720);
    const narrow = Size(390, 844);
    t.view.physicalSize = desktop;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);

    // 两页始终是同一对真实会话，切换宽度只将左侧发送端移至幕后，不替换进度。
    Widget device() => DirectPage(
        addresses: () async => [loopback],
        discover: () => const Stream.empty());
    final sender = device(), receiver = device();
    await t.pumpWidget(RepaintBoundary(
        key: key,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          home: LayoutBuilder(builder: (context, box) {
            final compact = box.maxWidth < 720;
            final width = compact ? box.maxWidth : box.maxWidth / 2 - 1;
            return Theme(
                data: _theme(compact),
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
          }),
        )));
    await press(t, find.widgetWithText(ChoiceChip, '接收').last);
    await t.pumpAndSettle();
    // A second physical file with the same name must not replace the
    // already selected source. No receiver is listening at review time.
    final other = Directory.fromUri(root.uri.resolve('other/'))..createSync();
    final duplicate =
        File.fromUri(other.uri.resolve(files.first.uri.pathSegments.last))
          ..writeAsStringSync('different fixture bytes');
    picker.files.add(files.first);
    await press(t, _id('pick'));
    await t.pumpAndSettle();
    picker.nextBatch = [duplicate, ...files.skip(1)];
    await press(t, _id('pick'));
    await t.pumpAndSettle();
    expect(find.text('有 1 个文件重名'), findsOneWidget);
    expect(inbox.listSync(), isEmpty);
    expect(_id('pairing'), findsNothing);
    if (screenshots) await capture(t, key, 'direct-conflict');
    await press(t, _id('conflicts.add'));
    await t.pumpAndSettle();
    expect(_text('已选 3 个文件'), findsOneWidget);
    await press(t, _id('listen'));
    await _until(t, '回环配对', () => _id('pairing').evaluate().isNotEmpty);
    final code = t.widget<SelectableText>(_id('pairing')).data!;
    await t.enterText(_id('code'), code);
    await press(t, _id('send'));
    await _until(t, '接收确认', () => _id('accept').evaluate().isNotEmpty);
    expect(inbox.listSync(), isEmpty);
    expect(_id('speed'), findsNothing);
    expect(_id('prepared'), findsOneWidget);
    await press(t, _id('accept'));

    bool measured(int count, double min) {
      final rates = t.widgetList<Text>(_id('speed')).toList();
      if (_text('第 2 个  ·  素材数据.bin').evaluate().length != count ||
          rates.length != count ||
          !rates.every((v) => v.data!.endsWith('/s'))) {
        return false;
      }
      final bars = t.widgetList<LinearProgressIndicator>(_id('item'));
      return bars.length == count &&
          bars.every((bar) => bar.value! >= min && bar.value! < 1);
    }

    Future<void> verifyFrame(int count, String layout) async {
      expect(_id('total'), findsNWidgets(count));
      expect(_id('item'), findsNWidgets(count));
      expect(_id('eta'), findsNWidgets(count));
      expect(_id('pairing'), findsNothing);
      expect(_id('digits'), findsNothing);
      expect(_text('第 2 个  ·  素材数据.bin'), findsNWidgets(count));
      for (final eta in t.widgetList<Text>(_id('eta'))) {
        expect(eta.data, matches(RegExp('[0-9]')));
      }
      for (final secret in [
        'RD1-',
        'rd-progress-',
        code,
        root.path,
        Directory.current.path,
        Directory.systemTemp.path
      ]) {
        expect(_text(secret), findsNothing);
      }
      expect(t.takeException(), isNull);
      if (screenshots) await capture(t, key, 'progress-$layout');
    }

    await _until(t, '两端实际速率与时间估算', () => measured(2, 0.15));
    expect(_text('对方已确认保存 1 / 3'), findsOneWidget);
    expect(_text('已保存 1 / 3'), findsOneWidget);
    expect(t.widget<Text>(_id('phase').first).data, '正在发送');
    expect(t.widget<Text>(_id('phase').last).data, '正在接收');
    await verifyFrame(2, 'desktop');

    t.view.physicalSize = narrow;
    await t.pump();
    await _until(t, '窄屏接收速率', () => measured(1, 0.4));
    expect(t.widget<Text>(_id('phase')).data, '正在接收');
    await verifyFrame(1, 'phone');
    await _until(t, '保存完毕', () => _text('已保存 3 / 3').evaluate().isNotEmpty);
    t.view.physicalSize = desktop;
    await t.pump();
    await _until(
        t, '对端保存确认', () => _text('对方已确认保存 3 / 3').evaluate().isNotEmpty);
    expect(_id('speed'), findsNothing);
    expect(_id('eta'), findsNothing);
    expect(inbox.listSync(), hasLength(3));
    for (final file in files) {
      final result =
          File.fromUri(inbox.uri.resolve(file.uri.pathSegments.last));
      expect(result.lengthSync(), file.lengthSync());
      expect(sha256.convert(result.readAsBytesSync()),
          sha256.convert(file.readAsBytesSync()));
    }
    expect(t.takeException(), isNull);
    stdout.writeln(jsonEncode({
      'acceptance': 'direct-partial-selection-v1',
      'conflictsSkipped': 1,
      'beforeAccept': 0,
      'received': files.length,
      'allHashesMatch': true,
      'bytes': files.fold<int>(0, (sum, file) => sum + file.lengthSync()),
      'originalSelectionKept': true,
    }));
  }, skip: Platform.isMacOS, timeout: const Timeout(Duration(minutes: 2)));
}
