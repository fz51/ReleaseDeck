import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'private_workspace.dart';

const _maxEntries = 20000, _maxBytes = 2 * 1024 * 1024 * 1024;
const _blockSize = 64 * 1024;
final _unsafe = RegExp(r'[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]', unicode: true);
final _reserved = RegExp(
    r'^(CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³])$',
    caseSensitive: false);
final _keyName = RegExp(
    r'(?:^|[._-])(?:secrets?|credentials?|passwords?|tokens?|private[_-]?key|access[_-]?token|api[_-]?key)(?:[._-]|$)',
    caseSensitive: false);
final _secret = RegExp(
    r'''-----BEGIN (?:[A-Z0-9]+ )?PRIVATE KEY(?: BLOCK)?-----|\b(?:AKIA|ASIA)[A-Z0-9]{16}\b|\bgh[pousr]_[A-Za-z0-9]{20,}|\bgithub_pat_[A-Za-z0-9_]{20,}|\b(?:Bearer|Basic)[ \t]{1,16}[A-Za-z0-9_+/=.-]{8,}|[a-z][a-z0-9+.-]{0,31}://[^\s/"'<>]{1,256}@''',
    caseSensitive: false);
final _credential = RegExp(
    r'''(?:^|[^A-Za-z0-9_])(?:password|passwd|passphrase|token|secret|(?:access|refresh|auth)[_-]?token|client[_-]?secret|(?:api|secret)[_-]?key|aws_secret_access_key)["']?[ \t]{0,16}[:=][ \t]{0,16}["']([A-Za-z0-9_+/=.-]{4,512})["']''',
    caseSensitive: false);

final _plainCredential = RegExp(
    r'^[ \t]{0,16}(?:export[ \t]{1,16})?(?:password|passwd|passphrase|token|secret|(?:access|refresh|auth)[_-]?token|client[_-]?secret|(?:api|secret)[_-]?key|aws_secret_access_key)[ \t]{0,16}[:=][ \t]{0,16}([A-Za-z0-9_+/=.-]{4,512})[ \t]*(?:[;#][^\r\n]*)?$',
    multiLine: true,
    caseSensitive: false);

void _require(bool condition, String reason) {
  if (!condition) throw FormatException(reason);
}

String _name(FileSystemEntity entity) =>
    entity.uri.pathSegments.lastWhere((part) => part.isNotEmpty);

void _validName(String name) {
  _require(
      name.isNotEmpty &&
          name != '.' &&
          name != '..' &&
          name.trim() == name &&
          !name.endsWith('.') &&
          utf8.decode(utf8.encode(name)) == name &&
          utf8.encode(name).length <= 255 &&
          !_unsafe.hasMatch(name) &&
          !RegExp(r'[/\\:*?"<>|]').hasMatch(name) &&
          !_reserved.hasMatch(name.split('.').first.trimRight()),
      '目录含不安全或不兼容的文件名，请先整理发布目录。');
  final lower = name.toLowerCase();
  _require(
      !name.startsWith('.') &&
          !_keyName.hasMatch(name) &&
          !const {'id_rsa', 'id_dsa', 'id_ecdsa', 'id_ed25519', 'keystore'}
              .contains(lower) &&
          !const ['.pem', '.key', '.p12', '.pfx', '.jks', '.keystore', '.pub']
              .any(lower.endsWith),
      '目录含隐藏文件或疑似密钥，请先整理只含公开文件的发布目录。');
}

String _pathKey(String path) => Platform.isWindows ? path.toLowerCase() : path;

String _directory(String path) {
  var directory = Directory(path).absolute;
  _require(!directory.uri.pathSegments.any((s) => s == '.' || s == '..'),
      '目录不能包含路径跳转。');
  while (directory.path.length > directory.parent.path.length &&
      directory.path.endsWith(Platform.pathSeparator)) {
    directory =
        Directory(directory.path.substring(0, directory.path.length - 1));
  }
  final root = directory.path;
  var current = directory;
  while (true) {
    _require(
        FileSystemEntity.typeSync(current.path, followLinks: false) ==
            FileSystemEntityType.directory,
        '目录经过链接或不是实际目录，已停止。');
    final parent = current.parent;
    if (parent.path == current.path) break;
    current = parent;
  }
  _require(_pathKey(directory.resolveSymbolicLinksSync()) == _pathKey(root),
      '目录解析结果发生变化，已停止。');
  return root;
}

