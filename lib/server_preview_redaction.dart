import 'log_redaction.dart';

// 凭据文档与复杂密钥格式不尝试逐行猜测字段边界。
final _credentialDocument = RegExp(
    r'''["']?\bkind["']?\s*:\s*["']?Secret(?:\b|$)|'''
    r'''<\s*(?:[a-z0-9_.-]+:)?(?:password|passwd|passphrase|private[_-]?key|api[_-]?key|secret|token|credentials?)\b|'''
    r'''<[^<>\n]*\b(?:name|key)\s*=\s*["'][^"'\n]*(?:password|secret|token|api[_-]?key)["']|'''
    r'''(?:^|[\s,{])["']?name["']?[ \t]*[:=][ \t]*["']?[a-z0-9_.-]*(?:password|passwd|secret|token|api[_-]?key)\b|'''
    r'''(?:^|\n)\s*\[(?:credentials?|secrets?|private[_-]?keys?)\]''',
    caseSensitive: false);
bool previewContainsCredentialDocument(String text) =>
    _credentialDocument.hasMatch(text);

final _field = RegExp(
    r'''(?:^|[^a-zA-Z0-9_%.-])["']?([a-zA-Z0-9_%.-]+|口令|密码|密钥|令牌)["']?[ \t\n]*(?=[:=])''');
final _shortPass = RegExp(r'(?:^|[._-])pass$', caseSensitive: false);
final _separators = RegExp('[._-]');
final _secretSuffix = RegExp(
    r'(?:authorization|password|passwd|pwd|passphrase|token|secret|apikey|accesskey|secretkey|privatekey|signingkey|credential[s]?|cookie|sessionid|口令|密码|密钥|令牌)$');
const _mask = '[REDACTED]';

final _authority =
    RegExp(r'''(\b[a-zA-Z][a-zA-Z0-9+.-]{0,31}://)[^/\\?#\s"<>]*@''');

bool _sensitive(String field) {
  var key = field;
  if (key.contains('%')) {
    try {
      key = Uri.decodeComponent(key);
    } on FormatException {
      return true;
    } on ArgumentError {
      return true;
    }
  }
  return _shortPass.hasMatch(key) ||
      _secretSuffix.hasMatch(key.toLowerCase().replaceAll(_separators, ''));
}

Iterable<int> _secretStarts(String text) sync* {
  for (final match in _field.allMatches(text)) {
    if (!_sensitive(match[1]!)) continue;
    // 分隔符不纳入匹配，避免漏掉 options=-Ddb.password=... 中的内层字段。
    var start = match.end + 1;
    while (start < text.length && (text[start] == ' ' || text[start] == '\t')) {
      start++;
    }
    yield start;
  }
}

int _quotedEnd(String text, int start) {
  final quote = text[start];
  final delimiter = text.startsWith(quote * 3, start) ? quote * 3 : quote;
  for (var i = start + delimiter.length; i < text.length; i++) {
    if (text[i] == '\\') {
      i++;
    } else if (text.startsWith(delimiter, i)) {
      return i + delimiter.length;
    }
  }
  return text.length;
}

// 返回实际配对的最外层结束位置。遇到错配、缺少结尾或引号未闭合，
// 隐藏余下内容，不将内层的 ] 或字符串里的括号误判成安全边界。
int _structuredEnd(String text, int start) {
  final closing = <String>[];
  var i = start;
  while (i < text.length) {
    final ch = text[i];
    if (ch == '"' || ch == "'") {
      i = _quotedEnd(text, i);
      continue;
    }
    if (ch == '{' || ch == '[') {
      closing.add(ch == '{' ? '}' : ']');
    } else if (ch == '}' || ch == ']') {
      if (closing.isEmpty || closing.removeLast() != ch) return text.length;
      if (closing.isEmpty) return i + 1;
    }
    i++;
  }
  return text.length;
}

/// 在按行遮盖之前处理完整 URL 和所有带引号/嵌套的值。保留物理行数，
/// 不让同一行上较早的敏感字段截断后一个字段的起始标记。
String _wholeValues(String raw) {
  final text = raw.replaceAllMapped(_authority, (m) => '${m[1]}$_mask@');
  final result = StringBuffer();
  var cursor = 0;
  for (final start in _secretStarts(text)) {
    if (start < cursor) continue;
    var first = start;
    while (first < text.length && ' \t\n'.contains(text[first])) {
      first++;
    }
    if (first == text.length) break;
    final ch = text[first];
    final int end;
    if (ch == '{' || ch == '[') {
      end = _structuredEnd(text, first);
    } else if (ch == '"' || ch == "'") {
      end = _quotedEnd(text, first);
    } else {
      continue;
    }
    result.write(text.substring(cursor, start));
    result.write(_mask);
    for (var i = start; i < end; i++) {
      if (text[i] == '\n') result.write('\n$_mask');
    }
    cursor = end;
  }
  result.write(text.substring(cursor));
  return result.toString();
}

/// 配置值可包含空格、分号、续行和 YAML 块。命中敏感字段时隐藏同行余下
/// 内容及其续行，不能把日志规则裁下的后半段留给查找或剪贴板。
String redactPreviewConfig(String text) {
  final lines = _wholeValues(text).split('\n');
  int? block;
  var continuation = false;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final body = line.trimLeft();
    final indent = line.length - body.length;
    if (continuation ||
        block != null &&
            (body.isEmpty ||
                indent > block ||
                indent == block && body.startsWith('- '))) {
      continuation = line.trimRight().endsWith('\\');
      if (body.isNotEmpty) lines[i] = _mask;
      continue;
    }
    block = null;
    final start = _secretStarts(line).firstOrNull;
    if (start == null) continue;
    final value = line.substring(start);
    lines[i] = '${line.substring(0, start)}$_mask';
    continuation = value.trimRight().endsWith('\\');
    // YAML 普通标量也可以跨行，无须显式的 | 或 >。
    block = indent;
  }
  return redactLog(lines.join('\n'));
}
