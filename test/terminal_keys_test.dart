import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/interactive_terminal.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:xterm/xterm.dart';

class _Pty implements TerminalChannel {
  final bytes = <String>[];
  @override
  void input(String data) => bytes.add(data);
  @override
  void resize(int columns, int rows, int pixelsWide, int pixelsHigh) {}
}

Finder key(String value) => find.byKey(ValueKey(value));
void main() {
  Future<void> mount(WidgetTester t, LiveTerminal live,
      {bool desktop = false}) async {
    t.view.physicalSize = Size(desktop ? 1000 : 360, 720);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
        theme: ThemeData(
            platform: desktop ? TargetPlatform.linux : TargetPlatform.android),
        home: MediaQuery(
            data: MediaQueryData(
                size: Size(desktop ? 1000 : 360, 720),
                viewInsets: desktop
                    ? EdgeInsets.zero
                    : const EdgeInsets.only(bottom: 320),
                textScaler: const TextScaler.linear(1.4)),
            child: Scaffold(
                body: InteractiveTerminal(
                    live: live,
                    endpoint: 'ops@isolated.test',
                    expanded: false,
                    fontSize: 14,
                    onExpand: () {})))));
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String name) async {
    await t.ensureVisible(key(name));
    await t.tap(key(name));
    await t.pumpAndSettle();
  }

  testWidgets('移动键栏实际方向/控制字节送至本端PTY，Ctrl本身不发送且只用一次', (t) async {
    final pty = _Pty();
    final live = LiveTerminal(pty, () => fail('unexpected close'))
      ..enableInput(true);
    addTearDown(live.close);
    await mount(t, live);
    expect(key('tty.keys.bar'), findsOneWidget);
    expect(find.byIcon(Icons.backspace_outlined), findsOneWidget);
    for (final label in [
      '↑',
      '↓',
      '←',
      '→',
      'Esc',
      'Tab',
      'Home',
      'End',
      'Enter',
      '⌫',
      'PgUp',
      'PgDn'
    ]) {
      await tap(t, 'tty.key.$label');
    }
    expect(pty.bytes, [
      '\x1b[A',
      '\x1b[B',
      '\x1b[D',
      '\x1b[C',
      '\x1b',
      '\t',
      '\x1b[H',
      '\x1b[F',
      '\r',
      '\x7f',
      '\x1b[5~',
      '\x1b[6~'
    ]);
    pty.bytes.clear();
    await tap(t, 'tty.keys.ctrl');
    expect(pty.bytes, isEmpty);
    t.testTextInput.enterText('c');
    await t.pumpAndSettle();
    expect(pty.bytes, ['\x03']);
    live.terminal.textInput('c');
    expect(pty.bytes, ['\x03', 'c']);
    await tap(t, 'tty.keys.ctrl');
    await tap(t, 'tty.keys.ctrl');
    live.terminal.textInput('a');
    expect(pty.bytes.last, 'a');
    await tap(t, 'tty.keys.ctrl');
    await t.pump(const Duration(seconds: 11));
    live.terminal.textInput('d');
    expect(pty.bytes.last, 'd');
    await tap(t, 'tty.keys.ctrl');
    live.terminal.textInput('İ');
    expect(pty.bytes.last, 'İ');
    expect(t.takeException(), isNull);
  });

  testWidgets('隐藏、搜索、输入失活及替换会话清除单次Ctrl，批量输入不被转换', (t) async {
    final a = _Pty(), b = _Pty();
    final first = LiveTerminal(a, () {})..enableInput(true);
    final next = LiveTerminal(b, () {})..enableInput(true);
    addTearDown(first.close);
    addTearDown(next.close);
    await mount(t, first);
    await tap(t, 'tty.keys.ctrl');
    await tap(t, 'tty.keys.toggle');
    expect(key('tty.keys.bar'), findsNothing);
    first.terminal.textInput('c');
    expect(a.bytes, ['c']);
    await tap(t, 'tty.keys.toggle');
    await tap(t, 'tty.keys.ctrl');
    await tap(t, 'tty.search.open');
    first.terminal.keyInput(TerminalKey.keyC);
    expect(a.bytes, ['c']);
    await tap(t, 'tty.search.close');
    first.terminal.textInput('c');
    expect(a.bytes.last, 'c');
    await tap(t, 'tty.keys.ctrl');
    first.enableInput(false);
    first.enableInput(true);
    await t.pumpAndSettle();
    first.terminal.textInput('d');
    expect(a.bytes.last, 'd');
    await tap(t, 'tty.keys.ctrl');
    first.terminal.textInput('bulk text');
    await t.pumpAndSettle();
    expect(find.text('粘贴至当前终端'), findsOneWidget);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    first.terminal.textInput('a');
    expect(a.bytes.last, 'a');
    await tap(t, 'tty.keys.ctrl');
    await mount(t, next);
    next.terminal.textInput('c');
    expect(b.bytes, ['c']);
    expect(a.bytes, ['c', 'c', 'd', 'a']);
    await tap(t, 'tty.keys.ctrl');
    next.close();
    await t.pumpAndSettle();
    next.terminal.textInput('c');
    expect(b.bytes, ['c']);
    expect(t.takeException(), isNull);
  });

  testWidgets('桌面默认收起，展开可操作；快捷控制与销毁不留下未消费状态', (t) async {
    final pty = _Pty();
    final live = LiveTerminal(pty, () {})..enableInput(true);
    addTearDown(live.close);
    await mount(t, live, desktop: true);
    expect(key('tty.keys.bar'), findsNothing);
    await tap(t, 'tty.keys.toggle');
    expect(key('tty.keys.bar'), findsOneWidget);
    await tap(t, 'tty.keys.ctrl');
    await tap(t, 'tty.key.↑');
    expect(pty.bytes, ['\x1b[1;5A']);
    await tap(t, 'tty.key.Ctrl+C');
    expect(pty.bytes.last, '\x03');
    await tap(t, 'tty.keys.ctrl');
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
    live.terminal.textInput('c');
    expect(pty.bytes.last, 'c');
    expect(t.takeException(), isNull);
  });
}
