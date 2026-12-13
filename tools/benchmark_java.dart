// 离线复验本机源码快照、编译、打包与随包核心的校验开销。只处理内置样本。
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:releasedeck/core_engine.dart';
import 'package:releasedeck/java_build.dart';
import 'package:releasedeck/java_sources.dart';
import 'package:releasedeck/private_workspace.dart';

Future<void> main() async {
  final explicit = Platform.environment['RELEASEDECK_TEST_JAVA'];
  if (!Platform.isLinux || explicit == null || !File(explicit).isAbsolute) {
    throw StateError('请在 Linux 指定 RELEASEDECK_TEST_JAVA 的可信 JDK 绝对路径。');
  }
  final tool = await JavaToolchain.locate();
  if (tool.executable != await File(explicit).resolveSymbolicLinks()) {
    throw StateError('JAVA_HOME 与指定 JDK 不匹配。');
  }
  final workspace = privateWorkspace(Directory.systemTemp, 'rd-java-bench-');
  const count = 256;
  try {
    final root = Directory.fromUri(workspace.uri.resolve('src/'));
    final pkg = await Directory.fromUri(root.uri.resolve('bench/'))
        .create(recursive: true);
    await File.fromUri(pkg.uri.resolve('Main.java')).writeAsString(
        'package bench; public final class Main {public static void main(String[] args){ System.out.println(Item1.id()); }}');
    for (int i = 1; i < count; i++) {
      await File.fromUri(pkg.uri.resolve('Item$i.java')).writeAsString(
          'package bench; final class Item$i {static int id(){return $i;}}');
    }
    final time = Stopwatch()..start();
    final source = await JavaSources.scan(root);
    final scan = time.elapsedMicroseconds;
    if (source.paths.length != count) throw StateError('源码数量不符。');
    final starts = <JavaBuildPhase, int>{};
    final artifact = await JavaBuilder().build(
        sources: source,
        toolchain: tool,
        mainClass: 'bench.Main',
        release: 17,
        progress: (phase) => starts[phase] = time.elapsedMicroseconds);
    final total = time.elapsedMicroseconds;
    try {
      final size = await artifact.file.length();
      final hash =
          (await sha256.bind(artifact.file.openRead()).single).toString();
      if (hash != artifact.sha256 || artifact.classes != count) {
        throw StateError('制品核对失败。');
      }
      final checks = <int>[];
      for (int i = 0; i <= 10; i++) {
        final clock = Stopwatch()..start();
        final item = await ReleaseCore.instance.verifyJar(artifact.file, size,
            mainClass: 'bench.Main', release: 17);
        final us = clock.elapsedMicroseconds;
        if (item.classes != count || item.sha256 != hash) {
          throw StateError('核心返回不符。');
        }
        if (i > 0) checks.add(us);
      }
      final points = [for (final p in JavaBuildPhase.values) starts[p]!, total];
      stdout.writeln(jsonEncode({
        'jdk': tool.major,
        'classes': count,
        'jarBytes': size,
        'jarSha256': hash,
        'sourceBytes': source.bytes,
        'scanUs': scan,
        'totalUs': total,
        for (final phase in JavaBuildPhase.values)
          '${phase.name}Us': points[phase.index + 1] - points[phase.index],
        'repeatVerifyUs': checks,
        'verified': true
      }));
    } finally {
      await artifact.close();
    }
  } finally {
    await workspace.delete(recursive: true);
  }
}
