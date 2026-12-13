import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

/// 仅创建全新目录。不会修改旧目录或用户选择的父目录的权限。
/// Windows 使用父目录继承的 ACL；POSIX 必须在写入前验证 0700。
Directory privateWorkspace(Directory parent, String prefix) {
  const failure = FileSystemException('无法创建私有暂存目录，请检查磁盘、目录权限和文件系统。');
  if (!RegExp(r'^[.a-zA-Z0-9_-]+-$').hasMatch(prefix) ||
      parent.path.contains('\u0000')) {
    throw failure;
  }
  if (Platform.isWindows) return parent.createTempSync(prefix);

  // Dart 部分运行时的 createTemp 会生成 0755。mkdtemp 在创建时即限制访问，
  // 也避免按路径对新目录 chmod 前的竞态。权限不足时拒绝继续写入。
  Directory? result;
  try {
    final library = DynamicLibrary.process();
    final allocate = library.lookupFunction<Pointer<Void> Function(IntPtr),
        Pointer<Void> Function(int)>('malloc');
    final free = library.lookupFunction<Void Function(Pointer<Void>),
        void Function(Pointer<Void>)>('free');
    final create = library.lookupFunction<
        Pointer<Uint8> Function(Pointer<Uint8>),
        Pointer<Uint8> Function(Pointer<Uint8>)>('mkdtemp');
    final dir = parent.absolute.path;
    final template =
        utf8.encode('$dir${dir.endsWith('/') ? '' : '/'}${prefix}XXXXXX');
    final pointer = allocate(template.length + 1).cast<Uint8>();
    if (pointer.address == 0) throw failure;
    try {
      final view = pointer.asTypedList(template.length + 1);
      view.setAll(0, template);
      view[template.length] = 0;
      if (create(pointer).address == 0) throw failure;
      result = Directory(utf8.decode(view.sublist(0, template.length)));
    } finally {
      free(pointer.cast());
    }
    if (FileSystemEntity.typeSync(result.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        result.statSync().mode & 0x1ff != 0x1c0) {
      throw failure;
    }
    return result;
  } catch (_) {
    try {
      result?.deleteSync();
    } on FileSystemException {
      // 仅清理自己创建的空目录，无法确认时保留。
    }
    throw failure;
  }
}
