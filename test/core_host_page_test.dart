import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/settings.dart';
import 'package:releasedeck/update_panel.dart';

import 'package:shared_preferences/shared_preferences.dart';
import 'capture_helpers.dart';

void main() {
  final render = Platform.environment['RELEASEDECK_CAPTURE_ENGINE'] == '1';
  if (render) setUpAll(loadFonts);
  for (final small in [false, true]) {
    final size = small ? 'phone' : 'desktop';
    testWidgets('核心自检与开源许可 $size', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize =
          small ? const Size(390, 844) : const Size(1280, 720);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
      final updates = UpdateController(currentTag: comparisonTag);
      addTearDown(updates.dispose);
      await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
      await t.pumpAndSettle();
      final app = t.widget<MaterialApp>(find.byType(MaterialApp));
      final key = GlobalKey();
      await t.pumpWidget(RepaintBoundary(
          key: key,
          child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: small ? app.darkTheme : app.theme,
              home: SettingsPage(
                  initial: const Preferences(autoCheck: false),
                  deck: const Deck(),
                  store: store,
                  updates: updates))));
      await t.pumpAndSettle();
      final button = find.byKey(const ValueKey('settings.checkCore'));
      await t.scrollUntilVisible(button, 170,
          scrollable: find
              .descendant(
                  of: find.byType(SettingsPage),
                  matching: find.byType(Scrollable))
              .first);
      await Scrollable.ensureVisible(t.element(button), alignment: .5);
      await t.pumpAndSettle();
      await t.runAsync(() async {
        await t.tap(button);
        for (var i = 0; i < 400; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await t.pump();
          if (find.text('正在检测…').evaluate().isEmpty) break;
        }
      });
      await t.pumpAndSettle();
      expect(find.textContaining('检测通过'), findsOneWidget);
      expect(find.textContaining('整件摘要正常'), findsOneWidget);
      expect(t.takeException(), isNull);
      if (render) await capture(t, key, 'engine-$size');
      final license = find.text('Go 组件许可');
      await t.ensureVisible(license);
      await t.pumpAndSettle();
      await t.runAsync(() async {
        final data = await rootBundle.loadString('assets/go-LICENSE.txt');
        expect(
            data,
            await File('core/vendor/golang.org/x/crypto/LICENSE')
                .readAsString());
        expect(data,
            await File('core/vendor/golang.org/x/sys/LICENSE').readAsString());
        await t.tap(license);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await t.pumpAndSettle();
      expect(find.textContaining('Copyright 2009 The Go Authors.'),
          findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
}
