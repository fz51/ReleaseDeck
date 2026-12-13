import 'log_redaction.dart';

/// 直接发送当前会话的交互式按键。逐行发送另走 ServerSession.send。
abstract interface class TerminalChannel {
  void input(String data);
  void resize(int columns, int rows, int pixelsWide, int pixelsHigh);
}

final _hidden = RegExp(
    r'[\x7f-\x9f\u00ad\u061c\u200b\u200e\u200f\u2028-\u202e\u2060\u2066-\u206f\ufeff]');
final _control = RegExp(r'[\x00-\x1f]');

/// 文本来自输入法或粘贴，只允许单行；按键与 PTY 协议帧单独验证。
bool safeTerminalText(String text) =>
    text.isNotEmpty &&
    text.length <= 16384 &&
    !_control.hasMatch(text) &&
    !_hidden.hasMatch(text);

final _keySequence = RegExp(
    r'^\x1b(?:[A-Za-z0-9]|O[0-9;]*[A-Za-z]|\[[0-9;?<>]*[@-~]|\[M[\x20-\u0800]{3})$');

bool safeTerminalInput(String text) {
  if (safeTerminalText(text)) return true;
  if (text.length == 1) return text.codeUnitAt(0) <= 31 || text == '\x7f';
  if (text == '\r\n' || text == '\x1bP!|00000000\x1b\\') return true;
  if (text.startsWith('\x1b[200~') && text.endsWith('\x1b[201~')) {
    return safeTerminalText(text.substring(6, text.length - 6));
  }
  return text.length <= 64 && _keySequence.hasMatch(text);
}

/// 只处理用户主动复制的完整选区。保留换行；部分选区可能缺少识别凭据所需的字段名。
String terminalSelection(String text) => redactLog(text
    .replaceAll('\r\n', '\n')
    .replaceAll(RegExp(r'[\x00-\x09\x0b-\x1f]'), '')
    .replaceAll(_hidden, ''));

enum _Mode { text, escape, charset, csi, string }

/// 一个 PTY 独占一个过滤器。xterm 会在下一块重扫未完成的序列，
/// 因此只转交完整、长度和数值均有界的控制序列。OSC、DCS、APC、PM、
/// SOS 的内容一律逐字符丢弃，分块边界上只保留计数和终止符状态。
class TerminalOutputFilter {
  _Mode _mode = _Mode.text;
  final _csi = StringBuffer();
  static final _params = RegExp(r'^[<=>?]?[0-9;]*[ -/]*$');
  static final _numbers = RegExp(r'[0-9]+');
  int _length = 0, _charset = 0;
  bool _osc = false, _afterEscape = false;

  void _startString(bool osc) {
    _mode = _Mode.string;
    _osc = osc;
    _length = 0;
    _afterEscape = false;
  }

  String filter(String chunk) {
    final result = StringBuffer();
    for (final c in chunk.codeUnits) {
      if (_mode == _Mode.string) {
        if (c == 0x9c || (_osc && c == 7) || (_afterEscape && c == 0x5c)) {
          _mode = _Mode.text;
        } else if (++_length > 65536) {
          throw const FormatException('终端控制字符串过长');
        }
        _afterEscape = c == 0x1b;
        continue;
      }
      if (c == 0x1b) {
        _mode = _Mode.escape;
        continue;
      }
      if (c >= 0x80 && c <= 0x9f) {
        // 8 位 C1 等价于 ESC 加相应的 ASCII 字符。
        if (c == 0x9b) {
          _mode = _Mode.csi;
          _csi.clear();
        } else if (const {0x90, 0x98, 0x9d, 0x9e, 0x9f}.contains(c)) {
          _startString(c == 0x9d);
        }
        continue;
      }
      switch (_mode) {
        case _Mode.text:
          if (c >= 32 || (c >= 7 && c <= 15)) result.writeCharCode(c);
        case _Mode.escape:
          _mode = _Mode.text;
          if (c == 0x5b) {
            _mode = _Mode.csi;
            _csi.clear();
          } else if (const {0x50, 0x58, 0x5d, 0x5e, 0x5f}.contains(c)) {
            _startString(c == 0x5d);
          } else if (c == 0x28 || c == 0x29) {
            _mode = _Mode.charset;
            _charset = c;
          } else if ('78DEHM><='.contains(String.fromCharCode(c))) {
            result
              ..write('\x1b')
              ..writeCharCode(c);
          }
        case _Mode.charset:
          _mode = _Mode.text;
          if (c >= 0x30 && c <= 0x7e) {
            result
              ..write('\x1b')
              ..writeCharCode(_charset)
              ..writeCharCode(c);
          }
        case _Mode.csi:
          if (c >= 0x40 && c <= 0x7e) {
            final params = _csi.toString();
            _mode = _Mode.text;
            // 限制滚屏和重复字符等指令的工作量，避免整数溢出。
            if (_params.hasMatch(params) &&
                _numbers.allMatches(params).every(
                    (n) => n[0]!.length <= 5 && int.parse(n[0]!) <= 8192)) {
              result
                ..write('\x1b[')
                ..write(params)
                ..writeCharCode(c);
            }
          } else if (c >= 0x20 && c <= 0x3f && _csi.length < 128) {
            _csi.writeCharCode(c);
          } else {
            throw const FormatException('终端控制序列过长或无效');
          }
        case _Mode.string:
          break;
      }
    }
    return result.toString().replaceAll(_hidden, '');
  }
}
