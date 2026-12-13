part of 'direct_transfer.dart';

const int directMaxFiles = 32;
const int directMaxFileBytes = 2 * 1024 * 1024 * 1024;
const int directMaxBatchBytes = 4 * directMaxFileBytes;

/// 一次展示整份清单，确认后按原顺序保存。回调索引从 0 开始。
typedef BatchAcceptance = Future<Directory?> Function(
    List<TransferOffer> offers);
typedef BatchProgress = void Function(int index, int done, int total);
typedef BatchSaved = void Function(int index);

/// completed 是已落盘（接收）或已获回执（发送）的连续前缀长度。
/// uncertain 表示下一项的提交已发出，但尚未拿到确定的保存结果。
class BatchTransferFailure extends TransferFailure {
  final int completed;
  final bool uncertain;
  const BatchTransferFailure(super.message,
      {required this.completed, this.uncertain = false});
}

void validateDirectSelection(List<({String name, int size})> files) {
  if (files.isEmpty || files.length > directMaxFiles) {
    throw const TransferFailure('一次请选择 1–32 个文件');
  }
  var bytes = 0;
  final names = <String>{};
  for (final file in files) {
    validateDirectFile(file.name, file.size);
    if (!names.add(file.name.toLowerCase())) {
      throw const TransferFailure('所选文件中有同名文件，请先改名或分开发送');
    }
    bytes += file.size;
    if (bytes > directMaxBatchBytes) {
      throw const TransferFailure('一次传输的文件合计不能超过 8 GiB');
    }
  }
}

class _Inbox {
  final PlannedAcceptance accept;
  final BatchProgress? progress;
  final BatchSaved? saved;
  final bool batch;
  _Inbox(BatchAcceptance callback, this.progress, this.saved)
      : accept = DirectSavePlan._original(callback),
        batch = true;
  const _Inbox.planned(this.accept, this.progress, this.saved) : batch = true;

  _Inbox.single(TransferAcceptance accept, TransferProgress? progress)
      : batch = false,
        saved = null,
        accept = DirectSavePlan._original((items) => accept(items.single)),
        progress = progress == null
            ? null
            : ((_, done, total) => progress(done, total));
}

class _BatchState {
  final BatchSaved? saved;
  int completed = 0;
  bool uncertain = false;
  _BatchState(this.saved);

  void commit() {
    uncertain = false;
    final index = completed++;
    saved?.call(index);
  }

  Future<T> track<T>(Future<T> Function() operation) async {
    try {
      return await operation();
    } on TransferFailure catch (e) {
      throw BatchTransferFailure(e.message,
          completed: completed, uncertain: uncertain);
    }
  }
}

/// 一次选文件操作持有一个校验记录。只保留大小、文件名和首次预检摘要，
/// 不缓存文件内容或配对信息。只要选择未变，重试或换设备时仍须比对原摘要。
final class DirectSourceCheck {
  DirectSourceCheck(
      {required this.name, required this.size, String? expectedSha256})
      : _digest = expectedSha256;

  final String name;
  final int size;
  String? _digest;
  bool _changed = false;
  bool get verified => _digest != null && !_changed;
  bool get needsSelection => _changed;

  Never _reject(int index) {
    _changed = true;
    throw TransferFailure('第 ${index + 1} 个文件已变化或无法读取。请重选或移除该项，本次未发送。');
  }

  void _match(int index, String digest) {
    if (_digest != null && _digest != digest) _reject(index);
    _digest ??= digest;
  }
}

class _Source {
  final File file;
  final String name;
  final FileStat initial;
  int get size => initial.size;
  late final CoreSegments index;
  String get hash => index.sha256;
  _Source(this.file, this.name, this.initial);

  // 首遍摘要可能耗时较长，轮到后面的文件时必须再排除源文件被替换的情况。
  void checkSource({bool sending = false}) {
    final changed = sending
        ? const TransferFailure('文件在发送期间已变化')
        : const TransferFailure('文件在准备期间已变化');
    if (_type(file.path) != FileSystemEntityType.file) throw changed;
    final stat = file.statSync();
    if (stat.type != FileSystemEntityType.file ||
        stat.size != size ||
        stat.modified != initial.modified ||
        stat.changed != initial.changed) {
      throw changed;
    }
  }

  Map<String, Object> get metadata =>
      {'name': name, 'size': size, 'sha256': hash};
}

// 仅在 RD1/RD2 身份核对完成后协商，沿用同一条加密信道及连续递增的双向 nonce。
// 旧接收端会将单字节 8 视作无效 JSON 并断开，绝不退回只传第一个文件。
const _batchRequest = 8, _batchReady = 9, _notSaved = 10;
const _unsupported = TransferFailure('接收方未确认支持批量直传，请更新客户端或逐个发送');

