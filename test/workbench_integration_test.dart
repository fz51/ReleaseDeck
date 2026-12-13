import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_linux/path_provider_linux.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/workbench.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_linux/shared_preferences_linux.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'capture_helpers.dart';
import 'loopback.dart';

// 桌面选择面板无法在 flutter test 中操作。文件读取、摘要计算和上传仍走生产代码。
class _ZipPicker extends FilePicker {
  final files = ['site-v1.zip', 'site-v2.zip', 'site-v1.zip'];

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
    final name = files.removeAt(0);
    final file = File('test/fixtures/$name').absolute;
    return FilePickerResult([
      PlatformFile(name: name, path: file.path, size: file.lengthSync()),
    ]);
  }
}

// 仅重定向数据目录，使用 Linux 插件真实写入指纹和待核对记录。
class _SupportPath extends PathProviderLinux {
  final Directory home;
  _SupportPath(this.home);

  @override
  Future<String?> getApplicationSupportPath() async => home.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final enabled = python != null && Platform.isLinux;
  final screenshot =
      enabled && Platform.environment['RELEASEDECK_CAPTURE_LIVE'] == '1';
  if (screenshot) setUpAll(loadFonts);
  testWidgets('空配置建站，经 SSH 发布 ZIP、验证 503 自动恢复、日志遮盖、跨环境复用和回退', (tester) async {
    final trial = (await tester.runAsync(() => startTrial(python!)))!;
    final client = (await tester.runAsync(newHome))!;
    final oldStore = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = SharedPreferencesLinux()
      ..pathProvider = _SupportPath(client);
    addTearDown(() => SharedPreferencesStorePlatform.instance = oldStore);
    final store =
        DeckStore((await tester.runAsync(SharedPreferences.getInstance))!);
    final target = trial.development;
    final picker = FilePicker.platform;
    FilePicker.platform = _ZipPicker();
    addTearDown(() => FilePicker.platform = picker);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    expect(store.load().projects, isEmpty);
    final key = GlobalKey();
    await tester.pumpWidget(RepaintBoundary(
        key: key, child: ReleaseDeck(store: store, initial: store.load())));

    // 框架的虚拟时钟只推进动画，向事件循环让出执行权才能完成真实 socket 与文件 I/O。
    Future<void> waitFor(Finder finder, {int timeout = 25}) async {
      final elapsed = Stopwatch()..start();
      while (finder.evaluate().isEmpty) {
        if (elapsed.elapsed > Duration(seconds: timeout)) {
          final summary = tester
              .widgetList<WorkbenchSummary>(find.byType(WorkbenchSummary))
              .firstOrNull;
          fail(
              '工作台未按时显示 $finder，步骤 ${summary?.operation}，异常 ${summary?.failed}，'
              '版本 ${summary?.status?['current']}，弹窗 ${find.byType(AlertDialog).evaluate().length}');
        }
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump(const Duration(milliseconds: 350));
    }

    Future<void> tap(String text) async {
      final button = find.text(text);
      await waitFor(button);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
    }

    Future<void> captureHealthy(String name) async {
      if (!screenshot) return;
      // 仅在完成重新探测并退出弹窗后，允许输出本机回环工作台。
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('HTTP 正常'), findsOneWidget);
      for (final secret in <String>[
        trial.config['password'],
        trial.config['fingerprint'],
        'PRIVATE KEY',
        'fixture-secret',
        trial.home.path,
        client.path,
        Directory.current.path
      ]) {
        expect(
            find.textContaining(secret, findRichText: true).evaluate().isEmpty,
            isTrue,
            reason: '工作台含有敏感信息，跳过截图');
      }
      await capture(tester, key, name);
    }

    // 从真实的空配置建立两个目标。模板只能带入连接信息，目录和检查项分开填写。
    await tap('新建项目');
    await waitFor(find.text('创建'));
    await tester.enterText(find.byType(TextFormField), target.project.name);
    await tap('创建');
    await waitFor(find.text('为开发环境添加服务'));
    final stages = store.load().projects.single.stages;
    expect(stages.map((s) => s.name), ['开发', '测试', '灰度', '生产']);
    expect(stages.map((s) => s.protected), [false, false, true, true]);

    Future<void> addService(Target selected, {bool useTemplate = false}) async {
      if (useTemplate) {
        await tap('参考其他环境的服务');
        await tap('开发 / website');
      } else {
        await tap('添加服务');
      }
      await waitFor(find.text('保存服务'));
      final data = selected.service.toJson();
      for (final field in [
        'name',
        'host',
        'user',
        'port',
        'root',
        'healthUrl',
        'logFile'
      ]) {
        final item = find.byKey(ValueKey('service.$field'));
        final value = data[field].toString();
        final initial = tester.widget<TextField>(item).controller!.text;
        if (useTemplate && ['name', 'host', 'user', 'port'].contains(field)) {
          expect(initial, value);
        } else {
          if (useTemplate) expect(initial, isEmpty);
          await tester.ensureVisible(item);
          await tester.enterText(item, value);
        }
      }
      await tap('保存服务');
      await waitFor(find.text('连接并查看'));
      final saved = store
          .load()
          .targets
          .singleWhere((t) => t.identity == selected.identity);
      expect(saved.service.toJson(),
          {...data, 'targetIdentity': selected.identity});
    }

    await addService(target);
    await tap('测试');
    await addService(trial.testing, useTemplate: true);
    await tap('开发');
    await tap('连接并查看');
    await waitFor(find.text('连接'));
    final input = find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(TextField));
    expect(tester.widget<TextField>(input).obscureText, isTrue);
    await tester.enterText(input, trial.config['password']);
    await tap('连接');
    await waitFor(find.text('已核对，信任'));
    final shown = find.descendant(
        of: find.byType(AlertDialog), matching: find.byType(SelectableText));
    expect(
        tester.widget<SelectableText>(shown).data ==
            trial.config['fingerprint'],
        isTrue);
    await tap('已核对，信任');
    await waitFor(find.text('发布新版本'));
    expect(
        store.load().pins[target.service.pinKey] == trial.config['fingerprint'],
        isTrue);

    Future<void> checkVersion(
        Target selected, LoopbackSite site, String version) async {
      await waitFor(find.text('发布新版本'));
      expect(store.load().receiptFor(selected), isNull);
      expect(await tester.runAsync(site.page), contains('<h1>$version</h1>'));
      await tester.tap(find.byTooltip('刷新状态'));
      await tester.pump();
      await waitFor(find.text('HTTP 正常'));
      final summary =
          tester.widget<WorkbenchSummary>(find.byType(WorkbenchSummary));
      expect(summary.target.identity, selected.identity);
      expect(summary.status?['current'], version);
      expect(find.text(version), findsWidgets);
    }

    Future<void> verifyReview(String version, {required bool reused}) async {
      final zip = File('test/fixtures/site-$version.zip');
      final digest = sha256.convert(zip.readAsBytesSync()).toString();
      expect(
          tester
              .widget<SelectableText>(
                  find.byKey(const ValueKey('deploy.review-sha256')))
              .data,
          digest);
      expect(find.text('SHA-256  ·  ${zip.lengthSync()} 字节'), findsOneWidget);
      expect(tester.widget<TextField>(find.byType(TextField)).readOnly, reused);
      expect(find.textContaining(zip.absolute.path), findsNothing);
      if (screenshot && version == 'v2') {
        await tester.pumpAndSettle();
        expect(
            find.textContaining(trial.config['password'], findRichText: true),
            findsNothing);
        await capture(
            tester, key, reused ? 'live-reuse-digest' : 'live-new-digest');
      }
    }

    for (final version in ['v1', 'v2']) {
      await tap('发布新版本');
      await waitFor(find.text('制品  site-$version.zip'));
      await verifyReview(version, reused: false);
      await tester.enterText(find.byType(TextFormField), version);
      await tester.pump(const Duration(milliseconds: 350));
      await tap('确认发布');
      await checkVersion(target, trial.dev, version);
    }
    // 用携带 v1 标记的 ZIP 发布 v3。真实 /health 校验目录名，持续返回 503 直到恢复。
    await tap('发布新版本');
    await waitFor(find.text('制品  site-v1.zip'));
    await tester.enterText(find.byType(TextFormField), 'v3');
    await tap('确认发布');
    await waitFor(find.text('发布失败 · 已恢复'), timeout: 70);
    expect(find.textContaining('已恢复至 v2', findRichText: true), findsWidgets);
    expect(trial.dev.unhealthy.isCompleted, isTrue);
    final access = trial.dev.log.readAsLinesSync();
    expect(access, contains(contains('dev GET /health 503 v1')));
    expect(access.last, contains('dev GET /health 200 v2'));
    expect(store.load().receiptFor(target), isNull);
    expect(await tester.runAsync(trial.dev.page), contains('<h1>v2</h1>'));
    await tap('重新查询');
    await waitFor(find.text('HTTP 正常'));
    final restored =
        tester.widget<WorkbenchSummary>(find.byType(WorkbenchSummary)).status!;
    expect(restored['current'], 'v2');
    expect(restored['previous'], 'v1');
    expect(restored['history'].first['restored'], isTrue);
    expect(find.text('已恢复原版本'), findsWidgets);
    await captureHealthy('live-restored');

    await tap('查看日志');
    await waitFor(find.textContaining('dev GET /health 200 v2 token=***',
        findRichText: true));
    expect(find.textContaining('fixture-secret', findRichText: true),
        findsNothing);

    // 切换后重新查询，再复用开发环境的 v2；仅允许重用已核验的文件和摘要。
    await tap('测试');
    expect(find.textContaining('dev GET', findRichText: true), findsNothing);
    expect(find.text('发布新版本'), findsNothing);
    await tap('连接并查看');
    await tap('发布新版本');
    await tap('复用开发已发布的 v2');
    await waitFor(find.text('来自开发，将复核 SHA-256'));
    await verifyReview('v2', reused: true);
    expect(tester.widget<TextField>(find.byType(TextField)).readOnly, isTrue);
    await tap('确认发布');
    await checkVersion(trial.testing, trial.stage, 'v2');

    await tap('开发');
    await tap('连接并查看');
    await tap('回退');
    await waitFor(find.text('回退至  v1'));
    expect(find.text('当前版本  v2'), findsOneWidget);
    await tap('确认回退');
    await checkVersion(target, trial.dev, 'v1');
    expect(await tester.runAsync(trial.stage.page), contains('<h1>v2</h1>'));
    expect(find.text('回退成功'), findsWidgets);

    final state = jsonDecode(
        File('${trial.home.path}/releasedeck-trial/dev/.releasedeck.json')
            .readAsStringSync());
    expect(state['current'], 'v1');
    expect(state['previous'], 'v2');
    expect(state['pending'], isNull);
    final history = state['history'] as List;
    expect(history.map((e) => e['action']),
        ['rollback', 'deploy', 'deploy', 'deploy']);
    expect(history.map((e) => e['version']), ['v1', 'v3', 'v2', 'v1']);
    for (final e in history) {
      final failed = e['version'] == 'v3';
      if (failed) {
        expect(e['ok'], isFalse);
        expect(e['restored'], isTrue);
      } else {
        expect(e['ok'], isTrue);
        expect(e['verified'], 'http');
      }
      final zip =
          File('test/fixtures/site-${failed ? "v1" : e['version']}.zip');
      expect(e['sha256'], sha256.convert(zip.readAsBytesSync()).toString());
    }
    final stored =
        File('${client.path}/shared_preferences.json').readAsStringSync();
    expect(stored.contains(trial.config['password']), isFalse);
    expect(stored.contains('fixture-secret'), isFalse);
    expect(stored.contains('site-v2.zip'), isFalse);
    expect(stored.contains(trial.config['fingerprint']), isTrue);
    await captureHealthy('live-rollback');
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 3)));
}
