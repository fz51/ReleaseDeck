import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/settings.dart';
import 'package:releasedeck/updates.dart';
import 'package:releasedeck/workbench.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../tools/windows_e2e/app.dart' as acceptance;
import '../tools/windows_e2e/configuration.dart';

class _OfflineReleases extends ReleaseUpdates {
  static const tag = 'v0.1.0-preview-402';
  static const base = 'https://github.com/fz51/ReleaseDeck/releases';
  int checks = 0;
  UpdateFailure? failure;

  @override
  Future<UpdateInfo> check(String currentTag) async {
    checks++;
    if (failure != null) throw failure!;
    return ReleaseUpdates.select([
      {
        'draft': false,
        'prerelease': true,
        'tag_name': tag,
        'html_url': '$base/tag/$tag',
        'assets': [
          for (final name in ['ReleaseDeck-windows-x64.zip', 'SHA256SUMS'])
            {
              'name': name,
              'size': 100,
              'state': 'uploaded',
              'browser_download_url': '$base/download/$tag/$name',
            },
        ],
      }
    ], currentTag, platform: 'windows');
  }
}

void main() {
  test('Windows验收同名现场与同名实例须保留精确选择及待核对绑定', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = DeckStore(prefs);
    final fixture = createConfigurationFixture();
    await store.save(fixture.deck);
    await store.savePreferences(fixture.preferences);
    await prefs.reload();
    final deck = store.load();
    final options = store.preferences();
    final target = configurationTarget(deck, options);
    expect(deck.toJson()['schema'], 2);
    expect(target.stage.site, '隔离现场');
    expect(target.service.instanceName, '验收实例-c');
    expect(deck.receiptFor(target), fixture.deck.receipts.values.single);
    expect(deck.targets.map(deck.receiptFor).whereType<String>(), hasLength(1));
    expect(
        matchesConfigurationSnapshot(
            deck: deck,
            preferences: options,
            deckJSON: jsonEncode(fixture.deck),
            preferencesJSON: jsonEncode(fixture.preferences)),
        isTrue);
    for (final changed in [
      {'projectId': ''},
      {'stageId': ''},
      {'stageId': target.project.stages.first.id},
      {'instanceId': target.stage.services.first.instanceId},
      {'dailyCheck': false},
      {'showHiddenRemote': true},
      {'preflightParallelism': 1},
      {'storageReserveMiB': 0},
      {'storageReserveMiB': -1},
    ]) {
      final altered =
          Preferences.parse(jsonEncode({...options.toJson(), ...changed}));
      expect(() => configurationTarget(deck, altered), throwsStateError);
    }
    expect(() => configurationTarget(deck.withReceipt(target, null), options),
        throwsStateError);
    expect(
        () => configurationTarget(
            deck.withPin(target.service.pinKey, 'other'), options),
        throwsStateError);
  });

  for (final size in [const Size(1280, 720), const Size(800, 600)]) {
    testWidgets('Windows验收 $size 启动后通过真实设置入口检查更新，失败和限流保留配置', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = AcceptanceStore(prefs);
      final fixture = createConfigurationFixture();
      await store.save(fixture.deck);
      await store.savePreferences(fixture.preferences);
      final updates = _OfflineReleases();

      Future<SettingsPage> launch() async {
        await tester.pumpWidget(ReleaseDeck(
            store: store,
            initial: store.load(),
            checkOnLaunch: true,
            updates: updates));
        await tester.pumpAndSettle();
        final deck = store.load();
        final target = configurationTarget(deck, store.preferences());
        final summary =
            tester.widget<WorkbenchSummary>(find.byType(WorkbenchSummary));
        expect(summary.target.destination, target.destination);
        expect(summary.trusted, isTrue);
        expect(summary.waiting, deck.receiptFor(target));
        final open = acceptance.settingsAction();
        expect(open, isNotNull);
        open!();
        await tester.pumpAndSettle();
        var done = false;
        final scrolling = acceptance.scrollToUpdates().then((_) => done = true);
        for (var i = 0; i < 35 && !done; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(done, isTrue);
        await scrolling;
        await tester.pumpAndSettle();
        return tester.widget<SettingsPage>(find.byType(SettingsPage));
      }

      final page = await launch();
      expect(updates.checks, 1);
      await store.waitForCheck(page.updates.checkedAt, page.updates.latestTag);
      await expectLater(store.waitForCheck(page.updates.checkedAt, 'wrong'),
          throwsStateError);
      expect(acceptance.actionButton('选择目录并下载'), isNotNull);
      updates.failure = const UpdateFailure('GitHub 限流');
      await page.updates.check();
      await tester.pumpAndSettle();
      expect(acceptance.actionButton('选择目录并下载'), isNull);
      final attempted = store.lastAttempt;
      await expectLater(
          store.waitForCheck(page.updates.checkedAt, page.updates.latestTag),
          throwsStateError);
      expect(attempted.failed, isTrue);
      expect(attempted.tag, _OfflineReleases.tag);
      updates.failure = const UpdateFailure('等待恢复', deferred: true);
      await page.updates.check();
      await tester.pumpAndSettle();
      expect(store.lastAttempt, attempted);
      await tester.pumpWidget(const SizedBox.shrink());
      await prefs.reload();
      final restarted = await launch();
      expect(updates.checks, 3);
      expect(restarted.updates.available, isTrue);
      expect(acceptance.actionButton('选择目录并下载'), isNull);
      expect(prefs.getString('releaseDeck.v1'), jsonEncode(fixture.deck));
      expect(prefs.getString('releaseDeck.preferences.v1'),
          jsonEncode(fixture.preferences));
      expect(tester.takeException(), isNull);
    });
  }

  test('Windows验收按配置语义核对模型往返，字段顺序变化不应阻断启动', () async {
    SharedPreferences.setMockInitialValues({});
    final disk = await SharedPreferences.getInstance();
    final store = DeckStore(disk);
    const service = Service(
        name: '接口',
        instanceName: '节点甲',
        host: 'isolated.invalid',
        user: 'isolated',
        root: '~/isolated');
    const stage = Stage('验收', site: '隔离现场', services: [service]);
    const project = Project('隔离验收', stages: [stage]);
    final deck = Deck(
            projects: const [project],
            pins: {service.pinKey: 'isolated-fingerprint'})
        .withReceipt(const Target(project, stage, service), 'a' * 32);
    final preferences = Preferences(
        theme: ThemeMode.dark,
        project: project.name,
        stage: stage.name,
        service: service.name,
        instanceId: service.instanceId,
        textPercent: 110,
        terminalFontSize: 18,
        autoCheck: true,
        sessionMinutes: 0);
    await store.save(deck);
    await store.savePreferences(preferences);
    final deckJSON = disk.getString('releaseDeck.v1')!;
    final optionsJSON = disk.getString('releaseDeck.preferences.v1')!;
    await disk.reload();
    expect(
        matchesConfigurationSnapshot(
            deck: store.load(),
            preferences: store.preferences(),
            deckJSON: deckJSON,
            preferencesJSON: optionsJSON),
        isTrue);
    expect(disk.getString('releaseDeck.v1'), deckJSON);
    expect(disk.getString('releaseDeck.preferences.v1'), optionsJSON);
    expect(store.load().receiptFor(store.load().targets.single), 'a' * 32);
  });

  test('Windows验收允许JSON对象字段重排，保留终端字号等非默认值', () {
    const deck = Deck();
    const preferences = Preferences(
        theme: ThemeMode.dark,
        textPercent: 110,
        terminalFontSize: 18,
        autoCheck: true,
        sessionMinutes: 0);
    final reordered = Map<String, dynamic>.fromEntries(
        preferences.toJson().entries.toList().reversed);
    expect(
        matchesConfigurationSnapshot(
            deck: deck,
            preferences: preferences,
            deckJSON: jsonEncode(deck),
            preferencesJSON: jsonEncode(reordered)),
        isTrue);
    reordered['terminalFontSize'] = 14;
    expect(
        matchesConfigurationSnapshot(
            deck: deck,
            preferences: preferences,
            deckJSON: jsonEncode(deck),
            preferencesJSON: jsonEncode(reordered)),
        isFalse);
    expect(
        matchesConfigurationSnapshot(
            deck: deck,
            preferences: preferences,
            deckJSON: '{',
            preferencesJSON: jsonEncode(preferences.toJson())),
        isFalse);
  });

  test('Windows验收不能把真实配置值变化当成字段重排', () {
    const service = Service(
        name: '接口', host: 'isolated.invalid', user: 'isolated', root: '~/case');
    const stage = Stage('验收', services: [service]);
    const project = Project('隔离', stages: [stage]);
    final deck = Deck(
            projects: const [project],
            pins: {service.pinKey: 'original-fingerprint'})
        .withReceipt(const Target(project, stage, service), 'b' * 32);
    final preferences = Preferences(
        project: project.name,
        stage: stage.name,
        service: service.name,
        instanceId: service.instanceId,
        textPercent: 110,
        terminalFontSize: 18,
        sessionMinutes: 0);
    final deckJSON = jsonEncode(deck);
    final optionsJSON = jsonEncode(preferences.toJson());
    final changed = deck.withPin(service.pinKey, 'changed-fingerprint');
    expect(
        matchesConfigurationSnapshot(
            deck: changed,
            preferences: preferences,
            deckJSON: deckJSON,
            preferencesJSON: optionsJSON),
        isFalse);
    expect(
        matchesConfigurationSnapshot(
            deck: deck,
            preferences: const Preferences(),
            deckJSON: deckJSON,
            preferencesJSON: optionsJSON),
        isFalse);
  });
}
