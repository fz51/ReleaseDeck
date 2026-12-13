import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'core_engine.dart';
import 'java_sources.dart';
import 'private_workspace.dart';

const _missingJdk = FormatException(
    '未找到完整 JDK。请设置 JAVA_HOME 指向可信的 JDK 17 或 21（含编译器和打包工具），再重新打开应用。');
const _cancelled = FormatException('已取消本机构建，保留之前选择的制品。');
const _maxBytes = 64 * 1024 * 1024;

String _key(String path) => Platform.isWindows ? path.toLowerCase() : path;
bool _within(String path, String root) {
  final prefix = root.endsWith(Platform.pathSeparator)
      ? root
      : '$root${Platform.pathSeparator}';
  return _key(path) == _key(root) || _key(path).startsWith(_key(prefix));
}

final class JavaToolchain {
  final String executable;
  final String _identity;
  final int major;
  const JavaToolchain._(this.executable, this._identity, this.major);
  List<int> get targets =>
      const [8, 11, 17, 21].where((v) => v <= major).toList();

  /// 只从用户安装的 JDK 或系统固定入口解析，不搜索项目、工作目录或 PATH。
  /// 探测阶段不运行外部进程，用户先看到实际的启动器绝对路径。
  static Future<JavaToolchain> locate() async {
    if (!Platform.isLinux && !Platform.isWindows) throw _missingJdk;
    try {
      final home = Platform.environment['JAVA_HOME'];
      final File candidate;
      if (home != null && home.isNotEmpty) {
        if (!Directory(home).isAbsolute ||
            (Platform.isWindows &&
                !RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(home))) {
          throw _missingJdk;
        }
        candidate = File.fromUri(Directory(home)
            .uri
            .resolve(Platform.isWindows ? 'bin/java.exe' : 'bin/java'));
      } else if (Platform.isLinux) {
        candidate = File('/usr/bin/java');
      } else {
        throw _missingJdk;
      }
      final path = await candidate.resolveSymbolicLinks();
      final file = File(path);
      if (!file.isAbsolute ||
          !RegExp(r'[/\\]bin[/\\]java(?:\.exe)?$',
                  caseSensitive: !Platform.isWindows)
              .hasMatch(path) ||
          (Platform.isWindows && !RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path)) ||
          RegExp(r'[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', unicode: true).hasMatch(path)) {
        throw _missingJdk;
      }
      final root = file.parent.parent.uri;
      final info = File.fromUri(root.resolve('release'));
      final api = File.fromUri(root.resolve('lib/ct.sym'));
      if (await FileSystemEntity.type(info.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await info.length() > 65536 ||
          !await api.exists() ||
          await api.length() == 0) {
        throw _missingJdk;
      }
      final version =
          RegExp(r'^JAVA_VERSION="([0-9]+)(?:[."]|[-+])', multiLine: true)
              .firstMatch(await info.readAsString());
      final major = int.tryParse(version?[1] ?? '') ?? 0;
      if (major != 17 && major != 21) throw _missingJdk;
      final size = await file.length();
      if (size <= 0 || size > _maxBytes) throw _missingJdk;
      return JavaToolchain._(
          path, await ReleaseCore.instance.digest(file, size), major);
    } on FormatException catch (e) {
      if (e.source == null) rethrow;
      throw _missingJdk;
    } catch (_) {
      throw _missingJdk;
    }
  }

  Future<void> _recheck(JavaSources snapshot) async {
    final current = await locate();
    if (_within(executable, snapshot.root) ||
        current.executable != executable ||
        current.major != major ||
        current._identity != _identity) {
      throw const FormatException('JDK 启动器与确认时不符，请重新选择可信的源码和 JDK。');
    }
  }
}

Future<void> _remove(Directory directory) async {
  if (await FileSystemEntity.type(directory.path, followLinks: false) ==
      FileSystemEntityType.directory) {
    await directory.delete(recursive: true);
  }
}

final class JavaArtifact {
  final Directory _folder;
  final File file;
  final String sha256;
  final int classes;
  final int release;
  final String mainClass;
  const JavaArtifact._(this._folder, this.file, this.sha256, this.classes,
      this.release, this.mainClass);
  Future<void> close() => _remove(_folder);
}

