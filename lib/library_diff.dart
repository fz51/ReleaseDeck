import 'release_manifest.dart';

final class LibraryItemDifference {
  const LibraryItemDifference._(
      this.name, this.before, this.after, this.changes);
  final String name;
  final ReleaseItem? before, after;
  final List<String> changes;
  bool get added => before == null;
  bool get removed => after == null;
  bool get changed => changes.isNotEmpty;
}

/// 仅比较清单元数据，不把相同版本标签视作相同制品，也不解释兼容说明为脚本。
final class LibraryDifference {
  LibraryDifference(ReleaseManifest before, ReleaseManifest after) {
    if (before.projectId != after.projectId) {
      throw const FormatException('不同项目的清单不能比较。');
    }
    final old = {for (final item in before.items) item.name: item};
    final next = {for (final item in after.items) item.name: item};
    final rows = <LibraryItemDifference>[];
    for (final name in [
      ...after.ordered.map((item) => item.name),
      ...before.ordered
          .where((item) => !next.containsKey(item.name))
          .map((item) => item.name)
    ]) {
      final a = old[name], b = next[name];
      final changes = <String>[];
      if (a == null) {
        changes.add('新增服务');
      } else if (b == null) {
        changes.add('删除服务');
      } else {
        if (a.version != b.version) changes.add('服务版本变化');
        if (a.sha256 != b.sha256) changes.add('制品内容变化');
        if (a.size != b.size) changes.add('制品大小变化');
        if (a.fileName != b.fileName) changes.add('制品文件名变化');
        if (a.template != b.template) changes.add('部署类型变化');
        if (a.compatibility != b.compatibility) changes.add('约束说明变化');
        if (a.allowedFrom.length != b.allowedFrom.length ||
            !a.allowedFrom.toSet().containsAll(b.allowedFrom)) {
          changes.add('升级起点变化');
        } else if (a.allowedFrom.join('\u0000') !=
            b.allowedFrom.join('\u0000')) {
          changes.add('升级起点顺序变化');
        }
        if (a.dependsOn.toSet().length != b.dependsOn.toSet().length ||
            !a.dependsOn.toSet().containsAll(b.dependsOn)) {
          changes.add('依赖变化');
        } else if (a.dependsOn.join('\u0000') != b.dependsOn.join('\u0000')) {
          changes.add('依赖顺序变化');
        }
      }
      rows.add(LibraryItemDifference._(name, a, b, List.unmodifiable(changes)));
    }
    items = List.unmodifiable(rows);
    final notes = <String>[];
    if (before.version != after.version) {
      notes.add('项目版本 ${before.version} → ${after.version}');
    }
    if (before.project != after.project) notes.add('项目名称变化');
    if (before.items.map((item) => item.name).join('\u0000') !=
        after.items.map((item) => item.name).join('\u0000')) {
      notes.add('清单服务顺序变化');
    }
    final added = rows.where((row) => row.added).length;
    final removed = rows.where((row) => row.removed).length;
    final changed =
        rows.where((row) => !row.added && !row.removed && row.changed).length;
    if (added + removed + changed > 0) {
      notes.add('新增 $added · 删除 $removed · 修改 $changed');
    }
    same = before.digest == after.digest;
    if (!same && notes.isEmpty) notes.add('清单元数据变化');
    summary = List.unmodifiable(notes);
  }
  late final List<LibraryItemDifference> items;
  late final List<String> summary;
  late final bool same;
}
