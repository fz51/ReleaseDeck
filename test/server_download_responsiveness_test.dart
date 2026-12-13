// 只在 RELEASEDECK_CAPTURE_SFTP_RESPONSIVENESS=1 时运行。需要隔离 SSH 夹具、
// 随包 Go 核心及 capture_helpers.dart 使用的本地字体。只访问 127.0.0.1。
// 只替代系统目录选择器。应用、文件页、SSH/SFTP、校验和保存均走生产入口。
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/private_workspace.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_progress.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';

const _folder = '/srv/orders/releases';
const _name = 'orders-2.4.1.bin';
const _remote = '$_folder/$_name';
const _size = 8 * 1024 * 1024 + 17;
const _events = ['connect', 'password', 'sftp'];

class _DirectoryPicker extends FilePicker {
  _DirectoryPicker(this.local);
  final Directory local;
  int calls = 0;

  @override
  Future<String?> getDirectoryPath(
      {String? dialogTitle,
      bool lockParentWindow = false,
      String? initialDirectory}) async {
    calls++;
    expect(calls, lessThanOrEqualTo(2));
    expect(local.listSync(followLinks: false), isEmpty);
    return local.path;
  }
}

Finder _key(String value) => find.byKey(ValueKey('server.$value'));

Future<void> _until(WidgetTester t, String stage, bool Function() ready,
    {Duration poll = const Duration(milliseconds: 16)}) async {
  final clock = Stopwatch()..start();
  while (!ready()) {
    if (clock.elapsed > const Duration(seconds: 35)) fail('等待$stage超时');
    await t.runAsync(() => Future<void>.delayed(poll));
    await t.pump(poll);
    expect(t.takeException(), isNull);
    expect(_key('error'), findsNothing, reason: stage);
  }
}

Future<void> _reveal(WidgetTester t, Finder finder) async {
  await Scrollable.ensureVisible(t.element(finder), alignment: .45);
  await t.pump();
}

Future<void> _tap(WidgetTester t, Finder finder) async {
  await _reveal(t, finder);
  await t.tap(finder);
  await t.pump();
  await t.pump(const Duration(milliseconds: 360));
}

Future<Json> _fixture(String python, Directory home) async {
  final process = await Process.start(python,
      ['-I', '-B', 'test/server_capabilities_fixture.py', home.path, 'files']);
  final drained = process.stderr.drain<void>();
  addTearDown(() async {
    await process.stdin.close();
    final code = await process.exitCode.timeout(const Duration(seconds: 8),
        onTimeout: () {
      process.kill();
      return -1;
    });
    await drained;
    expect(code, 0, reason: '隔离 SFTP 夹具未正常退出，已抑制原始诊断。');
  });
  try {
    final line = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 10));
    final config = jsonDecode(line) as Json;
    if (config['port'] is int &&
        config['port'] > 0 &&
        config['port'] <= 65535 &&
        config['password'] is String &&
        config['fingerprint'] is String) {
      return config;
    }
  } catch (_) {
    // 不打印握手原文及临时认证材料。
  }
  fail('隔离 SFTP 夹具没有返回有效配置');
}

