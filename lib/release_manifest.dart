import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'clear_bytes.dart';
import 'core_engine.dart';
import 'direct_codec.dart' show CoreDigestSequence, CoreStreamDigest;
import 'file_publish.dart';
import 'private_workspace.dart';
import 'transport_failure.dart' show TransportFailure;

const _maxItems = 64;
const _maxItemBytes = 2 * 1024 * 1024 * 1024;
const _maxTotalBytes = 4 * _maxItemBytes;
const _maxHeaderBytes = 256 * 1024;

void _require(bool valid, String reason) {
  if (!valid) throw FormatException(reason);
}

void _keys(Map<String, dynamic> data, List<String> keys) {
  _require(data.length == keys.length && keys.every(data.containsKey),
      '清单字段缺失或包含未知字段');
}

// 清单只携带发布元数据。制品本身和说明由制作者负责检查，摘要不能替代来源认证。
void _text(String text, int max, String reason) {
  _require(
      text.length <= max &&
          text.trim() == text &&
          !RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]')
              .hasMatch(text) &&
          utf8.decode(utf8.encode(text)) == text,
      reason);
}

void _label(String name) {
  _text(name, 48, '项目或服务名无效');
  _require(name.isNotEmpty && !RegExp(r'[/\\]').hasMatch(name), '项目或服务名无效');
}

void _version(String version) {
  _require(
      RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$').hasMatch(version) &&
          !version.contains('..'),
      '版本号无效');
}

void _fileName(String name) {
  _text(name, 255, '制品文件名无效');
  final base = name.split('.').first.trimRight();
  _require(
      base.isNotEmpty &&
          !name.endsWith('.') &&
          utf8.encode(name).length <= 255 &&
          !RegExp(r'[/\\:*?"<>|]').hasMatch(name) &&
          !RegExp(r'^(CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³])$',
                  caseSensitive: false)
              .hasMatch(base),
      '制品必须使用可跨平台读取的单一文件名');
}

final class ReleaseItem {
  final String name, fileName, version, sha256, compatibility, template;
  final int size;
  final List<String> dependsOn;

  /// 空列表不限制升级来源。显式填写时仅允许逐字匹配的已安装版本。
  final List<String> allowedFrom;

  static List<String> _origins(List<String> values) {
    _require(values.length <= 16, '升级起点最多填写 16 个版本');
    final seen = <String>{};
    for (final value in values) {
      try {
        _version(value);
      } on FormatException {
        throw const FormatException('升级起点需填写完整版本号，不支持空项、通配符或范围');
      }
      _require(seen.add(value), '升级起点不能包含重复版本');
    }
    return List<String>.unmodifiable(values);
  }

  static List<String> parseAllowedFrom(String input) {
    if (input.trim().isEmpty) return const [];
    return _origins(input.split(RegExp('[,，]')).map((v) => v.trim()).toList());
  }

