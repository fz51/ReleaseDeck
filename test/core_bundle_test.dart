import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_engine.dart';
import 'package:releasedeck/release_manifest.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ffi in [false, true]) {
    final label = ffi ? 'FFI' : '进程';
    late Directory root;
    late File package;
    late ReleaseManifest manifest;
    late ReleaseCore core;
    late List<int> original;
    late List<int> sizes;
    Future<List<String>> verify({String? digest, Future<void>? cancel}) =>
        core.bundleDigests(package,
            manifestSha256: digest ?? manifest.digest,
            sizes: sizes,
            cancel: cancel);
    final bad = isA<FormatException>()
        .having((e) => e.source, '无本地源信息', isNull)
        .having((e) => e.message, '不泄露路径', isNot(contains('PRIVATE')));
    group('$label 项目包单遍核验', () {
      setUp(() async {
        core = ffi ? ReleaseCore.ffiTest : ReleaseCore.instance;
        root = await Directory.systemTemp.createTemp('PRIVATE-rdb1-');
        addTearDown(() => root.delete(recursive: true));
        final api = await File.fromUri(root.uri.resolve('api.zip'))
            .writeAsBytes([1, 2, 3]);
        final web = await File.fromUri(root.uri.resolve('web.zip'))
            .writeAsBytes([9, 8, 7, 6, 5]);
        manifest = ReleaseManifest(
            project: '门店系统',
            projectId: 'a' * 32,
            version: 'v1',
            items: [
              await ReleaseItem.fromFile('web', 'v2', web, dependsOn: ['api']),
              await ReleaseItem.fromFile('api', 'v1', api),
            ]);
        package = File.fromUri(root.uri.resolve('本地应用.rdbundle'));
        await ReleaseBundle.write(package, manifest, {'api': api, 'web': web});
        original = await package.readAsBytes();
        sizes = manifest.items.map((i) => i.size).toList();
      });
      test('按原清单顺序而非部署顺序核对字节，不生成副本', () async {
        final entries = root.listSync().map((e) => e.path).toSet();
        final f = verify();
        sizes.clear();
        final sums = await f;
        expect(sums, manifest.items.map((e) => e.sha256));
        expect(sums.first, sha256.convert([9, 8, 7, 6, 5]).toString());
        expect(() => sums.clear(), throwsUnsupportedError);
        expect(root.listSync().map((e) => e.path).toSet(), entries);
        expect(await package.readAsBytes(), original);
      });
      test('等长篡改只报告对应制品实际摘要，独立打开仍拒绝', () async {
        original.last ^= 1;
        await package.writeAsBytes(original);
        final actual = await verify();
        expect(actual.first, manifest.items.first.sha256);
        expect(actual.last, isNot(manifest.items.last.sha256));
        await expectLater(
            ReleaseBundle.open(package), throwsA(isA<FormatException>()));
      });
      test('拒绝包头与独立清单不一致、尾随字节、截断和等长重分段', () async {
        await expectLater(verify(digest: '0' * 64), throwsA(bad));
        sizes = [4, 4];
        await expectLater(verify(), throwsA(bad));
        sizes = [5, 3];
        for (final bytes in [
          [...original]..[40] ^= 1,
          [...original, 1],
          original.sublist(0, original.length - 1),
        ]) {
          await package.writeAsBytes(bytes);
          await expectLater(verify(), throwsA(bad));
        }
      });
      test('用户取消或错误输入不返回部分结果，不影响下一次', () async {
        await expectLater(
            verify(cancel: Future<void>.value()),
            throwsA(isA<FormatException>()
                .having((e) => e.message, '提示', '操作已取消')));
        await expectLater(verify(digest: '0' * 63), throwsA(bad));
        for (final malformed in [
          <int>[],
          [0, 8],
          [8, -1],
          List.filled(65, 1),
          List.filled(5, 2147483648)
        ]) {
          sizes = malformed;
          await expectLater(verify(), throwsA(bad));
        }
        sizes = [5, 3];
        expect(await verify(), manifest.items.map((e) => e.sha256));
      });
    });
  }
}
