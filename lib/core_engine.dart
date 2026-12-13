import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'core_host.dart';

typedef _Native = Int32 Function(Pointer<Uint8>, Int32, Pointer<Uint8>, Int32);
typedef _Call = int Function(Pointer<Uint8>, int, Pointer<Uint8>, int);

const _limit = 65536;
const _bad = FormatException('本地核心返回无效结果，已停止操作。');
const _missing = FormatException('本地核心不可用，请检查应用是否完整安装。');
const _cancelledError = FormatException('操作已取消');

// Future 不支持撤销订阅。迟到的完成仅保留这个小状态器，收尾后不再
// 保留进程、缓冲区或调用方，也不能误杀已结束请求之后启动的进程。
final class _Cancellation {
  _Cancellation(Future<void>? signal) {
    signal?.then<void>((_) => _cancel(),
        onError: (Object _, StackTrace __) => _cancel());
  }
  bool _cancelled = false;
  void Function()? onCancel;
  void _cancel() {
    _cancelled = true;
    onCancel?.call();
  }

  void check() {
    if (_cancelled) throw _cancelledError;
  }

  void dispose() => onCancel = null;
}

/// 每次请求启动一个短进程，不建立网络接口。文件、凭据和参数不放进命令行。
Future<Uint8List> _desktop(Uint8List payload,
    {_Cancellation? cancellation}) async {
  cancellation?.check();
  final child = await CoreHost.start(beforeStart: cancellation?.check);
  var exited = false;
  final exit = child.exitCode.then((code) {
    exited = true;
    return code;
  });
  void stop() {
    if (exited) return;
    try {
      child.kill(ProcessSignal.sigkill);
    } on ProcessException {
      // 已退出的进程可能先于 exitCode 通知完成；下面仍等待句柄与流收尾。
    }
  }

  cancellation?.onCancel = stop;
  final buffer = BytesBuilder(copy: false);
  var stderr = 0;
  // 输入、输出和错误流并行排空。任何失败都终止本次进程并等所有资源收尾。
  final operations = <Future<void>>[
    child.stdout.forEach((chunk) {
      if (buffer.length + chunk.length > _limit) throw _bad;
      buffer.add(chunk);
    }),
    child.stderr.forEach((chunk) {
      stderr += chunk.length;
      if (stderr > _limit) throw _bad;
    }),
    () async {
      try {
        cancellation?.check();
        child.stdin.add(payload);
      } finally {
        await child.stdin.close();
      }
    }(),
    exit.then((code) {
      if (code != 0) throw _missing;
    }),
  ];
  try {
    cancellation?.check();
    await Future.wait<void>(operations, eagerError: true)
        .timeout(const Duration(minutes: 5));
    cancellation?.check();
    if (stderr != 0) throw _bad;
    return buffer.takeBytes();
  } catch (_) {
    stop();
    rethrow;
  } finally {
    cancellation?.onCancel = null;
    // eagerError 及 timeout 不会替我们回收其余异步流。异常在上方传播，
    // 这里仅消费剩余结果，避免取消结束后还留着子进程或未处理的异步错误。
    await Future.wait<void>(operations.map((operation) =>
        operation.then<void>((_) {}, onError: (Object _, StackTrace __) {})));
  }
}

// FFI 工作运行在独立 isolate。传递的只有小型请求和结果，输入文件由 Go 直接读取。
Uint8List _ffi(Uint8List payload) {
  final library = CoreHost.open();
  final call = library.lookupFunction<_Native, _Call>('RDHandle');
  return using((arena) {
    final source = arena<Uint8>(payload.length);
    final destination = arena<Uint8>(_limit);
    source.asTypedList(payload.length).setAll(0, payload);
    final count = call(source, payload.length, destination, _limit);
    if (count < 1 || count > _limit) throw _bad;
    return Uint8List.fromList(destination.asTypedList(count));
  });
}

Future<Uint8List> _native(Uint8List bytes) => Isolate.run(() => _ffi(bytes));

typedef _Data = Map<String, dynamic>;

Uint8List _encodeRequest(_Data input) =>
    const Utf8Encoder().convert(jsonEncode({'v': 1, ...input}));

typedef CoreArtifactCheck = ({String sha256, CoreArchive? archive});

