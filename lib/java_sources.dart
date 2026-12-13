import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';

const _maxFiles = 512, _maxDirectories = 256, _maxDepth = 12;
const _maxFileBytes = 2 * 1024 * 1024, _maxBytes = 16 * 1024 * 1024;
const _block = 64 * 1024;
const _changed = '源码在扫描后发生变化，请停止编辑后重新扫描。';
final _simple = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
final _unsafe = RegExp(r'[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]', unicode: true);
final _device =
    RegExp(r'^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])$', caseSensitive: false);
final _knownSecret = RegExp(
    r'''-----BEGIN (?:[A-Z0-9]+ )?PRIVATE KEY(?: BLOCK)?-----|\b(?:AKIA|ASIA)[A-Z0-9]{16}\b|\bgh[pousr]_[A-Za-z0-9]{20,}|\bgithub_pat_[A-Za-z0-9_]{20,}|\bxox[baprs]-[A-Za-z0-9-]{16,}|\bAIza[A-Za-z0-9_-]{30,}|\b(?:Bearer|Basic)[ \t]{1,16}[A-Za-z0-9_+/=.-]{8,}|[a-z][a-z0-9+.-]{0,31}://[^\s/"'<>]{1,256}@''',
    caseSensitive: false);
final _assigned = RegExp(
    r'''\b([A-Za-z_][A-Za-z0-9_]{0,127})["']?[ \t\r\n]{0,64}[:=,][ \t\r\n]{0,64}["']([^"']{0,4096})["']''');
const _secretNames = {
  'password',
  'passwd',
  'pwd',
  'passphrase',
  'token',
  'accesstoken',
  'refreshtoken',
  'authtoken',
  'bearertoken',
  'idtoken',
  'secret',
  'clientsecret',
  'apikey',
  'secretkey',
  'privatekey',
  'credentials',
  'awssecretaccesskey',
  'awssessiontoken',
};
const _placeholders = {
  '',
  '***',
  'password',
  'token',
  'secret',
  'example',
  'changeme',
  'placeholder',
  'undefined',
  'redacted',
  'null',
  'true',
  'false',
};

void _require(bool value, String message) {
  if (!value) throw FormatException(message);
}

String _key(String path) => Platform.isWindows ? path.toLowerCase() : path;
String _join(String root, String relative) =>
    '$root${Platform.pathSeparator}${relative.replaceAll('/', Platform.pathSeparator)}';

// 逐级核对原路径，不先 resolve 最后一级来掩盖用户所选的链接。
String _directory(String input) {
  var dir = Directory(input).absolute;
  final raw = dir.path;
  final parts = raw.split(RegExp(r'[/\\]'));
  _require(
      raw.isNotEmpty &&
          utf8.decode(utf8.encode(raw)) == raw &&
          utf8.encode(raw).length <= 4096 &&
          !_unsafe.hasMatch(raw) &&
          !parts.any((part) => part == '.' || part == '..'),
      '目录路径不安全，请选择整理好的独立源码目录。');
  if (Platform.isWindows) {
    _require(
        RegExp(r'^[A-Za-z]:[\\/]').hasMatch(raw) &&
            !raw.substring(2).contains(':'),
        '不支持网络、设备或特殊磁盘路径。');
  } else {
    _require(!raw.contains('\\'), '目录路径不兼容，请选择普通源码目录。');
    final top = parts.where((part) => part.isNotEmpty).firstOrNull;
    _require(
        !const {
          'etc',
          'proc',
          'sys',
          'dev',
          'boot',
          'bin',
          'sbin',
          'lib',
          'lib64',
          'usr',
          'run'
        }.contains(top),
        '不能从系统目录读取源码。');
  }
  _require(
      !parts.any((part) =>
          const {
            '.git',
            '.hg',
            '.svn',
            '.ssh',
            '.aws',
            '.azure',
            '.kube',
            '.gnupg',
            '.config',
            '.gradle',
            'windows',
            'system32',
            'syswow64',
            'winnt',
            'program files',
            'program files (x86)',
            'programdata'
          }.contains(part.toLowerCase()) ||
          _device.hasMatch(part.split('.').first)),
      '目录经过系统、仓库元数据或敏感配置目录，请先整理源码。');
  while (dir.path.length > dir.parent.path.length &&
      dir.path.endsWith(Platform.pathSeparator)) {
    dir = Directory(dir.path.substring(0, dir.path.length - 1));
  }
  _require(
      dir.parent.path != dir.path &&
          !dir.uri.pathSegments
              .lastWhere((part) => part.isNotEmpty)
              .startsWith('.'),
      '请选择独立、非隐藏的源码或暂存目录。');
  var cursor = dir;
  while (true) {
    _require(
        FileSystemEntity.typeSync(cursor.path, followLinks: false) ==
            FileSystemEntityType.directory,
        '目录经过链接或不是实际目录，已停止。');
    final parent = cursor.parent;
    if (parent.path == cursor.path) break;
    cursor = parent;
  }
  _require(_key(dir.resolveSymbolicLinksSync()) == _key(dir.path), _changed);
  return dir.path;
}

