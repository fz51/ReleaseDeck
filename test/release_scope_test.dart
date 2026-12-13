import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/release_scope.dart';

// 原包故意不按拓扑排序。web 的两条依赖共享 db；bridge 的另一条依赖
// external 不应因 bridge 受影响就被带入 web 的拆分包。
const _graph = <String, List<String>>{
  'mail': ['audit'],
  'web': ['api', 'cache'],
  'bridge': ['cache', 'external'],
  'cache': ['db'],
  'api': ['db'],
  'audit': ['web'],
  'external': [],
  'db': [],
  'solo': [],
};
const _webItems = ['web', 'cache', 'api', 'db'];
const _downstream = ['mail', 'bridge', 'audit'];

Service _service(String name, {String node = '', String? template}) => Service(
    name: name,
    instanceName: node,
    user: 'deploy',
    host: '${node.isEmpty ? name : node}.example.test',
    root: '~/$name',
    template: template ?? (name == 'web' ? 'static' : 'custom'));

final _stage = Stage('灰度', site: '华东', services: [
  for (final name in _graph.keys.toList().reversed)
    if (name != 'api') _service(name),
  _service('api', node: 'blue'),
  _service('api', node: 'green'),
  _service('outside'), // 环境中存在，但不在原包中。
]);
final _project = Project('订单平台', stages: [_stage]);

Future<ReleaseBundle> _source(Directory work) async {
  final items = <ReleaseItem>[];
  final files = <String, File>{};
  for (final row in _graph.entries) {
    final name = row.key;
    final service = _stage.services.firstWhere((s) => s.name == name);
    final File file;
    if (name == 'web') {
      file = File('test/fixtures/site-v1.zip');
    } else {
      // 多个服务使用同一文件名、不同内容，便于发现取错制品或重名覆盖。
      file = await File('${work.path}/$name/app.bin').create(recursive: true);
      await file.writeAsString('原始制品 $name\n');
    }
    final bytes = await file.readAsBytes();
    files[name] = file;
    items.add(ReleaseItem(
        name: name,
        template: service.template,
        fileName: file.uri.pathSegments.last,
        version: '$name-1',
        compatibility: '保留 $name 的兼容说明',
        size: bytes.length,
        sha256: sha256.convert(bytes).toString(),
        dependsOn: row.value));
  }
  return ReleaseBundle.fromFiles(
      ReleaseManifest(
          project: _project.name,
          projectId: _project.id,
          version: 'v1',
          items: items),
      files);
}

Iterable<String> _names(Iterable<ReleaseItem> items) =>
    items.map((i) => i.name);

