import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';

// 与 transport_test.dart 相同的无效示例；只测试授权 UI，不进行密钥解密或 SSH。
const _sample =
    '-----BEGIN OPENSSH PRIVATE KEY-----\nexample\n-----END OPENSSH PRIVATE KEY-----';
const _service =
    Service(name: 'API', host: 'isolated.invalid', user: 'ops', root: '~/api');
const _pick = ValueKey('auth.pick-key');
const _ready = ValueKey('auth.key-ready');

class _Picker extends FilePicker {
  final requests = <Completer<FilePickerResult?>>[];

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
  }) {
    expect(allowMultiple, isFalse);
    final pending = Completer<FilePickerResult?>();
    requests.add(pending);
    return pending.future;
  }
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<List<Auth?>> _open(WidgetTester tester) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  await tester.pumpWidget(const MaterialApp(home: Scaffold()));
  final results = <Auth?>[];
  unawaited(askAuth(tester.element(find.byType(Scaffold)), _service)
      .then(results.add));
  await tester.pumpAndSettle();
  await _tap(tester, find.text('私钥'));
  return results;
}

ButtonStyleButton _button(WidgetTester tester, Finder anchor) {
  final element = tester.element(anchor);
  if (element.widget is ButtonStyleButton) {
    return element.widget as ButtonStyleButton;
  }
  ButtonStyleButton? button;
  element.visitAncestorElements((parent) {
    if (parent.widget is ButtonStyleButton) {
      button = parent.widget as ButtonStyleButton;
      return false;
    }
    return true;
  });
  expect(button, isNotNull);
  return button!;
}

TextField _password(WidgetTester tester) =>
    tester.widget<TextField>(find.byWidgetPredicate((widget) =>
        widget is TextField && widget.decoration?.labelText == '私钥口令（可选）'));

