import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'transport_failure.dart';

/// 发布完整下载时必须使用操作系统的“不替换”原语，不能以 exists + rename 代替。
/// POSIX 先原子建立同盘硬链接；Windows MoveFileW 本身拒绝已存在的目标。
void publishReceivedFile(File part, File destination) {
  if (part.path.contains('\u0000') ||
      destination.path.contains('\u0000') ||
      FileSystemEntity.typeSync(part.path, followLinks: false) !=
          FileSystemEntityType.file) {
    throw const TransportFailure('只能保存普通暂存文件，路径不能含空字符。');
  }
  if (Platform.isWindows) {
    final library = DynamicLibrary.open('kernel32.dll');
    final allocate = library.lookupFunction<
        Pointer<Void> Function(Uint32, IntPtr),
        Pointer<Void> Function(int, int)>('LocalAlloc');
    final free = library.lookupFunction<Pointer<Void> Function(Pointer<Void>),
        Pointer<Void> Function(Pointer<Void>)>('LocalFree');
    final move = library.lookupFunction<
        Int32 Function(Pointer<Uint16>, Pointer<Uint16>),
        int Function(Pointer<Uint16>, Pointer<Uint16>)>('MoveFileW');
    Pointer<Uint16> string(String value) {
      final units = value.codeUnits;
      final pointer = allocate(0, (units.length + 1) * 2).cast<Uint16>();
      if (pointer.address == 0) throw const TransportFailure('无法分配文件路径内存。');
      pointer.asTypedList(units.length + 1).setAll(0, [...units, 0]);
      return pointer;
    }

    final source = string(part.absolute.path);
    Pointer<Uint16>? target;
    try {
      target = string(destination.absolute.path);
      if (move(source, target) == 0) {
        throw const TransportFailure('无法安全保存下载；目标可能已存在，请更换文件名或目录。');
      }
    } finally {
      free(source.cast());
      if (target != null) free(target.cast());
    }
  } else if (Platform.isLinux ||
      Platform.isMacOS ||
      Platform.isAndroid ||
      Platform.isIOS) {
    final library = DynamicLibrary.process();
    final allocate = library.lookupFunction<Pointer<Void> Function(IntPtr),
        Pointer<Void> Function(int)>('malloc');
    final free = library.lookupFunction<Void Function(Pointer<Void>),
        void Function(Pointer<Void>)>('free');
    final chmod = library.lookupFunction<Int32 Function(Pointer<Uint8>, Uint32),
        int Function(Pointer<Uint8>, int)>('chmod');
    final link = library.lookupFunction<
        Int32 Function(Pointer<Uint8>, Pointer<Uint8>),
        int Function(Pointer<Uint8>, Pointer<Uint8>)>('link');
    Pointer<Uint8> string(String value) {
      final bytes = utf8.encode(value);
      final pointer = allocate(bytes.length + 1).cast<Uint8>();
      if (pointer.address == 0) throw const TransportFailure('无法分配文件路径内存。');
      pointer.asTypedList(bytes.length + 1).setAll(0, [...bytes, 0]);
      return pointer;
    }

    final source = string(part.absolute.path);
    Pointer<Uint8>? target;
    try {
      target = string(destination.absolute.path);
      if (chmod(source, 0x180) != 0) {
        throw const TransportFailure('无法保护下载文件权限，已停止保存。');
      }
      if (link(source, target) != 0) {
        throw const TransportFailure('无法安全保存下载；目标可能已存在或目录不支持安全落盘，请更换本机目录或文件名。');
      }
    } finally {
      free(source.cast());
      if (target != null) free(target.cast());
    }
  } else {
    throw const TransportFailure('此平台暂不支持安全完成文件下载。');
  }
}
