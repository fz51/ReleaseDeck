import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/settings.dart';
import 'package:releasedeck/update_panel.dart';
import 'package:releasedeck/updates.dart';
import 'package:releasedeck/windows_installer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _version = 'v0.1.0-preview-3';
const _next = 'v0.1.0-preview-4';
const _base = 'https://github.com/fz51/ReleaseDeck/releases';
const _package = 'ReleaseDeck-windows-x64.zip';
const _payload = [1, 2, 3, 4, 5];

class _Headers extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
}

class _Reply extends Stream<List<int>> implements HttpClientResponse {
  _Reply(this.body);
  final List<int> body;
  @override
  int get statusCode => 200;
  @override
  int get contentLength => body.length;
  @override
  StreamSubscription<List<int>> listen(void Function(List<int>)? onData,
          {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      Stream.value(body).listen(onData,
          onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.body);
  final List<int> body;
  @override
  final headers = _Headers();
  @override
  bool followRedirects = true;
  @override
  Future<HttpClientResponse> close() async => _Reply(body);
}

// Exercise the normal release selector and download path without a network client.
// The asset deliberately has no API digest. The only trusted comparison value
// for a later local recheck is the SHA256SUMS fetched alongside this download.
class _Local extends Fake implements HttpClient {
  int requests = 0, signatures = 0;
  int signatureLength = 64;
  int size = _payload.length;
  bool sums = true;
  void Function()? duringSignature;
  final checksum = utf8.encode('${sha256.convert(_payload)}  $_package\n');

  @override
  Duration? connectionTimeout;
  @override
  String? userAgent;
  @override
  void close({bool force = false}) {}
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requests++;
    final name = url.pathSegments.last;
    if (name == 'releases') {
      final entries = {
        _package: size,
        if (sums) 'SHA256SUMS': checksum.length,
        if (signatureLength > 0) '$_package.sig': signatureLength,
      };
      return _Request(utf8.encode(jsonEncode([
        {
          'tag_name': _next,
          'draft': false,
          'prerelease': true,
          'html_url': '$_base/tag/$_next',
          'assets': [
            for (final e in entries.entries)
              {
                'name': e.key,
                'state': 'uploaded',
                'size': e.value,
                'browser_download_url': '$_base/download/$_next/${e.key}'
              }
          ]
        }
      ])));
    }
    if (name == 'SHA256SUMS') return _Request(checksum);
    if (name == _package) return _Request(_payload);
    if (name == '$_package.sig') {
      signatures++;
      duringSignature?.call();
      return _Request(Uint8List(64));
    }
    throw StateError('unexpected request');
  }
}

class _Recorder extends WindowsInstaller {
  InstallerStatus state = InstallerStatus.ready;
  int attempts = 0;
  @override
  bool get supported => true;
  @override
  Future<InstallerStatus> readiness() async => state;
  @override
  Future<void> install(
      {required String packagePath,
      required String target,
      required Uint8List signature}) async {
    attempts++;
    throw const UpdateFailure('测试助手拒绝签名');
  }
}

void main() {
  final screenshots =
      Platform.environment['RELEASEDECK_CAPTURE_UPDATE_CHECK'] == '1';
  if (screenshots) setUpAll(loadFonts);
  late _Local local;
  late _Recorder installer;
  late UpdateController controller;
  setUp(() {
    local = _Local();
    installer = _Recorder();
    controller = UpdateController(
        currentTag: _version,
        updates:
            ReleaseUpdates(platform: 'windows', clientFactory: () => local),
        installer: installer);
  });
  tearDown(() => controller.dispose());

  Future<File> downloaded() async {
    final folder = await Directory.systemTemp.createTemp('rd-check-');
    addTearDown(() => folder.delete(recursive: true));
    await controller.check();
    await controller.download(chooseDirectory: () async => folder.path);
    expect(controller.error, isNull);
    expect(controller.canInstall, isTrue);
    return File(controller.savedPath!);
  }

  Future<void> install() =>
      controller.install(confirm: () async => true, allowed: () => true);

  test('助手状态仅接受当前标签、单行成功且无诊断输出的响应', () {
    InstallerStatus parse(String line,
            {int code = 0, String stderr = '', String tag = _version}) =>
        InstallerStatus.fromResponse(ProcessResult(0, code, line, stderr), tag);
    expect(parse('CONFIGURED $_version\r\n'), InstallerStatus.ready);
    expect(parse('DISABLED\n'), InstallerStatus.disabled);
    expect(parse('CONFIGURED $_next'), InstallerStatus.mismatch);
    expect(parse('CONFIGURED dev', tag: 'dev'), isNot(InstallerStatus.ready));
    expect(parse('CONFIGURED $_version', code: 1), InstallerStatus.unavailable);
    expect(parse('CONFIGURED $_version', stderr: 'failed'),
        InstallerStatus.unavailable);
    for (final line in [
      '',
      'CONFIGURED $_version\nREADY',
      ' READY',
      'CONFIGURED $_version\n\n'
    ]) {
      expect(parse(line), isNot(InstallerStatus.ready));
    }
  });

  test('无效当前版本不请求网络，不产生安装资格', () async {
    controller.dispose();
    controller = UpdateController(
        currentTag: 'debug',
        updates:
            ReleaseUpdates(platform: 'windows', clientFactory: () => local),
        installer: installer);
    await controller.check();
    expect(controller.error, contains('无法识别当前版本'));
    expect(local.requests, 0);
    expect(controller.canInstall, isFalse);
  });

  test('同版另一次检查结果或同名副本都不能继承本次下载凭据', () async {
    final updates =
        ReleaseUpdates(platform: 'windows', clientFactory: () => local);
    final info = await updates.check(_version);
    final folder = await Directory.systemTemp.createTemp('rd-binding-');
    addTearDown(() => folder.delete(recursive: true));
    final file = await updates.download(info, folder);
    final other = await folder.createTemp('copy-');
    final copy =
        await file.copy(File.fromUri(other.uri.resolve(_package)).path);
    final denied = throwsA(
        isA<UpdateFailure>().having((e) => e.message, '凭据', contains('校验记录')));
    await expectLater(updates.verifyDownload(info, copy.path), denied);
    final second =
        await ReleaseUpdates(platform: 'windows', clientFactory: () => local)
            .check(_version);
    await expectLater(updates.verifyDownload(second, file.path), denied);
    await updates.verifyDownload(info, file.path);
    await updates.check(_version);
    await expectLater(updates.verifyDownload(info, file.path), denied);
  });

  test('复核中不能重复提交，取消不删除文件且支持离线重试', () async {
    final file = await downloaded();
    final requests = local.requests;
    final pending = controller.recheckDownload();
    expect(controller.verifying, isTrue);
    expect(controller.canInstall, isFalse);
    controller.cancel();
    await pending;
    expect(controller.notice, '已取消复核。');
    expect(controller.savedPath, file.path);
    await controller.recheckDownload();
    expect(controller.notice, contains('SHA-256 一致'));
    expect(local.requests, requests);
    expect(installer.attempts, 0);
  });

  test('离线复核始终使用原始清单摘要，等长同名替换撤销安装且不覆盖文件', () async {
    final file = await downloaded();
    final count = local.requests;
    await controller.recheckDownload();
    expect(controller.notice, contains('SHA-256 一致'));
    expect(controller.canInstall, isTrue);
    file.deleteSync();
    final other = _payload.reversed.toList();
    file.writeAsBytesSync(other);
    await controller.recheckDownload();
    expect(controller.error, contains('SHA-256'));
    expect(controller.savedPath, isNull);
    expect(controller.canInstall, isFalse);
    await install();
    expect(local.requests, count);
    expect(installer.attempts, 0);
    expect(file.readAsBytesSync(), other);
    await controller.download(chooseDirectory: () async => file.parent.path);
    expect(controller.error, contains('同名'));
    expect(file.readAsBytesSync(), other);
  });

  for (final mode in ['删除', '截断', '同名替换', '目录', '链接']) {
    test('确认前本地包$mode，拒绝获取签名或启动助手，允许重新下载', () async {
      final file = await downloaded();
      file.deleteSync();
      if (mode == '同名替换') file.writeAsBytesSync(_payload.reversed.toList());
      if (mode == '截断') file.writeAsBytesSync([1]);
      if (mode == '目录') Directory(file.path).createSync();
      if (mode == '链接') {
        final copy = File('${file.path}.original')..writeAsBytesSync(_payload);
        Link(file.path).createSync(copy.path);
      }
      await install();
      expect(controller.error, contains('重新下载'));
      expect(controller.canInstall, isFalse);
      expect(controller.savedPath, isNull);
      expect(local.signatures, 0);
      expect(installer.attempts, 0);
      final other = await file.parent.createTemp('retry-');
      await controller.download(chooseDirectory: () async => other.path);
      expect(controller.canInstall, isTrue);
    }, skip: Platform.isWindows && mode == '链接');
  }

  test('签名返回前更新包被等长替换，拒绝交接安装', () async {
    final file = await downloaded();
    local.duringSignature =
        () => file.writeAsBytesSync(_payload.reversed.toList());
    await install();
    expect(local.signatures, 1);
    expect(controller.canInstall, isFalse);
    expect(controller.error, contains('SHA-256'));
    expect(installer.attempts, 0);
  });

  test('助手检查后状态变化，清除自动安装入口但保留本地包', () async {
    final file = await downloaded();
    installer.state = InstallerStatus.mismatch;
    await install();
    expect(controller.error, contains('不匹配'));
    expect(controller.savedPath, file.path);
    expect(controller.canInstall, isFalse);
    expect(local.signatures, 0);
    expect(installer.attempts, 0);
  });

  test('摘要与签名附件齐全仍须助手验签，失败不代表已完成安装', () async {
    await downloaded();
    await install();
    expect(local.signatures, 1);
    expect(installer.attempts, 1);
    expect(controller.error, '测试助手拒绝签名');
  });

  for (final small in [false, true]) {
    final device = small ? 'phone' : 'desktop';
    testWidgets('升级自查分列助手信任状态和无效附件，仍可手动校验 $device', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize =
          small ? const Size(390, 844) : const Size(1280, 720);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      installer.state = InstallerStatus.disabled;
      local.signatureLength = 63;
      local.size = 48 << 20;
      await t.runAsync(controller.check);
      SharedPreferences.setMockInitialValues({});
      final store = DeckStore(await SharedPreferences.getInstance());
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
                  updates: controller))));
      await t.pumpAndSettle();
      final panel = find.byType(UpdatePanel);
      await t.scrollUntilVisible(panel, 180,
          scrollable: find
              .descendant(
                  of: find.byType(SettingsPage),
                  matching: find.byType(Scrollable))
              .first);
      await Scrollable.ensureVisible(t.element(panel), alignment: .65);
      await t.pumpAndSettle();
      expect(find.textContaining('未配置可信更新公钥'), findsOneWidget);
      expect(find.textContaining('签名附件（.sig）'), findsOneWidget);
      expect(find.text('选择目录并下载'), findsOneWidget);
      expect(find.text('退出并安装'), findsNothing);
      expect(t.takeException(), isNull);
      if (screenshots) await capture(t, key, 'update-check-$device');

      installer.state = InstallerStatus.ready;
      local.signatureLength = 64;
      local.sums = false;
      await t.runAsync(controller.check);
      await t.pumpAndSettle();
      expect(find.textContaining('缺少有效的 SHA256SUMS'), findsOneWidget);
      expect(find.text('选择目录并下载'), findsNothing);
      local.sums = true;
      await t.runAsync(controller.check);
      await t.pumpAndSettle();
      expect(find.text('自动安装暂不可用'), findsNothing);
      expect(find.textContaining('已找到同版签名附件'), findsOneWidget);
      expect(find.text('退出并安装'), findsNothing);
      expect(local.signatures, 0);
      expect(t.takeException(), isNull);
    });
  }
}