  ReleaseItem({
    required this.name,
    required this.fileName,
    required this.version,
    required this.sha256,
    required this.size,
    List<String> dependsOn = const [],
    List<String> allowedFrom = const [],
    this.compatibility = '',
    this.template = 'static',
  })  : allowedFrom = _origins(allowedFrom),
        dependsOn = List.unmodifiable(dependsOn) {
    _label(name);
    _fileName(fileName);
    _version(version);
    _require(RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256), '制品 SHA-256 无效');
    _require(size > 0 && size <= _maxItemBytes, '制品不能为空或超过 2 GiB');
    _require(
        RegExp(r'^[a-zA-Z][a-zA-Z0-9_-]{0,31}$').hasMatch(template), '模板类型无效');
    _text(compatibility, 256, '兼容说明限单行 256 个字符');
    _require(
        !RegExp(r':/|\\|(?:^|\s)~?/|\S+@\S+|PRIVATE KEY|(?:token|password|secret|authorization|api[_-]?key)\s*[:=]',
                caseSensitive: false)
            .hasMatch(compatibility),
        '兼容说明不能包含本机路径、连接地址或凭据');
    _require(dependsOn.length < _maxItems, '服务依赖过多');
    final names = <String>{name.toLowerCase()};
    for (final dependency in dependsOn) {
      _label(dependency);
      _require(names.add(dependency.toLowerCase()), '依赖不能重复或指向自身');
    }
  }

  static Future<ReleaseItem> fromFile(String name, String version, File file,
      {List<String> dependsOn = const [],
      List<String> allowedFrom = const [],
      String compatibility = '',
      String template = 'static'}) async {
    final fileName = file.uri.pathSegments.lastOrNull ?? '';
    _fileName(fileName);
    final deps = List<String>.of(dependsOn);
    final origins = _origins(allowedFrom);
    final (size, digest) = await _artifact(file);
    return ReleaseItem(
        name: name,
        fileName: fileName,
        version: version,
        sha256: digest,
        size: size,
        dependsOn: deps,
        allowedFrom: origins,
        compatibility: compatibility,
        template: template);
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'fileName': fileName,
        'version': version,
        'sha256': sha256,
        'size': size,
        'dependsOn': dependsOn,
        'compatibility': compatibility,
        'template': template,
        if (allowedFrom.isNotEmpty) 'allowedFrom': allowedFrom,
      };

  factory ReleaseItem.fromJson(Map<String, dynamic> data) {
    final restricted = data.containsKey('allowedFrom');
    final values = data['allowedFrom'];
    if (restricted &&
        (values is! List ||
            values.isEmpty ||
            values.length > 16 ||
            values.any((item) => item is! String))) {
      throw const FormatException('清单升级起点无效');
    }
    _keys(data, [
      'name',
      'fileName',
      'version',
      'sha256',
      'size',
      'dependsOn',
      'compatibility',
      'template',
      if (restricted) 'allowedFrom'
    ]);
    final deps = data['dependsOn'];
    if (data['name'] is! String ||
        data['fileName'] is! String ||
        data['version'] is! String ||
        data['sha256'] is! String ||
        data['size'] is! int ||
        data['compatibility'] is! String ||
        data['template'] is! String ||
        deps is! List ||
        deps.length >= _maxItems ||
        deps.any((item) => item is! String)) {
      throw const FormatException('清单制品字段类型错误');
    }
    return ReleaseItem(
        name: data['name'],
        fileName: data['fileName'],
        version: data['version'],
        sha256: data['sha256'],
        size: data['size'],
        dependsOn: deps.cast<String>(),
        allowedFrom: restricted ? (values as List).cast<String>() : const [],
        compatibility: data['compatibility'],
        template: data['template']);
  }
}

/// 兼容说明始终仅供人工确认。只有显式的 allowedFrom 会限制升级起点。
/// 保留无约束的 v1 字节与历史任务标识。旧客户端遇到新约束必须拒绝整包。
final class ReleaseManifest {
  final String project, projectId, version;
  final List<ReleaseItem> items;
  late final List<ReleaseItem> ordered;
  late final String digest;
  late final int _total;
  int get payloadBytes => _total;

  ReleaseManifest({
    required this.project,
    required this.projectId,
    required this.version,
    required List<ReleaseItem> items,
  }) : items = List.unmodifiable(items) {
    _label(project);
    _version(version);
    _require(RegExp(r'^[0-9a-f]{32,64}$').hasMatch(projectId), '项目标识无效');
    _require(items.isNotEmpty && items.length <= _maxItems, '清单需包含 1–64 项服务');
    _total = items.fold<int>(0, (sum, item) => sum + item.size);
    _require(_total <= _maxTotalBytes, '制品合计不能超过 8 GiB');
    final unique = items.map((item) => item.name.toLowerCase()).toSet();
    _require(unique.length == items.length, '清单中存在同名服务');
    final names = items.map((item) => item.name).toSet();
    for (final item in items) {
      _require(names.containsAll(item.dependsOn), '依赖的服务不在本次清单中');
    }
    // 每轮从就绪的服务中选择原清单里排在最前的一项。
    final done = <String>{};
    final result = <ReleaseItem>[];
    while (result.length < items.length) {
      final item = items.firstWhere(
          (item) =>
              !done.contains(item.name) && done.containsAll(item.dependsOn),
          orElse: () => throw const FormatException('服务之间存在循环依赖'));
      done.add(item.name);
      result.add(item);
    }
    ordered = List.unmodifiable(result);
    final encoded = utf8.encode(jsonEncode(toJson()));
    _require(encoded.length <= _maxHeaderBytes, '清单超过 256 KiB');
    digest = crypto.sha256.convert(encoded).toString();
  }

