import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

import 'capture_helpers.dart';

/// 仅手动运行。使用真实回环 SSH 会话和 SFTP，测试服务器不执行 shell 命令。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final mono = File('/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf');
    if (await mono.exists()) {
      final face = await mono.readAsBytes();
      await (FontLoader('monospace')
            ..addFont(Future.value(ByteData.sublistView(face))))
          .load();
    }
    await loadFonts();
    final loader = FontLoader('Segoe UI');
    for (final weight in ['Regular', 'Bold']) {
      final bytes =
          await File('$captureDirectory/NotoSansSC-$weight.otf').readAsBytes();
      loader.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
  });

  for (final phone in [false, true]) {
    final platform = phone ? 'phone' : 'desktop';
    testWidgets('SSH 交互与 SFTP 回环截图 $platform', (t) async {
      final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON']!;
      final home =
          (await t.runAsync(() => Directory.systemTemp.createTemp('rd-pty-')))!;
      addTearDown(() => home.delete(recursive: true));
      final process = (await t.runAsync(() => Process.start(
          python, ['test/server_fixture.py', home.path, 'files'])))!;
      final errors = process.stderr.transform(utf8.decoder).join();
      addTearDown(() async {
        await process.stdin.close();
        final status = await process.exitCode
            .timeout(const Duration(seconds: 6), onTimeout: () {
          process.kill();
          return -1;
        });
        if (status != 0) fail(await errors);
      });
      final line = (await t.runAsync(() => process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first))!;
      final config = jsonDecode(line) as Json;
      final host = ServerHost(
          id: 'd' * 32,
          name: '隔离测试机',
          host: '127.0.0.1',
          user: 'test',
          port: config['port']);
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final repo = ServerRepository(prefs);
      await repo.save([host]);
      await repo.trust(host.service.pinKey, config['fingerprint']);
      final store = DeckStore(prefs);
      await store.savePreferences(Preferences(
          theme: phone ? ThemeMode.dark : ThemeMode.light,
          autoCheck: false,
          sessionMinutes: 0));
      t.view.devicePixelRatio = 1;
      t.view.physicalSize =
          phone ? const Size(390, 844) : const Size(1280, 720);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final key = GlobalKey();
      await t.pumpWidget(RepaintBoundary(
          key: key, child: ReleaseDeck(store: store, initial: const Deck())));
      await t.pumpAndSettle();
      Future<void> until(bool Function() ok) async {
        final watch = Stopwatch()..start();
        while (!ok()) {
          if (watch.elapsed > const Duration(seconds: 15)) fail('等待回环会话超时');
          await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)));
          await t.pump(const Duration(milliseconds: 20));
        }
        await t.pump(const Duration(milliseconds: 350));
      }

      Future<void> press(Finder f) async {
        await t.ensureVisible(f);
        await t.tap(f);
        await t.pump();
        await t.pump(const Duration(milliseconds: 380));
      }

      if (phone) await press(find.byTooltip('项目列表'));
      await press(find.text('远程连接'));
      await t.pumpAndSettle();
      await press(find.byKey(const ValueKey('server.connect')));
      await t.enterText(find.byKey(const ValueKey(false)), config['password']);
      await press(find.text('连接'));
      final view = find.byType(TerminalView);
      await until(() => view.evaluate().isNotEmpty);
      final terminal = t.widget<TerminalView>(view).terminal;
      await until(() => terminal.buffer.getText().contains('connected'));
      for (final command in ['ls', 'cd sub', 'pwd']) {
        for (final rune in command.runes) {
          terminal.textInput(String.fromCharCode(rune));
        }
        terminal.keyInput(TerminalKey.enter);
      }
      await until(() => terminal.buffer.getText().contains('/sub'));
      expect(terminal.buffer.getText(), contains('app.log'));
      await capture(t, key, 'tools-terminal-$platform');
      // 用本轮终端实际返回内容检验截断、脱敏和过滤。口令字段是固定测试标记。
      await t.runAsync(() async {
        final lines = terminal.buffer.getText().trim().split('\n');
        await File('${home.path}/app.log').writeAsString(
            'fixture token=sample-test-only\n${lines.join('\n')}\n',
            mode: FileMode.append);
      });
      await press(find.text('文件'));
      await until(
          () => find.byType(LinearProgressIndicator).evaluate().isEmpty);
      final app = find.text('app.log');
      await t.scrollUntilVisible(app, 120,
          scrollable: find
              .descendant(
                  of: find.byType(ListView).last,
                  matching: find.byType(Scrollable))
              .first);
      await t.ensureVisible(find.byKey(const ValueKey('server.host')));
      await t.pumpAndSettle();
      expect(app.hitTestable(), findsOneWidget);
      await capture(t, key, 'tools-sftp-$platform');
      await press(app);
      await until(
          () => find.byType(LinearProgressIndicator).evaluate().isEmpty);
      final output = find.byKey(const ValueKey('server.log-output'));
      await t.ensureVisible(output);
      await t.pumpAndSettle();
      expect(find.textContaining('last-line-only', findRichText: true),
          findsWidgets);
      expect(find.textContaining('sample-test-only', findRichText: true),
          findsNothing);
      expect(
          find.textContaining('[REDACTED]', findRichText: true), findsWidgets);
      await capture(t, key, 'tools-logs-$platform');
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }
}
