import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/release_manifest.dart';

ReleaseItem _item(String name, [List<String> allowed = const []]) =>
    ReleaseItem(
        name: name,
        fileName: '$name.zip',
        version: 'v2',
        sha256: 'a' * 64,
        size: 3,
        allowedFrom: allowed);

ReleaseManifest _plan(List<String> allowed) => ReleaseManifest(
    project: 'App',
    projectId: '1' * 32,
    version: 'v2',
    items: [_item('api', allowed), _item('web')]);

void main() {
  test('无起点的清单保持 v1 字节，有约束的混合清单必须使用 v2 且规则参与摘要', () {
    final first = _plan([]);
    String rawItem(String n) =>
        '{"name":"$n","fileName":"$n.zip","version":"v2","sha256":"${'a' * 64}","size":3,"dependsOn":[],"compatibility":"","template":"static"}';
    final raw =
        '{"schema":1,"project":"App","projectId":"${'1' * 32}","version":"v2","items":[${rawItem("api")},${rawItem("web")}]}';
    expect(jsonEncode(first), raw);
    expect(first.digest, sha256.convert(utf8.encode(raw)).toString());
    final from = ['v1', 'V1'];
    final restricted = _plan(from);
    from.clear();
    final stored = jsonDecode(jsonEncode(restricted)) as Map<String, dynamic>;
    expect(stored['schema'], 2);
    expect(stored['items'][0]['allowedFrom'], ['v1', 'V1']);
    expect(stored['items'][1], isNot(contains('allowedFrom')));
    expect(restricted.items.first.allowedFrom.clear, throwsUnsupportedError);
    expect(ReleaseManifest.fromJson(stored).digest, restricted.digest);
    expect({
      restricted.digest,
      first.digest,
      _plan(['v1']).digest,
      _plan(['V1']).digest
    }, hasLength(4));
    expect(() => ReleaseManifest.fromJson({...stored, 'schema': 1}),
        throwsFormatException);
    expect(() => ReleaseManifest.fromJson({...first.toJson(), 'schema': 2}),
        throwsFormatException);
  });
  test('拒绝空起点、额外字段或歧义类型', () {
    final safe = _item('api').toJson();
    for (final malformed in <Object?>[
      null,
      'v1',
      true,
      {},
      [],
      [null],
      [1],
      ['v1', 'v1'],
      ['v1', ''],
      ['..'],
      ['v1*'],
      ['>2'],
      [' v1'],
      ['v1\n'],
      ['a' * 65],
      List.generate(17, (i) => 'v$i'),
    ]) {
      expect(() => ReleaseItem.fromJson({...safe, 'allowedFrom': malformed}),
          throwsFormatException);
    }
    expect(
        () => ReleaseItem.fromJson({
              ...safe,
              'allowedFrom': ['v1'],
              'override': true
            }),
        throwsFormatException);
    expect(_plan(List.generate(16, (i) => 'r$i')).items.first.allowedFrom,
        hasLength(16));
  });
  test('编辑输入忽略逗号两侧空格，禁止静默丢弃错误版本', () {
    expect(ReleaseItem.parseAllowedFrom('  '), isEmpty);
    expect(ReleaseItem.parseAllowedFrom('rc.1, V1， v1-beta.3 '),
        ['rc.1', 'V1', 'v1-beta.3']);
    for (final raw in [
      'v1,',
      ',v1',
      'v1,,v3',
      'v1， v1',
      'v1 v2',
      'v1..v3',
      '*'
    ]) {
      expect(() => ReleaseItem.parseAllowedFrom(raw), throwsFormatException);
    }
  });
}