class _Entry {
  _Entry(this.path, this.directory, FileStat stat, [this.sha = ''])
      : size = stat.size,
        mode = stat.mode,
        modified = stat.modified.microsecondsSinceEpoch,
        changed = stat.changed.microsecondsSinceEpoch;
  final String path, sha;
  final bool directory;
  final int size, mode, modified, changed;
  bool same(_Entry other) =>
      path == other.path &&
      directory == other.directory &&
      size == other.size &&
      mode == other.mode &&
      modified == other.modified &&
      changed == other.changed &&
      sha == other.sha;
}

class _HashSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

bool _credentials(String text) {
  if (_knownSecret.hasMatch(text)) return true;
  for (final match in _assigned.allMatches(text)) {
    final name = match[1]!.toLowerCase().replaceAll('_', '');
    if (!_secretNames.any((suffix) => name.endsWith(suffix))) continue;
    if (!_placeholders.contains(match[2]!.trim().toLowerCase())) return true;
  }
  return false;
}

void _publicUtf8(Uint8List data) {
  _require(
      !(data.length >= 3 && data[0] == 239 && data[1] == 187 && data[2] == 191),
      '源码必须使用无 BOM 的 UTF-8 编码。');
  final String text;
  try {
    text = utf8.decode(data, allowMalformed: false);
  } on FormatException {
    throw const FormatException('源码不是有效的 UTF-8 文本，请先转换编码。');
  }
  _require(!_unsafe.hasMatch(text.replaceAll(RegExp(r'[\t\r\n]'), '')),
      '源码包含控制或不可见字符，请先整理源码。');
  // Java 在词法分析前展开 Unicode 转义。这里只扩大常见秘密的检测面，
  // 不把此近似展开用于判断 Java 语法、包声明或类声明，避免误判正常源码。
  final expanded = text.replaceAllMapped(
      RegExp(r'\\u+[0-9a-fA-F]{4}'),
      (m) => String.fromCharCode(
          int.parse(m[0]!.substring(m[0]!.length - 4), radix: 16)));
  _require(
      !_credentials(text) &&
          !_credentials(expanded.replaceAll(r'\"', '"').replaceAll(r"\'", "'")),
      '源码含疑似凭据或私钥，请先整理仅含可发布内容的源码目录。');
}

class _Read {
  _Read(this.entry, this.data);
  final _Entry entry;
  final Uint8List data;
}

_Read _read(String path, String relative) {
  _directory(File(path).parent.path);
  _require(
      FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.file,
      '源码包含链接或特殊文件，已停止。');
  final before = File(path).statSync();
  _require(before.size >= 0 && before.size <= _maxFileBytes,
      '单个 Java 源文件不得超过 2 MiB。');
  final input = File(path).openSync();
  final bytes = BytesBuilder(copy: false);
  final sink = _HashSink();
  final hash = sha256.startChunkedConversion(sink);
  try {
    _require(input.lengthSync() == before.size, _changed);
    var remaining = before.size;
    while (remaining > 0) {
      final data = input.readSync(min(_block, remaining));
      _require(data.isNotEmpty, _changed);
      hash.add(data);
      bytes.add(data);
      remaining -= data.length;
    }
    _require(input.readSync(1).isEmpty && input.lengthSync() == before.size,
        _changed);
    hash.close();
    _directory(File(path).parent.path);
    _require(
        FileSystemEntity.typeSync(path, followLinks: false) ==
                FileSystemEntityType.file &&
            _Entry(relative, false, before)
                .same(_Entry(relative, false, File(path).statSync())),
        _changed);
    final data = bytes.takeBytes();
    _publicUtf8(data);
    return _Read(_Entry(relative, false, before, sink.value.toString()), data);
  } finally {
    input.closeSync();
  }
}

