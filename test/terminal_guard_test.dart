import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/interactive_terminal.dart';
import 'package:releasedeck/terminal_channel.dart';
import 'package:xterm/xterm.dart';

class _Channel implements TerminalChannel {
  final sent = <String>[];
  @override
  void input(String data) => sent.add(data);
  @override
  void resize(int columns, int rows, int pixelsWide, int pixelsHigh) {}
}

Future<void> _mount(WidgetTester t, LiveTerminal live) async {
  live.enableInput(true);
  await t.pumpWidget(MaterialApp(
      home: Scaffold(
          body: InteractiveTerminal(
              live: live,
              endpoint: 'ops@host.test:22',
              expanded: false,
              fontSize: 14,
              onExpand: () {}))));
  await t.pumpAndSettle();
  await t.tap(find.byType(TerminalView));
  await t.pumpAndSettle();
}

void main() {
  test('输入法文本无法模拟控制键，真实按键、方向键、PTY 应答仍可达', () {
    final wire = _Channel();
    final live = LiveTerminal(wire, () => fail('unexpected close'));
    live.enableInput(true);
    for (final value in [
      '\x00',
      '\r',
      '\n',
      '\x03',
      '\x1b[A',
      'abc\x1b[A',
      'one\ntwo',
      'rtl\u202e',
      'c1\u009d',
      'a\u2066b',
      'a\u200bb'
    ]) {
      live.terminal.textInput(value);
      live.terminal.paste(value);
    }
    expect(wire.sent, isEmpty);
    live.terminal.textInput('中');
    live.terminal.keyInput(TerminalKey.enter);
    live.terminal.keyInput(TerminalKey.keyC, ctrl: true);
    live.terminal.keyInput(TerminalKey.arrowUp);
    live.terminal.keyInput(TerminalKey.tab, shift: true);
    live.receive('\x1b[5n');
    expect(wire.sent, ['中', '\r', '\x03', '\x1b[A', '\x1b[Z', '\x1b[0n']);
    expect(safeTerminalInput('\x1b[200~${'x' * 16384}\x1b[201~'), isTrue);
    expect(safeTerminalInput('\x1b[200~a\x1bb\x1b[201~'), isFalse);
    expect(safeTerminalInput('plain\x1b[A'), isFalse);
    for (final frame in [
      '\x1b[1;5C',
      '\x1bOP',
      '\x1b[15~',
      '\x1b[<0;1;2M',
      '\x1bb'
    ]) {
      expect(safeTerminalInput(frame), isTrue);
    }
    live.close();
  });

  test('跨块 OSC、DCS、APC 和 C1 不进显示、剪贴板或会话，保留常用 VT', () {
    final filter = TerminalOutputFilter();
    const input = 'start\x1b]0;title\x07\x1b]52;c;ignored\x1b\\'
        '\x1bPbody\x1b\\\x1b_private\x1b\\\x1b^private\x1b\\'
        '\u009d0;title\u009c\u0090hidden\u009c'
        '\x1b[32m绿\x1b[0m\x1b[?1049h\x1b[?1049l\r\n'
        '\x1b(Bend\u202e';
    const expected = 'start\x1b[32m绿\x1b[0m\x1b[?1049h\x1b[?1049l\r\n\x1b(Bend';
    expect(input.split('').map(filter.filter).join(), expected);
    expect(TerminalOutputFilter().filter(input), expected);
    final wire = _Channel();
    final live = LiveTerminal(wire, () => fail('unexpected close'));
    live.terminal.onTitleChange = (_) => fail('title changed');
    live.receive('A\x1b]52;c;');
    live.receive('ignored\x1b');
    live.receive('\\B');
    expect(live.terminal.buffer.getText().trim(), 'AB');
    expect(wire.sent, isEmpty);
    live.close();
  });

  test('过长控制序列仅关闭所属会话，极端数值不会交给终端重复绘制', () async {
    final filter = TerminalOutputFilter();
    expect(filter.filter('A\x1b[99999999bB'), 'AB');
    expect(() => filter.filter('\x1b[${'0' * 129}'), throwsFormatException);
    var failures = 0;
    final a = LiveTerminal(_Channel(), () => failures++);
    final b = LiveTerminal(_Channel(), () => failures++);
    a.receive('\x1b]0;');
    for (var i = 0; i < 65; i++) {
      a.receive('x' * 1024);
    }
    a.receive('later');
    b.receive('separate');
    await Future<void>.delayed(Duration.zero);
    expect(failures, 1);
    expect(a.open, isFalse);
    expect(b.open, isTrue);
    expect(b.terminal.buffer.getText(), contains('separate'));
    b.close();
  });

  testWidgets('软键盘批量插入须确认，取消与切换后返回都不发送', (t) async {
    final wire = _Channel();
    final live = LiveTerminal(wire, () => fail('unexpected close'));
    await _mount(t, live);
    t.testTextInput.enterText('中');
    await t.pumpAndSettle();
    expect(wire.sent, ['中']);
    t.testTextInput.enterText('a\x1b[A');
    await t.pumpAndSettle();
    expect(wire.sent, ['中']);
    expect(find.text('粘贴至当前终端'), findsNothing);
    t.testTextInput.enterText('hello there');
    await t.pumpAndSettle();
    expect(find.text('粘贴至当前终端'), findsOneWidget);
    expect(wire.sent, ['中']);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    live.terminal.paste('取消');
    await t.pumpAndSettle();
    live.enableInput(false);
    live.enableInput(true);
    await t.tap(find.text('粘贴'));
    await t.pumpAndSettle();
    expect(wire.sent, ['中']);
    live.receive('\x1b[?2004h');
    live.terminal.textInput('确认');
    await t.pumpAndSettle();
    await t.tap(find.text('粘贴'));
    await t.pumpAndSettle();
    expect(wire.sent, ['中', '\x1b[200~确认\x1b[201~']);
    expect(t.takeException(), isNull);
    live.close();
  });

  testWidgets('只有显式复制写剪贴板，完整选区中的常见凭据先遮盖', (t) async {
    final wire = _Channel();
    final live = LiveTerminal(wire, () => fail('unexpected close'));
    await _mount(t, live);
    final messenger = t.binding.defaultBinaryMessenger;
    final copies = <String>[];
    var reads = 0;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copies.add(call.arguments['text']);
      }
      if (call.method == 'Clipboard.getData') {
        reads++;
        return {'text': 'ready'};
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    live.receive('\x1b]52;c;ignored\x07token=private');
    await t.pumpAndSettle();
    expect(copies, isEmpty);
    expect(reads, 0);
    final view = t.widget<TerminalView>(find.byType(TerminalView));
    view.controller!
        .setSelectionRange(const CellOffset(0, 0), const CellOffset(13, 0));
    await t.pump();
    await t.tap(find.byTooltip('复制选区'));
    await t.pumpAndSettle();
    expect(copies.single.trim(), 'token=[REDACTED]');
    await t.tap(find.byKey(const ValueKey('tty.paste')));
    await t.pumpAndSettle();
    expect(reads, 1);
    expect(wire.sent, isEmpty);
    await t.tap(find.text('粘贴'));
    await t.pumpAndSettle();
    expect(wire.sent, ['ready']);
    expect(t.takeException(), isNull);
    live.close();
  });
}