void main() {
  late Directory work;
  late ReleaseBundle source;
  setUp(() async {
    work = await Directory.systemTemp.createTemp('rd-scope-');
    addTearDown(() => work.delete(recursive: true));
    source = await _source(work);
    addTearDown(source.close);
  });

  test('多层依赖去重，分别保持清单与执行顺序，实例数和制品字节独立计算', () async {
    final scope = await ReleaseScope.load(source, _project, _stage);
    final roots = {'web'};
    final choice = scope.select(roots);
    roots
      ..clear()
      ..add('solo');
    expect(choice.problems, isEmpty);
    expect(choice.roots, {'web'});
    expect(_names(choice.items), _webItems);
    expect(_names(choice.ordered), ['db', 'cache', 'api', 'web']);
    expect(_names(choice.dependents), unorderedEquals(_downstream));
    expect(choice.instances, 5); // api 有两台实例，但只有一件制品。
    final bytes = _webItems.fold<int>(
        0, (sum, name) => sum + source.files[name]!.lengthSync());
    expect(choice.bytes, bytes);

    final combined = scope.select({'bridge', 'web'});
    expect(combined.problems, isEmpty);
    expect(_names(combined.items),
        ['web', 'bridge', 'cache', 'api', 'external', 'db']);
    expect(combined.instances, 7);
    expect(_names(combined.dependents), unorderedEquals(['mail', 'audit']));
    expect(choice.roots, {'web'});
    expect(_names(choice.items), _webItems);

    final preview = choice.manifest('v2');
    expect(preview.projectId, _project.id);
    expect(preview.project, _project.name);
    expect(preview.version, 'v2');
    expect(preview.items.map((item) => item.toJson()), [
      for (final item in source.manifest.items)
        if (_webItems.contains(item.name)) item.toJson(),
    ]);
    final execution = await preview.executionPlan();
    expect(execution.order, [3, 1, 2, 0]);
    expect(execution.total, bytes);
  });

  test('排除的下游需显式确认，无下游可直接创建，服务版本与制品保持原样', () async {
    final scope = await ReleaseScope.load(source, _project, _stage);
    final choice = scope.select({'web'});
    await expectLater(() => choice.create('v2'), throwsFormatException);
    final independent = scope.select({'solo'});
    expect(independent.dependents, isEmpty);
    final bundle = await independent.create('v2');
    addTearDown(bundle.close);
    expect(bundle.files.keys, ['solo']);
    expect(bundle.manifest.items.single.toJson(),
        source.manifest.items.last.toJson());
    await bundle.close();
    expect(await source.files['solo']!.exists(), isTrue);
    // 另一次选择或创建成功不能代替有下游风险的确认。
    await expectLater(() => choice.create('v2'), throwsFormatException);
  });

  test('同名制品各自独立，源包关闭后仍能导出并重开，摘要与预览一致', () async {
    final original = source.manifest.digest;
    final scope = await ReleaseScope.load(source, _project, _stage);
    final choice = scope.select({'web'});
    final preview = choice.manifest('v2');
    final expected = {
      for (final name in _webItems)
        name: await source.files[name]!.readAsBytes()
    };
    final split = await choice.create('v2', acknowledgeDependents: true);
    addTearDown(split.close);
    expect(split.manifest.digest, preview.digest);
    expect(split.manifest.digest, isNot(original));
    expect(source.manifest.digest, original);
    expect(source.manifest.version, 'v1');
    expect(split.files.keys, unorderedEquals(_webItems));
    expect(split.files.values.map((f) => f.path).toSet(), hasLength(4));
    for (final name in _webItems) {
      expect(split.files[name]!.path, isNot(source.files[name]!.path));
      expect(await source.files[name]!.readAsBytes(), expected[name]);
    }
    // 单独路径仍可能是硬链接，改写源包副本再验证实际字节。
    await source.files['api']!.writeAsString('changed');
    await source.close();
    for (final name in _webItems) {
      expect(await split.files[name]!.readAsBytes(), expected[name]);
    }
    final exported = File('${work.path}/拆分.rdbundle');
    await ReleaseBundle.write(exported, split.manifest, split.files);
    await split.close();
    final reopened = await ReleaseBundle.open(exported);
    addTearDown(reopened.close);
    expect(reopened.manifest.toJson(), preview.toJson());
    expect(reopened.manifest.digest, preview.digest);
    expect(reopened.files.keys, unorderedEquals(_webItems));
    for (final name in _webItems) {
      expect(await reopened.files[name]!.readAsBytes(), expected[name]);
    }
  });

  test('拆包保留上游升级限制，仅选不受限的服务时恢复兼容格式，均可重开', () async {
    final entries = [
      for (final item in source.manifest.items)
        if (item.name == 'api')
          ReleaseItem.fromJson({
            ...item.toJson(),
            'allowedFrom': ['api-0', 'rc-1']
          })
        else
          item
    ];
    final guarded = await ReleaseBundle.fromFiles(
        ReleaseManifest(
            project: _project.name,
            projectId: _project.id,
            version: 'v2',
            items: entries),
        source.files);
    addTearDown(guarded.close);
    final scope = await ReleaseScope.load(guarded, _project, _stage);
    for (final root in ['web', 'solo']) {
      final split =
          await scope.select({root}).create('v3', acknowledgeDependents: true);
      final path = File('${work.path}/$root.rdbundle');
      await ReleaseBundle.write(path, split.manifest, split.files);
      await split.close();
      final reopened = await ReleaseBundle.open(path);
      addTearDown(reopened.close);
      final plan = reopened.manifest;
      expect(plan.toJson()['schema'], root == 'web' ? 2 : 1);
      if (root == 'web') {
        final service = plan.items.singleWhere((i) => i.name == 'api');
        expect(service.allowedFrom, ['api-0', 'rc-1']);
        expect(service.sha256,
            source.manifest.items.singleWhere((i) => i.name == 'api').sha256);
      } else {
        expect(plan.items.single.allowedFrom, isEmpty);
        expect(plan.items.single.toJson(), isNot(contains('allowedFrom')));
      }
    }
  });

  test('项目与环境按身份核对，拒绝原清单之外的服务或未知名称', () async {
    final other = Project(_project.name, id: 'f' * 64, stages: [_stage]);
    final foreign = Stage(_stage.name,
        id: 'e' * 64, site: _stage.site, services: _stage.services);
    await expectLater(
        () => ReleaseScope.load(source, other, _stage), throwsFormatException);
    await expectLater(() => ReleaseScope.load(source, _project, foreign),
        throwsFormatException);
    final scope = await ReleaseScope.load(source, _project, _stage);
    expect(() => scope.select({'outside'}), throwsFormatException);
    expect(() => scope.select({'web', 'unknown'}), throwsFormatException);
  });

  test('空选、全选及依赖补齐后全选均不能拆包，原版本与非法版本不能用于新包', () async {
    final scope = await ReleaseScope.load(source, _project, _stage);
    for (final roots in [
      <String>{},
      _graph.keys.toSet(),
      {'mail', 'bridge', 'solo'},
    ]) {
      final invalid = scope.select(roots);
      expect(invalid.problems, isNotEmpty);
      expect(() => invalid.manifest('v2'), throwsFormatException);
      await expectLater(() => invalid.create('v2', acknowledgeDependents: true),
          throwsFormatException);
    }
    final valid = scope.select({'solo'});
    for (final version in ['v1', '', '../v2', 'v..2', 'v' * 65]) {
      expect(() => valid.manifest(version), throwsFormatException);
      await expectLater(() => valid.create(version), throwsFormatException);
    }
  });

  test('缺少间接依赖目标或某一实例模板不符会阻止生成，只核对本次范围内的目标', () async {
    for (final broken in [
      _stage
          .withServices(_stage.services.where((s) => s.name != 'db').toList()),
      _stage.withServices([
        for (final s in _stage.services)
          if (s.instanceName == 'green')
            _service('api', node: 'green', template: 'static')
          else
            s,
      ]),
    ]) {
      final scope = await ReleaseScope.load(
          source, _project.withStages([broken]), broken);
      final choice = scope.select({'web'});
      expect(choice.problems, isNotEmpty);
      expect(() => choice.manifest('v2'), throwsFormatException);
      await expectLater(() => choice.create('v2', acknowledgeDependents: true),
          throwsFormatException);
      expect(scope.select({'solo'}).problems, isEmpty);
    }
    final minimal = _stage.withServices(
        _stage.services.where((s) => _webItems.contains(s.name)).toList());
    final scope = await ReleaseScope.load(
        source, _project.withStages([minimal]), minimal);
    final choice = scope.select({'web'});
    expect(choice.problems, isEmpty);
    expect(_names(choice.dependents), unorderedEquals(_downstream));
  });

  test('不能用拆包绕过未选项的目录重叠或身份冲突', () async {
    final target = _stage.services.firstWhere((s) => s.name == 'solo');
    for (final bad in [
      Service(
          name: 'old',
          user: target.user,
          host: target.host,
          root: '${target.root}/backup'),
      Service(
          name: 'old',
          user: target.user,
          host: 'other.test',
          root: '~/backup',
          instanceId: target.instanceId),
      Service(
          name: 'old',
          user: target.user,
          host: 'other.test',
          root: '~/backup',
          targetIdentity: Target(_project, _stage, target).identity),
    ]) {
      final stage = _stage.withServices([..._stage.services, bad]);
      final scope =
          await ReleaseScope.load(source, _project.withStages([stage]), stage);
      expect(scope.select({'solo'}).problems.single, contains('冲突'));
      expect(scope.select({'web'}).problems, isEmpty);
    }
  });

  test('同 ID 环境切换现场或暂存中目标变化应拒绝，原包仍可用', () async {
    final services = [..._stage.services];
    final stage = _stage.withServices(services);
    final project = _project.withStages([stage]);
    await expectLater(ReleaseScope.load(source, project, stage.withSite('华南')),
        throwsFormatException);
    final scope = await ReleaseScope.load(source, project, stage);
    final choice = scope.select({'solo'});
    await expectLater(choice.create('v3', onCopied: (_) => services.clear()),
        throwsFormatException);
    expect(() => choice.manifest('v3'), throwsFormatException);
    expect(source.files['solo']!.existsSync(), isTrue);
  });

  test('预览后间接依赖等长篡改并恢复时间戳，确认下游也不能把新摘要当作原制品', () async {
    final scope = await ReleaseScope.load(source, _project, _stage);
    final choice = scope.select({'web'});
    final preview = choice.manifest('v2');
    final db = source.files['db']!;
    final stamp = await db.lastModified();
    final bytes = await db.readAsBytes();
    bytes.last ^= 1;
    await db.writeAsBytes(bytes);
    await db.setLastModified(stamp);
    expect(await db.length(), preview.items.last.size);
    await expectLater(() => choice.create('v2', acknowledgeDependents: true),
        throwsFormatException);
    expect(await db.readAsBytes(), bytes);
    expect(await source.files['web']!.exists(), isTrue);
  });
}
