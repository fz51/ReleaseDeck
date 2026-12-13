import 'dart:convert';
import 'dart:io';

import 'core_engine.dart';
import 'server_compare_local.dart';
import 'server_connection.dart';
import 'server_preview.dart';

typedef CompareSteps = Future<List<int>> Function(List<int>, List<int>);

/// A row is created only after both sources have passed preview redaction.
/// Line numbers are one-based. An absent number means insertion or removal.
typedef ComparedLine = ({int? left, int? right, String text});
typedef ChangeBlock = ({int start, int end});

class ComparedText {
  const ComparedText._(this.rows, this.changes, this.leftTerminated,
      this.rightTerminated, this.removed, this.added);
  final List<ComparedLine> rows;
  final List<ChangeBlock> changes;
  final bool leftTerminated, rightTerminated;
  final int removed, added;

  bool get same => changes.isEmpty && leftTerminated == rightTerminated;
  String? get ending => leftTerminated == rightTerminated
      ? null
      : leftTerminated
          ? '仅左侧有末尾换行'
          : '仅右侧有末尾换行';

  /// The synthetic empty field after a final newline is not a physical line.
  static List<String> _lines(String text) {
    if (text.isEmpty) return const [];
    final end = text.endsWith('\n') ? text.length - 1 : text.length;
    var count = 1;
    for (var i = 0; i < end; i++) {
      if (text.codeUnitAt(i) == 10 && ++count > 4096) {
        throw const ServerPreviewFailure('单个文本超过 4096 行，无法对比。');
      }
    }
    return text.substring(0, end).split('\n');
  }

  static Future<ComparedText> forDraft(String original, String value,
      {CompareSteps? compute}) {
    if (serverPreviewDisplay(original) != original ||
        serverPreviewDisplay(value) != value) {
      throw const ServerPreviewFailure('无法核对含敏感字段的副本。');
    }
    return _diff(original, value, compute ?? ReleaseCore.instance.lineChanges);
  }

  static Future<ComparedText> _diff(
      String a, String b, CompareSteps compute) async {
    final left = _lines(a), right = _lines(b);
    // Per-comparison interning. Even the local Go worker sees neither names
    // nor paths, line contents, credentials or reusable hashes of the text.
    final table = <String, int>{};
    int encode(String text) => table.putIfAbsent(text, () => table.length + 1);
    final one = left.map(encode).toList(growable: false);
    final two = right.map(encode).toList(growable: false);
    const invalid = ServerPreviewFailure('无法核对行差异，请在设置中检测本机核心。');
    final List<int> steps;
    try {
      steps = await compute(one, two);
    } catch (_) {
      throw invalid;
    }
    if (steps.length > one.length + two.length) throw invalid;
    var i = 0, j = 0, removed = 0, added = 0;
    final rows = <ComparedLine>[];
    final blocks = <ChangeBlock>[];
    int? start;
    void finish() {
      if (start != null) blocks.add((start: start!, end: rows.length));
      start = null;
    }

    for (final step in steps) {
      if (step == 0 &&
          i < left.length &&
          j < right.length &&
          left[i] == right[j]) {
        finish();
        rows.add((left: i + 1, right: j + 1, text: left[i]));
        i++;
        j++;
      } else if (step == -1 && i < left.length) {
        start ??= rows.length;
        rows.add((left: i + 1, right: null, text: left[i++]));
        removed++;
      } else if (step == 1 && j < right.length) {
        start ??= rows.length;
        rows.add((left: null, right: j + 1, text: right[j++]));
        added++;
      } else {
        throw invalid;
      }
    }
    if (i != left.length || j != right.length) throw invalid;
    finish();
    return ComparedText._(List.unmodifiable(rows), List.unmodifiable(blocks),
        a.endsWith('\n'), b.endsWith('\n'), removed, added);
  }
}

bool canCompareText(ServerFile file) {
  try {
    checkServerPreview(file);
    return true;
  } on ServerPreviewFailure {
    return false;
  }
}

typedef SideBySideLine = ({ComparedLine? left, ComparedLine? right});