Future<List<_Entry>> _tree(String root) async {
  _require(_directory(root) == root, _changed);
  final initial = _Entry('', true, Directory(root).statSync());
  final result = <_Entry>[initial];
  final folded = <String>{};
  var files = 0, directories = 0, bytes = 0;
  Future<void> walk(Directory parent, String prefix, int depth) async {
    await for (final entity in parent.list(followLinks: false)) {
      final name = entity.uri.pathSegments.lastWhere((part) => part.isNotEmpty);
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      _require(
          type == FileSystemEntityType.directory ||
              type == FileSystemEntityType.file,
          '源码目录包含链接或特殊文件，请先整理。');
      final isDirectory = type == FileSystemEntityType.directory;
      final stem = !isDirectory && name.endsWith('.java')
          ? name.substring(0, name.length - 5)
          : name;
      _require(
          _simple.hasMatch(stem) &&
              !_device.hasMatch(stem) &&
              (isDirectory || name == '$stem.java'),
          '只接受使用简单 ASCII 包目录和类文件名的纯 Java 源码根。');
      final relative = prefix.isEmpty ? name : '$prefix/$name';
      _require(depth <= _maxDepth && utf8.encode(relative).length <= 180,
          '源码目录层级或相对路径过长，请先整理。');
      _require(folded.add(relative.toLowerCase()), '源码目录存在重复或大小写冲突。');
      final before = _Entry(relative, isDirectory, entity.statSync());
      if (isDirectory) {
        _require(++directories <= _maxDirectories, '源码包目录不得超过 256 个。');
        result.add(before);
        await walk(Directory(entity.path), relative, depth + 1);
        _require(
            before.same(_Entry(relative, true, entity.statSync())) &&
                FileSystemEntity.typeSync(entity.path, followLinks: false) ==
                    FileSystemEntityType.directory,
            _changed);
      } else {
        _require(++files <= _maxFiles, 'Java 源文件不得超过 512 个。');
        bytes += before.size;
        _require(
            before.size >= 0 && bytes <= _maxBytes, 'Java 源码总大小不得超过 16 MiB。');
        final read = _read(entity.path, relative);
        _require(
            before.same(_Entry(relative, false, entity.statSync())), _changed);
        result.add(read.entry);
      }
    }
  }

  await walk(Directory(root), '', 1);
  _require(files > 0, '目录没有 Java 源文件，请选择独立源码根。');
  _require(
      initial.same(_Entry('', true, Directory(root).statSync())), _changed);
  result.sort((a, b) => a.path.compareTo(b.path));
  return result;
}

void _same(List<_Entry> expected, List<_Entry> actual) {
  _require(
      expected.length == actual.length &&
          List.generate(expected.length, (i) => i)
              .every((i) => expected[i].same(actual[i])),
      _changed);
}

String _digest(List<_Entry> entries) => sha256
    .convert(utf8.encode(jsonEncode([
      'ReleaseDeck/java-sources/v1',
      [
        for (final entry in entries.where((e) => !e.directory))
          [entry.path, entry.sha]
      ],
    ])))
    .toString();

// Dart Directory.create 遇到已存在目录也会成功。原生 mkdir 保证这一次
// 只能认领不存在的目录，不把其他调用创建的 sources 当成自己的输出。
void _mkdir(String path) {
  using((arena) {
    final int result;
    if (Platform.isWindows) {
      final create = DynamicLibrary.open('kernel32.dll').lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Void>),
          int Function(Pointer<Utf16>, Pointer<Void>)>('CreateDirectoryW');
      result =
          create(path.toNativeUtf16(allocator: arena), nullptr) != 0 ? 0 : -1;
    } else {
      final create = DynamicLibrary.process().lookupFunction<
          Int32 Function(Pointer<Utf8>, Uint32),
          int Function(Pointer<Utf8>, int)>('mkdir');
      result = create(path.toNativeUtf8(allocator: arena), 0x1c0);
    }
    _require(result == 0, '源码暂存目录已存在或无法排他创建，请使用新的私有工作区。');
  });
  _require(
      FileSystemEntity.typeSync(path, followLinks: false) ==
              FileSystemEntityType.directory &&
          (Platform.isWindows ||
              Directory(path).statSync().mode & 0x1ff == 0x1c0),
      '源码暂存目录不是安全的私有目录。');
}

