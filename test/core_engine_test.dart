import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_engine.dart';
import 'package:releasedeck/release_manifest.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ffi in [false, true]) {
    final label = ffi ? '嵌入 FFI' : '桌面进程';
    ReleaseCore engine() => ffi ? ReleaseCore.ffiTest : ReleaseCore.instance;
    test('$label · 逐字节核对普通文件，含空文件及带中文空格和特殊符号的绝对路径', () async {
      final dir = await Directory.systemTemp.createTemp('release-core-');
      addTearDown(() => dir.delete(recursive: true));
      final f = File('${dir.path}/测试 #1 %2E%2e.bin');
      for (final n in [0, 1, 65536, 1048599]) {
        final data = Uint8List.fromList(List.generate(n, (i) => i & 255));
        await f.writeAsBytes(data);
        final digest = await engine().digest(f, n);
        expect(digest, sha256.convert(data).toString());
        expect(await f.readAsBytes(), data);
        await expectLater(engine().digest(f, n + 1), throwsFormatException);
      }
      if (!Platform.isWindows) {
        final alias = await Link('${dir.path}/alias').create(f.path);
        await expectLater(engine().digest(File(alias.path), await f.length()),
            throwsFormatException);
      }
      await expectLater(
          engine().digest(File(dir.path), 1), throwsFormatException);
      await f.delete();
      await expectLater(engine().digest(f, 1), throwsFormatException);
    });
    test('$label · 计划保留原清单顺序、上游依赖和 64 位体积总数', () async {
      final backend = engine();
      final graph = [
        [1, 2],
        [2],
        <int>[],
        [0]
      ];
      final budget = List.filled(4, 2147483648);
      final plan = await backend.plan(graph, budget);
      expect(plan.order, [2, 1, 0, 3]);
      expect(plan.dependencies, [
        [2, 1],
        [2],
        [],
        [2, 1, 0]
      ]);
      expect(plan.total, 8589934592);
      expect(() => plan.order.clear(), throwsUnsupportedError);
      expect(() => plan.dependencies.first.add(1), throwsUnsupportedError);
      await expectLater(
          backend.plan([
            [1],
            [0]
          ], [
            1,
            1
          ]),
          throwsFormatException);
      await expectLater(
          backend.plan([
            [1, 1],
            []
          ], [
            1,
            1
          ]),
          throwsFormatException);
      await expectLater(
          backend.plan([
            [2],
            []
          ], [
            1,
            1
          ]),
          throwsFormatException);
      await expectLater(
          backend.plan([...graph, []], [...budget, 1]), throwsFormatException);
    });
  }
  test('桌面和嵌入调用并发时结果相互隔离，一次错误不污染后续请求', () async {
    final file = File('test/fixtures/site-v2.zip');
    final bytes = await file.readAsBytes();
    final expected = sha256.convert(bytes).toString();
    final cores = [ReleaseCore.instance, ReleaseCore.ffiTest];
    await Future.wait(List.generate(8, (i) async {
      final core = cores[i % 2];
      if (i.isEven) {
        await expectLater(core.digest(file, 1), throwsFormatException);
      }
      expect(await core.digest(file, bytes.length), expected);
    }));
    final items = [
      await ReleaseItem.fromFile('web', 'v2', file, dependsOn: const ['api']),
      await ReleaseItem.fromFile('api', 'v2', file)
    ];
    final manifest = ReleaseManifest(
        project: '测试', projectId: '2' * 32, version: 'v2', items: items);
    expect((await manifest.executionPlan()).order, [1, 0]);
    expect(items.map((item) => item.sha256), everyElement(expected));
  });
}
