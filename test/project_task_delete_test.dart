import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/project_task_history.dart';

import 'project_task_history_fixtures.dart';

class _RejectStore extends DeckStore {
  _RejectStore(super.preferences);
  bool reject = false;
  @override
  Future<void> save(Deck deck) async {
    if (reject) throw StateError('fixture-only save failure');
    await super.save(deck);
  }
}

Future<void> _tap(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder);
  await t.tap(finder);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('第二次确认取消或保存失败不清历史；删除成功才清固定项目本机索引', (t) async {
    final f = (await t.runAsync(HistoryFixture.create))!;
    addTearDown(f.link.dispose);
    final run =
        (await t.runAsync(() => f.task('a' * 32, at: DateTime.utc(9999))))!;
    await f.store.save(f.store.load().withReceipt(
        run.steps.first.target, run.requestFor(run.steps.first, 'deploy')));
    final before = f.preferences.getString(ProjectTaskHistoryStore.key);
    final records = List<String>.of(f.store.projectRecords);
    final store = _RejectStore(f.preferences);
    await t.pumpWidget(ReleaseDeck(
        store: store, initial: store.load(), transport: f.transport));
    await t.pumpAndSettle();
    Future<void> ask() async {
      await _tap(t, find.byTooltip('管理配置'));
      await _tap(t, find.text('移除当前项目'));
      await _tap(t, find.text('从本机移除'));
      expect(find.text('仍有请求待核对'), findsOneWidget);
    }

    await ask();
    await _tap(t, find.text('取消'));
    expect(store.load().projects.single.id, f.project.id);
    expect(f.preferences.getString(ProjectTaskHistoryStore.key), before);
    expect(store.projectRecords, records);
    expect(store.load().receipts, isNotEmpty);
    await ask();
    store.reject = true;
    await _tap(t, find.text('已核实并移除记录'));
    expect(store.load().projects.single.id, f.project.id);
    expect(f.preferences.getString(ProjectTaskHistoryStore.key), before);
    expect(store.projectRecords, records);
    store.reject = false;
    await ask();
    await _tap(t, find.text('已核实并移除记录'));
    for (var i = 0; i < 50 && store.projectRecords.isNotEmpty; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump();
    }
    expect(store.load().projects, isEmpty);
    expect(store.projectRecords, isEmpty);
    expect(f.preferences.getString(ProjectTaskHistoryStore.key), isNot(before));
    expect(f.transport.calls, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
}
