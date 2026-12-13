import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/library_diff.dart';
import 'package:releasedeck/release_manifest.dart';

ReleaseItem item(String name,
        {String version = 'v1',
        String sha = 'a',
        int size = 3,
        String file = 'app.zip',
        String template = 'static',
        String compatibility = '',
        List<String> deps = const []}) =>
    ReleaseItem(
        name: name,
        fileName: file,
        version: version,
        sha256: sha * 64,
        size: size,
        template: template,
        compatibility: compatibility,
        dependsOn: deps);
ReleaseManifest manifest(List<ReleaseItem> items,
        {String version = 'v1', String project = '对比项目', String id = 'a'}) =>
    ReleaseManifest(
        project: project, projectId: id * 32, version: version, items: items);

void main() {
  test('相同清单无差别，跨项目明确拒绝', () {
    final before = manifest([item('api')]);
    final same = LibraryDifference(before, manifest([item('api')]));
    expect(same.same, isTrue);
    expect(same.summary, isEmpty);
    expect(same.items.single.changes, isEmpty);
    expect(() => same.items.clear(), throwsUnsupportedError);
    expect(() => LibraryDifference(before, manifest([item('api')], id: 'b')),
        throwsFormatException);
  });
  test('服务新增删除、版本内容尺寸文件名和部署约束逐字段比较', () {
    final before = manifest([item('api'), item('legacy')]);
    final after = manifest([
      item('api',
          version: 'v2',
          sha: 'b',
          size: 4,
          file: 'api.jar',
          template: 'quarkus',
          compatibility: 'Java 17'),
      item('web', deps: ['api'])
    ], version: 'v2', project: '改名项目');
    final diff = LibraryDifference(before, after);
    expect(diff.same, isFalse);
    expect(diff.items.where((row) => row.added).single.name, 'web');
    expect(diff.items.where((row) => row.removed).single.name, 'legacy');
    expect(
        diff.items.first.changes,
        containsAll(
            ['服务版本变化', '制品内容变化', '制品大小变化', '制品文件名变化', '部署类型变化', '约束说明变化']));
    expect(diff.summary, contains('项目名称变化'));
    expect(diff.summary.join(' '), contains('新增 1 · 删除 1 · 修改 1'));
  });
  test('同版本同长度的不同SHA仍显示内容变化，依赖集合与依赖顺序不混淆', () {
    final before = manifest([
      item('a'),
      item('b'),
      item('web', deps: ['a', 'b'])
    ]);
    final reorder = LibraryDifference(
        before,
        manifest([
          item('a'),
          item('b'),
          item('web', deps: ['b', 'a'])
        ]));
    expect(reorder.items.last.changes, ['依赖顺序变化']);
    final changed = LibraryDifference(
        before,
        manifest([
          item('a'),
          item('b'),
          item('web', sha: 'b', deps: ['a'])
        ]));
    expect(changed.items.last.changes, ['制品内容变化', '依赖变化']);
    final order = LibraryDifference(
        before,
        manifest([
          item('b'),
          item('a'),
          item('web', deps: ['a', 'b'])
        ]));
    expect(order.summary, contains('清单服务顺序变化'));
  });
}
