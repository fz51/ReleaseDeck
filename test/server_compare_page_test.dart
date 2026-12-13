import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show ByteData, FontLoader, LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/server_compare_dialog.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'manifest_editor_test.dart' show waitForUi;

const _root = '/srv/orders';
const _left = 'service=orders-api\n'
    'region=cn-east\n'
    'password=CANARY_LEFT\n'
    'workers=4\n'
    'timeout_ms=1500\n'
    'retries=3\n'
    'queue=orders\n'
    'metrics=true\n'
    'pool=16\n'
    'trace=false\n'
    'retry_ms=200\n'
    'log_level=info\n'
    'audit=true\n'
    'buffer_kb=64\n'
    'keepalive=30\n';
final _right = _left
    .replaceFirst('CANARY_LEFT', 'CANARY_NEXT')
    .replaceFirst('workers=4', 'workers=8')
    .replaceFirst('timeout_ms=1500', 'timeout_ms=3000')
    .replaceFirst('log_level=info', 'log_level=warn');

ServerFile _file(String name, String text, {String parent = _root}) =>
    ServerFile(
        path: '$parent/$name',
        name: name,
        size: utf8.encode(text).length,
        modified: 1797062400,
        mode: 0x81a4,
        uid: 1001,
        gid: 1001);

// 只替换 Go 边界。小型样本用相同的行标识求最长公共子序列，平局先删除。
List<int> _steps(List<int> a, List<int> b) {
  final n = a.length, m = b.length;
  final lengths = List.generate(n + 1, (_) => List.filled(m + 1, 0));
  for (var i = n - 1; i >= 0; i--) {
    for (var j = m - 1; j >= 0; j--) {
      final skipA = lengths[i + 1][j], skipB = lengths[i][j + 1];
      lengths[i][j] = a[i] == b[j]
          ? lengths[i + 1][j + 1] + 1
          : skipA >= skipB
              ? skipA
              : skipB;
    }
  }
  final steps = <int>[];
  var i = 0, j = 0;
  while (i < n || j < m) {
    if (i < n && j < m && a[i] == b[j]) {
      steps.add(0);
      i++;
      j++;
    } else if (j == m || i < n && lengths[i + 1][j] >= lengths[i][j + 1]) {
      steps.add(-1);
      i++;
    } else {
      steps.add(1);
      j++;
    }
  }
  return steps;
}

class _Fixture {
  _Fixture({this.left = _left, String? other}) : right = other ?? _right;
  String left, right;
  late final file = _file('app.conf', left);
  late final reference = _file('app.next.conf', right);
  late final excluded = [
    _file('foreign.conf', right, parent: '/srv/orders-old'),
    _file('nested.conf', right, parent: '$_root/archive'),
    _file('id_ed25519', right),
    _file('client.pem', right),
    const ServerFile(name: 'alias.txt', path: '$_root/alias.txt', link: true),
    const ServerFile(name: 'logs', path: '$_root/logs', directory: true),
    const ServerFile(name: 'large.txt', path: '$_root/large.txt', size: 65537),
  ];
  final reads = <ServerFile>[];
  final inputs = <(List<int>, List<int>)>[];
  bool trusted = true, current = true;
  int checks = 0, picks = 0;
  File? local;
  Completer<void>? gate;
  void Function()? onCompute;

  Future<void> check() async {
    checks++;
    if (!trusted) throw StateError('CANARY_IDENTITY');
  }

  Future<String> read(ServerFile item) async {
    reads.add(item);
    // 故意返回尚未脱敏的内容，确保弹窗自行检查。
    if (identical(item, file)) return left;
    if (identical(item, reference)) return right;
    throw StateError('CANARY_FORBIDDEN');
  }

  Future<List<int>> compute(List<int> a, List<int> b) async {
    inputs.add((List.of(a), List.of(b)));
    await gate?.future;
    onCompute?.call();
    return _steps(a, b);
  }

  Completer<void> pause() {
    final waiting = gate = Completer<void>();
    addTearDown(() {
      if (!waiting.isCompleted) waiting.complete();
    });
    return waiting;
  }
}

Finder _id(String name) => find.byKey(ValueKey('server.compare.$name'));
Finder _other(ServerFile file) => _id('other.${file.path}');

Future<void> _tap(WidgetTester t, Finder finder, {bool pending = false}) async {
  await Scrollable.ensureVisible(t.element(finder), alignment: .5);
  await t.pump();
  await t.tap(finder);
  await t.pump();
  if (!pending) await t.pumpAndSettle();
}

