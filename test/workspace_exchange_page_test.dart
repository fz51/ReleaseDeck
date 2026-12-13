import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/workspace_exchange.dart';
import 'package:releasedeck/workspace_exchange_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _project = Project('商城', stages: [
  Stage('生产', site: '华东', services: [
    Service(
        name: 'api',
        host: 'api.example',
        user: 'operator',
        root: '/srv/app',
        healthUrl: 'https://api.example/check',
        verifyVersion: true),
  ])
]);

void main() {
  late DeckStore store;

  Future<void> launch(WidgetTester tester, {bool empty = false}) async {
    SharedPreferences.setMockInitialValues({});
    store = DeckStore(await SharedPreferences.getInstance());
    if (!empty) await store.save(const Deck(projects: [_project]));
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
        home: Builder(
            builder: (context) => Scaffold(
                    body: Center(
                        child: TextButton(
                  onPressed: () async {
                    final result = await Navigator.push<bool>(
                        context,
                        MaterialPageRoute(
                            builder: (_) =>
                                WorkspaceExchangePage(store: store)));
                    if (context.mounted && result == true) {
                      ScaffoldMessenger.of(context)
                          .showSnackBar(const SnackBar(content: Text('已新增')));
                    }
                  },
                  child: const Text('打开'),
                ))))));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    final widget = find.text(text);
    await tester.ensureVisible(widget);
    await tester.pumpAndSettle();
    await tester.tap(widget);
    await tester.pumpAndSettle();
  }

  testWidgets('默认脱敏，显式开启迁移才出现校验码，换页后恢复脱敏', (tester) async {
    await launch(tester);
    await tap(tester, '生成脱敏清单');
    expect(find.text('复制清单'), findsOneWidget);
    expect(find.textContaining('校验码  '), findsNothing);
    await tap(tester, '包含迁移所需的连接配置');
    expect(find.text('复制清单'), findsNothing);
    await tap(tester, '生成迁移清单');
    expect(find.textContaining('校验码  '), findsOneWidget);
    await tap(tester, '导入');
    await tap(tester, '导出');
    expect(find.text('生成脱敏清单'), findsOneWidget);
    expect(find.text('复制清单'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('预览和取消不写入，修改内容撤销授权，确认后仅新增项目并返回 true', (tester) async {
    await launch(tester, empty: true);
    final exchange =
        WorkspaceExchange.export([_project], includeConnections: true);
    final input = find.byKey(const ValueKey('workspace.source'));
    await tester.enterText(input, exchange.text);
    await tap(tester, '预览导入');
    expect(find.textContaining('operator@api.example:22'), findsOneWidget);
    expect(find.textContaining(exchange.code), findsOneWidget);
    expect(store.load().projects, isEmpty);
    await tap(tester, '核对并新增');
    await tap(tester, '取消');
    expect(store.load().projects, isEmpty);
    await tester.enterText(input, '{}');
    await tester.pumpAndSettle();
    expect(find.text('核对并新增'), findsNothing);
    await tap(tester, '预览导入');
    expect(find.textContaining('不支持此清单'), findsOneWidget);
    await tester.enterText(input, exchange.text);
    await tap(tester, '预览导入');
    await tap(tester, '核对并新增');
    await tap(tester, '已核对，确认新增');
    expect(find.text('已新增'), findsOneWidget);
    expect(store.load().projects.single.id, _project.id);
    expect(store.load().pins, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