/// 卷号仅在当前请求内有效。carry 是本组开始前的留存字节，同卷必须一致。
typedef CoreStorageInput = ({
  int target,
  int inbox,
  int targetFree,
  int inboxFree,
  int size,
  int expanded,
  int carryTarget,
  int carryInbox,
});

typedef CoreStorageResult = ({
  int priorTarget,
  int targetPeak,
  int priorInbox,
  int inboxPeak,
  int retainedAfter,
  int targetMargin,
  int inboxMargin,
});

final class CoreArchive {
  final int expandedBytes, files;
  final String problem;
  const CoreArchive._(this.expandedBytes, this.files, this.problem);

  static CoreArchive? _parse(Object? raw, bool expected) {
    if (!expected) {
      if (raw != null) throw _bad;
      return null;
    }
    if (raw is! _Data || raw.length != 3) throw _bad;
    final bytes = raw['expandedBytes'],
        count = raw['files'],
        issue = raw['problem'];
    if (bytes is! int || count is! int || issue is! String) throw _bad;
    if (issue.isEmpty) {
      if (bytes < 0 || bytes > 2147483648 || count < 1 || count > 20000) {
        throw _bad;
      }
    } else if (bytes != 0 ||
        count != 0 ||
        !const {
          'format',
          'path',
          'conflict',
          'link',
          'limit',
          'unsupported',
          'crc'
        }.contains(issue)) {
      throw _bad;
    }
    return CoreArchive._(bytes, count, issue);
  }
}

final class _BatchFile {
  const _BatchFile(
      this.original, this.path, this.size, this.stat, this.archive);
  final bool? archive;
  final String original, path;
  final int size;
  final FileStat stat;
}

// 父目录解析及文件属性读取会多次跨越系统 I/O 边界。只让相邻的
// 四项重叠，等待整组结束才交付或报错。后验必须重新走原路径。
Future<List<T>> _metadataPass<T>(int count, _Cancellation cancellation,
    Future<T> Function(int index) inspect) async {
  final results = <T>[];
  for (var start = 0; start < count; start += 4) {
    cancellation.check();
    results.addAll(await Future.wait([
      for (var i = start; i < count && i < start + 4; i++) inspect(i),
    ]));
  }
  cancellation.check();
  return results;
}

bool _sameFileStat(FileStat a, FileStat b) =>
    a.type == b.type &&
    a.size == b.size &&
    a.mode == b.mode &&
    a.modified == b.modified &&
    a.changed == b.changed;

