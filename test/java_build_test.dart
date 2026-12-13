import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_engine.dart';
import 'package:releasedeck/java_build.dart';
import 'package:releasedeck/java_sources.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final java = Platform.environment['RELEASEDECK_TEST_JAVA'];
  group('受约束的本机 JDK 构建', () {
    late Directory root;
    late File mainFile;
    late File signal;
    late JavaToolchain tool;
    late JavaSources snapshot;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('rd-test-compiler-');
      addTearDown(() => root.delete(recursive: true));
      final src =
          await Directory('${root.path}/src/demo').create(recursive: true);
      signal = File('${root.path}/ran');
      mainFile = await File('${src.path}/Main.java').writeAsString('''
package demo;
public final class Main {
  static { try { new java.io.File("${signal.path}").createNewFile(); } catch (Exception e) { throw new RuntimeException(e); } }
  public static void main(String[] args) { System.out.println(Helper.text()); }
}
''');
      await File('${src.path}/Helper.java').writeAsString('''
package demo;
final class Helper { static String text() { return "隔离示例"; } }
''');
      tool = await JavaToolchain.locate();
      expect(tool.executable, await File(java!).resolveSymbolicLinks());
      expect(tool.targets, containsAll([8, 11, 17]));
      expect(tool.targets.contains(21), tool.major >= 21);
      snapshot = await JavaSources.scan(src.parent);
    });
    Future<JavaArtifact> build(
            {JavaBuilder? job,
            String name = 'demo.Main',
            int release = 17,
            void Function(JavaBuildPhase)? onPhase}) =>
        (job ?? JavaBuilder()).build(
            sources: snapshot,
            toolchain: tool,
            mainClass: name,
            release: release,
            progress: onPhase);

    test('实际编译、固定时间 JAR 和 Go 桌面 / FFI 复核，不执行项目类', () async {
      final phases = <JavaBuildPhase>[];
      final first = await build(onPhase: phases.add);
      addTearDown(first.close);
      expect(phases, JavaBuildPhase.values);
      expect(first.classes, 2);
      expect(first.mainClass, 'demo.Main');
      final bytes = await first.file.readAsBytes();
      expect(first.sha256, sha256.convert(bytes).toString());
      final second = await build();
      addTearDown(second.close);
      expect(second.sha256, first.sha256);
      expect(second.file.path, isNot(first.file.path));
      final core = ReleaseCore.ffiTest;
      final verified = await core.verifyJar(first.file, bytes.length,
          mainClass: 'demo.Main', release: 17);
      expect(verified, (sha256: first.sha256, classes: 2));
      for (final (name, target, size) in [
        ('demo.Helper', 17, bytes.length),
        ('demo.Main', 11, bytes.length),
        ('demo.Main', 17, bytes.length + 1)
      ]) {
        await expectLater(
            core.verifyJar(first.file, size, mainClass: name, release: target),
            throwsFormatException);
      }
      expect(await signal.exists(), isFalse);
      final temp = first.file.parent;
      await first.close();
      expect(await temp.exists(), isFalse);
      expect(await second.file.exists(), isTrue);
      expect(await mainFile.exists(), isTrue);
    });
    test('不同目标使用 --release，非静态和错误入口被阻止', () async {
      for (final target in tool.targets.where((v) => v != 17)) {
        final result = await build(release: target);
        addTearDown(result.close);
        expect(result.release, target);
      }
      await expectLater(
          build(name: 'demo.Helper'),
          throwsA(isA<FormatException>()
              .having((e) => e.message, 'reason', contains('main'))));
      await mainFile.writeAsString(
          'package demo; public class Main { public void main(String[] args) {} }');
      snapshot = await JavaSources.scan(mainFile.parent.parent);
      await expectLater(build(), throwsFormatException);
      expect(await signal.exists(), isFalse);
    });
    test('阻止注入参数、复用任务和过期文件', () async {
      for (final name in [
        'demo.Unknown',
        '-J',
        'demo.Main\n',
        '@inputs.txt',
        'demo.Main;echo'
      ]) {
        await expectLater(build(name: name), throwsFormatException);
      }
      await expectLater(build(release: 19), throwsFormatException);
      final job = JavaBuilder()..cancel();
      await expectLater(build(job: job), throwsFormatException);
      await expectLater(build(job: job), throwsFormatException);
      await mainFile.writeAsString('package demo; class Changed {}');
      final steps = <JavaBuildPhase>[];
      await expectLater(build(onPhase: steps.add), throwsFormatException);
      expect(steps, [JavaBuildPhase.staging]);
    });
    test('各阶段均可取消，取消不会返回制品或修改源码', () async {
      for (final stage in JavaBuildPhase.values) {
        final job = JavaBuilder();
        final steps = <JavaBuildPhase>[];
        await expectLater(
            build(
                job: job,
                onPhase: (phase) {
                  steps.add(phase);
                  if (phase == stage) job.cancel();
                }),
            throwsA(isA<FormatException>()
                .having((e) => e.message, 'reason', contains('取消'))));
        expect(steps.last, stage);
      }
      expect(await signal.exists(), isFalse);
      expect((await JavaSources.scan(mainFile.parent.parent)).digest,
          snapshot.digest);
    });
    test('编译错误只提示受控相对路径与行列，不回显源码或绝对路径', () async {
      await mainFile.writeAsString(
          'package demo;\nclass Main { void run() { doNotLogThisIdentifier(); } }');
      snapshot = await JavaSources.scan(mainFile.parent.parent);
      await expectLater(
          build(),
          throwsA(isA<FormatException>()
              .having((e) => e.message, '位置', contains('demo/Main.java 第 2 行'))
              .having((e) => e.message, '源码',
                  isNot(contains('doNotLogThisIdentifier')))
              .having((e) => e.message, '绝对路径', isNot(contains(root.path)))
              .having((e) => e.source, '诊断原文', isNull)));
    });
  }, skip: !Platform.isLinux || java == null || java.isEmpty);
}
