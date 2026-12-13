import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/log_redaction.dart';

void main() {
  test('正常日志和相近的非凭据字段保持原样', () {
    const value = '服务已启动\r\ntoken_count=12 passwordPolicy=strict '
        'monkey=ok public_key=visible user@example.com\n';
    expect(redactLog(value), value);
    expect(redactLog(''), '');
  });

  test('HTTP 凭据头完整遮盖而保留后续行', () {
    const value = 'Authorization: Bearer short.secret\r\n'
        'proxy-authorization: Basic dXNlcjpwYXNz\n'
        'Cookie: session=secret; tracking=private\n'
        'Set-Cookie: session=another; Path=/; HttpOnly\nstatus=200';
    expect(
        redactLog(value),
        'Authorization: [REDACTED]\r\n'
        'proxy-authorization: [REDACTED]\n'
        'Cookie: [REDACTED]\n'
        'Set-Cookie: [REDACTED]\nstatus=200');
    expect(redactLog('using bEaReR abc.def, then Basic dXNlcjpwYXNz'),
        'using bEaReR [REDACTED], then Basic [REDACTED]');
  });

  test('JSON 转义引号、嵌套凭据和大小写变体不泄露值', () {
    final input = jsonEncode({
      'password': 'first "quoted" value\\tail',
      'Authorization': 'Bearer second',
      'access_token': 'third',
      'client-secret': 'fourth',
      'credentials': {
        'user': 'fifth',
        'nested': ['sixth']
      },
      'ok': 1,
      'passwordPolicy': 'strict',
    });
    expect(jsonDecode(redactLog(input)), {
      'password': '[REDACTED]',
      'Authorization': '[REDACTED]',
      'access_token': '[REDACTED]',
      'client-secret': '[REDACTED]',
      'credentials': '[REDACTED]',
      'ok': 1,
      'passwordPolicy': 'strict',
    });
  });

  test('赋值、引号和常用环境变量只遮盖敏感值', () {
    const input = 'password="some spaces" count=2, token=abc.def; mode=ok\n'
        "DB_PASSWORD='secret with space' AWS_SECRET_ACCESS_KEY=cloud-secret\n"
        'apiKey: secret-key, refresh-token=secret-refresh&safe=true';
    expect(
        redactLog(input),
        'password="[REDACTED]" count=2, token=[REDACTED]; mode=ok\n'
        "DB_PASSWORD='[REDACTED]' AWS_SECRET_ACCESS_KEY=[REDACTED]\n"
        'apiKey: [REDACTED], refresh-token=[REDACTED]&safe=true');
  });

  test('命令行显式凭据参数与带 scheme 的 token 值不泄露后缀', () {
    expect(
        redactLog('run --password=secret --access-token "with spaces" '
            '--token-count=2 token: Bearer scheme-secret, ok=1'),
        'run --password=[REDACTED] --access-token "[REDACTED]" '
        '--token-count=2 token: [REDACTED], ok=1');
    expect(jsonDecode(redactLog('{"token":123,"ok":2}')),
        {'token': '[REDACTED]', 'ok': 2});
  });

  test('日志消息字符串内部的赋值也遮盖', () {
    expect(redactLog('"password=secret"'), '"password=[REDACTED]"');
    expect(jsonDecode(redactLog('{"message":"password=secret"}')),
        {'message': 'password=[REDACTED]'});
  });

  test('URL userinfo 与敏感查询参数隐藏，主机路径普通参数保留', () {
    const input =
        'https://user:p%40ss@example.com:443/path?token=secret&mode=ok '
        'ssh://user@host/path '
        'https://example.net/?access%5Ftoken=second&%61pi_key=third#section';
    expect(
        redactLog(input),
        'https://[REDACTED]@example.com:443/path?token=[REDACTED]&mode=ok '
        'ssh://[REDACTED]@host/path '
        'https://example.net/?access%5Ftoken=[REDACTED]&%61pi_key=[REDACTED]#section');
    expect(redactLog('https://host/path?broken%ZZ=value&mode=ok'),
        'https://host/path?broken%ZZ=value&mode=ok');
  });

  test('多种私钥块及尾部截断隐藏，公钥证书与后续正常行保留', () {
    for (final label in [
      'PRIVATE KEY',
      'RSA PRIVATE KEY',
      'EC PRIVATE KEY',
      'OPENSSH PRIVATE KEY',
      'ENCRYPTED PRIVATE KEY',
      'PGP PRIVATE KEY BLOCK'
    ]) {
      expect(
          redactLog('before\n-----BEGIN $label-----\nsecret\n'
              '-----END $label-----\nafter'),
          'before\n[REDACTED PRIVATE KEY]\nafter');
      expect(redactLog('before\n-----BEGIN $label-----\nsecret'),
          'before\n[REDACTED PRIVATE KEY]');
    }
    const public =
        '-----BEGIN PUBLIC KEY-----\nvisible\n-----END PUBLIC KEY-----\n'
        '-----BEGIN CERTIFICATE-----\nvisible\n-----END CERTIFICATE-----';
    expect(redactLog(public), public);
  });

  test('未闭合敏感字符串与对象遮盖至窗口末尾', () {
    expect(redactLog(r'{"password":"secret\"tail'), '{"password":"[REDACTED]');
    expect(redactLog('credentials={"nested":["secret"], "tail":"unfinished'),
        'credentials=[REDACTED]');
    expect(
        redactLog('-----BEGIN PRIVATE KEY-----\nouter\n'
            '-----BEGIN RSA PRIVATE KEY-----\ninner\n'
            '-----END RSA PRIVATE KEY-----\nouter\n'
            '-----END PRIVATE KEY-----\nnormal'),
        '[REDACTED PRIVATE KEY]\nnormal');
  });

  test('只含后半截的窗口没有足够上下文，调用方须先脱敏再截取', () {
    // 不把任意普通文本当作秘密，也不能声称无起始标记的私钥尾部已安全。
    expect(redactLog('fragment-without-field-or-marker'),
        'fragment-without-field-or-marker');
    expect(redactLog('token=secret-value').substring(5), '=[REDACTED]');
  });

  test('执行器完整星号掩码保持原样，带后缀或前缀的值仍遮盖', () {
    const masked = 'token=*** password="***" Cookie: ***\n'
        '{"access_token":"***","secret":"***"}';
    expect(redactLog(masked), masked);
    expect(redactLog('Bearer *** Basic ***'), 'Bearer *** Basic ***');
    expect(redactLog('Bearer ***suffix Basic ***suffix'),
        'Bearer [REDACTED] Basic [REDACTED]');
    expect(redactLog('token=***suffix password=prefix*** api_key="***suffix"'),
        'token=[REDACTED] password=[REDACTED] api_key="[REDACTED]"');
  });

  test('重复脱敏稳定，长伪标记和未闭合引号不产生回溯退化', () {
    const sample = 'Authorization: Bearer abc\n'
        'https://user:secret@host/?password=value&ok=1\n'
        '{"private_key":"secret","ok":true}';
    final result = redactLog(sample);
    expect(redactLog(result), result);
    final longValue = 'x' * 200000;
    expect(redactLog('password="$longValue${r'\' * 200000}'),
        'password="[REDACTED]');
    final pseudoMarkers = '-----BEGIN RSA PRIVATE KEY----\n' * 10000;
    expect(redactLog(pseudoMarkers), pseudoMarkers);
  }, timeout: const Timeout(Duration(seconds: 15)));
}
