// 只用于显示日志；不得把脱敏结果写回配置、传输内容或远端日志。
const _hidden = '[REDACTED]';

final _privateMarkers = RegExp(
    r'-----(BEGIN|END) ((?:[A-Z0-9]+ )?PRIVATE KEY(?: BLOCK)?)-----',
    caseSensitive: false);
final _urlScheme = RegExp(r'\b[A-Za-z][A-Za-z0-9+.-]{0,31}://');
final _fieldName = RegExp(r'[A-Za-z_%][A-Za-z0-9_%-]*');
final _authValue = RegExp(r'\b(Bearer|Basic)[ \t]+([A-Za-z0-9*._~+/-]+=*)',
    caseSensitive: false);

/// 尽力遮盖常见凭据，不能保证识别自定义字段、编码内容或全部敏感信息。
///
/// 应先对完整可用的日志窗口脱敏，再截取显示。私钥缺少结束标记时遮盖至末尾；
/// 已丢失字段名、引号或私钥 BEGIN 标记的片段无法可靠识别。不要将各网络分块
/// 分别调用此无状态函数后直接拼接，跨块的凭据需要上层保留完整上下文。
String redactLog(String value) {
  if (value.isEmpty) return value;
  final fields = _redactFields(_redactUserInfo(_redactPrivateKeys(value)));
  return fields.replaceAllMapped(
      _authValue, (m) => m[2] == '***' ? m[0]! : '${m[1]} $_hidden');
}

String _redactPrivateKeys(String value) {
  final result = StringBuffer();
  final open = <String>[];
  var cursor = 0;
  for (final match in _privateMarkers.allMatches(value)) {
    final label = match[2]!.toUpperCase();
    if (match[1]!.toUpperCase() == 'BEGIN') {
      if (open.isEmpty) {
        result.write(value.substring(cursor, match.start));
        result.write('[REDACTED PRIVATE KEY]');
      }
      open.add(label);
    } else if (open.isNotEmpty && open.last == label) {
      open.removeLast();
      if (open.isEmpty) cursor = match.end;
    }
  }
  if (open.isEmpty) result.write(value.substring(cursor));
  return result.toString();
}

String _redactUserInfo(String value) {
  final result = StringBuffer();
  var cursor = 0;
  for (final match in _urlScheme.allMatches(value)) {
    if (match.start < cursor) continue;
    var end = match.end;
    while (end < value.length && !'/\\?# \t\r\n\'"<>'.contains(value[end])) {
      end++;
    }
    final authority = value.substring(match.end, end);
    final at = authority.lastIndexOf('@');
    if (at < 0) continue;
    result.write(value.substring(cursor, match.end));
    result.write('$_hidden@');
    cursor = match.end + at + 1;
  }
  result.write(value.substring(cursor));
  return result.toString();
}

const _secretNames = {
  'authorization',
  'proxyauthorization',
  'cookie',
  'setcookie',
  'password',
  'passwd',
  'pwd',
  'passphrase',
  'token',
  'accesstoken',
  'refreshtoken',
  'idtoken',
  'authtoken',
  'bearertoken',
  'secret',
  'clientsecret',
  'apikey',
  'secretkey',
  'privatekey',
  'credentials',
  'awssecretaccesskey',
  'awssessiontoken',
};
const _secretSuffixes = [
  '_password',
  '_passwd',
  '_pwd',
  '_passphrase',
  '_token',
  '_secret',
  '_api_key',
  '_private_key',
];

String? _secretName(String name) {
  try {
    // 同时识别 URL 查询参数中常见的百分号编码字段名，不解码或回写值。
    final lower = Uri.decodeComponent(name).toLowerCase().replaceAll('-', '_');
    final compact = lower.replaceAll('_', '');
    if (_secretNames.contains(compact) || _secretSuffixes.any(lower.endsWith)) {
      return compact;
    }
  } on FormatException {
    // 无效 UTF-8 不能让日志查看失败。
  } on ArgumentError {
    // Dart 对无效的百分号编码使用 ArgumentError。
  }
  return null;
}