extension _ManifestFrames on _Channel {
  Future<void> sendOffers(List<_Source> sources) async {
    if (sources.length == 1) {
      await send(utf8.encode(jsonEncode(sources.single.metadata)));
      return;
    }
    try {
      await signal(_batchRequest);
      if ((await receive(1)).single != _batchReady) throw _unsupported;
    } on Exception {
      throw _unsupported;
    }
    await send(utf8.encode(jsonEncode({
      'batch': 1,
      'files': [for (final s in sources) s.metadata]
    })));
  }

  Future<List<TransferOffer>> readOffers(bool batch) async {
    final first = await receive(2048);
    if (first.length != 1 || first.single != _batchRequest) {
      return List.unmodifiable([_offer(jsonDecode(utf8.decode(first)))]);
    }
    if (!batch) {
      await signal(0);
      throw _unsupported;
    }
    await signal(_batchReady);
    final body = utf8.decode(await receive(16 * 1024));
    final data = jsonDecode(body);
    if (data is! Map<String, dynamic> ||
        data.length != 2 ||
        data['batch'] is! int ||
        data['batch'] != 1 ||
        data['files'] is! List ||
        (data['files'] as List).length < 2 ||
        (data['files'] as List).length > directMaxFiles ||
        jsonEncode(data) != body) {
      throw const TransferFailure('批量文件清单无效');
    }
    final offers = [for (final row in data['files'] as List) _offer(row)];
    validateDirectSelection(
        [for (final o in offers) (name: o.name, size: o.size)]);
    return List.unmodifiable(offers);
  }
}

extension _BatchStream on DirectTransfer {
  Future<List<_Source>> _prepareFiles(List<File> files) async {
    if (files.isEmpty || files.length > directMaxFiles) {
      throw const TransferFailure('一次请选择 1–32 个文件');
    }
    final checks = sourceChecks?.toList(growable: false);
    if (checks != null && checks.length != files.length) {
      throw const TransferFailure('待发清单已变化，请重新选择文件。');
    }
    final sources = <_Source>[];
    // 先完成数量、重名和体积检查，超限时不读取正文也不连接接收方。
    for (final (i, file) in List<File>.of(files).indexed) {
      _check();
      final check = checks?[i];
      if (_type(file.path) != FileSystemEntityType.file) {
        if (check != null) check._reject(i);
        throw const TransferFailure('只能发送普通文件，不接受符号链接');
      }
      final anchored = file.absolute;
      final source = _Source(anchored,
          anchored.uri.pathSegments.lastOrNull ?? '', await anchored.stat());
      if (check != null &&
          (check.needsSelection ||
              check.name != source.name ||
              check.size != source.size)) {
        check._reject(i);
      }
      sources.add(source);
    }
    validateDirectSelection(
        [for (final s in sources) (name: s.name, size: s.size)]);
    onPrepared?.call(0, sources.length);
    for (var start = 0; start < sources.length;) {
      _check();
      // 小件只含一个分段。相邻小件共用一次本地核验，保持清单顺序。
      // 每组限制 8 MiB，避免大件长时间挡住进度回调和后续取消。
      var end = start + 1;
      var bytes = sources[start].size;
      if (bytes <= CoreSegments.segmentSize) {
        while (end < sources.length &&
            sources[end].size <= CoreSegments.segmentSize &&
            bytes + sources[end].size <= 8 * 1024 * 1024) {
          bytes += sources[end++].size;
        }
      }
      for (var i = start; i < end; i++) {
        sources[i].checkSource();
      }
      final List<CoreSegments> indices;
      try {
        if (end == start + 1) {
          final source = sources[start];
          indices = [
            await ReleaseCore.instance
                .segments(source.file, source.size, cancel: _stop.future)
          ];
        } else {
          indices = await ReleaseCore.instance.smallSegments([
            for (var i = start; i < end; i++)
              (file: sources[i].file, size: sources[i].size)
          ], cancel: _stop.future);
        }
      } on FormatException {
        _check();
        final range = end == start + 1 ? '${start + 1}' : '${start + 1}–$end';
        throw TransferFailure('第 $range 个文件校验失败。请检查文件是否变化、读取权限及设置中的发布核心。');
      }
      for (var i = start; i < end; i++) {
        _check();
        final source = sources[i];
        source.checkSource();
        source.index = indices[i - start];
        checks?[i]._match(i, source.hash);
        onPrepared?.call(i + 1, sources.length);
      }
      start = end;
    }
    // 长队列校验期间，较早的源也可能改变。连接前不暴露过期的文件清单。
    for (final source in sources) {
      _check();
      source.checkSource();
    }
    return sources;
  }