class _Entry {
  _Entry(this.path, this.directory, FileStat stat,
      {this.digest = '', this.crc = 0})
      : size = stat.size,
        modified = stat.modified.microsecondsSinceEpoch,
        changed = stat.changed.microsecondsSinceEpoch,
        mode = stat.mode;
  final String path, digest;
  final bool directory;
  final int size, modified, changed, mode, crc;
  bool matches(_Entry other, {bool contents = true}) =>
      path == other.path &&
      directory == other.directory &&
      size == other.size &&
      modified == other.modified &&
      changed == other.changed &&
      mode == other.mode &&
      (!contents || digest == other.digest && crc == other.crc);
}

class _HashSink implements Sink<Digest> {
  Digest? digest;
  @override
  void add(Digest data) => digest = data;
  @override
  void close() {}
}

final _crcTable = List<int>.generate(256, (index) {
  var value = index;
  for (var bit = 0; bit < 8; bit++) {
    value = value & 1 == 0 ? value >>> 1 : 0xedb88320 ^ (value >>> 1);
  }
  return value;
}, growable: false);

bool _credentials(String text) {
  if (_secret.hasMatch(text)) return true;
  for (final candidate in [
    ..._credential.allMatches(text),
    ..._plainCredential.allMatches(text)
  ]) {
    final value = candidate[1]!.toLowerCase();
    if (!const {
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
      'false'
    }.contains(value)) return true;
  }
  return false;
}

_Entry _readFile(String path, String relative, {RandomAccessFile? output}) {
  _require(
      FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.file,
      '文件经过链接或包含特殊文件，请先整理发布目录。');
  final before = File(path).statSync();
  _require(before.size >= 0 && before.size <= _maxBytes, '单个文件超过 2 GiB，已停止构建。');
  final input = File(path).openSync();
  final sink = _HashSink();
  final hash = sha256.startChunkedConversion(sink);
  var crc = 0xffffffff, remaining = before.size;
  var tail = '';
  try {
    _require(input.lengthSync() == before.size, '扫描期间文件发生变化，请重新扫描。');
    while (remaining > 0) {
      final data = input.readSync(min(_blockSize, remaining));
      _require(data.isNotEmpty, '扫描期间文件被截断，请重新扫描。');
      hash.add(data);
      for (final byte in data) {
        crc = _crcTable[(crc ^ byte) & 255] ^ (crc >>> 8);
      }
      final text = tail + latin1.decode(data);
      _require(!_credentials(text), '文件含疑似凭据或私钥，请先整理只含公开文件的发布目录。');
      tail = text.substring(max(0, text.length - 2048));
      output?.writeFromSync(data);
      remaining -= data.length;
    }
    hash.close();
    _require(
        input.lengthSync() == before.size &&
            FileSystemEntity.typeSync(path, followLinks: false) ==
                FileSystemEntityType.file &&
            _Entry(relative, false, before).matches(
                _Entry(relative, false, File(path).statSync()),
                contents: false),
        '扫描期间文件发生变化，请重新扫描。');
    return _Entry(relative, false, before,
        digest: sink.digest.toString(), crc: (crc ^ 0xffffffff) & 0xffffffff);
  } finally {
    input.closeSync();
  }
}

