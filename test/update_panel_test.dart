import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/settings.dart';
import 'package:releasedeck/update_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:releasedeck/updates.dart';
import 'package:releasedeck/windows_installer.dart';

import '../tools/windows_e2e/app.dart' as acceptance;

const _root = 'https://github.com/fz51/ReleaseDeck/releases';
const _tag = 'v0.1.0-preview-3';
const _old = 'v0.1.0-preview.2';

class _Service extends ReleaseUpdates {
  late final task = Completer<File>();
  String platform = 'linux';
  bool signed = true;
  int signatureLength = 64;
  int signatures = 0;
  String? failure;
  bool deferred = false;
  bool current = false;
  int checks = 0;
  Directory? path;
  @override
  Future<UpdateInfo> check(String currentTag) async {
    checks++;
    if (failure != null) throw UpdateFailure(failure!, deferred: deferred);
    return ReleaseUpdates.select([
      {
        'tag_name': _tag,
        'draft': false,
        'prerelease': true,
        'html_url': '$_root/tag/$_tag',
        'assets': [
          for (final name in [
            platform == 'windows'
                ? 'ReleaseDeck-windows-x64.zip'
                : 'ReleaseDeck-linux-x64.tar.gz',
            'SHA256SUMS',
            if (platform == 'windows' && signed)
              'ReleaseDeck-windows-x64.zip.sig'
          ])
            {
              'state': 'uploaded',
              'name': name,
              'size': name.endsWith('.sig') ? 64 : 100,
              'browser_download_url': '$_root/download/$_tag/$name'
            },
        ],
      }
    ], current ? _tag : currentTag, platform: platform);
  }

  @override
  Future<File> download(UpdateInfo info, Directory directory,
      {void Function(int received, int total)? onProgress}) {
    path = directory;
    onProgress?.call(50, 100);
    return task.future;
  }

  @override
  Future<void> verifyDownload(UpdateInfo info, String path) async {}

  @override
  Future<Uint8List> signature(UpdateInfo info) async {
    signatures++;
    return Uint8List(signatureLength);
  }

  @override
  void cancel() {
    if (path != null && !task.isCompleted) {
      task.completeError(const UpdateFailure('取消', cancelled: true));
    }
  }
}

class _Installer extends WindowsInstaller {
  bool configuredKey = true;
  int installs = 0;
  String? failure;
  Completer<void>? pending;
  Completer<bool>? status;
  @override
  bool get supported => true;
  @override
  Future<InstallerStatus> readiness() async =>
      (status == null ? configuredKey : await status!.future)
          ? InstallerStatus.ready
          : InstallerStatus.disabled;
  @override
  Future<void> install(
      {required String packagePath,
      required String target,
      required Uint8List signature}) async {
    installs++;
    if (failure != null) throw UpdateFailure(failure!);
    await pending?.future;
  }
}

class _SavingStore extends DeckStore {
  _SavingStore(super.preferences);
  final pending = Completer<void>();
  @override
  Future<void> savePreferences(Preferences value) => pending.future;
}