  /// 保留 v1 清单的同步预览与摘要。实际执行前由 Go 独立排程，顺序不符时
  /// 绝不更改计划号或把一次旧确认应用到新的实例顺序。
  Future<CorePlan> executionPlan() async {
    final index = {for (final entry in items.indexed) entry.$2.name: entry.$1};
    final plan = await ReleaseCore.instance.plan([
      for (final item in items)
        [for (final name in item.dependsOn) index[name]!]
    ], [
      for (final item in items) item.size
    ]);
    _require(
        plan.total == _total &&
            plan.order.indexed.every(
                (entry) => identical(ordered[entry.$1], items[entry.$2])),
        '执行顺序与清单预览不符，已停止发布');
    return plan;
  }

  Map<String, dynamic> toJson() => {
        'schema': items.any((item) => item.allowedFrom.isNotEmpty) ? 2 : 1,
        'project': project,
        'projectId': projectId,
        'version': version,
        'items': [for (final item in items) item.toJson()],
      };

  factory ReleaseManifest.fromJson(Map<String, dynamic> data) {
    _keys(data, const ['schema', 'project', 'projectId', 'version', 'items']);
    final entries = data['items'];
    if (data['schema'] is! int ||
        (data['schema'] != 1 && data['schema'] != 2) ||
        data['project'] is! String ||
        data['projectId'] is! String ||
        data['version'] is! String ||
        entries is! List ||
        entries.length > _maxItems ||
        entries.any((item) => item is! Map<String, dynamic>)) {
      throw const FormatException('清单版本或字段类型错误');
    }
    final restricted = entries
        .cast<Map<String, dynamic>>()
        .any((entry) => entry.containsKey('allowedFrom'));
    _require(restricted == (data['schema'] == 2), '升级起点与清单格式不匹配');
    return ReleaseManifest(
        project: data['project'],
        projectId: data['projectId'],
        version: data['version'],
        items: [for (final entry in entries) ReleaseItem.fromJson(entry)]);
  }
}

Future<FileStat> _regular(File file, int maximum) async {
  final type = await FileSystemEntity.type(file.path, followLinks: false);
  _require(type == FileSystemEntityType.file, '请选择普通文件，不接受链接或目录');
  final stat = await file.stat();
  _require(
      stat.type == FileSystemEntityType.file &&
          stat.size > 0 &&
          stat.size <= maximum,
      '文件为空或超过大小限制');
  return stat;
}

// 本机暂存只需一次批量落盘核验。每次只读取当前制品，
// 不能将下一个制品的字节计入当前条目，也不能将短读当成完成。
Stream<Uint8List> _copyBytes(
    RandomAccessFile input, int size, RandomAccessFile output) async* {
  var left = size;
  while (left > 0) {
    final chunk = await input.read(left.clamp(1, 256 * 1024));
    _require(chunk.isNotEmpty, '制品内容被截断');
    await output.writeFrom(chunk);
    left -= chunk.length;
    yield chunk;
  }
}

Future<(int, String)> _artifact(File file) async {
  final before = await _regular(file, _maxItemBytes);
  final digest = await ReleaseCore.instance.digest(file, before.size);
  final after = await _regular(file, _maxItemBytes);
  _require(before.size == after.size && before.modified == after.modified,
      '读取期间制品已改变');
  return (before.size, digest);
}

// 保留一个很小的取消标志。未触发的 Future 不持有文件或界面回调。
final class _CopyStop {
  _CopyStop(Future<void>? signal) {
    signal?.then<void>((_) => stopped = true,
        onError: (Object _, StackTrace __) => stopped = true);
  }
  bool stopped = false;
  void check() => _require(!stopped, '操作已取消');
}

bool _unchanged(FileStat before, FileStat after) =>
    before.size == after.size &&
    before.modified == after.modified &&
    before.changed == after.changed &&
    before.mode == after.mode;

// 先固定本窗，写入和本机核验都完成后才读下一窗。摘要状态不跨制品。
final class _BundleCopy {
  _BundleCopy(Future<void>? cancel, this.onCopied) : stop = _CopyStop(cancel);
  final _CopyStop stop;
  final void Function(int)? onCopied;
  final _sequence = CoreDigestSequence();
  final _buffer = Uint8List(CoreStreamDigest.window);
  int _copied = 0;

  void close() {
    clearBytes(_buffer);
    _sequence.close();
  }