Future<String> _filePath(String absolute, _Cancellation cancellation) async {
  cancellation.check();
  final file = File(absolute);
  if (await FileSystemEntity.type(absolute, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const FormatException('请选择大小符合要求的普通文件');
  }
  cancellation.check();
  // 只解析父目录，不能把用户选择的末级符号链接悄悄当作普通文件。
  final parent = await file.parent.resolveSymbolicLinks();
  final name = file.uri.pathSegments.last;
  cancellation.check();
  return File.fromUri(
      Directory(parent).uri.resolveUri(Uri(pathSegments: [name]))).path;
}

/// 连续原始文件块的只读摘要；最后一块按实际字节数计算，不补零。
final class CoreSegments {
  static const int segmentSize = 2 * 1024 * 1024;
  final String sha256;
  final Uint8List? _digests;
  CoreSegments._(this.sha256, Uint8List digests)
      : _digests = Uint8List.fromList(digests);
  // 小文件的唯一分段覆盖全文，不必再次计算或存储同一份摘要。
  CoreSegments._whole(this.sha256) : _digests = null;
  int get count => _digests == null ? 1 : _digests.length ~/ 32;
  String digestAt(int i) {
    RangeError.checkValidIndex(i, this, 'i', count);
    if (_digests == null) return sha256;
    return _digests
        .getRange(i * 32, (i + 1) * 32)
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
  }
}

/// 列出的是原清单下标，不接受后端返回的主机、连接信息或任意脚本。
final class CorePlan {
  final List<int> order;
  final List<List<int>> dependencies;
  final int total;
  const CorePlan._(this.order, this.dependencies, this.total);
}

/// 应用所有本地调度请求都走同一份版本化协议。缺失组件或协议不匹配直接报错。
final class ReleaseCore {
  const ReleaseCore._(this._forceFfi);
  final bool _forceFfi;
  static const instance = ReleaseCore._(false);
  static ReleaseCore get ffiTest {
    if (!CoreHost.tester) throw _missing;
    return const ReleaseCore._(true);
  }

  Future<_Data> _request(_Data input, {_Cancellation? cancellation}) async {
    try {
      cancellation?.check();
      final bytes = _encodeRequest(input);
      if (bytes.length > _limit) throw _bad;
      final output = _forceFfi || CoreHost.embedded
          ? await _native(bytes)
          : await _desktop(bytes, cancellation: cancellation);
      // FFI 不能在原生读取中间拆毁 isolate，等收尾后也不交付取消的结果。
      cancellation?.check();
      // lines 和 storage 只有一层对象，在解码覆盖重复字段之前拒绝歧义。
      final keys = input['op'] == 'lines' || input['op'] == 'storage'
          ? <String>{}
          : null;
      final reply = jsonDecode(utf8.decode(output),
          reviver: keys == null
              ? null
              : (key, value) {
                  if (key is String && !keys.add(key)) throw _bad;
                  return value;
                });
      if (reply is! _Data ||
          reply['v'] is! int ||
          reply['v'] != 1 ||
          reply['ok'] is! bool) throw _bad;
      if (reply['ok'] == false) {
        if (reply.length != 3) throw _bad;
        throw switch (reply['error']) {
          'changed' => const FormatException('读取期间制品已改变'),
          'unavailable' => const FormatException('制品无法读取，请核对文件与权限'),
          'invalid' => const FormatException('本地核心拒绝了无效请求，请核对文件及依赖'),
          'internal' => _missing,
          _ => _bad,
        };
      }
      return reply;
    } on FormatException catch (e) {
      cancellation?.check();
      if (e.source == null) rethrow;
      throw _bad;
    } catch (_) {
      cancellation?.check();
      throw _missing;
    }
  }

  Future<_Data> _fileRequest(String op, File file, int size,
      {Future<void>? cancel, String? mainClass, int? release}) async {
    final cancellation = _Cancellation(cancel);
    try {
      cancellation.check();
      if (size < (op == 'segments' ? 1 : 0) || size > 2147483648) {
        throw const FormatException('请选择大小符合要求的普通文件');
      }
      // 同步冻结绝对路径；iOS 容器等合法父路径别名仍按原规则规范化。
      final path = await _filePath(file.absolute.path, cancellation);
      return await _request({
        'op': op,
        'path': path,
        'size': size,
        if (mainClass != null) 'main': mainClass,
        if (release != null) 'release': release
      }, cancellation: cancellation);
    } on FormatException catch (e) {
      cancellation.check();
      if (e.source == null) rethrow;
      throw _bad;
    } catch (_) {
      cancellation.check();
      // 文件系统错误可能含绝对路径；原始异常不越过适配器。
      throw const FormatException('制品无法读取，请核对文件与权限');
    } finally {
      cancellation.dispose();
    }
  }

  bool _validDigest(_Data msg, int size) =>
      msg['size'] is int &&
      msg['size'] == size &&
      msg['sha256'] is String &&
      (msg['sha256'] as String).length == 64 &&
      RegExp(r'^[a-f0-9]{64}$').hasMatch(msg['sha256']);

  Future<String> digest(File file, int size, {Future<void>? cancel}) async {
    final msg = await _fileRequest('sha256', file, size, cancel: cancel);
    if (msg.length != 4 || !_validDigest(msg, size)) throw _bad;
    return msg['sha256'] as String;
  }

  /// 审计本地版本库中的 RDB1。调用方须先从独立清单验证项目与规范编码，
  /// 再按清单原序对比实际摘要。不会提取文件或为稍后的导入、发布背书。
  Future<List<String>> bundleDigests(File file,
      {required String manifestSha256,
      required List<int> sizes,
      Future<void>? cancel}) async {
    final cancellation = _Cancellation(cancel);
    try {
      cancellation.check();
      final digest = RegExp(r'^[a-f0-9]{64}$');
      if (manifestSha256.length != 64 ||
          !digest.hasMatch(manifestSha256) ||
          sizes.isEmpty ||
          sizes.length > 64) throw _bad;
      final frozen = List<int>.unmodifiable(sizes);
      var total = 0;
      for (final n in frozen) {
        if (n < 1 || n > 2147483648) throw _bad;
        total += n;
      }
      if (total > 8589934592 || frozen.isEmpty || frozen.length > 64) {
        throw _bad;
      }
      final original = file.absolute.path;
      final path = await _filePath(original, cancellation);
      final before = await File(path).stat();
      cancellation.check();
      final header = before.size - 40 - total;
      if (before.type != FileSystemEntityType.file ||
          header < 1 ||
          header > 262144) {
        throw const FormatException('项目包长度与清单不符，请重新导入');
      }
      final reply = await _request({
        'op': 'bundle',
        'path': path,
        'size': before.size,
        'manifest': manifestSha256,
        'sizes': frozen,
      }, cancellation: cancellation);
      final hashes = reply['sha256'], lengths = reply['sizes'];
      if (reply.length != 5 ||
          reply['manifest'] != manifestSha256 ||
          hashes is! List ||
          lengths is! List ||
          hashes.length != frozen.length ||
          lengths.length != frozen.length) throw _bad;
      final sums = <String>[];
      for (final (i, size) in frozen.indexed) {
        final value = hashes[i];
        if (lengths[i] is! int ||
            lengths[i] != size ||
            value is! String ||
            value.length != 64 ||
            !digest.hasMatch(value)) throw _bad;
        sums.add(value);
      }
      final current = await _filePath(original, cancellation);
      final after = await File(current).stat();
      cancellation.check();
      if (path != current || !_sameFileStat(before, after)) {
        throw const FormatException('核验期间项目包已变化');
      }
      return List<String>.unmodifiable(sums);
    } on FormatException catch (e) {
      cancellation.check();
      if (e.source == null) rethrow;
      throw _bad;
    } catch (_) {
      cancellation.check();
      throw const FormatException('无法读取项目包，请检查路径和权限');
    } finally {
      cancellation.dispose();
    }
  }

  /// 按输入顺序核验本地文件。任一小批次失败时不交付部分摘要或逐件回退。
  /// 元数据后验能检测常见并发修改，但跨文件没有原子快照；发送前仍需
  /// 用期望 SHA-256 复核实际字节，不能把此结果当作文件锁。
  Future<List<String>> digests(List<({File file, int size})> items,
      {Future<void>? cancel}) async {
    final result = await _batch(items, cancel: cancel);
    return List<String>.unmodifiable(result.map((e) => e.sha256));
  }

  /// 根据清单指定需要解压的制品，不猜测暂存文件的后缀。任何 ZIP 错误都由
  /// 调用方在核对整批清单摘要后逐服务处理，不返回条目名或本机路径。
  Future<List<CoreArtifactCheck>> deployment(
      List<({File file, int size, bool archive})> items,
      {Future<void>? cancel}) async {
    if (items.isEmpty || items.length > 64) throw _bad;
    return _batch(
        [for (final item in items) (file: item.file, size: item.size)],
        archives: [for (final item in items) item.archive], cancel: cancel);
  }

  Future<List<CoreArtifactCheck>> _batch(List<({File file, int size})> items,
      {List<bool>? archives, Future<void>? cancel}) async {
    final cancellation = _Cancellation(cancel);
    try {
      cancellation.check();
      if (items.isEmpty || items.length > 64) throw _bad;
      // 在第一次 await 前冻结全部记录与绝对路径，调用方改动原 List 不会
      // 改变正在核验的对象、顺序、尺寸或分批边界。
      final original = [
        for (final (i, item) in items.indexed)
          (
            path: item.file.absolute.path,
            size: item.size,
            archive: archives?[i]
          )
      ];
      cancellation.check();
      if (original.isEmpty || original.length > 64) throw _bad;
      var total = 0;
      for (final item in original) {
        if (item.size < 1 || item.size > 2147483648) throw _bad;
        total += item.size;
        if (total > 8589934592) throw _bad;
      }
      final files =
          await _metadataPass(original.length, cancellation, (i) async {
        final item = original[i];
        final path = await _filePath(item.path, cancellation);
        final stat = await File(path).stat();
        cancellation.check();
        if (stat.type != FileSystemEntityType.file || stat.size != item.size) {
          throw const FormatException('读取期间制品已改变');
        }
        return _BatchFile(item.path, path, item.size, stat, item.archive);
      });
      _Data request(List<_BatchFile> batch) => {
            'op': archives == null ? 'batch' : 'deployment',
            if (archives != null)
              'archives': [for (final item in batch) item.archive!],
            'paths': [for (final item in batch) item.path],
            'sizes': [for (final item in batch) item.size],
          };
      final batches = <List<_BatchFile>>[];
      var batch = <_BatchFile>[];
      final baseBytes = _encodeRequest(request(const [])).length;
      final separators = archives == null ? 2 : 3;
      var encodedBytes = baseBytes;
      for (final file in files) {
        // 各个数组各自的逗号占一字节。每条路径只转义/UTF-8 编码一次，
        // 避免在 UI isolate 重复编码不断增长的候选数组。
        final entryBytes = utf8.encode(jsonEncode(file.path)).length +
            file.size.toString().length +
            (file.archive?.toString().length ?? 0);
        if (baseBytes + entryBytes > _limit) throw _bad;
        if (encodedBytes + entryBytes + (batch.isEmpty ? 0 : separators) >
            _limit) {
          batches.add(batch);
          batch = [];
          encodedBytes = baseBytes;
        }
        encodedBytes += entryBytes + (batch.isEmpty ? 0 : separators);
        batch.add(file);
      }
      batches.add(batch);
      final result = <CoreArtifactCheck>[];
      for (final part in batches) {
        cancellation.check();
        final msg = await _request(request(part), cancellation: cancellation);
        final sums = msg['sha256'], sizes = msg['sizes'];
        final inspections = msg['inspections'];
        if (archives != null &&
            (inspections is! List || inspections.length != part.length)) {
          throw _bad;
        }
        if (msg.length != (archives == null ? 4 : 5) ||
            sums is! List ||
            sizes is! List ||
            sums.length != part.length ||
            sizes.length != part.length) throw _bad;
        for (var i = 0; i < part.length; i++) {
          if (sizes[i] is! int ||
              sizes[i] != part[i].size ||
              sums[i] is! String ||
              (sums[i] as String).length != 64 ||
              !RegExp(r'^[a-f0-9]{64}$').hasMatch(sums[i])) throw _bad;
          result.add((
            sha256: sums[i] as String,
            archive: archives == null
                ? null
                : CoreArchive._parse(inspections[i], part[i].archive!)
          ));
        }
      }
      // 前件读完后仍可能在后件/后续小批次运行期间变化。整次成功前再按
      // 原路径后验全部条目，拒绝父路径别名变化与可检测的同长度改写。
      await _metadataPass<void>(files.length, cancellation, (i) async {
        final file = files[i];
        final path = await _filePath(file.original, cancellation);
        if (path != file.path) throw const FormatException('读取期间制品已改变');
        final stat = await File(file.path).stat();
        cancellation.check();
        if (!_sameFileStat(file.stat, stat)) {
          throw const FormatException('读取期间制品已改变');
        }
      });
      cancellation.check();
      return List<CoreArtifactCheck>.unmodifiable(result);
    } on FormatException catch (error) {
      cancellation.check();
      if (error.source == null) rethrow;
      throw _bad;
    } catch (_) {
      cancellation.check();
      throw const FormatException('制品无法读取，请核对文件与权限');
    } finally {
      cancellation.dispose();
    }
  }

  /// 只用于本机简单源码构建产物。外部 Maven/Quarkus 包仍按普通制品验证。
  Future<({String sha256, int classes})> verifyJar(File file, int size,
      {required String mainClass,
      required int release,
      Future<void>? cancel}) async {
    if (size < 1 ||
        size > 64 * 1024 * 1024 ||
        !const {8, 11, 17, 21}.contains(release) ||
        mainClass.length > 120 ||
        !RegExp(r'^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*$')
            .hasMatch(mainClass)) {
      throw const FormatException('请核对入口类、Java 目标版本及 JAR 大小。');
    }
    final msg = await _fileRequest('jar', file, size,
        cancel: cancel, mainClass: mainClass, release: release);
    final classes = msg['classes'];
    if (msg.length != 5 ||
        !_validDigest(msg, size) ||
        classes is! int ||
        classes < 1 ||
        classes > 4096) throw _bad;
    return (sha256: msg['sha256'] as String, classes: classes);
  }

  /// 同一次预检中的一组单段文件。每个索引与原位置绑定。
  Future<List<CoreSegments>> smallSegments(List<({File file, int size})> files,
      {Future<void>? cancel}) async {
    if (files.isEmpty || files.length > 32) throw _bad;
    final selected = List.of(files, growable: false);
    if (selected.any((f) => f.size < 1 || f.size > CoreSegments.segmentSize)) {
      throw _bad;
    }
    final sums = await digests(selected, cancel: cancel);
    return List.unmodifiable(sums.map(CoreSegments._whole));
  }

  Future<CoreSegments> segments(File file, int size,
      {Future<void>? cancel}) async {
    final msg = await _fileRequest('segments', file, size, cancel: cancel);
    if (msg.length != 5 ||
        !_validDigest(msg, size) ||
        msg['segments'] is! String) throw _bad;
    final encoded = msg['segments'] as String;
    final count =
        (size + CoreSegments.segmentSize - 1) ~/ CoreSegments.segmentSize;
    // 先核对固定长度，再解码、回编码，拒绝无 padding、URL-safe、空白或
    // 非规范尾位等宽松 base64 变体；总响应仍受 64 KiB 协议上限限制。
    if (encoded.length != ((count * 32 + 2) ~/ 3) * 4) throw _bad;
    final Uint8List raw;
    try {
      raw = base64.decode(encoded);
    } on FormatException {
      throw _bad;
    }
    if (raw.length != count * 32 || base64.encode(raw) != encoded) throw _bad;
    return CoreSegments._(msg['sha256'] as String, raw);
  }

  /// 只传递本次比较中共享的行编号，不向核心发送文本或路径。
  /// -1 删除，0 保留，1 新增。最优对齐由核心计算，这里只线性复核回执。
  Future<List<int>> lineChanges(List<int> left, List<int> right) async {
    List<int> snapshot(List<int> source) {
      try {
        final length = source.length;
        if (length > 4096) throw _bad;
        return List<int>.generate(length, (i) {
          final id = source[i];
          if (id < 1 || id > 8192) throw _bad;
          return id;
        }, growable: false);
      } catch (_) {
        // 延迟类型转换的列表也不能把无效值带进错误信息。
        throw _bad;
      }
    }

    final a = snapshot(left), b = snapshot(right);
    final msg = await _request({'op': 'lines', 'left': a, 'right': b});
    final raw = msg['steps'];
    if (msg.length != 3 ||
        raw is! List ||
        raw.length < a.length ||
        raw.length < b.length ||
        raw.length > a.length + b.length) throw _bad;

    var i = 0, j = 0;
    final steps = <int>[];
    final removed = <int>{}, added = <int>{};
    for (final step in raw) {
      if (step is! int || step < -1 || step > 1) throw _bad;
      if ((step <= 0 && i >= a.length) || (step >= 0 && j >= b.length)) {
        throw _bad;
      }
      // 在相邻两处保留行之间，同一编号若既删除又新增，至少还能多保留一行。
      if (step == -1) {
        final id = a[i++];
        if (added.contains(id)) throw _bad;
        removed.add(id);
      } else if (step == 1) {
        final id = b[j++];
        if (removed.contains(id)) throw _bad;
        added.add(id);
      } else {
        if (a[i++] != b[j++]) throw _bad;
        removed.clear();
        added.clear();
      }
      steps.add(step);
    }
    if (i != a.length || j != b.length) throw _bad;
    return List<int>.unmodifiable(steps);
  }

  /// 批次空间预检只传匿名卷号和字节数。即使本步余量为负，后续仍按
  /// 完整计划推算。任何一行与当前请求不符时，整组回执不可用于放行。
  Future<List<CoreStorageResult>> storage(List<CoreStorageInput> input,
      {required int reserve}) async {
    if (reserve < 0 || reserve > (1 << 40)) throw _bad;
    final List<CoreStorageInput> rows;
    try {
      final n = input.length;
      if (n < 1 || n > 256) throw _bad;
      rows =
          List<CoreStorageInput>.generate(n, (i) => input[i], growable: false);
    } catch (_) {
      // 在第一次等待前冻结所有记录，避免延迟类型转换泄露未经校验的值。
      throw _bad;
    }

    final retained = <int, int>{};
    void volume(int id, int free, int carry) {
      if (id < 1 ||
          id > 512 ||
          free < 0 ||
          free > 0x7fffffffffffffff ||
          carry < 0 ||
          carry > (1 << 50) ||
          retained.putIfAbsent(id, () => carry) != carry) throw _bad;
    }

    final request = <List<int>>[];
    for (final row in rows) {
      volume(row.target, row.targetFree, row.carryTarget);
      volume(row.inbox, row.inboxFree, row.carryInbox);
      if ((row.target == row.inbox && row.targetFree != row.inboxFree) ||
          row.size < 1 ||
          row.size > (1 << 31) ||
          row.expanded < -1 ||
          row.expanded > (1 << 31)) throw _bad;
      request.add([
        row.target,
        row.inbox,
        row.targetFree,
        row.inboxFree,
        row.size,
        row.expanded,
        row.carryTarget,
        row.carryInbox,
      ]);
    }

    final msg =
        await _request({'op': 'storage', 'reserve': reserve, 'rows': request});
    final raw = msg['rows'];
    if (msg.length != 3 || raw is! List || raw.length != rows.length) {
      throw _bad;
    }
    final results = <CoreStorageResult>[];
    for (final (i, row) in rows.indexed) {
      final cells = raw[i];
      if (cells is! List || cells.length != 7 || cells.any((v) => v is! int)) {
        throw _bad;
      }
      final result = (
        priorTarget: cells[0] as int,
        targetPeak: cells[1] as int,
        priorInbox: cells[2] as int,
        inboxPeak: cells[3] as int,
        retainedAfter: cells[4] as int,
        targetMargin: cells[5] as int,
        inboxMargin: cells[6] as int,
      );
      // 沿输入顺序独立复核每个峰值和余量。先前不足也不能省掉其留存。
      // 同卷暂存两份制品，解包时只剩一份制品和展开内容，两个阶段取大值。
      final same = row.target == row.inbox;
      final prior = retained[row.target]!;
      final inbox = same ? 0 : retained[row.inbox]!;
      final staged = same ? row.size * 2 : row.size;
      final unpacked = row.size + (row.expanded == -1 ? 0 : row.expanded);
      final peak = staged > unpacked ? staged : unpacked;
      final after = prior + (row.expanded == -1 ? row.size : row.expanded);
      if (result.priorTarget != prior ||
          result.targetPeak != peak ||
          result.priorInbox != inbox ||
          result.inboxPeak != (same ? 0 : row.size) ||
          result.retainedAfter != after ||
          result.targetMargin != row.targetFree - prior - peak - reserve ||
          result.inboxMargin !=
              (same ? 0 : row.inboxFree - inbox - row.size - reserve)) {
        throw _bad;
      }
      retained[row.target] = after;
      results.add(result);
    }
    return List<CoreStorageResult>.unmodifiable(results);
  }

  Future<CorePlan> plan(List<List<int>> deps, List<int> sizes) async {
    final n = deps.length;
    if (n < 1 || n > 64 || n != sizes.length) throw _bad;
    final graph = [for (final d in deps) List<int>.of(d)];
    final lengths = List<int>.of(sizes);
    final msg = await _request({'op': 'plan', 'deps': graph, 'sizes': lengths});
    final raw = msg['order'],
        upstream = msg['dependencies'],
        total = msg['total'];
    if (msg.length != 5 ||
        raw is! List ||
        upstream is! List ||
        raw.length != n ||
        upstream.length != n ||
        total is! int ||
        total != lengths.reduce((a, b) => a + b)) throw _bad;
    final order = <int>[];
    final transitive = List<List<int>>.filled(n, const []);
    for (final i in raw) {
      if (i is! int || i < 0 || i >= n || order.contains(i)) throw _bad;
      final expected = <int>{};
      for (final j in graph[i]) {
        if (!order.contains(j)) throw _bad;
        expected
          ..add(j)
          ..addAll(transitive[j]);
      }
      final actual = upstream[i];
      if (actual is! List || actual.length != expected.length) throw _bad;
      var last = -1;
      for (final ancestor in actual) {
        if (ancestor is! int || !expected.remove(ancestor)) throw _bad;
        final pos = order.indexOf(ancestor);
        if (pos <= last) throw _bad;
        last = pos;
      }
      transitive[i] = List<int>.unmodifiable(actual);
      order.add(i);
    }
    return CorePlan._(
        List.unmodifiable(order), List.unmodifiable(transitive), total);
  }
}
