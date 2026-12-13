import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/server_files_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _name = 'orders-2.4.1.zip';
const _source = 'ops@edge.example.test:22:/srv/releases/$_name';
const _folder = r'D:\Downloads\发布归档';
const _size = 3 * 1024 * 1024;
final _digest = sha256.convert(Uint8List(_size)..last = 71).toString();

Finder _field(String value) => find.byKey(ValueKey('server.transfer-$value'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_SFTP_TARGET'] == '1';
  if (render) {
    setUpAll(() async {
      await loadFonts();
      final windows = FontLoader('Segoe UI');
      for (final weight in ['Regular', 'Bold']) {
        final font = File('$captureDirectory/NotoSansSC-$weight.otf');
        windows.addFont(font.readAsBytes().then(ByteData.sublistView));
      }
      await windows.load();
    });
  }

  final name = _field('name');
  final digest = _field('sha256');
  final confirm = _field('confirm');
  ({String name, String? sha256})? result;
  var returned = false;

  Future<void> open(WidgetTester t,
      {bool upload = false,
      String? observed,
      int? size = _size,
      bool phone = false,
      GlobalKey? screen}) async {
    result = null;
    returned = false;
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = phone ? const Size(390, 844) : const Size(1280, 720);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);

    // 复用本版产品主题。仅挂载对话框，不创建连接或启动传输。
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await t.pumpWidget(ReleaseDeck(store: store, initial: const Deck()));
    await t.pumpAndSettle();
    final app = t.widget<MaterialApp>(find.byType(MaterialApp));
    final theme = phone ? app.darkTheme! : app.theme!;
    await t.pumpWidget(RepaintBoundary(
        key: screen,
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: theme.copyWith(platform: TargetPlatform.windows),
            home: const Scaffold())));
    await t.pumpAndSettle();
    final pending = serverTransferTarget(t.element(find.byType(Scaffold)),
        upload: upload,
        name: _name,
        source: upload ? '$_folder\\$_name' : _source,
        destination:
            upload ? 'ops@edge.example.test:22:/srv/releases' : _folder,
        size: size,
        observedSha256: observed);
    unawaited(pending.then<void>((target) {
      returned = true;
      result = target;
    }));
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(t.takeException(), isNull);
  }

  Future<void> submit(WidgetTester t) async {
    expect(confirm.hitTestable(), findsOneWidget);
    await t.tap(confirm);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  }

  void checkFocus(WidgetTester t, Finder field) {
    expect(t.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    expect(field.hitTestable(), findsOneWidget);
    expect(returned, isFalse);
  }

  testWidgets('上传不显示下载校验，也不会带出摘要，保持单一文件名检查', (t) async {
    await open(t, upload: true, observed: _digest);
    expect(find.text('确认上传文件'), findsOneWidget);
    expect(find.text('确认上传'), findsOneWidget);
    expect(find.textContaining('仅当前账号可读写'), findsOneWidget);
    expect(digest, findsNothing);
    expect(find.text(_digest, findRichText: true), findsNothing);
    await t.enterText(name, '../outside');
    await submit(t);
    expect(find.textContaining('单一文件名'), findsOneWidget);
    checkFocus(t, name);
    await t.enterText(name, 'new.zip');
    await submit(t);
    expect(result, (name: 'new.zip', sha256: null));
  });

  testWidgets('下载只接受 64 位十六进制，不截断超长输入或过滤中间的换行', (t) async {
    await open(t);
    for (final invalid in [
      _digest.substring(1),
      '${_digest}a',
      '${_digest.substring(1)}g',
      '${_digest.substring(0, 32)}\n${_digest.substring(32)}',
    ]) {
      await t.enterText(digest, invalid);
      await submit(t);
      expect(find.textContaining('64 位十六进制'), findsOneWidget);
      expect(t.widget<TextField>(digest).controller!.text, invalid);
      checkFocus(t, digest);
    }
    await t.enterText(digest, '  ${_digest.toUpperCase()}\n');
    await t.enterText(name, '归档.zip');
    await submit(t);
    expect(result, (name: '归档.zip', sha256: _digest));
  });

  testWidgets('未核对时可留空，不把未知大小当成空文件', (t) async {
    await open(t, size: null);
    expect(find.text('大小未知'), findsOneWidget);
    await t.enterText(digest, ' \t ');
    await submit(t);
    expect(result, (name: _name, sha256: null));
  });

  testWidgets('同次读取的摘要不能被其他值替换，手输一致的值可确认', (t) async {
    await open(t, observed: _digest.toUpperCase(), size: 0);
    expect(find.text('0 B'), findsOneWidget);
    expect(find.text(_digest, findRichText: true), findsOneWidget);
    await t.enterText(digest, 'f' * 64);
    await submit(t);
    expect(find.textContaining('与本次连接读取的摘要不一致'), findsOneWidget);
    checkFocus(t, digest);
    await t.enterText(digest, 'invalid');
    await submit(t);
    expect(find.textContaining('64 位十六进制'), findsOneWidget);
    checkFocus(t, digest);
    await t.enterText(digest, ' $_digest ');
    await submit(t);
    expect(result, (name: _name, sha256: _digest));
  });

  testWidgets('异常会话摘要不可跳过或显示原文，取消返回空结果', (t) async {
    await open(t, observed: 'BAD_OBSERVATION');
    expect(find.textContaining('BAD_OBSERVATION', findRichText: true),
        findsNothing);
    expect(find.textContaining('重新核对远端文件'), findsOneWidget);
    expect(t.widget<FilledButton>(confirm).onPressed, isNull);
    await submit(t);
    expect(returned, isFalse);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(returned, isTrue);
    expect(result, isNull);
  });

  for (final phone in [false, true]) {
    final layout = phone ? 'phone' : 'desktop';
    testWidgets('下载确认 · 文件与摘要可见，窄屏键盘不遮挡校验和确认 $layout', (t) async {
      final screen = GlobalKey();
      await open(t,
          phone: phone, observed: phone ? _digest : null, screen: screen);
      expect(find.text('确认下载文件'), findsOneWidget);
      expect(find.text('确认下载'), findsOneWidget);
      expect(find.text(_source, findRichText: true), findsOneWidget);
      expect(find.text(_folder, findRichText: true), findsOneWidget);
      expect(find.text('3.0 MiB（3145728 B）'), findsOneWidget);
      expect(t.widget<TextField>(name).controller!.text, _name);
      if (phone) {
        expect(find.text(_digest, findRichText: true), findsOneWidget);
        expect(find.textContaining('留空也会核对'), findsOneWidget);
      } else {
        await t.enterText(digest, _digest);
        FocusManager.instance.primaryFocus?.unfocus();
        await t.pumpAndSettle();
      }
      expect(name.hitTestable(), findsOneWidget);
      expect(digest.hitTestable(), findsOneWidget);
      expect(confirm.hitTestable(), findsOneWidget);
      if (render) await capture(t, screen, 'server-transfer-target-$layout');
      if (phone) {
        t.view.viewInsets = const FakeViewPadding(bottom: 290);
        addTearDown(t.view.resetViewInsets);
        await t.pumpAndSettle();
        await t.ensureVisible(name);
        await t.showKeyboard(name);
        await t.testTextInput.receiveAction(TextInputAction.next);
        await t.pumpAndSettle();
        checkFocus(t, digest);
        await t.enterText(digest, 'not-hex');
        await submit(t);
        checkFocus(t, digest);
        expect(t.getBottomRight(confirm).dy, lessThanOrEqualTo(844 - 290));
        await t.enterText(digest, '   ');
      }
      await submit(t);
      expect(result, (name: _name, sha256: _digest));
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }
}