  Future<void> transfer(RandomAccessFile input, ReleaseItem item,
      RandomAccessFile output, String mismatch) async {
    stop.check();
    final stream = _sequence.start(item.size);
    var left = item.size;
    while (left > 0) {
      stop.check();
      final n = left.clamp(1, _buffer.length);
      var at = 0;
      while (at < n) {
        final count = await input.readInto(_buffer, at, n);
        stop.check();
        _require(count > 0, '制品内容被截断');
        at += count;
      }
      final bytes = Uint8List.sublistView(_buffer, 0, n);
      try {
        await Future.wait<void>([
          stream.add([bytes]),
          output.writeFrom(bytes).then<void>((_) {}),
        ]);
      } on StateError {
        throw const FormatException('本地核心未能核对项目包，请检查应用是否完整安装。');
      }
      stop.check();
      left -= n;
      _copied += n;
      onCopied?.call(_copied);
    }
    _require(stream.result == item.sha256, mismatch);
  }
}

Future<void> _copySource(File file, ReleaseItem item,
    Future<void> Function(RandomAccessFile input) copy) async {
  final before = await _regular(file, _maxItemBytes);
  _require(before.size == item.size, '制品长度已改变');
  final input = await file.open();
  try {
    await copy(input);
    _require(
        await input.length() == item.size &&
            await input.position() == item.size,
        '读取期间制品已改变');
  } finally {
    await input.close();
  }
  _require(
      _unchanged(before, await _regular(file, _maxItemBytes)), '读取期间制品已改变');
}

// Dart 的 FileStat 不含文件标识，部分平台的 changed 还是创建时间。
// 旧读句柄的摘要不能证明同一路径此刻仍指向已确认内容。把原路径复核
// 合并到最终落盘检查，每件仅额外读一次；这不是跨文件的原子快照或文件锁。
Future<void> _verifySources(ReleaseManifest manifest, Map<String, File> sources,
    Future<void>? cancel) async {
  final sums = await ReleaseCore.instance.digests([
    for (final item in manifest.items)
      (file: sources[item.name]!, size: item.size)
  ], cancel: cancel);
  for (final (index, item) in manifest.items.indexed) {
    _require(sums[index] == item.sha256, '制品 SHA-256 不匹配，原件内容已改变，请重新选择');
  }
}

Future<Uint8List> _read(RandomAccessFile input, int size) async {
  final bytes = Uint8List(size);
  var offset = 0;
  while (offset < size) {
    final n = await input.readInto(bytes, offset);
    _require(n > 0, '离线包头部不完整');
    offset += n;
  }
  return bytes;
}

/// RDB1 | 大端 uint32 清单长度 | SHA-256 原始 32 字节 | UTF-8 清单 | 原序制品。
/// 离线包不压缩、不展开 ZIP、不执行制品。接收方需通过可信渠道核对清单 digest。
final class ReleaseBundle {
  static const _magic = 0x52444231;
  static const _prefix = 40;
  final ReleaseManifest manifest;
  final Map<String, File> files;
  final Directory _root;

  ReleaseBundle._(this.manifest, Map<String, File> files, this._root)
      : files = Map.unmodifiable(files);

  static Map<String, File> _sources(
      ReleaseManifest manifest, Map<String, File> files) {
    final sources = files.map((name, file) => MapEntry(name, file.absolute));
    _require(
        sources.length == manifest.items.length &&
            manifest.items.every((item) => sources.containsKey(item.name)),
        '制品列表与清单服务不一致');
    return sources;
  }

