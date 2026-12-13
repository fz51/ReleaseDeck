import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'widget_test.dart' show TestTransport, project;

const _key = 'releaseDeck.preferences.v1';
const _reserve = 'storageReserveMiB';
Finder get _field => find.byKey(const ValueKey('settings.storageReserveMiB'));

Future<void> _reveal(WidgetTester t, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    await t.scrollUntilVisible(finder, 200,
        scrollable: find
            .descendant(
                of: find.byType(SettingsPage),
                matching: find.byType(Scrollable))
            .first);
  }
  await Scrollable.ensureVisible(t.element(finder), alignment: 0.45);
  await t.pumpAndSettle();
}

Future<void> _open(WidgetTester t, {bool phone = false}) async {
  if (phone) {
    await t.tap(find.byTooltip('项目列表'));
    await t.pumpAndSettle();
    final settings = find.text('设置与更新');
    await t.ensureVisible(settings);
    await t.tap(settings);
  } else {
    await t.tap(find.byTooltip('设置'));
  }
  await t.pumpAndSettle();
  await _reveal(t, _field);
}

Future<void> _choose(WidgetTester t, String label) async {
  await t.tap(_field);
  await t.pumpAndSettle();
  final item = find.text(label).last;
  await t.ensureVisible(item);
  await t.tap(item);
  await t.pumpAndSettle();
}