Future<GlobalKey> _mount(WidgetTester t, _Fixture f,
    {bool phone = false, bool local = false}) async {
  t.view.physicalSize = phone ? const Size(390, 844) : const Size(1280, 720);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({});
  final store = DeckStore(await SharedPreferences.getInstance());
  await t.pumpWidget(ReleaseDeck(store: store, initial: store.load()));
  await t.pumpAndSettle();
  final app = t.widget<MaterialApp>(find.byType(MaterialApp));
  final screen = GlobalKey();
  await t.pumpWidget(RepaintBoundary(
      key: screen,
      child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: phone ? app.darkTheme : app.theme,
          home: const Scaffold())));
  await t.pumpAndSettle();
  unawaited(showDialog<void>(
      context: t.element(find.byType(Scaffold)),
      builder: (_) => ServerCompareDialog(
          file: f.file,
          endpoint: 'ops@orders.example.test:22',
          files: [f.file, f.reference, ...f.excluded],
          read: f.read,
          checkIdentity: f.check,
          isCurrent: () => f.current,
          pickLocal: local
              ? () async {
                  f.picks++;
                  return f.local;
                }
              : null,
          computeSteps: f.compute)));
  await t.pumpAndSettle();
  expect(_other(f.reference), findsOneWidget);
  expect(f.reads, isEmpty);
  expect(f.inputs, isEmpty);
  expect(f.picks, 0);
  return screen;
}

void _noSecrets() {
  expect(find.textContaining('CANARY_', findRichText: true), findsNothing);
}

void _cleared() {
  _noSecrets();
  expect(_id('result'), findsNothing);
  for (final value in ['workers=4', 'workers=8', 'log_level=warn']) {
    expect(find.textContaining(value, findRichText: true), findsNothing);
  }
}

Future<void> _dispose(WidgetTester t) async {
  expect(t.takeException(), isNull);
  await t.pumpWidget(const SizedBox.shrink());
  await t.pumpAndSettle();
}

