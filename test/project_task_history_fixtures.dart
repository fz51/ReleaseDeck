import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/project_task_history.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'widget_test.dart' show TestTransport;

class HistoryFixture {
  HistoryFixture(this.preferences, this.store, this.history, this.project,
      this.link, this.transport);
  final SharedPreferences preferences;
  final DeckStore store;
  final ProjectTaskHistoryStore history;
  final Project project;
  final ProjectLink link;
  final TestTransport transport;
  static Future<HistoryFixture> create() async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final store = DeckStore(preferences);
    final project = Project('订单平台', id: '1' * 32, stages: [
      Stage('生产', id: '2' * 32, protected: true, services: [
        Service(
            name: 'API',
            instanceName: '实例 A',
            id: '5' * 32,
            instanceId: '6' * 32,
            host: 'PRIVATE-HOST.test',
            user: 'PRIVATE-USER',
            root: '~/PRIVATE-ROOT/a'),
        Service(
            name: 'API',
            instanceName: '实例 B',
            id: '5' * 32,
            instanceId: '7' * 32,
            host: 'PRIVATE-HOST.test',
            user: 'PRIVATE-USER',
            root: '~/PRIVATE-ROOT/b'),
      ]),
      Stage('测试', id: '3' * 32, services: [
        Service(
            name: 'API',
            instanceName: '测试实例',
            id: '5' * 32,
            instanceId: '8' * 32,
            host: 'OTHER-HOST.test',
            user: 'test',
            root: '~/OTHER-ROOT'),
      ]),
    ]);
    await store.save(Deck(projects: [
      project
    ], pins: {
      for (final stage in project.stages)
        for (final service in stage.services) service.pinKey: 'PRIVATE-PIN'
    }));
    final transport = TestTransport()..fingerprint = 'PRIVATE-PIN';
    final link = ProjectLink(
        store: store,
        transport: transport,
        auth: (_) async => const Auth('fixture-only'),
        confirm: (_, __) async => true);
    return HistoryFixture(
        preferences,
        store,
        ProjectTaskHistoryStore(preferences),
        store.load().projects.single,
        link,
        transport);
  }

  Future<ProjectRun> task(String id,
      {int stage = 0,
      String version = 'v2',
      List<StepState>? states,
      String current = 'v1',
      ReleaseManifest? manifest,
      DateTime? at}) async {
    final scope = project.stages[stage];
    final plan = manifest ??
        ReleaseManifest(
            project: project.name,
            projectId: project.id,
            version: version,
            items: [
              ReleaseItem(
                  name: 'API',
                  fileName: 'app.zip',
                  version: version,
                  sha256: 'b' * 64,
                  size: 3)
            ]);
    final run = ProjectRun(
        project: project,
        stage: scope,
        manifest: plan,
        files: const {},
        link: link,
        id: id);
    for (final step in run.steps) {
      step.state = states?[step.index] ?? StepState.changed;
      step.current = current;
      step.runtime = 'files';
      step.pinned = 'PRIVATE-PIN';
      step.detail =
          'PRIVATE-LOG password=fixture-value /PRIVATE/PATH user@PRIVATE-HOST';
    }
    final record = ProjectRecord(
        id, scope.id, run.plan, plan, at ?? DateTime.now().toUtc(),
        recoveryProof: 'PRIVATE-RECOVERY-PROOF');
    await store.saveProjectRecords(
        [record.encode(), ...store.projectRecords.take(39)]);
    final trust = await history.begin(run, store);
    await history.capture(run, store, trustAtStart: trust);
    return run;
  }
}