Future<void> _stage(
    String source, List<_Entry> expected, String destination) async {
  var target = Directory(destination).absolute;
  while (target.path.length > target.parent.path.length &&
      target.path.endsWith(Platform.pathSeparator)) {
    target = Directory(target.path.substring(0, target.path.length - 1));
  }
  _require(
      target.uri.pathSegments.lastWhere((part) => part.isNotEmpty) == 'sources',
      '源码只能暂存到新工作区的 sources 子目录。');
  final parent = _directory(target.parent.path);
  final root = _directory(source);
  _require(
      root == source &&
          _key(parent) != _key(source) &&
          !_key(parent).startsWith('${_key(source)}${Platform.pathSeparator}'),
      '源码暂存目录必须位于原源码目录之外。');
  _require(
      Platform.isWindows || Directory(parent).statSync().mode & 0x1ff == 0x1c0,
      '请使用应用创建的私有暂存工作区。');
  _require(
      FileSystemEntity.typeSync(target.path, followLinks: false) ==
          FileSystemEntityType.notFound,
      '源码暂存路径已经存在，禁止覆盖。');
  _same(expected, await _tree(source));
  _require(
      _directory(parent) == parent &&
          (Platform.isWindows ||
              Directory(parent).statSync().mode & 0x1ff == 0x1c0),
      _changed);
  _mkdir(target.path);
  // 失败时不递归清理不确定的路径。调用方只在 stage 成功后启动编译，
  // 并在 finally 中清理自己创建的完整私有工作区。
  for (final entry in expected.where((e) => e.path.isNotEmpty)) {
    _require(_directory(target.path) == target.path, _changed);
    final path = _join(target.path, entry.path);
    if (entry.directory) {
      _directory(Directory(path).parent.path);
      _mkdir(path);
    } else {
      final data = _read(_join(source, entry.path), entry.path);
      _require(entry.same(data.entry), _changed);
      _directory(File(path).parent.path);
      final outputFile = File(path)..createSync(exclusive: true);
      final output = outputFile.openSync(mode: FileMode.writeOnly);
      try {
        for (var at = 0; at < data.data.length; at += _block) {
          output.writeFromSync(
              data.data, at, min(at + _block, data.data.length));
        }
        output.flushSync();
      } finally {
        output.closeSync();
      }
    }
  }
  _same(expected, await _tree(source));
  final copied = await _tree(target.path);
  _require(
      copied.length == expected.length &&
          List.generate(expected.length, (i) => i).every((i) =>
              copied[i].path == expected[i].path &&
              copied[i].directory == expected[i].directory) &&
          _digest(copied) == _digest(expected) &&
          _directory(parent) == parent &&
          _directory(target.path) == target.path &&
          (Platform.isWindows ||
              Directory(parent).statSync().mode & 0x1ff == 0x1c0 &&
                  copied
                      .where((entry) => entry.directory)
                      .every((entry) => entry.mode & 0x1ff == 0x1c0)),
      '源码暂存内容无法核实，已停止编译。');
}

/// 本机纯 Java 源码的只读快照；不执行命令、不写日志、不加载源码。
/// 常见秘密检测不能保证识别所有编码或自定义凭据，仍须人工复核。
/// 与静态目录构建相同，Dart I/O 无 openat/O_NOFOLLOW：前后完整复核
/// 用于检测意外并发编辑，不能抵御同账号恶意瞬时替换后还原路径。
final class JavaSources {
  JavaSources._(this.root, this._entries)
      : paths = List.unmodifiable(
            _entries.where((e) => !e.directory).map((e) => e.path)),
        bytes = _entries
            .where((e) => !e.directory)
            .fold(0, (sum, e) => sum + e.size),
        digest = _digest(_entries);
  final List<_Entry> _entries;
  final List<String> paths;
  final int bytes;
  final String digest;
  final String root;

  static Future<JavaSources> scan(Directory source) async {
    final path = source.absolute.path;
    return Isolate.run(() async {
      try {
        final root = _directory(path);
        final entries = await _tree(root);
        _same(entries, await _tree(root));
        return JavaSources._(root, List.unmodifiable(entries));
      } on FormatException catch (error) {
        if (error.source == null) rethrow;
        throw const FormatException('无法检查源码文本，请先整理源码。');
      } catch (_) {
        throw const FormatException('无法检查源码目录，请核对文件、权限和编码。');
      }
    });
  }

  Future<void> stage(Directory destination) async {
    final path = destination.absolute.path, source = root, entries = _entries;
    await Isolate.run(() async {
      try {
        await _stage(source, entries, path);
      } on FormatException catch (error) {
        if (error.source == null) rethrow;
        throw const FormatException('无法核实源码暂存内容，已停止编译。');
      } catch (_) {
        throw const FormatException('无法暂存源码，请检查文件和私有工作区。');
      }
    });
  }
}