void main() {
  if (Platform.environment['RELEASEDECK_CAPTURE_SFTP_RESPONSIVENESS'] != '1') {
    return;
  }
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadFonts();
    final windows = FontLoader('Segoe UI');
    for (final weight in ['Regular', 'Bold']) {
      final font = File('$captureDirectory/NotoSansSC-$weight.otf');
      windows.addFont(font.readAsBytes().then(ByteData.sublistView));
    }
    await windows.load();
  });

  testWidgets('真实 SFTP 下载 · 中途取消恢复可操作，在原连接重新确认并完整保存', (t) async {
    final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
    if (python == null || python.isEmpty || !File(python).isAbsolute) {
      fail('请指定 RELEASEDECK_SSH_TEST_PYTHON 为隔离夹具解释器的绝对路径。');
    }
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 720);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);

    final temp = privateWorkspace(Directory.systemTemp, 'rd-sftp-ui-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final root = Directory(temp.resolveSymbolicLinksSync());
    final home = Directory.fromUri(root.uri.resolve('remote'))..createSync();
    final local = Directory.fromUri(root.uri.resolve('Downloads'))
      ..createSync();
    final target = File.fromUri(local.uri.resolve(_name));
    final source = File.fromUri(home.uri.resolve(_remote.substring(1)));
    source.parent.createSync(recursive: true);
    final data = Uint8List(_size);
    for (var i = 0; i < data.length; i++) {
      data[i] = (31 * i + (i >> 8) + 17 * (i >> 16)) & 255;
    }
    // 摘要取自最初的合成字节，独立于下载端和服务端的读取结果。
    final expected = sha256.convert(data).toString();
    source.writeAsBytesSync(data, flush: true);
    final before = source.statSync();
    final events = File.fromUri(home.uri.resolve('events'));
    final config = (await t.runAsync(() => _fixture(python, home)))!;
    final picker = _DirectoryPicker(local);
    final original = FilePicker.platform;
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = original);

    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = DeckStore(prefs);
    await store.savePreferences(const Preferences(
        theme: ThemeMode.light, sessionMinutes: 0, autoCheck: false));
    final host = ServerHost(
        id: 'd' * 32,
        name: '订单服务 · 回环验收',
        user: 'test',
        host: '127.0.0.1',
        port: config['port']);
    final hosts = ServerRepository(prefs);
    await hosts.save([host]);
    await hosts.trust(host.service.pinKey, config['fingerprint']);
    expect(hosts.load().single.service.endpoint, host.service.endpoint);
    expect(store.load().projects, isEmpty);

    final screen = GlobalKey();
    await t.pumpWidget(RepaintBoundary(
        key: screen, child: ReleaseDeck(store: store, initial: store.load())));
    await t.pumpAndSettle();
    await _tap(t, find.text('远程连接'));
    await t.pumpAndSettle();
    expect(events.existsSync(), isFalse);
    await _tap(t, _key('connect'));
    await t.enterText(find.byKey(const ValueKey(false)), config['password']);
    await _tap(t, find.text('连接'));
    await _until(t, '独立 SFTP 会话', () => _key('path').evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(find.text('仅 SFTP'), findsOneWidget);
    expect(find.widgetWithText(ChoiceChip, '文件'), findsOneWidget);
    expect(events.readAsLinesSync(), _events);
    await _reveal(t, _key('path'));
    await t.enterText(_key('path'), _folder);
    await t.testTextInput.receiveAction(TextInputAction.done);
    final download = _key('download.$_remote');
    await _until(t, '真实目录列表', () => download.evaluate().isNotEmpty);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(_key('path')).controller!.text, _folder);
    final input = _key('transfer-sha256');
    final confirm = _key('transfer-confirm');
    final cancel = _key('transfer-cancel');
    final summary = _key('transfer-progress');
    final timing = _key('transfer-rate');
    final result = _key('transfer-result');
    final bar = find.descendant(
        of: find.byType(ServerProgressView),
        matching: find.byType(LinearProgressIndicator));

    void checkSession() {
      expect(events.readAsLinesSync(), _events);
      expect(find.text('仅 SFTP'), findsOneWidget);
      expect(find.text('1 个活动会话'), findsOneWidget);
      expect(t.widget<TextField>(_key('path')).controller!.text, _folder);
      expect(find.byWidgetPredicate((w) => w is TextField && w.obscureText),
          findsNothing);
      final secret = config['password'] as String;
      expect(
          t
              .widgetList<EditableText>(find.byType(EditableText))
              .any((field) => field.controller.text.contains(secret)),
          isFalse);
      final persisted = prefs.getKeys().map(prefs.get).join();
      expect(persisted.contains(secret), isFalse);
      expect(persisted.contains(local.path), isFalse);
      expect(persisted.contains(expected), isFalse);
    }

    void checkSource() {
      expect(listEquals(source.readAsBytesSync(), data), isTrue);
      final after = source.statSync();
      expect((after.size, after.mode, after.modified, after.changed),
          (before.size, before.mode, before.modified, before.changed));
      // 只允许夹具自己的事件文件和日志，及本次预置的唯一样本。
      expect(root.listSync(followLinks: false).map((e) => e.uri),
          unorderedEquals([home.uri, local.uri]));
      expect(
          home.listSync(recursive: true, followLinks: false).map((e) => e.path
              .substring(home.path.length)
              .replaceAll(Platform.pathSeparator, '/')),
          unorderedEquals([
            '/events',
            '/test.log',
            '/srv',
            '/srv/orders',
            _folder,
            _remote
          ]));
    }

    bool usable() =>
        download.evaluate().isNotEmpty &&
        t.widget<IconButton>(download).onPressed != null &&
        t.widget<TextField>(_key('path')).enabled == true;

    Future<void> review(int attempt) async {
      checkSession();
      expect(usable(), isTrue);
      await _tap(t, download);
      await _until(t, '第 $attempt 次确认下载', () => input.evaluate().isNotEmpty);
      await t.pumpAndSettle();
      expect(picker.calls, attempt);
      expect(
          t.widget<TextField>(_key('transfer-name')).controller!.text, _name);
      expect(find.text('${host.service.endpoint}:$_remote', findRichText: true),
          findsOneWidget);
      expect(find.text(local.path, findRichText: true), findsOneWidget);
      // 取消不会沿用上一次的确认，也不会从输入框或应用偏好自动填充。
      expect(t.widget<TextField>(input).controller!.text, isEmpty);
      await t.enterText(input, expected);
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pumpAndSettle();
      expect(t.widget<TextField>(input).controller!.text, expected);
      expect(confirm.hitTestable(), findsOneWidget);
      expect(local.listSync(followLinks: false), isEmpty);
      expect(summary, findsNothing);
    }

    // 读取真实界面的采样值，并核实进度对应实际暂存文件。截图及测量都在
    // 下载阶段进行，不能以核对阶段的不定进度条代替已写入字节。
    Future<int> moving({required bool withRate}) async {
      await _until(t, '下载中间帧', () {
        if (result.evaluate().isNotEmpty) fail('已结束，未捕获下载中间帧');
        if (bar.evaluate().isEmpty) return false;
        final fraction = t.widget<LinearProgressIndicator>(bar).value;
        return fraction != null &&
            fraction >= (withRate ? .30 : .15) &&
            fraction < .95 &&
            (!withRate ||
                timing.evaluate().isNotEmpty &&
                    t.widget<Text>(timing).data!.contains('/s'));
      });
      await _reveal(t, summary);
      await t.pumpAndSettle();
      final fraction = t.widget<LinearProgressIndicator>(bar).value!;
      final received = (fraction * _size).round();
      expect(received, inExclusiveRange(0, _size));
      expect(t.widget<Text>(summary).data, startsWith('下载 · '));
      expect(cancel.hitTestable(), findsOneWidget);
      expect(t.widget<TextButton>(cancel).onPressed, isNotNull);
      expect(usable(), isFalse);
      expect(target.existsSync(), isFalse);
      final staging = local.listSync(followLinks: false).single as Directory;
      final part = File.fromUri(staging.uri.resolve('payload.part'));
      expect(part.lengthSync(), inInclusiveRange(received, _size));
      return received;
    }

    await review(1);
    await capture(t, screen, 'sftp-responsive-confirm');
    expect(local.listSync(), isEmpty);
    final first = Stopwatch()..start();
    await _tap(t, confirm);
    final cancelAtBytes = await moving(withRate: false);
    first.stop();

    // 从用户真实点击到取消回执出现、进度消失且原下载按钮和地址栏
    // 都重新启用的首帧。用 Stopwatch 记录实际耗时，不计入截图等待。
    const cancelPoll = Duration(milliseconds: 1);
    final response = Stopwatch()..start();
    await t.tap(cancel);
    await t.pump();
    await _until(
        t,
        '取消后原文件重新可下载',
        () =>
            result.evaluate().isNotEmpty &&
            summary.evaluate().isEmpty &&
            cancel.evaluate().isEmpty &&
            usable(),
        poll: cancelPoll);
    response.stop();
    expect(t.widget<SelectableText>(result).data, '传输已取消。');
    expect(bar, findsNothing);
    expect(timing, findsNothing);
    expect(_key('error'), findsNothing);
    expect(local.listSync(followLinks: false), isEmpty);
    expect(FileSystemEntity.typeSync(target.path, followLinks: false),
        FileSystemEntityType.notFound);
    checkSession();
    checkSource();
    await _reveal(t, result);
    await capture(t, screen, 'sftp-responsive-cancelled');

    // 原目录、原连接和同一个空收件目录。重新通过 UI 选择、确认并下载。
    await review(2);
    // 重试耗时包含测试调度和中途截图，单列截图开销，不能直接用作带宽基准。
    final retry = Stopwatch()..start();
    await _tap(t, confirm);
    final received = await moving(withRate: true);
    final rate = t.widget<Text>(timing).data!;
    expect(rate, contains('/s'));
    expect(rate, contains('预计还需'));
    final screenshot = Stopwatch()..start();
    await capture(t, screen, 'sftp-responsive-progress');
    screenshot.stop();
    await _until(
        t, '核验落盘并清理暂存', () => result.evaluate().isNotEmpty && usable());
    retry.stop();
    await _reveal(t, result);
    await t.pumpAndSettle();
    expect(t.widget<SelectableText>(result).data,
        '文件传输完成 · $_size B\n${target.path}\nSHA-256 $expected');
    expect(_key('transfer-progress'), findsNothing);
    expect(_key('error'), findsNothing);
    expect(local.listSync(followLinks: false).single.path, target.path);
    expect(FileSystemEntity.typeSync(target.path, followLinks: false),
        FileSystemEntityType.file);
    final saved = target.readAsBytesSync();
    expect(listEquals(saved, data), isTrue);
    expect(sha256.convert(saved).toString(), expected);
    checkSession();
    checkSource();
    await capture(t, screen, 'sftp-responsive-success');

    await _tap(t, _key('connect'));
    await t.pumpAndSettle();
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
    expect(events.readAsLinesSync(), _events);
    expect(picker.calls, 2);
    expect(store.load().projects, isEmpty);
    expect(store.projectRecords, isEmpty);
    expect(store.load().receipts, isEmpty);
    final persisted = prefs.getKeys().map(prefs.get).join();
    expect(persisted.contains(config['password'] as String), isFalse);
    expect(persisted.contains(local.path), isFalse);
    expect(persisted.contains(expected), isFalse);
    stdout.writeln(jsonEncode({
      'acceptance': 'sftp-download-responsiveness-v1',
      'cancelAtBytes': cancelAtBytes,
      'startToCancelUs': first.elapsedMicroseconds,
      'cancelToReadyUs': response.elapsedMicroseconds,
      'cancelPollUs': cancelPoll.inMicroseconds,
      'cancelledWithoutPublishing': true,
      'retryWallUs': retry.elapsedMicroseconds,
      'retryScreenshotUs': screenshot.elapsedMicroseconds,
      'sameConnection': true,
      'sshAuthentications': 1,
      'sftpConnections': 1,
      'credentialsPersisted': false,
      'bytes': saved.length,
      'sha256': expected,
      'verified': true,
      'observedProgressBytes': received,
      'rateAndEstimateVisible': true,
      'remoteSampleUnchanged': true,
      'localStagingClean': true,
      'pickerCalls': picker.calls,
      'fixtureEvents': events.readAsLinesSync(),
    }));
  },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      timeout: const Timeout(Duration(minutes: 2)));
}