Future<List<_Entry>> _tree(String source, {bool contents = true}) async {
  _require(_directory(source) == source, '源目录发生变化，请重新扫描。');
  final rootStat = Directory(source).statSync();
  final result = <_Entry>[_Entry('', true, rootStat)];
  final folded = <String>{};
  var bytes = 0, zipBytes = 22;
  Future<void> walk(Directory directory, String prefix, int depth) async {
    await for (final entity in directory.list(followLinks: false)) {
      _require(result.length <= _maxEntries, '目录超过 20000 个条目，已停止构建。');
      _require(depth <= 64, '目录层级超过 64 层，已停止构建。');
      final name = _name(entity);
      _validName(name);
      final relative = prefix.isEmpty ? name : '$prefix/$name';
      _require(
          utf8.encode(relative).length <= 4096 &&
              folded.add(relative.toLowerCase()),
          '目录存在大小写冲突或路径过长，请先整理发布目录。');
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      _require(
          type == FileSystemEntityType.directory ||
              type == FileSystemEntityType.file,
          '目录包含链接或特殊文件，请先整理发布目录。');
      final before = entity.statSync();
      final isDirectory = type == FileSystemEntityType.directory;
      if (!isDirectory) bytes += before.size;
      final nameBytes = utf8.encode(relative).length + (isDirectory ? 1 : 0);
      zipBytes += 76 + 2 * nameBytes + (isDirectory ? 0 : before.size);
      // 在打开大文件前先核对累计量，不能为超限目录额外读取整件制品。
      _require(before.size >= 0 && bytes <= _maxBytes && zipBytes <= _maxBytes,
          '目录内容或生成 ZIP 超过 2 GiB，已停止构建。');
      final entry = !isDirectory && contents
          ? _readFile(entity.path, relative)
          : _Entry(relative, isDirectory, before);
      _require(
          _Entry(relative, isDirectory, before).matches(entry, contents: false),
          '扫描期间条目发生变化，请重新扫描。');
      result.add(entry);
      if (isDirectory) {
        await walk(Directory(entity.path), relative, depth + 1);
        _require(entry.matches(_Entry(relative, true, entity.statSync())),
            '扫描期间目录发生变化，请重新扫描。');
      }
    }
  }

  await walk(Directory(source), '', 1);
  _require(result.any((entry) => !entry.directory), '目录没有可发布的普通文件。');
  _require(result.first.matches(_Entry('', true, Directory(source).statSync())),
      '扫描期间目录发生变化，请重新扫描。');
  result.sort((a, b) => a.path.compareTo(b.path));
  return result;
}

void _same(List<_Entry> before, List<_Entry> after, {bool contents = true}) {
  _require(
      before.length == after.length &&
          List.generate(before.length, (i) => i)
              .every((i) => before[i].matches(after[i], contents: contents)),
      '扫描后文件已更改、增删或移动，请重新扫描并确认。');
}

Uint8List _header(int size) => Uint8List(size);
void _u16(Uint8List data, int offset, int value) =>
    ByteData.sublistView(data).setUint16(offset, value, Endian.little);
void _u32(Uint8List data, int offset, int value) =>
    ByteData.sublistView(data).setUint32(offset, value, Endian.little);