/// Within a replacement, pair deleted and added rows by position. A gap in
/// either column stays blank instead of borrowing a line from the next match.
List<SideBySideLine> sideBySide(List<ComparedLine> rows, int start, int end) {
  final result = <SideBySideLine>[];
  var pos = start;
  while (pos < end) {
    final row = rows[pos];
    if (row.left != null && row.right != null) {
      result.add((left: row, right: row));
      pos++;
      continue;
    }
    final left = <ComparedLine>[], right = <ComparedLine>[];
    while (pos < end) {
      final next = rows[pos];
      if (next.left != null && next.right != null) break;
      (next.left == null ? right : left).add(next);
      pos++;
    }
    for (var i = 0; i < left.length || i < right.length; i++) {
      result.add((
        left: i < left.length ? left[i] : null,
        right: i < right.length ? right[i] : null
      ));
    }
  }
  return result;
}

/// Only the actual objects of a single, unambiguous directory snapshot
/// can participate. A path supplied by a text field never becomes a target.
class CompareSelection {
  factory CompareSelection(ServerFile file, List<ServerFile> snapshot) {
    final names = <String>{}, duplicate = <String>{};
    for (final entry in snapshot) {
      if (!names.add(entry.path)) duplicate.add(entry.path);
    }
    if (!canCompareText(file) ||
        !snapshot.any((f) => identical(file, f)) ||
        duplicate.contains(file.path)) {
      throw const ServerPreviewFailure('目录条目已变化或不支持对比，请刷新后重新选择。');
    }
    final folder = file.path.substring(0, file.path.lastIndexOf('/') + 1);
    return CompareSelection._(
        file,
        List.unmodifiable(snapshot.where((f) =>
            f.path != file.path &&
            !duplicate.contains(f.path) &&
            f.path == folder + f.name &&
            canCompareText(f))));
  }

  const CompareSelection._(this.file, this.options);
  final ServerFile file;
  final List<ServerFile> options;

  Future<ComparedText> compare({
    ServerFile? remote,
    File? local,
    required Future<String> Function(ServerFile) read,
    required bool Function() isCurrent,
    required Future<void> Function() checkIdentity,
    CompareSteps? computeSteps,
  }) async {
    if ((remote == null) == (local == null) ||
        remote != null && !options.any((f) => identical(f, remote))) {
      throw const ServerPreviewFailure('请选择同一目录中的另一份文本，或选择本机文件。');
    }

    const denied = ServerPreviewFailure('连接授权已变化，请重新连接后对比。');
    Future<void> guard() async {
      if (!isCurrent()) throw denied;
      try {
        await checkIdentity();
      } catch (_) {
        throw denied;
      }
      if (!isCurrent()) throw denied;
    }

    final localPin = LocalComparisonPin();
    Future<String> source(ServerFile? target) async {
      await guard();
      final String text;
      try {
        text = target != null
            ? await read(target)
            : await readLocalComparison(local!,
                isCurrent: isCurrent, pin: localPin);
      } on ServerPreviewFailure {
        rethrow;
      } catch (_) {
        throw const ServerPreviewFailure('无法读取对比文本，请核对权限和文件状态。');
      }
      await guard();
      // The production reader enforces the byte limit on the original file.
      // Redaction can expand very small values, so also cap the display copy.
      if (text.length > serverPreviewLimit * 2 ||
          utf8.encode(text).length > serverPreviewLimit * 2) {
        throw const ServerPreviewFailure('文本过长，请选择较小的文件。');
      }
      return serverPreviewDisplay(text);
    }

    final a = await source(file);
    final b = await source(remote);
    final result = await ComparedText._diff(
        a, b, computeSteps ?? ReleaseCore.instance.lineChanges);
    // A server read pins raw bytes to this exact listing entry. Check both
    // again after the worker returns before showing even a partial result.
    if (await source(file) != a || await source(remote) != b) {
      throw const ServerPreviewFailure('对比期间文本已变化，请刷新目录后重新选择。');
    }
    await guard();
    return result;
  }
}
