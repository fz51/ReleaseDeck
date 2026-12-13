import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/server_page.dart';
import 'package:releasedeck/direct_page.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:releasedeck/work_tabs.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'widget_test.dart' show dev, prod, project;
import 'manifest_editor_test.dart' show FixturePicker;
import 'capture_helpers.dart';

Finder id(String s) => find.byKey(ValueKey(s));
Future<void> wait(WidgetTester t, bool Function() check) async {
  final start = Stopwatch()..start();
  while (!check()) {
    if (start.elapsed.inSeconds > 30) fail('等待隔离直传夹具超时');
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 16)));
    await t.pump(const Duration(milliseconds: 24));
  }
}

Future<void> click(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.tap(f);
  await t.pumpAndSettle();
}

void main() {
  final render = Platform.environment['RELEASEDECK_CAPTURE_TABS'] == '1';
  if (render) setUpAll(loadFonts);
  testWidgets('两倍像素比、窄屏和深色下切换相同 SSH 地址的两个实例，返回正确原标签', (t) async {
    t.view.physicalSize = const Size(780, 1688);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await store.save(const Deck(projects: [project]));
    await store.savePreferences(
        const Preferences(autoCheck: false, theme: ThemeMode.dark));
    final key = GlobalKey();
    await t.pumpWidget(RepaintBoundary(
        key: key, child: ReleaseDeck(store: store, initial: store.load())));
    await t.pumpAndSettle();
    Future<State> visit(String name, String root) async {
      await click(t, find.widgetWithText(ChoiceChip, name));
      await click(t, find.byTooltip('管理配置'));
      await click(t, find.text('打开此主机终端'));
      expect(t.widget<ServerPage>(find.byType(ServerPage)).source!.service.root,
          root);
      return t.state(find.byType(ServerPage));
    }

    final a = await visit('开发', dev.root);
    await click(t, id('work.direct'));
    await click(t, id('direct.textMode'));
    await t.enterText(id('direct.textInput'), 'preview-only');
    await click(t, id('work.dashboard'));
    final b = await visit('生产', prod.root);
    expect(a,
        same(t.stateList(find.byType(ServerPage, skipOffstage: false)).first));
    expect(b, isNot(same(a)));
    expect(find.textContaining('开发 · 站点'), findsOneWidget);
    expect(find.textContaining('生产 · 站点'), findsOneWidget);
    if (render) await capture(t, key, 'tabs-mobile-dark');
    await click(t, id('work.dashboard'));
    expect(await visit('开发', dev.root), same(a));
    await click(t, id('work.direct'));
    expect(find.text('preview-only'), findsOneWidget);
    t.view.physicalSize = const Size(2880, 1800);
    await t.pumpAndSettle();
    await click(t, id('work.remote'));
    expect(t.state(find.byType(ServerPage)), same(a));
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('隐藏的直传标签等待接收，真实加密回环保持手动确认，未确认不写文件，不抢焦点', (t) async {
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('local-receive-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/transfer.bin')
      ..writeAsBytesSync(List<int>.generate(192 * 1024, (i) => i % 113));
    final inbox = Directory('${dir.path}/inbox')..createSync();
    final old = FilePicker.platform;
    FilePicker.platform = FixturePicker()..folder = inbox.path;
    addTearDown(() => FilePicker.platform = old);
    final status = ValueNotifier((label: '', attention: false));
    final page = DirectPage(
        addresses: () async => [InternetAddress.loopbackIPv4],
        onStatus: (s) =>
            status.value = (label: s.label, attention: s.attention));
    var area = WorkArea.direct;
    await t.pumpWidget(MaterialApp(home: StatefulBuilder(builder: (c, redraw) {
      return WorkTabs(
          active: area,
          open: (next) => redraw(() => area = next),
          remote: const Scaffold(body: Text('保持前台')),
          direct: page,
          home: const Scaffold(),
          remoteLabel: '',
          remoteAlert: false,
          transfer: status);
    })));
    await t.pumpAndSettle();
    await click(t, find.widgetWithText(ChoiceChip, '接收'));
    await t.tap(id('direct.listen'));
    await wait(t, () => id('direct.pairing').evaluate().isNotEmpty);
    final code = t.widget<SelectableText>(id('direct.pairing')).data!;
    await click(t, id('work.remote'));
    final sender = DirectTransfer();
    addTearDown(sender.cancel);
    var sent = false;
    final sending = sender.send(code, file).whenComplete(() => sent = true);
    sending.ignore();
    await wait(t, () => status.value.attention);
    expect(status.value.label, '待确认');
    expect(find.text('保持前台'), findsOneWidget);
    expect(find.textContaining('transfer.bin'), findsNothing);
    expect(id('direct.accept'), findsNothing);
    expect(inbox.listSync(), isEmpty);
    await click(t, id('work.direct'));
    await t.ensureVisible(id('direct.accept'));
    await t.tap(id('direct.accept'));
    await wait(t, () => status.value.label == '已接收');
    await wait(t, () => sent);
    await sending;
    expect(sha256.convert((inbox.listSync().single as File).readAsBytesSync()),
        sha256.convert(file.readAsBytesSync()));
    await t.pumpWidget(const SizedBox.shrink());
    status.dispose();
  });
}
