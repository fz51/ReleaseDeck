import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

const _stride = 1 << 20;

/// 仅索引当前 xterm 缓冲；不执行正则、不读远端、不保存查询或日志副本。
class TerminalSearch extends ChangeNotifier {
  TerminalSearch(this.terminal,
      {this.maxMatches = 1000, this.maxCells = 1000000});
  final Terminal terminal;
  final int maxMatches, maxCells;
  String query = '';
  bool caseSensitive = false, limited = false, valid = true, invalid = false;
  List<BufferRangeLine> _matches = const [];
  int _index = -1;
  BufferRangeLine? _anchor;
  List<BufferRangeLine> get matches => _matches;
  int get index => _index;
  BufferRangeLine? get current => _index < 0 ? null : _matches[_index];

  void find(String value, {bool? matchCase}) {
    query = value;
    caseSensitive = matchCase ?? caseSensitive;
    _anchor = null;
    refresh();
  }

  void invalidate() {
    if (_index >= 0) _anchor = current;
    _matches = const [];
    _index = -1;
    valid = false;
    notifyListeners();
  }

  void refresh() {
    invalid = query.length > 256 ||
        RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(query) ||
        utf8.decode(utf8.encode(query)) != query;
    limited = false;
    valid = true;
    final result = <BufferRangeLine>[];
    if (query.isNotEmpty && !invalid) {
      final buffer = terminal.buffer;
      var start = buffer.height, cells = 0;
      // 极端超宽窗口只索引最近的有界内容，必须在界面明确标注限制。
      while (start > 0) {
        final length = buffer.lines[start - 1].length;
        if (cells + length > maxCells || length >= _stride) break;
        cells += length;
        start--;
      }
      limited = start > 0;
      final needle = caseSensitive ? query : query.toLowerCase();
      var text = StringBuffer();
      var begins = <int>[], ends = <int>[];
      bool collect() {
        final haystack = text.toString();
        var from = 0;
        while (from <= haystack.length - needle.length) {
          final at = haystack.indexOf(needle, from);
          if (at < 0) break;
          if (result.length >= maxMatches) {
            limited = true;
            return false;
          }
          final a = begins[at], b = ends[at + needle.length - 1];
          result.add(BufferRangeLine(CellOffset(a % _stride, a ~/ _stride),
              CellOffset(b % _stride, b ~/ _stride)));
          from = at + 1; // 字面匹配允许重叠。
        }
        text = StringBuffer();
        begins = [];
        ends = [];
        return true;
      }

      var stopped = false;
      for (var y = start; y < buffer.height; y++) {
        final line = buffer.lines[y];
        if (y > start && !line.isWrapped && !collect()) {
          stopped = true;
          break;
        }
        final length = line.getTrimmedLength(line.length);
        for (var x = 0; x < length; x++) {
          final code = line.getCodePoint(x);
          if (code == 0 && x > 0 && line.getWidth(x - 1) == 2) continue;
          // xterm 的宽字在最后一格时会把补位放到下一软换行的开头。
          if (code == 0 && x == 0 && line.isWrapped && y > start) {
            final previous = buffer.lines[y - 1];
            if (previous.length > 0 &&
                previous.getWidth(previous.length - 1) == 2) continue;
          }
          final glyph = code == 0 ? ' ' : String.fromCharCode(code);
          final folded = caseSensitive ? glyph : glyph.toLowerCase();
          final width = line.getWidth(x).clamp(1, 2);
          final end = (x + width).clamp(0, line.length);
          text.write(folded);
          for (var i = 0; i < folded.length; i++) {
            begins.add(y * _stride + x);
            ends.add(y * _stride + end);
          }
        }
      }
      if (!stopped) collect();
    }
    _matches = List.unmodifiable(result);
    _index =
        result.isEmpty ? -1 : result.indexWhere((range) => range == _anchor);
    if (_index < 0 && result.isNotEmpty) _index = 0;
    _anchor = null;
    notifyListeners();
  }

  void move({bool previous = false}) {
    if (!valid || _matches.isEmpty) return;
    _index = (_index + (previous ? -1 : 1)) % _matches.length;
    notifyListeners();
  }

  void clear() {
    query = '';
    caseSensitive = limited = invalid = false;
    valid = true;
    _matches = const [];
    _index = -1;
    _anchor = null;
    notifyListeners();
  }

  @override
  void dispose() {
    query = '';
    _matches = const [];
    _index = -1;
    _anchor = null;
    super.dispose();
  }
}