enum JavaBuildPhase { staging, compiling, packaging, verifying }

/// 编译器仅读取本次核过的源码快照。不接受构建脚本、插件、环境变量选项或自定义参数。
final class JavaBuilder {
  final _cancel = Completer<void>();
  Process? _active;
  bool _used = false;

  void cancel() {
    if (!_cancel.isCompleted) _cancel.complete();
    final child = _active;
    if (child != null) _stop(child);
  }

  void _stop(Process child) {
    try {
      child.kill(ProcessSignal.sigkill);
    } on ProcessException {
      // 退出通知可能晚于操作系统回收；_run 仍等待退出并排空输出。
    }
  }

  void _check() {
    if (_cancel.isCompleted) throw _cancelled;
  }

  static List<String> candidates(JavaSources sources) => [
        for (final path in sources.paths)
          if (path.endsWith('.java') && path.length <= 125)
            path.substring(0, path.length - 5).replaceAll('/', '.')
      ];

  // 不回显编译器 stderr。仅从已确认的源文件名中匹配文件与行号。
  String _hint(String stderr, JavaSources sources) {
    final failure = RegExp(
            r'(?:^|[/\\\s])([A-Za-z_][a-zA-Z0-9_]*\.java):([0-9]{1,7}):([0-9]{1,7}): compiler\.err\.',
            multiLine: true)
        .firstMatch(stderr);
    if (failure == null) return '';
    final names =
        sources.paths.where((path) => path.split('/').last == failure[1]);
    if (names.length != 1) return '';
    return ' ${names.single} 第 ${failure[2]} 行第 ${failure[3]} 列。';
  }

  Future<void> _run(JavaSources sources, JavaToolchain toolchain,
      Directory work, String module, List<String> args,
      {required bool compile}) async {
    _check();
    await toolchain._recheck(sources);
    _check();
    final child = await Process.start(
        toolchain.executable,
        [
          '-Xmx256m',
          '-XX:-UsePerfData',
          '-Dfile.encoding=UTF-8',
          '-Djava.io.tmpdir=.',
          '-Duser.home=.',
          '--module',
          module,
          ...args
        ],
        runInShell: false,
        workingDirectory: work.path,
        includeParentEnvironment: false,
        environment: {
          if (Platform.isWindows && Platform.environment['SystemRoot'] != null)
            'SystemRoot': Platform.environment['SystemRoot']!,
          if (Platform.isLinux) 'LANG': 'C.UTF-8',
        });
    _active = child;
    if (_cancel.isCompleted) _stop(child);
    final diagnostic = BytesBuilder();
    final drain = Future.wait<void>([
      child.stdout.drain<void>(),
      child.stderr.forEach((chunk) {
        final left = 4096 - diagnostic.length;
        if (left > 0) {
          diagnostic.add(chunk.length > left ? chunk.sublist(0, left) : chunk);
        }
      })
    ]);
    var timedOut = false;
    final deadline = Timer(Duration(seconds: compile ? 90 : 30), () {
      timedOut = true;
      _stop(child);
    });
    try {
      await child.stdin.close();
      final code = await child.exitCode;
      _active = null;
      deadline.cancel();
      await drain;
      _check();
      if (timedOut) throw const FormatException('本机构建超时，请检查 JDK 和项目规模。');
      if (code != 0) {
        if (!compile) {
          throw const FormatException('JAR 打包失败，请检查磁盘空间和本机 JDK 的打包模块。');
        }
        final hint = _hint(
            utf8.decode(diagnostic.takeBytes(), allowMalformed: true), sources);
        throw FormatException('Java 编译失败。$hint 请检查源码、依赖和目标版本。');
      }
    } finally {
      deadline.cancel();
      if (_active != null) {
        _stop(child);
        await child.exitCode;
        _active = null;
      }
    }
  }

  Future<void> _limitOutput(Directory classes) async {
    const err = FormatException('编译结果不符合要求，请检查类数量、名称和总大小。');
    var entries = 0, count = 0, size = 0;
    await for (final item
        in classes.list(recursive: true, followLinks: false)) {
      _check();
      if (++entries > 8192) throw err;
      if (item is Directory) continue;
      if (item is! File || !item.path.endsWith('.class')) throw err;
      size += await item.length();
      if (++count > 4096 || size > _maxBytes) throw err;
    }
    if (count == 0) throw err;
  }

