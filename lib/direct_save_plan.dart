part of 'direct_transfer.dart';

/// 只在接收设备使用。null 表示拒绝整批，不向对端发送目录、冲突或改名信息。
typedef PlannedAcceptance = Future<DirectSavePlan?> Function(
    List<TransferOffer> offers);

/// 保存位置和文件名与收到的这一批请求绑定。仅预览冲突不等于同意另存。
final class DirectSavePlan {
  final Directory directory;
  final List<String> names;
  // 保留首次预览时的冲突清单，手动改名不会改变目录快照，也不会重新选号。
  final List<String> _suggested;
  final List<TransferOffer> _offers;
  final bool _approved;
  final FileStat? _snapshot;

  DirectSavePlan._(this.directory, this._offers, this.names, this._approved,
      [this._snapshot, List<String>? suggested])
      : _suggested = suggested ?? names;

  /// 旧入口没有提供冲突授权，保留原始名称，任何同名目标都会阻止保存。
  static PlannedAcceptance _original(BatchAcceptance accept) {
    return (offers) async {
      final directory = await accept(offers);
      if (directory == null) return null;
      return DirectSavePlan._(DirectTransfer._destination(directory), offers,
          List.unmodifiable(offers.map((e) => e.name)), true);
    };
  }

  /// 只检查原名和候选名，不枚举目录，不创建文件或占位符。先保留整批原名，
  /// 这样先到的重名文件不会占用后面文件的合法原名。
  factory DirectSavePlan.preview(Directory folder, List<TransferOffer> offers,
      {bool reviewNames = false}) {
    validateDirectSelection(
        [for (final item in offers) (name: item.name, size: item.size)]);
    final directory = DirectTransfer._destination(folder);
    final snapshot = directory.statSync();
    final reserved = offers.map((e) => e.name.toLowerCase()).toSet();
    final output = <String>[];
    var changed = false;
    var probes = 0;
    for (final item in offers) {
      final name = item.name;
      final kind = _type('${directory.path}/$name');
      if (kind == FileSystemEntityType.notFound) {
        output.add(name);
        continue;
      }
      if (kind != FileSystemEntityType.file) {
        throw const TransferFailure('同名目标不是普通文件，请更换目录。');
      }
      changed = true;
      for (var n = 2;; n++) {
        // 限制整批探测次数，不在拥挤目录中无界搜索。
        if (++probes > 1024) throw const TransferFailure('目录中同名文件过多，请更换目录。');
        final copy = _copyName(name, n);
        if (reserved.contains(copy.toLowerCase()) ||
            _type('${directory.path}/$copy') != FileSystemEntityType.notFound) {
          continue;
        }
        validateDirectFile(copy, item.size);
        reserved.add(copy.toLowerCase());
        output.add(copy);
        break;
      }
    }

    return DirectSavePlan._(directory, List.unmodifiable(offers),
        List.unmodifiable(output), !changed && !reviewNames, snapshot);
  }

  int get conflictCount => _offers
      .asMap()
      .keys
      .where((i) => _suggested[i] != _offers[i].name)
      .length;
  bool get hasConflicts => conflictCount > 0;
  bool get needsConfirmation => !_approved;

  String suggestedName(int index) => _suggested[index];
  String extension(int index) => _extension(_offers[index].name);

  /// 改名只更新本机预览，之前即使批准过也必须对整个新计划再次确认。
  DirectSavePlan rename(int index, String name) {
    if (index < 0 || index >= names.length || _snapshot == null) {
      throw const TransferFailure('接收请求已变化，请重新选择保存位置。');
    }
    validateDirectFile(name, _offers[index].size);
    final suffix = extension(index);
    if (_extension(name) != suffix) {
      throw TransferFailure(
          suffix.isEmpty ? '原文件没有扩展名，请勿添加扩展名。' : '请保留原扩展名 $suffix，区分大小写。');
    }
    final key = name.toLowerCase();
    if (_suggested[index] != _offers[index].name &&
        key == _offers[index].name.toLowerCase()) {
      throw const TransferFailure('原名已被占用，请换一个名称。');
    }
    for (var i = 0; i < names.length; i++) {
      if (i != index &&
          (_offers[i].name.toLowerCase() == key ||
              names[i].toLowerCase() == key)) {
        throw const TransferFailure('名称与本批其他文件的原名或保存名重复。');
      }
    }
    final output = List<String>.of(names)..[index] = name;
    validateDirectSelection([
      for (final (i, item) in _offers.indexed)
        (name: output[i], size: item.size)
    ]);
    final target = _checkDirectory();
    if (_type('${target.path}/$name') != FileSystemEntityType.notFound) {
      throw const TransferFailure('该名称已被占用，请换一个名称。');
    }
    return DirectSavePlan._(directory, _offers, List.unmodifiable(output),
        false, _snapshot, _suggested);
  }

  /// 只确认预览原样展示的名称。确认后即使目录有变化也不再重新选号。
  DirectSavePlan confirm() =>
      DirectSavePlan._(directory, _offers, names, true, _snapshot, _suggested);
  DirectSavePlan keepBoth() => confirm();

  Directory _validate(List<TransferOffer> offers) {
    if (!_approved) throw const TransferFailure('没有确认保存名，未保存文件。');
    if (offers.length != _offers.length) throw const TransferFailure('接收请求已变化');
    for (var i = 0; i < offers.length; i++) {
      if (!identical(_offers[i], offers[i])) {
        throw const TransferFailure('接收请求已变化');
      }
    }
    return _checkDirectory();
  }

  Directory _checkDirectory() {
    final target = DirectTransfer._destination(directory);
    if (target.path != directory.path) throw const TransferFailure('保存目录已变化');
    // 人工核对期间若目录已被移动、替换或原冲突已消失，作废预览。
    // 文件系统时间精度不一，最终仍由系统逐项原子排他发布。
    final snapshot = _snapshot;
    if (snapshot != null) {
      const changed = TransferFailure('目录内容已变化，请重新选择保存位置');
      final now = target.statSync();
      if (now.type != FileSystemEntityType.directory ||
          snapshot.changed != now.changed ||
          snapshot.modified != now.modified) {
        throw changed;
      }
      for (var i = 0; i < names.length; i++) {
        final name = _offers[i].name;
        final expected = name == _suggested[i]
            ? FileSystemEntityType.notFound
            : FileSystemEntityType.file;
        if (_type('${target.path}/$name') != expected) throw changed;
      }
    }
    return target;
  }

  static String _extension(String original) {
    final compound = RegExp(r'\.tar\.(?:gz|bz2|xz|zst)$', caseSensitive: false)
        .firstMatch(original);
    final dot = compound?.start ?? original.lastIndexOf('.');
    return dot > 0 ? original.substring(dot) : '';
  }

  static String _copyName(String original, int index) {
    final extension = _extension(original);
    final stem = original.substring(0, original.length - extension.length);
    final suffix = ' ($index)$extension';
    var budget = 255 - utf8.encode(suffix).length;
    // 按完整 Unicode 码点保留前缀，决不为了编号截断扩展名。
    final prefix = StringBuffer();
    for (final rune in stem.runes) {
      final char = String.fromCharCode(rune);
      budget -= utf8.encode(char).length;
      if (budget < 0) break;
      prefix.write(char);
    }
    if (prefix.isEmpty) throw const TransferFailure('文件扩展名过长，无法安全编号，请更换目录。');
    return '${prefix.toString().trimRight()}$suffix';
  }
}