Future<void> _cannotSubmit(WidgetTester tester, List<Auth?> results) async {
  await _tap(tester, find.text('连接'));
  expect(results, isEmpty, reason: '不能交付已失效或还在读取的凭据');
  expect(find.byType(AlertDialog), findsOneWidget);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FilePicker original;
  late _Picker picker;
  late List<Completer<Object?>> reads;

  setUp(() {
    original = FilePicker.platform;
    picker = _Picker();
    FilePicker.platform = picker;
    if (Platform.isMacOS) {
      const files = MethodChannel('dev.releasedeck.app/files');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(files, (call) async {
        expect(call.method, 'pickFile');
        return (await picker.pickFiles())?.files.single.path;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(files, null));
    }
    reads = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) {
      if (call.method == 'Clipboard.getData') {
        final result = Completer<Object?>();
        reads.add(result);
        return result.future;
      }
      return Future<Object?>.value();
    });
  });
  tearDown(() {
    for (final read in reads) {
      if (!read.isCompleted) read.complete(null);
    }
    for (final request in picker.requests) {
      if (!request.isCompleted) request.complete(null);
    }
    FilePicker.platform = original;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets('ABA：粘贴等待期间私钥→密码→私钥，旧回调不能提交旧凭据', (tester) async {
    final results = await _open(tester);
    await _tap(tester, find.text('粘贴私钥'));
    expect(reads, hasLength(1));
    await _tap(tester, find.text('密码'));
    await _tap(tester, find.text('私钥'));
    reads.single.complete({'text': _sample});
    await tester.pumpAndSettle();
    // 不依赖新增控件或 API：旧版会在此真的返回 Auth，作为负对照。
    await _cannotSubmit(tester, results);
    await _tap(tester, find.text('取消'));
    expect(results, [null]);
  });

  for (final source in ['paste', 'file']) {
    testWidgets('$source 等待中禁止重复来源、连接和键盘提交，但允许改模式', (tester) async {
      final results = await _open(tester);
      final initial = source == 'paste' ? find.text('粘贴私钥') : find.byKey(_pick);
      await _tap(tester, initial);
      expect(_button(tester, find.text('粘贴私钥')).onPressed, isNull);
      expect(_button(tester, find.byKey(_pick)).onPressed, isNull);
      expect(_button(tester, find.text('连接')).onPressed, isNull);
      await _tap(tester, find.text('粘贴私钥'));
      await _tap(tester, find.byKey(_pick));
      _password(tester).onSubmitted?.call('');
      await tester.pumpAndSettle();
      expect(reads, hasLength(source == 'paste' ? 1 : 0));
      expect(picker.requests, hasLength(source == 'file' ? 1 : 0));
      expect(results, isEmpty);
      await _tap(tester, find.text('密码'));
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
          isEmpty);
      if (source == 'paste') {
        reads.single.complete({'text': _sample});
      } else {
        picker.requests.single.complete(null);
      }
      await tester.pumpAndSettle();
      await _tap(tester, find.text('私钥'));
      await _cannotSubmit(tester, results);
      await _tap(tester, find.text('取消'));
      expect(results, [null]);
    });
  }

  testWidgets('重新粘贴先清空旧口令与旧密钥，空结果不得恢复旧凭据', (tester) async {
    final results = await _open(tester);
    await _tap(tester, find.text('粘贴私钥'));
    reads.single.complete({'text': _sample});
    await tester.pumpAndSettle();
    expect(find.byKey(_ready), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'old-phrase');
    await _tap(tester, find.text('粘贴私钥'));
    expect(_password(tester).controller!.text, isEmpty);
    expect(find.byKey(_ready), findsNothing);
    expect(_button(tester, find.text('连接')).onPressed, isNull);
    reads.last.complete(null);
    await tester.pumpAndSettle();
    await _cannotSubmit(tester, results);
    await _tap(tester, find.text('取消'));
  });

  testWidgets('从粘贴改为选文件立即清空旧口令与旧密钥，取消选择不能回用', (tester) async {
    final results = await _open(tester);
    await _tap(tester, find.text('粘贴私钥'));
    reads.single.complete({'text': _sample});
    await tester.pumpAndSettle();
    expect(find.byKey(_ready), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'old-phrase');
    await _tap(tester, find.byKey(_pick));
    expect(_password(tester).controller!.text, isEmpty);
    expect(find.byKey(_ready), findsNothing);
    expect(_button(tester, find.text('连接')).onPressed, isNull);
    picker.requests.single.complete(null);
    await tester.pumpAndSettle();
    await _cannotSubmit(tester, results);
    await _tap(tester, find.text('取消'));
  });

  for (final source in ['paste', 'file']) {
    for (final boundary in ['cancel', 'pause']) {
      testWidgets('$source 等待时 $boundary，迟到结果不能回填或进入下一次授权', (tester) async {
        final results = await _open(tester);
        await tester.enterText(find.byType(TextField), 'pending-phrase');
        await _tap(
            tester, source == 'paste' ? find.text('粘贴私钥') : find.byKey(_pick));
        if (boundary == 'cancel') {
          await _tap(tester, find.text('取消'));
          expect(results, [null]);
        } else {
          tester.binding
              .handleAppLifecycleStateChanged(AppLifecycleState.paused);
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsOneWidget);
          expect(_password(tester).controller!.text, isEmpty);
          expect(results, isEmpty);
        }
        FilePickerResult? selected;
        Directory? home;
        if (source == 'paste') {
          reads.single.complete({'text': _sample});
        } else {
          // 只写无效示例到本测试临时目录，迟到结果有可读文件，避免因路径不存在
          // 而把缺失生命周期门禁误判为通过；不读取任何真实密钥或用户配置。
          home = await tester.runAsync(() async {
            final directory =
                await Directory.systemTemp.createTemp('auth-lifetime-');
            final fixture = await File('${directory.path}/id_fixture')
                .writeAsString(_sample);
            if (!Platform.isWindows) {
              expect(
                  (await Process.run('chmod', ['600', fixture.path])).exitCode,
                  0);
            }
            return directory;
          });
          addTearDown(() => home!.delete(recursive: true));
          selected = FilePickerResult([
            PlatformFile(
                name: 'id_fixture',
                size: _sample.length,
                path: '${home!.path}/id_fixture'),
          ]);
          picker.requests.single.complete(selected);
        }
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pumpAndSettle();
        if (boundary == 'cancel') {
          expect(results, [null]);
          final next = await _open(tester);
          expect(find.byKey(_ready), findsNothing);
          expect(_password(tester).controller!.text, isEmpty);
          await _cannotSubmit(tester, next);
          await _tap(tester, find.text('取消'));
        } else {
          expect(find.byType(AlertDialog), findsOneWidget);
          expect(find.byKey(_ready), findsNothing);
          expect(_password(tester).controller!.text, isEmpty);
          await _cannotSubmit(tester, results);
          await _tap(tester, find.text('取消'));
        }
      });
    }
  }

  testWidgets('pause 清除已经载入的密钥与口令，恢复前台仍需重新录入', (tester) async {
    final results = await _open(tester);
    await _tap(tester, find.text('粘贴私钥'));
    reads.single.complete({'text': _sample});
    await tester.pumpAndSettle();
    expect(find.byKey(_ready), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'loaded-phrase');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(_password(tester).controller!.text, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byKey(_ready), findsNothing);
    await _cannotSubmit(tester, results);
    await _tap(tester, find.text('取消'));
    expect(results, [null]);
  });
}
