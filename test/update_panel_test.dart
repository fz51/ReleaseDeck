import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/update_panel.dart';
import 'package:releasedeck/updates.dart';

const _root = 'https://github.com/fz51/ReleaseDeck/releases';
const _tag = 'v0.1.0-preview-3';
const _old = 'v0.1.0-preview.2';

class _Service extends ReleaseUpdates {
  late final task = Completer<File>();
  String platform = 'linux';
  String? failure;
  int checks = 0;
  Directory? path;
  @override
  Future<UpdateInfo> check(String currentTag) async {
    checks++;
    if (failure != null) throw UpdateFailure(failure!);
    return ReleaseUpdates.select([
      {
        'tag_name': _tag,
        'draft': false,
        'prerelease': true,
        'html_url': '$_root/tag/$_tag',
        'assets': [
          for (final name in ['ReleaseDeck-linux-x64.tar.gz', 'SHA256SUMS'])
            {
              'state': 'uploaded',
              'name': name,
              'size': 100,
              'browser_download_url': '$_root/download/$_tag/$name'
            },
        ],
      }
    ], currentTag, platform: platform);
  }

  @override
  Future<File> download(UpdateInfo info, Directory directory,
      {void Function(int received, int total)? onProgress}) {
    path = directory;
    onProgress?.call(50, 100);
    return task.future;
  }

  @override
  void cancel() =>
      task.completeError(const UpdateFailure('取消', cancelled: true));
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
            controller: controller, chooseDirectory: () async => '/chosen'),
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
}
