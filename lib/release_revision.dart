import 'deck.dart';
import 'release_manifest.dart';

/// 只复用已经打开的项目包。不会从环境的发布历史中猜测制品或依赖关系。
final class ReleaseRevision {
  ReleaseRevision(this.source, Project project, Stage stage) {
    if (source.manifest.projectId != project.id ||
        !project.stages.any((s) => s.id == stage.id)) {
      throw const FormatException('原包不属于当前项目或环境，请重新选择。');
    }
    for (final item in source.manifest.items) {
      final targets = stage.services.where((s) => s.name == item.name);
      if (targets.isEmpty || targets.any((s) => s.template != item.template)) {
        throw FormatException('「${item.name}」缺少目标或模板已变化，请重新创建项目包。');
      }
      if (!source.files.containsKey(item.name)) {
        throw FormatException('原包缺少「${item.name}」制品，请重新导入。');
      }
    }
  }

  final ReleaseBundle source;
  late final Map<String, ReleaseItem> items = Map.unmodifiable(
      {for (final item in source.manifest.items) item.name: item});
  static bool sameFile(ReleaseItem a, ReleaseItem b) =>
      a.sha256 == b.sha256 && a.size == b.size && a.fileName == b.fileName;

  // 允许的起点是精确匹配的版本集合，仅改变填写顺序不形成新策略。
  static bool sameAllowedFrom(List<String> a, List<String> b) =>
      a.length == b.length && a.toSet().containsAll(b);

  static bool unchanged(ReleaseItem old, ReleaseItem item) =>
      sameFile(old, item) &&
      old.version == item.version &&
      old.compatibility == item.compatibility &&
      sameAllowedFrom(old.allowedFrom, item.allowedFrom) &&
      old.dependsOn.length == item.dependsOn.length &&
      old.dependsOn.toSet().containsAll(item.dependsOn);

  static String changes(ReleaseItem old, ReleaseItem item) {
    final labels = <String>[
      if (!sameFile(old, item)) '更换制品',
      if (item.version != old.version) '${old.version} → ${item.version}',
      if (old.dependsOn.length != item.dependsOn.length ||
          !old.dependsOn.toSet().containsAll(item.dependsOn))
        '依赖变更',
      if (old.compatibility != item.compatibility) '兼容说明变更',
      if (!sameAllowedFrom(old.allowedFrom, item.allowedFrom))
        old.allowedFrom.isEmpty
            ? '新增升级起点限制'
            : item.allowedFrom.isEmpty
                ? '解除升级起点限制'
                : '升级起点变化',
    ];
    return labels.isEmpty ? '沿用原版' : labels.join('  ·  ');
  }

  void check(ReleaseItem item, {required bool reuse}) {
    final previous = items[item.name];
    if (previous == null || previous.template != item.template) {
      throw const FormatException('服务或部署类型与原包不一致。');
    }
    if (reuse &&
        (!sameFile(previous, item) || previous.version != item.version)) {
      throw FormatException('「${item.name}」原制品与清单不符，请重新打开可信项目包。');
    }
    if (previous.version == item.version && !sameFile(previous, item)) {
      throw FormatException('「${item.name}」已更换制品，请使用新的服务版本。');
    }
  }
}