  Future<JavaArtifact> build(
      {required JavaSources sources,
      required JavaToolchain toolchain,
      required String mainClass,
      required int release,
      void Function(JavaBuildPhase)? progress}) async {
    if (_used) throw const FormatException('请重新确认构建计划。');
    _used = true;
    _check();
    if (!toolchain.targets.contains(release) ||
        !candidates(sources).contains(mainClass) ||
        !RegExp(r'^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*$')
            .hasMatch(mainClass)) {
      throw const FormatException('请选择与包目录一致的完整入口类名和支持的 Java 版本。');
    }
    Directory? work, result;
    try {
      progress?.call(JavaBuildPhase.staging);
      _check();
      work = privateWorkspace(Directory.systemTemp, 'releasedeck-compile-');
      if (_within(work.path, sources.root)) {
        throw const FormatException('不能将临时工作区包含在源码目录中。');
      }
      await sources.stage(Directory.fromUri(work.uri.resolve('sources')));
      _check();
      await Directory.fromUri(work.uri.resolve('empty')).create();
      final classes =
          await Directory.fromUri(work.uri.resolve('classes')).create();
      // 用受约束的 ASCII 相对路径生成参数文件，避免 Windows 命令行长度限制。
      final paths = sources.paths;
      if (paths.any((name) =>
          !RegExp(r'^(?:[A-Za-z_][A-Za-z0-9_]*/)*[A-Za-z_][A-Za-z0-9_]*\.java$')
              .hasMatch(name))) {
        throw const FormatException('源码路径不适合离线编译。');
      }
      await File.fromUri(work.uri.resolve('inputs.txt')).writeAsString(
          paths.map((name) => 'sources/$name\n').join(),
          flush: true);
      progress?.call(JavaBuildPhase.compiling);
      await _run(
          sources,
          toolchain,
          work,
          'jdk.compiler/com.sun.tools.javac.Main',
          [
            '-proc:none',
            '-implicit:none',
            '--release',
            '$release',
            '-classpath',
            'empty',
            '-sourcepath',
            'empty',
            '-encoding',
            'UTF-8',
            '-g:none',
            '-XDrawDiagnostics',
            '-Xmaxerrs',
            '1',
            '-d',
            'classes',
            '@inputs.txt'
          ],
          compile: true);
      await _limitOutput(classes);
      _check();
      progress?.call(JavaBuildPhase.packaging);
      await _run(
          sources,
          toolchain,
          work,
          'jdk.jartool/sun.tools.jar.Main',
          [
            '--create',
            '--file',
            'app.jar',
            '--date=2000-01-01T00:00:00Z',
            '--main-class',
            mainClass,
            '-C',
            'classes',
            '.'
          ],
          compile: false);
      _check();
      progress?.call(JavaBuildPhase.verifying);
      _check();
      result = privateWorkspace(Directory.systemTemp, 'releasedeck-jar-');
      final file = await File.fromUri(work.uri.resolve('app.jar'))
          .rename(File.fromUri(result.uri.resolve('app.jar')).path);
      final size = await file.length();
      final ({String sha256, int classes}) verified;
      try {
        verified = await ReleaseCore.instance.verifyJar(file, size,
            mainClass: mainClass, release: release, cancel: _cancel.future);
      } on FormatException {
        _check();
        throw const FormatException(
            'JAR 校验未通过。请核对入口类、public static void main(String[])、字节码版本及随包核心。');
      }
      _check();
      await _remove(work);
      work = null;
      _check();
      final artifact = JavaArtifact._(
          result, file, verified.sha256, verified.classes, release, mainClass);
      result = null;
      return artifact;
    } on FormatException catch (e) {
      _check();
      if (e.source == null) rethrow;
      throw const FormatException('源码或构建结果格式不正确。');
    } catch (_) {
      _check();
      throw const FormatException('本机构建失败，请检查 JDK、临时目录权限和磁盘空间。');
    } finally {
      try {
        if (result != null) await _remove(result);
      } finally {
        if (work != null) await _remove(work);
      }
    }
  }
}