Future<String> _build(
    String source, List<_Entry> expected, String destination) async {
  final root = _directory(destination);
  final separator = Platform.pathSeparator;
  _require(
      _pathKey(root) != _pathKey(source) &&
          !_pathKey(root).startsWith('${_pathKey(source)}$separator'),
      '暂存目录必须位于源目录之外。');
  _require(
      (Platform.isWindows || Directory(root).statSync().mode & 63 == 0) &&
          await Directory(root).list(followLinks: false).isEmpty,
      '请使用全新、空的私有暂存目录。');
  _same(expected, await _tree(source, contents: false), contents: false);
  final zip = File('$root${separator}site.zip');
  var owned = false;
  RandomAccessFile? output;
  try {
    zip.createSync(exclusive: true);
    owned = true;
    output = zip.openSync(mode: FileMode.writeOnly);
    final central = <Uint8List>[];
    for (final entry in expected.where((e) => e.path.isNotEmpty)) {
      final name = utf8.encode('${entry.path}${entry.directory ? '/' : ''}');
      final size = entry.directory ? 0 : entry.size;
      final offset = output.positionSync();
      final local = _header(30);
      _u32(local, 0, 0x04034b50);
      _u16(local, 4, 20);
      _u16(local, 6, 0x800);
      _u16(local, 12, 33);
      _u32(local, 14, entry.crc);
      _u32(local, 18, size);
      _u32(local, 22, size);
      _u16(local, 26, name.length);
      output.writeFromSync(local);
      output.writeFromSync(name);
      if (!entry.directory) {
        final actual = _readFile(
            '$source$separator${entry.path.replaceAll('/', separator)}',
            entry.path,
            output: output);
        _require(entry.matches(actual), '扫描后文件内容已改变，请重新扫描。');
      }
      final record = _header(46 + name.length);
      _u32(record, 0, 0x02014b50);
      _u16(record, 4, 0x314);
      _u16(record, 6, 20);
      _u16(record, 8, 0x800);
      _u16(record, 14, 33);
      _u32(record, 16, entry.crc);
      _u32(record, 20, size);
      _u32(record, 24, size);
      _u16(record, 28, name.length);
      _u32(record, 38, entry.directory ? (0x41ed << 16) | 16 : 0x81a4 << 16);
      _u32(record, 42, offset);
      record.setRange(46, record.length, name);
      central.add(record);
    }
    final start = output.positionSync();
    for (final record in central) {
      output.writeFromSync(record);
    }
    final end = _header(22);
    _u32(end, 0, 0x06054b50);
    _u16(end, 8, central.length);
    _u16(end, 10, central.length);
    _u32(end, 12, output.positionSync() - start);
    _u32(end, 16, start);
    output.writeFromSync(end);
    output.flushSync();
    output.closeSync();
    output = null;
    _same(expected, await _tree(source));
    _require(
        _directory(root) == root &&
            FileSystemEntity.typeSync(zip.path, followLinks: false) ==
                FileSystemEntityType.file &&
            zip.lengthSync() <= _maxBytes,
        '构建暂存内容发生变化，已停止。');
    return zip.path;
  } catch (_) {
    output?.closeSync();
    if (owned) {
      // 仅删除本次创建的文件，不清空调用方目录，不跟随被替换的链接。
      try {
        if (_directory(root) == root &&
            FileSystemEntity.typeSync(zip.path, followLinks: false) ==
                FileSystemEntityType.file) {
          zip.deleteSync();
        }
      } catch (_) {}
    }
    rethrow;
  }
}

/// 检查用户整理好的公开网站输出目录；秘密检测只识别常见形态，仍需人工审阅。
/// 每个大文件分块校验，目录扫描和 ZIP 构建均在独立 isolate 中执行。
/// 标准 Dart I/O 没有 openat/O_NOFOLLOW；应停止其他写入，不能抵御同账号恶意并发替换。
final class StaticSite {
  StaticSite._(this._source, this._entries)
      : paths = List.unmodifiable(
            _entries.where((e) => !e.directory).map((e) => e.path)),
        bytes = _entries
            .where((e) => !e.directory)
            .fold(0, (sum, e) => sum + e.size);
  final String _source;
  final List<_Entry> _entries;
  final List<String> paths;
  final int bytes;

  /// 系统临时目录的默认 umask 未必私有；空目录保护成功后才能写入制品。
  static Future<Directory> createWorkspace() async {
    final created = privateWorkspace(Directory.systemTemp, 'releasedeck-site-');
    try {
      final path = _directory(created.path);
      _require(await Directory(path).list(followLinks: false).isEmpty,
          '静态制品暂存目录不安全，已停止。');
      return Directory(path);
    } catch (_) {
      try {
        await created.delete();
      } catch (_) {}
      throw const FormatException('无法创建私有暂存目录，请检查本机临时目录权限。');
    }
  }

  static Future<StaticSite> scan(Directory directory) async {
    final path = directory.absolute.path;
    return Isolate.run(() async {
      try {
        final root = _directory(path);
        final entries = await _tree(root);
        _same(entries, await _tree(root, contents: false), contents: false);
        return StaticSite._(root, entries);
      } on FormatException {
        rethrow;
      } catch (_) {
        throw const FormatException('无法检查目录，请先整理发布目录并检查访问权限。');
      }
    });
  }

  Future<File> build(Directory privateTempDir) async {
    final destination = privateTempDir.absolute.path;
    final source = _source, entries = _entries;
    final path = await Isolate.run(() async {
      try {
        return await _build(source, entries, destination);
      } on FormatException {
        rethrow;
      } catch (_) {
        throw const FormatException('无法生成静态制品，请检查源文件与私有暂存目录。');
      }
    });
    return File(path);
  }
}