  static Future<void> write(
      File destination, ReleaseManifest manifest, Map<String, File> files,
      {Future<void>? cancel, void Function(int bytes)? onCopied}) async {
    destination = destination.absolute;
    final sources = _sources(manifest, files);
    final copy = _BundleCopy(cancel, onCopied);
    try {
      if (cancel != null) {
        await Future<void>.value();
        copy.stop.check();
      }
      if (await FileSystemEntity.type(destination.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FileSystemException('目标文件已存在');
      }
      final work = privateWorkspace(destination.parent, '.releasedeck-bundle-');
      try {
        final part = File('${work.path}/bundle.part');
        final output = await part.open(mode: FileMode.write);
        try {
          final body = utf8.encode(jsonEncode(manifest.toJson()));
          final header = ByteData(_prefix)
            ..setUint32(0, _magic)
            ..setUint32(4, body.length);
          header.buffer
              .asUint8List()
              .setRange(8, _prefix, crypto.sha256.convert(body).bytes);
          await output.writeFrom(header.buffer.asUint8List());
          await output.writeFrom(body);
          for (final item in manifest.items) {
            copy.stop.check();
            await _copySource(
                sources[item.name]!,
                item,
                (input) =>
                    copy.transfer(input, item, output, '制品 SHA-256 不匹配'));
          }
          await output.flush();
        } finally {
          await output.close();
        }
        // 刚写出的包已有经过规范化验证的独立清单，直接按制品原序流式复核，
        // 不解包、不在 UI isolate 上重读数 GiB 文件。导入仍逐字节验证实际副本。
        copy.stop.check();
        await _verifySources(manifest, sources, cancel);
        copy.stop.check();
        final sums = await ReleaseCore.instance.bundleDigests(part,
            manifestSha256: manifest.digest,
            sizes: [for (final item in manifest.items) item.size],
            cancel: cancel);
        _require(
            manifest.items.indexed
                .every((entry) => sums[entry.$1] == entry.$2.sha256),
            '离线包落盘核验失败');
        // 在文件系统内一次性以不替换方式发布，绝不删除用户在检查后创建的目标。
        try {
          copy.stop.check();
          publishReceivedFile(part, destination);
        } on TransportFailure {
          throw const FileSystemException('无法安全保存项目包，请更换目录或文件名');
        }
      } finally {
        await work.delete(recursive: true);
      }
    } finally {
      copy.close();
    }
  }

  static Future<ReleaseBundle> open(File package,
      {Future<void>? cancel,
      void Function(int bytes)? onCopied,
      void Function(int bytes)? onTotal,
      String? expectedProjectId,
      String? expectedManifestDigest}) async {
    package = package.absolute;
    final copy = _BundleCopy(cancel, onCopied);
    try {
      if (cancel != null) {
        await Future<void>.value();
        copy.stop.check();
      }
      return await _import((root) async {
        final result = await _inspect(package, root, copy,
            cancel: cancel,
            onTotal: onTotal,
            expectedProjectId: expectedProjectId,
            expectedManifestDigest: expectedManifestDigest);
        copy.stop.check();
        return result;
      });
    } finally {
      copy.close();
    }
  }

  /// 将本机已选的制品固定到独立目录，避免先写离线包再逐件导入。
  static Future<ReleaseBundle> fromFiles(
      ReleaseManifest manifest, Map<String, File> files,
      {Future<void>? cancel, void Function(int bytes)? onCopied}) async {
    final sources = _sources(manifest, files);
    var stopped = false;
    cancel?.then<void>((_) {
      stopped = true;
    }, onError: (Object _, StackTrace __) {
      stopped = true;
    });
    void check() => _require(!stopped, '操作已取消');
    if (cancel != null) {
      await Future<void>.value();
      check();
    }
    return _import((root) async {
      final copies = <String, File>{};
      var copied = 0;
      Future<File> copy(int index) async {
        check();
        final item = manifest.items[index];
        final file = await _itemFile(root, index, item);
        final output = await file.open(mode: FileMode.write);
        try {
          check();
          await _copySource(sources[item.name]!, item, (input) async {
            await for (final chunk in _copyBytes(input, item.size, output)) {
              copied += chunk.length;
              onCopied?.call(copied);
              check();
            }
          });
          await output.flush();
        } finally {
          await output.close();
        }
        return file;
      }

      // 小文件的耗时主要是打开、刷新和关闭。仅相邻且单块可容纳的文件
      // 并行，最多 4 个。先等待本组所有句柄释放再处理错误或清理目录。
      for (var start = 0; start < manifest.items.length;) {
        check();
        var end = start;
        while (end < manifest.items.length &&
            end - start < 4 &&
            manifest.items[end].size <= 256 * 1024) {
          end++;
        }
        if (end == start) end++;
        final group =
            await Future.wait([for (var i = start; i < end; i++) copy(i)]);
        for (final (offset, file) in group.indexed) {
          copies[manifest.items[start + offset].name] = file;
        }
        start = end;
      }
      // 必须在所有副本写入、刷新并关闭后核对将实际交给任务的文件。
      // 原文件在选包时的哈希不能代替本次校验。取消、缺少核心、任何一项
      // 不符均由 _import 清理本次独占目录，绝不返回部分项目包。
      check();
      await _verifySources(manifest, sources, cancel);
      check();
      final sums = await ReleaseCore.instance.digests([
        for (final item in manifest.items)
          (file: copies[item.name]!, size: item.size)
      ], cancel: cancel);
      check();
      for (final (i, item) in manifest.items.indexed) {
        _require(sums[i] == item.sha256, '制品 SHA-256 不匹配');
      }
      return (manifest, copies);
    });
  }

  // 服务名永不用于拼路径。同名文件位于不同序号的独立目录。
  static Future<File> _itemFile(
      Directory root, int index, ReleaseItem item) async {
    final dir = await Directory('${root.path}/$index').create();
    return File('${dir.path}/${item.fileName}');
  }

  static Future<ReleaseBundle> _import(
      Future<(ReleaseManifest, Map<String, File>)> Function(Directory)
          read) async {
    final root = privateWorkspace(Directory.systemTemp, 'releasedeck-import-');
    try {
      final (manifest, files) = await read(root);
      return ReleaseBundle._(manifest, files, root);
    } catch (_) {
      await root.delete(recursive: true);
      rethrow;
    }
  }

  static Future<(ReleaseManifest, Map<String, File>)> _inspect(
      File package, Directory root, _BundleCopy copy,
      {Future<void>? cancel,
      void Function(int bytes)? onTotal,
      String? expectedProjectId,
      String? expectedManifestDigest}) async {
    const limit = _prefix + _maxHeaderBytes + _maxTotalBytes;
    final stat = await _regular(package, limit);
    copy.stop.check();
    final input = await package.open();
    var inputClosed = false;
    try {
      final prefix = await _read(input, _prefix);
      final header = ByteData.sublistView(prefix);
      final length = header.getUint32(4);
      _require(
          header.getUint32(0) == _magic &&
              length > 0 &&
              length <= _maxHeaderBytes &&
              _prefix + length <= stat.size,
          '未知离线包版本或清单长度无效');
      final bytes = await _read(input, length);
      final hash = crypto.sha256.convert(bytes);
      for (var i = 0; i < hash.bytes.length; i++) {
        _require(prefix[8 + i] == hash.bytes[i], '清单 SHA-256 不匹配');
      }
      late final String text;
      final Object? data;
      try {
        text = utf8.decode(bytes);
        data = jsonDecode(text);
      } on FormatException {
        throw const FormatException('离线包清单编码无效');
      }
      if (data is! Map<String, dynamic>) {
        throw const FormatException('离线包清单格式无效');
      }
      final manifest = ReleaseManifest.fromJson(data);
      // 只接受本版本确定的序列化形式，拒绝重复 JSON 键及歧义编码。
      _require(
          jsonEncode(manifest.toJson()) == text &&
              manifest.digest == hash.toString(),
          '清单编码不规范');
      _require(stat.size == _prefix + length + manifest._total, '离线包长度与清单不一致');
      _require(
          expectedProjectId == null || manifest.projectId == expectedProjectId,
          '项目标识不匹配，请切换到该项目包所属的项目。');
      copy.stop.check();
      _require(
          expectedManifestDigest == null ||
              manifest.digest == expectedManifestDigest,
          '项目包与所选清单不符，请检查文件并重新选择。');
      onTotal?.call(manifest._total);
      final files = <String, File>{};
      for (final item in manifest.items) {
        copy.stop.check();
        final file = await _itemFile(root, files.length, item);
        final output = await file.open(mode: FileMode.write);
        files[item.name] = file;
        try {
          await copy.transfer(input, item, output, '包内制品 SHA-256 不匹配');
        } finally {
          await output.close();
        }
      }
      _require(
          await input.length() == stat.size &&
              await input.position() == stat.size,
          '离线包内容已改变');
      await input.close();
      inputClosed = true;
      // 必须重新按当前包路径打开，旧句柄仍可能指向已被换走的合法包。
      // 原件和提取副本分别核验，不能用其中一次摘要为另一份文件背书。
      copy.stop.check();
      final originals = await ReleaseCore.instance.bundleDigests(package,
          manifestSha256: manifest.digest,
          sizes: [for (final item in manifest.items) item.size],
          cancel: cancel);
      _require(
          manifest.items.indexed
              .every((entry) => originals[entry.$1] == entry.$2.sha256),
          '离线包内制品 SHA-256 不匹配，原件内容已改变，请重新选择');
      // 流摘要验证复制时的字节。不能凭它信任已关闭的提取副本。
      copy.stop.check();
      final hashes = await ReleaseCore.instance.digests([
        for (final item in manifest.items)
          (file: files[item.name]!, size: item.size)
      ], cancel: cancel);
      for (final (index, item) in manifest.items.indexed) {
        _require(hashes[index] == item.sha256, '包内制品 SHA-256 不匹配');
      }
      _require(_unchanged(stat, await _regular(package, limit)), '离线包内容已改变');
      copy.stop.check();
      return (manifest, files);
    } finally {
      if (!inputClosed) await input.close();
    }
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= _remove();
  Future<void> _remove() async {
    if (await _root.exists()) await _root.delete(recursive: true);
  }
}
