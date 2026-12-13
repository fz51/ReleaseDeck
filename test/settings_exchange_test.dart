import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/settings.dart';
import 'package:releasedeck/workspace_exchange.dart';
import 'widget_test.dart' as app;
import 'package:releasedeck/deck.dart';

void main() {
  testWidgets('设置页导入立即刷新工作台，独立保存终端字号，不自动连接', (t) async {
    final ssh = app.TestTransport();
    final store = await app.setup(t, const Size(1180, 790), const Deck(), ssh);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.comma);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
    Future<void> tap(Finder f) async {
      if (f.evaluate().isEmpty) {
        await t.scrollUntilVisible(f, 240,
            scrollable: find
                .descendant(
                    of: find.byType(SettingsPage),
                    matching: find.byType(Scrollable))
                .first);
      }
      await t.ensureVisible(f);
      await t.pumpAndSettle();
      await t.tap(f);
      await t.pumpAndSettle();
    }

    await tap(find.byKey(const ValueKey('settings.terminalSize')));
    await tap(find.text('18 px').last);
    await tap(find.byKey(const ValueKey('settings.exchange')));
    final exchange =
        WorkspaceExchange.export([app.project], includeConnections: true);
    await t.enterText(
        find.byKey(const ValueKey('workspace.source')), exchange.text);
    for (final action in ['预览导入', '核对并新增', '已核对，确认新增']) {
      await tap(find.text(action));
    }
    expect(store.load().projects.single.id, app.project.id);
    await tap(find.text('保存设置'));
    expect(store.preferences().terminalFontSize, 18);
    expect(find.byKey(const ValueKey('project.open')), findsOneWidget);
    expect(ssh.calls, isEmpty);
    expect(t.takeException(), isNull);
  });
}
