import 'dart:async';

import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

/// Ctrl 只消费一次用户按键；PTY输出、视图重绘不会消费或重新启用它。
class TerminalControl {
  bool _armed = false;
  Timer? _expiry;
  VoidCallback? onChanged;
  bool get armed => _armed;
  void toggle() {
    if (_armed) {
      clear();
      return;
    }
    _armed = true;
    _expiry = Timer(const Duration(seconds: 10), clear);
    onChanged?.call();
  }

  void clear() {
    _expiry?.cancel();
    _expiry = null;
    if (!_armed) return;
    _armed = false;
    onChanged?.call();
  }

  bool consume() {
    final value = _armed;
    clear();
    return value;
  }
}

class TerminalKeysBar extends StatelessWidget {
  const TerminalKeysBar(
      {super.key,
      required this.control,
      required this.onControl,
      required this.onKey,
      required this.onInterrupt,
      this.compact = false});
  final bool control, compact;
  final VoidCallback onControl, onInterrupt;
  final ValueChanged<TerminalKey> onKey;

  @override
  Widget build(BuildContext context) {
    final style = TextButton.styleFrom(
        minimumSize: const Size(42, 38),
        padding: const EdgeInsets.symmetric(horizontal: 9));
    Widget key(String label, TerminalKey code) => TextButton(
        key: ValueKey('tty.key.$label'),
        style: style,
        onPressed: () => onKey(code),
        child: code == TerminalKey.backspace
            ? const Icon(Icons.backspace_outlined,
                size: 18, semanticLabel: '退格')
            : Text(label, maxLines: 1));
    final keys = <Widget>[
      Tooltip(
          message: 'Ctrl只用于下一次按键，10秒后取消；再点可取消',
          child: TextButton(
              key: const ValueKey('tty.keys.ctrl'),
              style: style.copyWith(
                  backgroundColor: MaterialStatePropertyAll(control
                      ? Theme.of(context).colorScheme.primaryContainer
                      : null)),
              onPressed: onControl,
              child: Text(control ? 'Ctrl · 1' : 'Ctrl'))),
      key('Esc', TerminalKey.escape),
      key('Tab', TerminalKey.tab),
      key('Home', TerminalKey.home),
      key('End', TerminalKey.end),
      key('↑', TerminalKey.arrowUp),
      key('↓', TerminalKey.arrowDown),
      key('←', TerminalKey.arrowLeft),
      key('→', TerminalKey.arrowRight),
      key('Enter', TerminalKey.enter),
      key('⌫', TerminalKey.backspace),
      key('PgUp', TerminalKey.pageUp),
      key('PgDn', TerminalKey.pageDown),
      TextButton(
          key: const ValueKey('tty.key.Ctrl+C'),
          style: style,
          onPressed: onInterrupt,
          child: const Text('Ctrl+C')),
    ];
    return compact
        ? SingleChildScrollView(
            scrollDirection: Axis.horizontal, child: Row(children: keys))
        : Wrap(spacing: 1, runSpacing: 0, children: keys);
  }
}
