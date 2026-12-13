import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

class _NoTransport extends ServerTransport {
  int attempts = 0;
  @override
  Future<ServerSession> open(
      ServerHost host, Auth auth, Future<bool> Function(String) verify,
      {ServerCancellation? cancellation}) async {
    attempts++;
    throw StateError('The presentation test cannot start SSH.');
  }
}

class _FailingPicker extends FilePicker {
  int calls = 0;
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
    calls++;
    if (calls == 1) {
      throw const FormatException('picker-never-show-this-message');
    }
    return FilePickerResult([
      for (final name in ['a', 'b'])
        PlatformFile(
            name: name, path: '/picker-never-show-this-path/$name', size: 120)
    ]);
  }
}

void main() {
  final render = Platform.environment['RELEASEDECK_CAPTURE_AUTH'] == '1';
  if (render) setUpAll(loadFonts);
  for (final layout in ['desktop', 'scaled', 'narrow']) {
    testWidgets('远程主机簿直接授权 · $layout · 文件异常保密，多个返回值不读取', (t) async {
      final narrow = layout == 'narrow';
      final scaled = layout == 'scaled';
      t.view.devicePixelRatio = narrow
          ? 2
          : scaled
              ? 1.5
              : 1;
      t.view.physicalSize = narrow
          ? const Size(780, 1688)
          : scaled
              ? const Size(1920, 1080)
              : const Size(1440, 900);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = DeckStore(prefs);
      await store.savePreferences(
          const Preferences(autoCheck: false, theme: ThemeMode.light));
      final host = ServerHost(
          id: 'e' * 32,
          name: '订单服务 · 测试',
          host: 'orders.test',
          user: 'release',
          port: 22);
      await ServerRepository(prefs).save([host]);
      final before = {for (final k in prefs.getKeys()) k: prefs.get(k)};
      final guard = _NoTransport();
      final old = FilePicker.platform;
      final picker = _FailingPicker();
      FilePicker.platform = picker;
      addTearDown(() => FilePicker.platform = old);
      await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
      await t.pumpAndSettle();
      final app = t.widget<MaterialApp>(find.byType(MaterialApp));
      final screen = GlobalKey();
      await t.pumpWidget(RepaintBoundary(
          key: screen,
          child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: (scaled ? app.darkTheme : app.theme)!
                  .copyWith(platform: TargetPlatform.windows),
              home: ServerWorkspace(store: store, transport: guard))));
      await t.pumpAndSettle();
      Future<void> tap(Finder target) async {
        await t.ensureVisible(target);
        await t.pumpAndSettle();
        await t.tap(target);
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
      }

      await tap(find.byKey(const ValueKey('server.connect')));
      await tap(find.text('私钥'));
      expect(picker.calls, 0);
      expect(find.text('等待授权'), findsOneWidget);
      expect(find.textContaining('个活动会话'), findsNothing);
      expect(find.byTooltip('release@orders.test:22  等待授权'), findsOneWidget);
      expect(find.text('正在连接…'), findsNothing);
      expect(find.byKey(const ValueKey('server.cancel-opening')), findsNothing);
      expect(find.text('粘贴私钥'), findsOneWidget);
      if (render) await capture(t, screen, 'auth-$layout');
      final choose = find.byKey(const ValueKey('auth.pick-key'));
      for (var i = 1; i <= 2; i++) {
        await tap(choose);
        expect(picker.calls, i);
        expect(find.textContaining('picker-never-show'), findsNothing);
        expect(find.textContaining('无法读取私钥'), findsOneWidget);
        expect(find.byKey(const ValueKey('auth.key-ready')), findsNothing);
        if (render && scaled && i == 1) await capture(t, screen, 'auth-error');
        await tap(find.text('连接'));
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(guard.attempts, 0);
      }
      await tap(find.text('取消'));
      expect(find.byType(AlertDialog), findsNothing);
      expect(guard.attempts, 0);
      expect({for (final k in prefs.getKeys()) k: prefs.get(k)}, before);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    }, skip: !(Platform.isLinux || Platform.isWindows));
  }
}
