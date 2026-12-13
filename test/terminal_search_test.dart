import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/interactive_terminal.dart';
import 'package:releasedeck/server_tab.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:releasedeck/terminal_search.dart';
import 'package:releasedeck/terminal_search_widgets.dart';
import 'package:xterm/xterm.dart';

class _Wire implements TerminalChannel {
  final sent = <String>[];
  @override
  void input(String data) => sent.add(data);
  @override
  void resize(int columns, int rows, int pixelsWide, int pixelsHigh) {}
}

Finder id(String name) => find.byKey(ValueKey('tty.search.$name'));

void main() {
  test('字面查找、大小写、重叠与前后循环都不产生远端输入', () {
    final terminal = Terminal();
    final sent = <String>[];
    terminal.onOutput = sent.add;
    terminal.write('Foo foo [a.*] aaaa');
    final search = TerminalSearch(terminal);
    addTearDown(search.dispose);
    search.find('foo');
    expect(search.matches, hasLength(2));
    expect(search.index, 0);
    search.move();
    expect(search.index, 1);
    search.move();
    expect(search.index, 0);
    search.move(previous: true);
    expect(search.index, 1);
    search.find('foo', matchCase: true);
    expect(search.matches, hasLength(1));
    search.find('[a.*]');
    expect(search.matches, hasLength(1));
    search.find('aa');
    expect(search.matches, hasLength(3));
    expect(sent, isEmpty);
  });

  test('软换行可跨行命中，真实换行不被拼接', () {
    final terminal = Terminal()..resize(10, 4);
    terminal.write('abcdefghijhello\r\nxyz');
    final search = TerminalSearch(terminal);
    addTearDown(search.dispose);
    search.find('ijhello');
    expect(search.current!.begin, const CellOffset(8, 0));
    expect(search.current!.end, const CellOffset(5, 1));
    expect(terminal.buffer.getText(search.current), 'ijhello');
    search.find('helloxyz');
    expect(search.matches, isEmpty);
  });

  test('中文和emoji按显示cell定位，光标留下的空格仍可查找', () {
    final terminal = Terminal()..resize(30, 4);
    terminal.write('a中😀z 中😀');
    final search = TerminalSearch(terminal);
    addTearDown(search.dispose);
    search.find('中😀');
    expect(search.matches, hasLength(2));
    expect(search.current!.begin, const CellOffset(1, 0));
    expect(search.current!.end, const CellOffset(5, 0));
    expect(terminal.buffer.getText(search.current), '中😀');
    terminal.write('\r\nA\x1b[5GB');
    search.find('A   B');
    expect(search.current!.begin, const CellOffset(0, 1));
    expect(search.current!.end, const CellOffset(5, 1));
  });

  test('备用屏幕、清屏、截断重扫撤销旧位置，状态不跨缓冲', () {
    final terminal = Terminal(maxLines: 5)..resize(20, 2);
    terminal.write('old hit');
    final search = TerminalSearch(terminal);
    addTearDown(search.dispose);
    search.find('hit');
    expect(search.matches, hasLength(1));
    terminal.write('\x1b[?1049hnew screen');
    search.invalidate();
    expect(search.current, isNull);
    search.refresh();
    expect(search.matches, isEmpty);
    terminal.write('\x1b[?1049l');
    search.refresh();
    expect(search.matches, hasLength(1));
    terminal.write('\r\x1b[2Kgone');
    search.refresh();
    expect(search.matches, isEmpty);
    for (var i = 0; i < 10; i++) {
      terminal.write('\r\nline $i');
    }
    search.find('old');
    expect(search.matches, isEmpty);
  });

  test('过多命中、过大缓冲及非法查询均有界，清除会忘记查询', () {
    final terminal = Terminal()..write('aaaaa');
    final search = TerminalSearch(terminal, maxMatches: 3);
    search.find('a');
    expect(search.matches, hasLength(3));
    expect(search.limited, isTrue);
    for (final query in ['x' * 257, 'a\nb', '\x1b[A', '\ud800']) {
      search.find(query);
      expect(search.invalid, isTrue);
      expect(search.current, isNull);
    }
    search.find('a', matchCase: true);
    search.clear();
    expect(search.query, '');
    expect(search.caseSensitive, isFalse);
    expect(search.matches, isEmpty);
    search.dispose();
    final bounded = TerminalSearch(terminal, maxCells: 1);
    addTearDown(bounded.dispose);
    bounded.find('a');
    expect(bounded.limited, isTrue);
    expect(bounded.matches, isEmpty);
  });

  Future<void> mount(WidgetTester t, LiveTerminal live,
      {double width = 1000,
      double scale = 1,
      bool active = true,
      ServerTab? tab}) async {
    t.view.physicalSize = Size(width, 650);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final child = MediaQuery(
        data: MediaQueryData(
            size: Size(width, 650), textScaler: TextScaler.linear(scale)),
        child: Scaffold(
            body: InteractiveTerminal(
                live: live,
                endpoint: 'ops@isolated.test:22',
                expanded: false,
                fontSize: 14,
                onExpand: () {})));
    await t.pumpWidget(MaterialApp(
        home: tab == null
            ? child
            : ServerTabScope(
                tab: tab, active: active, onUpdate: () {}, child: child)));
    await t.pumpAndSettle();
  }

  Future<void> shortcut(WidgetTester t) async {
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyF);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
  }

  TerminalSearchPainter painter(WidgetTester t) =>
      t.widget<CustomPaint>(id('highlights')).painter! as TerminalSearchPainter;

  testWidgets('快捷键打开、本机输入、前后定位与真实滚动/高亮，Escape不发远端', (t) async {
    final wire = _Wire();
    final live = LiveTerminal(wire, () => fail('unexpected failure'))
      ..enableInput(true);
    addTearDown(live.close);
    live.receive(
        List.generate(90, (i) => i == 0 || i == 80 ? 'needle $i' : 'line $i')
            .join('\r\n'));
    await mount(t, live);
    await t.tap(find.byType(TerminalView));
    await t.pumpAndSettle();
    await shortcut(t);
    expect(id('query'), findsOneWidget);
    await t.enterText(id('query'), 'needle');
    await t.pumpAndSettle();
    expect(painter(t).search.matches, hasLength(2));
    expect(painter(t).search.index, 0);
    final view = t.widget<TerminalView>(find.byType(TerminalView));
    final first = view.scrollController!.offset;
    await t.tap(id('next'));
    await t.pumpAndSettle();
    expect(painter(t).search.index, 1);
    expect(view.scrollController!.offset, greaterThan(first));
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(painter(t).search.index, 0);
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.pumpAndSettle();
    expect(painter(t).search.index, 1);
    expect(wire.sent, isEmpty);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(id('query'), findsNothing);
    expect(wire.sent, isEmpty);
    await t.tap(find.byType(TerminalView));
    await t.pumpAndSettle();
    t.testTextInput.enterText('x');
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(wire.sent, ['x', '\x1b']);
    // xterm 的双击识别定时器有300ms窗口，不属于远端或搜索计时。
    await t.pump(const Duration(milliseconds: 400));
    expect(t.takeException(), isNull);
  });

  testWidgets('窄屏大字体、触屏查找、大小写和来流重扫保持本地操作', (t) async {
    final wire = _Wire();
    final live = LiveTerminal(wire, () => fail('unexpected failure'))
      ..enableInput(true);
    addTearDown(live.close);
    live.receive('Local local');
    await mount(t, live, width: 360, scale: 2);
    await t.tap(id('open'));
    await t.pumpAndSettle();
    await t.enterText(id('query'), 'local');
    await t.pumpAndSettle();
    expect(painter(t).search.matches, hasLength(2));
    await t.tap(id('case'));
    await t.pumpAndSettle();
    expect(painter(t).search.matches, hasLength(1));
    live.receive('\r\nlocal');
    expect(painter(t).search.valid, isFalse);
    await t.pump(const Duration(milliseconds: 150));
    await t.pumpAndSettle();
    expect(painter(t).search.matches, hasLength(2));
    var refreshedDuringStream = false;
    for (var i = 0; i < 12; i++) {
      live.receive(' data');
      await t.pump(const Duration(milliseconds: 20));
      refreshedDuringStream |= painter(t).search.valid;
    }
    expect(refreshedDuringStream, isTrue);
    // 搜索期间用户键与粘贴不可提交，PTY自身的状态应答仍正常。
    live.terminal.keyInput(TerminalKey.enter);
    live.terminal.paste('private query');
    live.receive('\x1b[5n');
    await t.pumpAndSettle();
    expect(wire.sent, ['\x1b[0n']);
    expect(find.text('粘贴至当前终端'), findsNothing);
    await t.tap(id('close'));
    await t.pumpAndSettle();
    expect(id('query'), findsNothing);
    await t.tap(find.byKey(const ValueKey('tty.key.Ctrl+C')));
    await t.pumpAndSettle();
    expect(wire.sent.last, '\x03');
    expect(t.takeException(), isNull);
  });

  testWidgets('替换会话、禁用输入、断线和销毁都清理查询与高亮', (t) async {
    final a = LiveTerminal(_Wire(), () {})..enableInput(true);
    final b = LiveTerminal(_Wire(), () {})..enableInput(true);
    addTearDown(a.close);
    addTearDown(b.close);
    a.receive('session A');
    b.receive('session B');
    await mount(t, a);
    await t.tap(id('open'));
    await t.pumpAndSettle();
    await t.enterText(id('query'), 'session A');
    await t.pumpAndSettle();
    final firstController = t.widget<TextField>(id('query')).controller!;
    await mount(t, b);
    expect(firstController.text, '');
    expect(id('query'), findsNothing);
    await t.tap(id('open'));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(id('query')).controller!.text, '');
    await t.enterText(id('query'), 'session B');
    await t.pumpAndSettle();
    b.enableInput(false);
    await t.pumpAndSettle();
    expect(id('query'), findsNothing);
    b.enableInput(true);
    await t.tap(id('open'));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(id('query')).controller!.text, '');
    await t.enterText(id('query'), 'destroy me');
    await t.pumpAndSettle();
    final controller = t.widget<TextField>(id('query')).controller!;
    b.close();
    await t.pumpAndSettle();
    expect(controller.text, '');
    expect(id('highlights'), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
    expect(controller.text, '');
    await mount(t, a);
    await t.tap(id('open'));
    await t.pumpAndSettle();
    await t.enterText(id('query'), 'dispose while open');
    await t.pumpAndSettle();
    final activeController = t.widget<TextField>(id('query')).controller!;
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
    expect(activeController.text, '');
    expect(t.takeException(), isNull);
  });

  testWidgets('标签失活会立即丢弃查找状态，不在回到会话时恢复', (t) async {
    final live = LiveTerminal(_Wire(), () {})..enableInput(true);
    addTearDown(live.close);
    final tab = ServerTab(1, null);
    await mount(t, live, tab: tab);
    await t.tap(id('open'));
    await t.pumpAndSettle();
    await t.enterText(id('query'), 'private query');
    await t.pumpAndSettle();
    await mount(t, live, tab: tab, active: false);
    expect(id('query'), findsNothing);
    await t.tap(id('open'));
    await t.pumpAndSettle();
    expect(id('query'), findsNothing);
    await mount(t, live, tab: tab, active: true);
    await t.tap(id('open'));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(id('query')).controller!.text, '');
    expect(t.takeException(), isNull);
  });
}
