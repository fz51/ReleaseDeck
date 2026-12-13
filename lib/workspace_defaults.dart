import 'deck.dart';
import 'preferences.dart';

// 旧版只有名称，在当前父级内唯一时才使用。已有标识失效时，不让重名项接管。
Project? defaultProject(Deck deck, Preferences prefs) => deck.projects
    .where((p) => prefs.projectId.isNotEmpty
        ? p.id == prefs.projectId
        : prefs.project.isNotEmpty && p.name == prefs.project)
    .singleOrNull;

Stage? defaultStage(Project? project, Preferences prefs) {
  if (project == null ||
      (prefs.projectId.isNotEmpty
          ? project.id != prefs.projectId
          : prefs.project.isNotEmpty && project.name != prefs.project)) {
    return null;
  }
  return project.stages
      .where((s) => prefs.stageId.isNotEmpty
          ? s.id == prefs.stageId
          : prefs.stage.isNotEmpty && s.name == prefs.stage)
      .singleOrNull;
}

Service? defaultService(Stage? stage, Preferences prefs) {
  if (stage == null ||
      (prefs.stageId.isNotEmpty
          ? stage.id != prefs.stageId
          : prefs.stage.isNotEmpty && stage.name != prefs.stage)) {
    return null;
  }
  return stage.services
      .where((s) => prefs.instanceId.isNotEmpty
          ? s.instanceId == prefs.instanceId
          : prefs.service.isNotEmpty && s.name == prefs.service)
      .singleOrNull;
}