bool _nameUnit(int unit) =>
    unit >= 48 && unit <= 57 ||
    unit >= 65 && unit <= 90 ||
    unit >= 97 && unit <= 122 ||
    unit == 95 ||
    unit == 45 ||
    unit == 37;

int _spaces(String value, int index) {
  while (index < value.length &&
      (value.codeUnitAt(index) == 32 || value.codeUnitAt(index) == 9)) {
    index++;
  }
  return index;
}

// 引号和值逐字符扫描；不使用可能在长反斜杠或缺少闭引号时回溯的正则。
int _quotedEnd(String value, int start) {
  final quote = value.codeUnitAt(start);
  var index = start + 1;
  while (index < value.length) {
    final unit = value.codeUnitAt(index);
    if (unit == quote) return index;
    index += unit == 92 ? 2 : 1;
  }
  return value.length;
}

int _structuredEnd(String value, int start) {
  final closing = <int>[];
  var index = start;
  while (index < value.length) {
    final unit = value.codeUnitAt(index);
    if (unit == 34 || unit == 39) {
      final end = _quotedEnd(value, index);
      if (end == value.length) return end;
      index = end + 1;
      continue;
    }
    if (unit == 123 || unit == 91) {
      closing.add(unit == 123 ? 125 : 93);
    } else if (unit == 125 || unit == 93) {
      if (closing.isEmpty || closing.removeLast() != unit) return value.length;
      if (closing.isEmpty) return index + 1;
    }
    index++;
  }
  return value.length;
}

String _redactFields(String value) {
  final result = StringBuffer();
  var cursor = 0;
  for (final match in _fieldName.allMatches(value)) {
    final flag = match.start >= 2 &&
        value.substring(match.start - 2, match.start) == '--' &&
        (match.start == 2 || ' \t\r\n\'"'.contains(value[match.start - 3]));
    if (match.start < cursor ||
        match.start > 0 &&
            _nameUnit(value.codeUnitAt(match.start - 1)) &&
            !flag) {
      continue;
    }
    var index = match.end;
    final before = match.start > 0 ? value.codeUnitAt(match.start - 1) : 0;
    final quotedKey = (before == 34 || before == 39) &&
        index < value.length &&
        value.codeUnitAt(index) == before;
    if (quotedKey) index++;
    index = _spaces(value, index);
    if (index == value.length) continue;
    if (value[index] == ':' || value[index] == '=') {
      index = _spaces(value, index + 1);
    } else if (!flag || index == match.end) {
      continue;
    }
    final name = _secretName(match[0]!);
    if (name == null) continue;
    if (index == value.length) continue;
    var start = index;
    var replacement = _hidden;
    int end;
    if (value[index] == '"' || value[index] == "'") {
      start++;
      end = _quotedEnd(value, index);
    } else if (value[index] == '{' || value[index] == '[') {
      end = _structuredEnd(value, index);
      if (quotedKey) {
        final quote = String.fromCharCode(before);
        replacement = '$quote$_hidden$quote';
      }
    } else if (!quotedKey &&
        const {'authorization', 'proxyauthorization', 'cookie', 'setcookie'}
            .contains(name)) {
      // Cookie 属性和 Authorization scheme 均属于同一个凭据值。
      end = index;
      while (end < value.length && value[end] != '\r' && value[end] != '\n') {
        end++;
      }
    } else {
      final auth = _authValue.matchAsPrefix(value, index);
      end = auth?.end ?? index;
      if (auth == null) {
        while (end < value.length &&
            !' \t\r\n,;&?#}])<>\'"`'.contains(value[end])) {
          end++;
        }
      }
      if (quotedKey) {
        final quote = String.fromCharCode(before);
        replacement = '$quote$_hidden$quote';
      }
    }
    if (end == start && start == index) continue;
    // 执行器已完整遮盖的值保持稳定；不能把带有真实后缀的 ***suffix 当作掩码。
    if (value.substring(start, end).trim() == '***') continue;
    result.write(value.substring(cursor, start));
    result.write(replacement);
    cursor = end;
  }
  result.write(value.substring(cursor));
  return result.toString();
}