void main() {
  late _Service service;
  late UpdateController controller;
  setUp(() {
    service = _Service();
    controller = UpdateController(currentTag: _old, updates: service);
  });
  tearDown(() => controller.dispose());

  Future<void> render(WidgetTester tester, {bool dark = false}) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      theme: dark
          ? ThemeData.dark(useMaterial3: true)
          : ThemeData.light(useMaterial3: true),
      home: Scaffold(
          body: ListView(padding: const EdgeInsets.all(36), children: [
        UpdatePanel(
            controller: controller,
            chooseDirectory: () async => '/chosen',
            canInstall: () => true),
      ])),
    ));
  }

  testWidgets('手动检查失败后可恢复，选目录才下载，取消后可再次检查', (tester) async {
    await render(tester);
    expect(service.checks, 0);
    service.failure = '网络不可用';
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('网络不可用'), findsOneWidget);
    expect(controller.checkedAt, isNotNull);
    service.failure = null;
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.textContaining(_tag), findsWidgets);
    expect(service.path, isNull);
    await tester.tap(find.text('选择目录并下载'));
    await tester.pump();
    expect(service.path?.path, '/chosen');
    expect(find.textContaining('50%'), findsOneWidget);
    await controller.check();
    expect(service.checks, 2);
    await tester.tap(find.text('取消下载'));
    await tester.pumpAndSettle();
    expect(find.text('已取消下载。'), findsOneWidget);
    expect(controller.downloading, isFalse);
    expect(controller.savedPath, isNull);
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(service.checks, 3);
    expect(controller.notice, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('自动检查只提供移动端官方发布页，可复制链接', (tester) async {
    service.platform = 'android';
    await controller.check();
    await render(tester, dark: true);
    expect(controller.available, isTrue);
    expect(find.text('选择目录并下载'), findsNothing);
    final messenger = tester.binding.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.tap(find.text('复制发布页地址'));
    await tester.pumpAndSettle();
    expect(copied, '$_root/tag/$_tag');
    expect(tester.takeException(), isNull);
  });

  test('取消选目录不会下载，核验成功后展示实际保存路径', () async {
    await controller.check();
    await controller.download(chooseDirectory: () async => null);
    expect(service.path, isNull);
    service.task.complete(File('/chosen/release.tar.gz'));
    await controller.download(chooseDirectory: () async => '/chosen');
    expect(controller.savedPath, '/chosen/release.tar.gz');
    expect(controller.error, isNull);
  });
  Future<_Installer> downloadedWindows(
      {bool configured = true, bool signed = true}) async {
    controller.dispose();
    service.platform = 'windows';
    service.signed = signed;
    final installer = _Installer()..configuredKey = configured;
    controller = UpdateController(
        currentTag: _old, updates: service, installer: installer);
    await controller.check();
    service.task.complete(File('/chosen/ReleaseDeck-windows-x64.zip'));
    await controller.download(chooseDirectory: () async => '/chosen');
    return installer;
  }

  testWidgets('Windows 未配置可信公钥或缺签名只提供手动核验', (tester) async {
    await downloadedWindows(configured: false);
    await render(tester);
    expect(find.text('退出并安装'), findsNothing);
    expect(find.textContaining('未配置可信更新公钥'), findsOneWidget);
    expect(find.textContaining('SHA-256 只校验下载完整性'), findsOneWidget);
    expect(controller.savedPath, isNotNull);
  });

  testWidgets('重新检查失败和重启只保留新版提醒，清空下载、安装和签名权限', (tester) async {
    final installer = await downloadedWindows();
    expect(controller.canInstall, isTrue);
    service.failure = 'GitHub 限流';
    await controller.check();
    final attempted = controller.checkedAt;
    expect(controller.error, service.failure);
    expect(controller.latestTag, _tag);
    expect(controller.savedPath, isNull);
    expect(controller.canInstall, isFalse);
    expect(controller.installerConfigured, isFalse);
    service.deferred = true;
    await controller.check();
    expect(controller.checkedAt, same(attempted));
    controller.dispose();
    controller = UpdateController(
        currentTag: _old,
        updates: service,
        installer: installer,
        previousTag: controller.latestTag,
        previousFailure: true);
    await render(tester);
    expect(find.textContaining('上次发现 $_tag'), findsOneWidget);
    expect(find.textContaining('上次检查未成功'), findsOneWidget);
    await controller.check();
    await tester.pumpAndSettle();
    expect(controller.checkedAt, isNull);
    expect(find.textContaining('上次发现 $_tag'), findsOneWidget);
    expect(find.text('选择目录并下载'), findsNothing);
    expect(find.text('退出并安装'), findsNothing);
    expect(service.signatures, 0);
    service.failure = null;
    service.current = true;
    await controller.check();
    await tester.pumpAndSettle();
    expect(controller.available, isFalse);
    expect(find.text('未发现更新'), findsOneWidget);
    expect(find.textContaining('上次发现'), findsNothing);
  });

  test('等待助手就绪时取消检查，迟到的结果不会写入或恢复安装入口', () async {
    final installer = await downloadedWindows();
    final previous = controller.checkedAt;
    installer.status = Completer<bool>();
    final check = controller.check();
    await Future<void>.delayed(Duration.zero);
    expect(controller.checking, isTrue);
    controller.cancel();
    installer.status!.complete(true);
    await check;
    expect(controller.notice, '已取消检查。');
    expect(controller.latestTag, _tag);
    expect(controller.canInstall, isFalse);
    expect(controller.installerConfigured, isFalse);
    expect(controller.checkedAt, same(previous));
    expect(controller.savedPath, isNull);
  });

  test('确认后等待助手期间页面已离开，不再请求签名或安装', () async {
    final installer = await downloadedWindows();
    installer.status = Completer<bool>();
    var active = true;
    final install =
        controller.install(confirm: () async => true, allowed: () => active);
    await Future<void>.delayed(Duration.zero);
    expect(controller.installing, isTrue);
    active = false;
    installer.status!.complete(true);
    await install;
    expect(service.signatures, 0);
    expect(installer.installs, 0);
  });

  test('缺少签名不可安装，确认取消不读取签名也不启动安装', () async {
    var installer = await downloadedWindows(signed: false);
    expect(controller.canInstall, isFalse);
    await controller.install(confirm: () async => true, allowed: () => true);
    expect(installer.installs, 0);
    service = _Service();
    installer = await downloadedWindows();
    await controller.install(confirm: () async => false, allowed: () => true);
    expect(service.signatures, 0);
    expect(installer.installs, 0);
    expect(controller.installing, isFalse);
  });

  testWidgets('安装须二次确认并说明未保存设置与备份', (tester) async {
    final installer = await downloadedWindows();
    await render(tester);
    expect(find.textContaining('SHA-256 只校验下载完整性'), findsOneWidget);
    await tester.ensureVisible(find.text('退出并安装'));
    await tester.tap(find.text('退出并安装'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('退出并安装更新？'), findsOneWidget);
    expect(find.textContaining('未保存的设置会丢失'), findsOneWidget);
    expect(find.textContaining('备份当前程序文件'), findsOneWidget);
    expect(installer.installs, 0);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(installer.installs, 0);
    expect(controller.installing, isFalse);
    expect(find.text('退出并安装'), findsOneWidget);
  });

  testWidgets('Windows验收实际设置页可进入确认框，伪造签名拒绝后继续留在设置页', (tester) async {
    final installer = await downloadedWindows();
    installer.failure = '发布者签名无效，保留当前版本。';
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(MaterialApp(
        home: SettingsPage(
            initial: const Preferences(),
            deck: const Deck(),
            store: store,
            updates: controller)));
    await tester.scrollUntilVisible(find.text('退出并安装'), 180,
        scrollable: find
            .descendant(
                of: find.byType(SettingsPage),
                matching: find.byType(Scrollable))
            .first);

    void press(String label) {
      final button = acceptance.actionButton(label);
      expect(button, isNotNull);
      (button!.widget as FilledButton).onPressed!();
    }

    press('退出并安装');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(acceptance.actionButton('退出并安装'), isNull);
    expect(service.signatures, 0);
    press('确认退出并安装');
    await tester.pumpAndSettle();
    expect(service.signatures, 1);
    expect(installer.installs, 1);
    expect(controller.installing, isFalse);
    expect(controller.error, installer.failure);
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(acceptance.actionButton('退出并安装'), isNotNull);
  });

  test('拒绝非 64 字节签名，安装失败保留下载且可重试', () async {
    final installer = await downloadedWindows();
    service.signatureLength = 63;
    await controller.install(confirm: () async => true, allowed: () => true);
    expect(controller.error, contains('签名长度无效'));
    expect(installer.installs, 0);
    service.signatureLength = 64;
    installer.failure = '签名验证失败';
    await controller.install(confirm: () async => true, allowed: () => true);
    expect(controller.error, '签名验证失败');
    expect(controller.savedPath, isNotNull);
    expect(controller.canInstall, isTrue);
    installer.failure = null;
    await controller.install(confirm: () async => true, allowed: () => true);
    expect(installer.installs, 2);
    expect(controller.notice, isNull);
  });

  test('设置路由失效或正在保存时不能启动，安装期间拒绝二次提交', () async {
    final installer = await downloadedWindows();
    await controller.install(confirm: () async => true, allowed: () => false);
    expect(installer.installs, 0);
    var route = true;
    await controller.install(
        confirm: () async {
          route = false;
          return true;
        },
        allowed: () => route);
    expect(installer.installs, 0);
    installer.pending = Completer<void>();
    final first =
        controller.install(confirm: () async => true, allowed: () => true);
    await Future<void>.delayed(Duration.zero);
    expect(controller.installing, isTrue);
    await controller.install(confirm: () async => true, allowed: () => true);
    expect(installer.installs, 1);
    installer.pending!.complete();
    await first;
  });
  testWidgets('设置写入期间不能安装，失败后可继续操作', (tester) async {
    await downloadedWindows();
    SharedPreferences.setMockInitialValues({});
    final store = _SavingStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(MaterialApp(
        home: SettingsPage(
            initial: const Preferences(),
            deck: const Deck(),
            store: store,
            updates: controller)));
    await tester.tap(find.text('保存设置'));
    await tester.pump();
    await tester.scrollUntilVisible(find.text('退出并安装'), 180,
        scrollable: find
            .descendant(
                of: find.byType(SettingsPage),
                matching: find.byType(Scrollable))
            .first);
    final install = tester.widget<FilledButton>(find.ancestor(
        of: find.text('退出并安装'),
        matching: find.byWidgetPredicate((widget) => widget is FilledButton)));
    expect(install.onPressed, isNull);
    expect(tester.widget<PopScope>(find.byType(PopScope)).canPop, isFalse);
    store.pending.completeError(StateError('write failed'));
    await tester.pumpAndSettle();
    expect(find.textContaining('保存失败').hitTestable(), findsOneWidget);
    await tester.ensureVisible(find.text('退出并安装'));
    await tester.pumpAndSettle();
    expect(find.textContaining('保存失败').hitTestable(), findsOneWidget);
    expect(
        tester
            .widget<FilledButton>(find.ancestor(
                of: find.text('退出并安装'),
                matching:
                    find.byWidgetPredicate((widget) => widget is FilledButton)))
            .onPressed,
        isNotNull);
  });

  testWidgets('设置页在安装期间禁止保存与返回，安装失败恢复', (tester) async {
    final installer = await downloadedWindows();
    installer.pending = Completer<void>();
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(MaterialApp(
        home: SettingsPage(
            initial: const Preferences(),
            deck: const Deck(),
            store: store,
            updates: controller)));
    final installing =
        controller.install(confirm: () async => true, allowed: () => true);
    await tester.pump();
    expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '保存设置'))
            .onPressed,
        isNull);
    expect(tester.widget<PopScope>(find.byType(PopScope)).canPop, isFalse);
    installer.pending!.completeError(const UpdateFailure('安装准备失败'));
    await installing;
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '保存设置'))
            .onPressed,
        isNotNull);
    expect(tester.widget<PopScope>(find.byType(PopScope)).canPop, isTrue);
  });
}