  // 只在已经通过分段摘要的缓冲里提前封装下一帧。在途的网络帧始终
  // 只有一帧。对端确认、用户取消和源文件状态都在写出前再次核实。
  Future<void> _sendSegment(
      Uint8List segment,
      _Channel channel,
      DirectFileDigest? file,
      _Source source,
      int base,
      TransferProgress? progress) async {
    Future<Uint8List> prepare(int start) => channel._seal(
        Uint8List.sublistView(
            segment, start, min(start + _block, segment.length)),
        file: file);

    Future<void> acknowledge() async {
      if ((await channel.receive(1)).single != 5) {
        throw const TransferFailure('未收到数据块确认');
      }
    }

    _check();
    var frame = await prepare(0);
    for (var at = 0; at < segment.length; at += _block) {
      _check();
      source.checkSource(sending: true);
      await channel._writeFrame(frame);
      _check();
      final end = min(at + _block, segment.length);
      if (end == segment.length) {
        await acknowledge();
      } else {
        // 本机运算和对端回执任一失败都会关闭连接，不会重用已分配的 nonce。
        await Future.wait<void>([
          acknowledge(),
          prepare(end).then<void>((value) {
            frame = value;
          }),
        ], eagerError: true);
      }
      _check();
      progress?.call(base + end, source.size);
    }
    _check();
  }

  Future<void> _sendItem(_Source source, _Channel channel, _BatchState state,
      TransferProgress? progress) async {
    final answer = await channel.receive(1, timeout: _decision + _idle);
    if (answer.single != 1) throw const TransferFailure('接收方未同意保存');
    _check();
    const changed = TransferFailure('文件在发送期间已变化');
    source.checkSource(sending: true);
    final input = await source.file.open();
    try {
      if (await input.length() != source.size) throw changed;
      final file = source.size >= 4096 ? DirectFileDigest(source.size) : null;
      String? smallHash;
      var done = 0;
      for (var index = 0; index < source.index.count; index++) {
        _check();
        source.checkSource(sending: true);
        final length = min(CoreSegments.segmentSize, source.size - done);
        final segment = await input.read(length);
        try {
          _check();
          if (segment.length != length ||
              !await channel.matches(segment, source.index.digestAt(index))) {
            throw changed;
          }
          if (file == null) smallHash = sha256.convert(segment).toString();
          await _sendSegment(segment, channel, file, source, done, progress);
          done += length;
        } finally {
          clearBytes(segment);
        }
      }
      if ((file?.result ?? smallHash) != source.hash ||
          done != source.size ||
          await input.length() != source.size) {
        throw changed;
      }
    } finally {
      await input.close();
    }
    _check();
    final commit = await channel._seal([2]);
    // 最后一帧获确认后仍会异步检查长度、关闭输入和封装提交信号。
    // 全部结束再核对源状态，从这里到 socket.add 之间没有异步间隔。
    _check();
    source.checkSource(sending: true);
    state.uncertain = true;
    await channel._writeFrame(commit);
    // 大文件关闭并重读后才发回执。回执不明时不得继续下一项或自动重发。
    final receipt =
        await channel.receive(1, timeout: const Duration(minutes: 5));
    if (receipt.single == _notSaved) {
      state.uncertain = false;
      throw const TransferFailure('接收方未能保存此文件，请核对目录和剩余空间');
    }
    if (receipt.single != 3) {
      throw const TransferFailure('未收到文件保存确认');
    }
    state.commit();
  }

  Future<List<File>> _receiveFiles(
      _Channel channel, _Inbox inbox, _BatchState state) async {
    final offers = await channel.readOffers(inbox.batch);
    _check();
    final plan = await Future.any<DirectSavePlan?>(
            [inbox.accept(offers), _stop.future.then((_) => null)])
        .timeout(_decision);
    _check();
    if (plan == null) {
      await channel.signal(0);
      throw const TransferFailure('已拒绝接收');
    }
    late final Directory destination;
    try {
      destination = plan._validate(offers);
    } on TransferFailure {
      await channel.signal(0);
      rethrow;
    }
    // 先检查所有已知冲突，避免因末项已有同名文件而留下本可避免的部分结果。
    for (final name in plan.names) {
      if (_type('${destination.path}/$name') != FileSystemEntityType.notFound) {
        await channel.signal(0);
        throw const TransferFailure('同名文件已存在，请更换目录');
      }
    }
    final saved = <File>[];
    for (var i = 0; i < offers.length; i++) {
      _check();
      final result = await _save(destination, offers[i], channel,
          (done, total) => inbox.progress?.call(i, done, total), state.commit,
          batch: offers.length > 1, saveName: plan.names[i]);
      saved.add(result);
    }
    return List.unmodifiable(saved);
  }
}