Future<void> _save(WidgetTester t) async {
  await t.tap(find.text('保存设置'));
  await t.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_STORAGE'] == '1';
  setUpAll(() async {
    if (!render) return;
    await loadFonts();
    final loader = FontLoader('Segoe UI');
    for (final weight in ['Regular', 'Bold']) {
      final font =
          await File('$captureDirectory/NotoSansSC-$weight.otf').readAsBytes();
      loader.addFont(Future.value(ByteData.sublistView(font)));
    }
    await loader.load();
  });

  test('缺省和旧版偏好只有基础检查，各档余量按整数 MiB 往返，零值不写入', () {
    const options = [0, 256, 512, 1024, 2048, 5120, 10240, 51200];
    expect(storageReserveOptionsMiB, options);
    for (final value in [
      const Preferences(),
      Preferences.parse(null),
      Preferences.parse('{"sessionMinutes":5}'),
      Preferences.parse('{"storageReserveMiB":0}'),
    ]) {
      expect(value.storageReserveInvalid, isFalse);
      expect(value.storageReserveMiB, 0);
      expect(value.toJson().containsKey(_reserve), isFalse);
    }
    for (final n in options) {
      final value = Preferences(storageReserveMiB: n, sessionMinutes: 0);
      expect(value.toJson()[_reserve], n == 0 ? null : n);
      final restored = Preferences.parse(jsonEncode(value));
      expect(restored.storageReserveInvalid, isFalse);
      expect(restored.storageReserveMiB, n);
      expect(restored.sessionMinutes, 0);
    }
  });

  test('显式空值、非整数和未支持档位不能按零余量重新保存', () {
    for (final invalid in [
      null,
      false,
      '512',
      0.0,
      256.0,
      -1,
      768,
      65536,
      [256],
      {'value': 256}
    ]) {
      final prefs = Preferences.parse(jsonEncode({
        _reserve: invalid,
        'theme': 'dark',
        'preflightParallelism': 2,
      }));
      expect(prefs.storageReserveInvalid, isTrue, reason: '$invalid');
      expect(prefs.theme, ThemeMode.dark);
      expect(prefs.preflightParallelism, 2);
      expect(prefs.toJson, throwsFormatException);
    }
    expect(const Preferences(storageReserveMiB: 999).storageReserveInvalid,
        isTrue);
  });

  test('整份偏好无法解析时也必须重新确认余量', () async {
    for (final value in ['{', '[]', '{"project":3}', 42]) {
      SharedPreferences.setMockInitialValues({_key: value});
      final store = DeckStore(await SharedPreferences.getInstance());
      expect(store.preferences().recovered, isTrue);
      expect(store.preferences().storageReserveInvalid, isTrue);
    }
  });

  late GlobalKey screen;
  late TestTransport transport;
  Future<DeckStore> mount(WidgetTester t,
      {String? initial, bool phone = false}) async {
    if (initial != null) {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(() async => t.pumpWidget(const SizedBox()));
      SharedPreferences.setMockInitialValues({_key: initial});
      transport = TestTransport();
    } else {
      await t.pumpWidget(const SizedBox());
      await t.pumpAndSettle();
      SharedPreferences.resetStatic();
    }
    final store = DeckStore(await SharedPreferences.getInstance());
    if (initial != null) await store.save(const Deck(projects: [project]));
    screen = GlobalKey();
    await t.pumpWidget(RepaintBoundary(
        key: screen,
        child: ReleaseDeck(
            store: store, initial: store.load(), transport: transport)));
    await t.pumpAndSettle();
    return store;
  }

  for (final phone in [false, true]) {
    final platform = phone ? 'phone' : 'desktop';
    testWidgets('空间设置样图 $platform，保存后重启生效，改回基础检查移除字段', (t) async {
      final theme = phone ? ThemeMode.dark : ThemeMode.light;
      final store = await mount(t,
          phone: phone,
          initial: jsonEncode(Preferences(
              theme: theme, autoCheck: false, preflightParallelism: 2)));
      await _open(t, phone: phone);
      expect(Theme.of(t.element(_field)).brightness,
          phone ? Brightness.dark : Brightness.light);
      expect(find.text('仅检查基础容量'), findsOneWidget);
      await _choose(t, '2 GiB');
      expect(store.preferences().storageReserveMiB, 0);
      expect(find.textContaining('每个卷须至少剩余 2 GiB'), findsOneWidget);
      expect(find.textContaining('含续发和接力'), findsOneWidget);
      await _reveal(t, _field);
      if (render) await capture(t, screen, 'storage-settings-$platform');
      await _save(t);
      expect(find.byType(SettingsPage), findsNothing);
      expect(store.preferences().storageReserveMiB, 2048);
      final reopened = await mount(t, phone: phone);
      expect(reopened.preferences().storageReserveMiB, 2048);
      expect(reopened.preferences().preflightParallelism, 2);
      await _open(t, phone: phone);
      expect(find.text('2 GiB'), findsOneWidget);
      await _choose(t, '仅检查基础容量');
      await _save(t);
      expect(reopened.preferences().storageReserveMiB, 0);
      final raw = (await SharedPreferences.getInstance()).getString(_key)!;
      expect(jsonDecode(raw).containsKey(_reserve), isFalse);
      expect(transport.calls, isEmpty);
      expect(t.takeException(), isNull);
    },
        variant: TargetPlatformVariant.only(
            phone ? TargetPlatform.android : TargetPlatform.windows));
  }

  testWidgets('手机大字模式下错误值需主动选择并保存，返回不解除暂停', (t) async {
    t.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    const invalid =
        '{"theme":"dark","sessionMinutes":0,"storageReserveMiB":512.0}';
    final store = await mount(t, phone: true, initial: invalid);
    await _open(t, phone: true);
    expect(find.textContaining('在线项目发版已暂停'), findsOneWidget);
    await _save(t);
    expect(find.textContaining('重新选择每卷最低余量'), findsOneWidget);
    expect(store.preferences().storageReserveInvalid, isTrue);
    await _reveal(t, _field);
    await _choose(t, '512 MiB');
    await t.pageBack();
    await t.pumpAndSettle();
    expect((await SharedPreferences.getInstance()).getString(_key), invalid);
    await _open(t, phone: true);
    await _choose(t, '512 MiB');
    expect(store.preferences().storageReserveInvalid, isTrue);
    await _save(t);
    final prefs = (await mount(t, phone: true)).preferences();
    expect(prefs.storageReserveInvalid, isFalse);
    expect(prefs.storageReserveMiB, 512);
    expect(prefs.theme, ThemeMode.dark);
    expect(prefs.sessionMinutes, 0);
    expect(transport.calls, isEmpty);
    expect(t.takeException(), isNull);
  });
}
