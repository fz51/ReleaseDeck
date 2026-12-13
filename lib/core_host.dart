import 'dart:ffi';
import 'dart:io';

// 两种通信都只绑定同一个随包核心。测试夹具只能由非产品 flutter_tester 使用。
abstract final class CoreHost {
  static bool get tester =>
      !const bool.fromEnvironment('dart.vm.product') &&
      const ['flutter_tester', 'flutter_tester.exe']
          .contains(File(Platform.resolvedExecutable).uri.pathSegments.last);
  static bool get embedded =>
      !tester && (Platform.isAndroid || Platform.isIOS || Platform.isMacOS);
  static File _file(String name) => tester
      ? File('.dart_tool/rd-test-core/$name').absolute
      : File.fromUri(
          File(Platform.resolvedExecutable).parent.uri.resolve(name));

  static Future<Process> start(
      {bool direct = false, void Function()? beforeStart}) async {
    final binary =
        _file(Platform.isWindows ? 'ReleaseDeckCore.exe' : 'ReleaseDeckCore');
    // 只对固定的随包程序做一次本地 lstat，不解析链接，不接受外部工具路径。
    if (await FileSystemEntity.type(binary.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FormatException('本地核心不可用，请检查应用是否完整安装。');
    }
    beforeStart?.call();
    return Process.start(binary.path, direct ? const ['--direct-v1'] : const [],
        workingDirectory: binary.parent.path,
        runInShell: false,
        includeParentEnvironment: false,
        environment: {
          if (Platform.isWindows && Platform.environment['SystemRoot'] != null)
            'SystemRoot': Platform.environment['SystemRoot']!,
        });
  }

  static DynamicLibrary open() {
    if (tester) {
      final file = _file(Platform.isWindows
          ? 'ReleaseDeckCore.dll'
          : Platform.isMacOS
              ? 'libReleaseDeckCore.dylib'
              : 'libReleaseDeckCore.so');
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.file) throw const FormatException('测试库缺失');
      return DynamicLibrary.open(file.path);
    }
    if (Platform.isAndroid) return DynamicLibrary.open('libReleaseDeckCore.so');
    if (Platform.isIOS || Platform.isMacOS) return DynamicLibrary.process();
    throw const FormatException('平台不支持内嵌核心');
  }
}