void _checkIds(_Fixture f) {
  final (left, right) = f.inputs.single;
  // 凭据值不同，但脱敏后的这一行必须共用同一个 ID。末尾换行不占行。
  expect(left, hasLength(15));
  expect(right, hasLength(15));
  expect(left[2], right[2]);
  expect([
    for (var i = 0; i < left.length; i++)
      if (left[i] != right[i]) i
  ], [
    3,
    4,
    11
  ]);
  expect({...left, ...right}, unorderedEquals(List.generate(18, (i) => i + 1)));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_COMPARE'] == '1';
  if (render) {
    setUpAll(() async {
      await loadFonts();
      // Windows 的 Material 文本默认请求 Segoe UI。仅为截图注册本地中文字形。
      final loader = FontLoader('Segoe UI');
      for (final weight in ['Regular', 'Bold']) {
        final data = await File('$captureDirectory/NotoSansSC-$weight.otf')
            .readAsBytes();
        loader.addFont(Future.value(ByteData.sublistView(data)));
      }
      await loader.load();
    });
  }

  for (final phone in [false, true]) {
    final device = phone ? 'phone' : 'desktop';
    testWidgets('文件比对样图 $device，脱敏后只传行编号，分段导航不重读', (t) async {
      final f = _Fixture();
      final screen = await _mount(t, f, phone: phone);
      expect(Theme.of(t.element(find.byType(ServerCompareDialog))).brightness,
          phone ? Brightness.dark : Brightness.light);
      for (final item in [f.file, ...f.excluded]) {
        expect(_other(item), findsNothing, reason: item.path);
      }
      await _tap(t, _other(f.reference));
      expect(f.checks, greaterThan(0));
      expect(f.reads, [f.file, f.reference, f.file, f.reference]);
      _checkIds(f);
      _noSecrets();
      expect(_id('result'), findsOneWidget);
      expect(find.text('1 / 2 处'), findsOneWidget);
      expect(find.text('−3'), findsOneWidget);
      expect(find.text('+3'), findsOneWidget);
      // 两行连续变化组成一段，只显示前后两行上下文。
      for (final line in [
        'region=cn-east',
        'password=[REDACTED]',
        'workers=4',
        'workers=8',
        'timeout_ms=1500',
        'timeout_ms=3000',
        'retries=3',
        'queue=orders'
      ]) {
        expect(find.text(line), findsWidgets, reason: line);
      }
      for (final line in [
        'service=orders-api',
        'metrics=true',
        'log_level=info'
      ]) {
        expect(find.text(line), findsNothing);
      }
      if (render) await capture(t, screen, 'compare-$device');
      await _tap(t, _id('next'));
      expect(find.text('2 / 2 处'), findsOneWidget);
      for (final line in [
        'trace=false',
        'retry_ms=200',
        'log_level=info',
        'log_level=warn',
        'audit=true',
        'buffer_kb=64'
      ]) {
        expect(find.text(line), findsWidgets, reason: line);
      }
      expect(find.text('keepalive=30'), findsNothing);
      expect(find.text('pool=16'), findsNothing);
      expect(find.text('workers=8'), findsNothing);
      await _tap(t, _id('previous'));
      expect(find.text('workers=8'), findsOneWidget);
      expect(f.reads, hasLength(4));
      expect(f.inputs, hasLength(1));
      await _tap(t, _id('choose'));
      _cleared();
      expect(_other(f.reference), findsOneWidget);
      expect(f.reads, hasLength(4));
      await _tap(t, _id('close'));
      expect(find.byType(ServerCompareDialog), findsNothing);
      await _dispose(t);
    },
        variant: TargetPlatformVariant.only(
            phone ? TargetPlatform.android : TargetPlatform.windows));
  }

  for (final (left, right, label, count) in [
    ('', '', '两侧均为空文本', 0),
    ('port=80\n', 'port=80', '仅左侧有末尾换行', 1),
    ('port=80', 'port=80\n', '仅右侧有末尾换行', 1),
    ('token=CANARY_A\n', 'token=CANARY_B\n', '可见文本相同', 1),
  ]) {
    testWidgets('$label，内容边界和凭据不制造虚假差异', (t) async {
      final f = _Fixture(left: left, other: right);
      await _mount(t, f);
      await _tap(t, _other(f.reference));
      expect(find.textContaining(label), findsWidgets);
      expect(f.reads, [f.file, f.reference, f.file, f.reference]);
      final (a, b) = f.inputs.single;
      expect(a, hasLength(count));
      expect(b, a);
      _noSecrets();
      await _dispose(t);
    });
  }

  testWidgets('筛选不触发文件读取，显示空白字符只改变渲染，回到候选列表清空筛选', (t) async {
    final f = _Fixture(left: 'a b\r\nport=80\r\n', other: 'a  b\nport=80\n');
    await _mount(t, f, phone: true);
    final filter = _id('filter');
    await t.enterText(filter, 'foreign');
    await t.pumpAndSettle();
    expect(_other(f.reference), findsNothing);
    expect(_other(f.excluded.first), findsNothing);
    await t.enterText(filter, 'NEXT');
    await t.pumpAndSettle();
    expect(f.reads, isEmpty);
    await _tap(t, _other(f.reference));
    expect(find.text('a b'), findsOneWidget);
    expect(find.text('a  b'), findsOneWidget);
    expect(find.text('1 / 1 处'), findsOneWidget);
    await _tap(t, _id('spaces'));
    expect(find.text('a·b'), findsOneWidget);
    expect(find.text('a··b'), findsOneWidget);
    expect(f.inputs, hasLength(1));
    expect(f.reads, hasLength(4));
    await _tap(t, _id('choose'));
    expect(t.widget<TextField>(filter).controller!.text, isEmpty);
    _cleared();
    await _dispose(t);
  });

  for (final changeLeft in [true, false]) {
    testWidgets('重新比对先清除旧结果，计算期间${changeLeft ? '主文件' : '对照文件'}等长变化不交付',
        (t) async {
      final f = _Fixture();
      await _mount(t, f);
      await _tap(t, _other(f.reference));
      expect(_id('result'), findsOneWidget);
      final waiting = f.pause();
      await _tap(t, _id('recheck'), pending: true);
      expect(f.inputs, hasLength(2));
      _cleared();
      if (changeLeft) {
        f.left = f.left.replaceFirst('workers=4', 'workers=7');
      } else {
        f.right = f.right.replaceFirst('workers=8', 'workers=9');
      }
      waiting.complete();
      await t.pumpAndSettle();
      expect(_id('error'), findsOneWidget);
      _cleared();
      await _dispose(t);
    });
  }

  for (final pending in [false, true]) {
    testWidgets('授权失效后清空${pending ? '在途' : '已完成'}比对，不展示认证异常或缓存', (t) async {
      final f = _Fixture();
      await _mount(t, f);
      final gate = pending ? f.pause() : null;
      await _tap(t, _other(f.reference), pending: pending);
      expect(f.inputs, hasLength(1));
      if (!pending) expect(_id('result'), findsOneWidget);
      f.trusted = false;
      gate?.complete();
      await t.pump(const Duration(seconds: 3));
      await t.pumpAndSettle();
      _cleared();
      expect(_id('error'), findsOneWidget);
      final reads = f.reads.length;
      f.trusted = true;
      await t.pump(const Duration(seconds: 2));
      expect(f.reads, hasLength(reads));
      _cleared();
      await _dispose(t);
    });
  }

  testWidgets('比对中切离当前会话，迟到结果不得交给另一会话', (t) async {
    final f = _Fixture();
    await _mount(t, f, phone: true);
    final waiting = f.pause();
    await _tap(t, _other(f.reference), pending: true);
    expect(f.reads, [f.file, f.reference]);
    f.current = false;
    waiting.complete();
    await t.pump(const Duration(seconds: 2));
    _cleared();
    expect(f.reads, hasLength(2));
    await _dispose(t);
  });

  testWidgets('正文不是可预览文本时不进入计算，也不展示原始内容', (t) async {
    final f = _Fixture(other: 'CANARY_BINARY\u0000');
    await _mount(t, f);
    await _tap(t, _other(f.reference));
    expect(_id('error'), findsOneWidget);
    expect(f.inputs, isEmpty);
    _cleared();
    await _dispose(t);
  });

  testWidgets('桌面双栏空缺不借下一行，键盘跨段和全文切换不重新读取', (t) async {
    final f = _Fixture(
      left: 'head\nold\nsame\nz\nend\n',
      other: 'head\nsame\nn1\nn2\nend\n',
    );
    await _mount(t, f);
    await _tap(t, _other(f.reference));
    expect(_id('result'), findsOneWidget);
    expect(find.text('old'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.f7);
    await t.pumpAndSettle();
    expect(find.text('2 / 2 处'), findsOneWidget);
    expect(find.text('n2'), findsOneWidget);
    expect(find.text('old'), findsNothing);
    await _tap(t, _id('all'));
    expect(find.text('old'), findsOneWidget);
    expect(find.text('n2'), findsOneWidget);
    expect(find.text('end'), findsNWidgets(2));
    final positions = find
        .text('end')
        .evaluate()
        .map((e) => t.getCenter(find.byWidget(e.widget)))
        .toList();
    expect(positions.first.dy, closeTo(positions.last.dy, .1));
    expect(positions.first.dx, lessThan(positions.last.dx));
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.f7);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.pumpAndSettle();
    expect(find.text('1 / 2 处'), findsOneWidget);
    expect(f.reads, hasLength(4));
    expect(f.inputs, hasLength(1));
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(_id('result'), findsNothing);
    await _dispose(t);
  });

  testWidgets('窄窗大字号仍可滚动、切换全文和关闭，空白行不撑破布局', (t) async {
    final f = _Fixture(left: 'x\nx\nx\n\n\n', other: 'x\ny\nz\n\n');
    await _mount(t, f, phone: true);
    t.view.physicalSize = const Size(320, 540);
    t.platformDispatcher.textScaleFactorTestValue = 1.7;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpAndSettle();
    // With large type the instructions can fill the viewport before the
    // first candidate has been built. Scroll the actual lazy list first.
    await t.dragUntilVisible(
        _other(f.reference), _id('files'), const Offset(0, -180));
    await t.pumpAndSettle();
    await _tap(t, _other(f.reference));
    expect(_id('result'), findsOneWidget);
    await _tap(t, _id('all'));
    final lines =
        find.descendant(of: _id('result'), matching: find.byType(ListView));
    await t.drag(lines, const Offset(0, -340));
    await t.pumpAndSettle();
    expect(find.text('（空行）').hitTestable(), findsWidgets);
    expect(_id('error'), findsNothing);
    await _tap(t, _id('close'));
    expect(_id('result'), findsNothing);
    await _dispose(t);
  });

  for (final change in [false, true]) {
    testWidgets('选择本机文件后立即核对，隐藏本机路径并复读确认 change=$change', (t) async {
      final temp = Directory.systemTemp.createTempSync('rd-compare-');
      addTearDown(() => temp.delete(recursive: true));
      final dir = temp.resolveSymbolicLinksSync();
      final local = File('$dir/current.conf')..writeAsStringSync(_right);
      final f = _Fixture()..local = local;
      if (change) {
        final time = local.lastModifiedSync();
        f.onCompute = () {
          local
              .writeAsStringSync(_right.replaceFirst('workers=8', 'workers=9'));
          local.setLastModifiedSync(time);
        };
      }
      await _mount(t, f, local: true);
      await _tap(t, _id('local'), pending: true);
      await waitForUi(
          t,
          () =>
              _id('result').evaluate().isNotEmpty ||
              _id('error').evaluate().isNotEmpty);
      expect(f.picks, 1);
      _checkIds(f);
      expect(find.textContaining(dir, findRichText: true), findsNothing);
      _noSecrets();
      if (change) {
        expect(_id('error'), findsOneWidget);
        _cleared();
      } else {
        expect(f.reads, [f.file, f.file]);
        expect(_id('result'), findsOneWidget);
        expect(find.text('workers=8'), findsOneWidget);
        expect(local.readAsStringSync(), _right);
      }
      await _dispose(t);
    });
  }
}
