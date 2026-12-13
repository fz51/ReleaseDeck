import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/direct_page.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/project_page.dart';
import 'package:releasedeck/server_page.dart';

import 'widget_test.dart' show project, setup, TestTransport;

Future<void> _press(WidgetTester t, Finder target) async {
  await t.ensureVisible(target);
  await t.tap(target);
  await t.pumpAndSettle();
}

Future<void> _shortcut(WidgetTester t, LogicalKeyboardKey key) async {
  await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await t.sendKeyEvent(key);
  await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await t.pumpAndSettle();
}

void _noConnection(TestTransport ssh) {
  // 「连接服务器」也是远程页面的按钮文案，不能据此判断是否弹出了认证框。
  expect(find.byType(AlertDialog), findsNothing);
  expect(find.text('正在连接…'), findsNothing);
  expect(find.text('断开连接'), findsNothing);
  expect(ssh.calls, isEmpty);
}

Future<void> _back(WidgetTester t) async {
  await t.pageBack();
  await t.pumpAndSettle();
  expect(find.byType(Dashboard), findsOneWidget);
  expect(find.byType(Drawer), findsNothing);
  expect(t.takeException(), isNull);
}

void main() {
  const desktop = Size(1280, 720);
  for (final size in [desktop, const Size(360, 760)]) {
    testWidgets('$size 无项目时可进入远程和文件直传，不请求认证或启动配对', (t) async {
      final ssh = TestTransport();
      await setup(t, size, const Deck(), ssh);
      Future<void> open(String label) async {
        if (size != desktop) await _press(t, find.byTooltip('项目列表'));
        expect(find.text('项目发布'), findsNothing);
        await _press(t, find.text(label));
        _noConnection(ssh);
      }

      await open('远程连接');
      expect(find.byType(ServerPage), findsOneWidget);
      expect(find.text('添加主机'), findsOneWidget);
      expect(
          t
              .widget<FilledButton>(
                  find.byKey(const ValueKey('server.connect')))
              .onPressed,
          isNull);
      await _back(t);

      await open('文件直传');
      expect(find.byType(DirectPage), findsOneWidget);
      expect(find.byKey(const ValueKey('direct.pick')), findsOneWidget);
      expect(find.byKey(const ValueKey('direct.pairing')), findsNothing);
      await _back(t);
      expect(find.text('新建项目'), findsOneWidget);
      _noConnection(ssh);
    });

    testWidgets('$size 项目发版与主机终端沿用所选生产目标，返回不自动查询', (t) async {
      final ssh = TestTransport();
      const deck = Deck(projects: [project]);
      final store = await setup(t, size, deck, ssh);
      await store.save(deck);
      await _press(t, find.widgetWithText(ChoiceChip, '生产'));
      await _press(t, find.byKey(const ValueKey('project.open')));
      final page = t.widget<ProjectPage>(find.byType(ProjectPage));
      expect(page.project.id, project.id);
      expect(page.stage.name, '生产');
      expect(page.stage.protected, isTrue);
      expect(find.text('创建项目包'), findsOneWidget);
      expect(find.text('导入离线包'), findsOneWidget);
      _noConnection(ssh);
      await _back(t);

      await _press(t, find.byTooltip('管理配置'));
      await _press(t, find.text('打开此主机终端'));
      final terminal = t.widget<ServerPage>(find.byType(ServerPage));
      // 项目入口必须携带完整实例，不能退回按端点匹配的主机入口。
      final production = project.stages.last;
      final service = production.services.single;
      final source = terminal.source!;
      expect(terminal.initial, isNull);
      expect(source.project.id, project.id);
      expect(source.stage.id, production.id);
      expect(source.stage.protected, isTrue);
      expect(source.service.instanceId, service.instanceId);
      expect(source.service.root, service.root);
      expect(find.text(source.caption), findsOneWidget);
      expect(find.textContaining(service.root), findsOneWidget);
      expect(find.textContaining(project.stages.first.services.single.root),
          findsNothing);
      expect(
          t
              .widget<FilledButton>(
                  find.byKey(const ValueKey('server.connect')))
              .onPressed,
          isNotNull);
      _noConnection(ssh);
      await _back(t);
      expect(find.text('连接并查看'), findsOneWidget);
      _noConnection(ssh);
    });
  }

  for (final size in [desktop, const Size(350, 700)]) {
    testWidgets('$size 切换常驻工具标签不重建、不串输入，关闭后丢弃草稿', (t) async {
      final ssh = TestTransport();
      await setup(t, size, const Deck(), ssh);
      Finder id(String key) => find.byKey(ValueKey(key));
      await _press(t, id('work.remote'));
      final first = t.state(find.byType(ServerPage));
      await _press(t, id('sessions.add'));
      final second = t.state(find.byType(ServerPage));
      await _press(t, id('work.direct'));
      await _press(t, id('direct.textMode'));
      await t.enterText(id('direct.textInput'), 'local-only-draft');
      final page = t.state(find.byType(DirectPage));
      await _press(t, id('work.remote'));
      expect(t.state(find.byType(ServerPage)), same(second));
      expect(id('direct.textInput'), findsNothing);
      await _press(t, id('sessions.select.1'));
      expect(t.state(find.byType(ServerPage)), same(first));
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.text('新建项目'), findsOneWidget);
      await _press(t, id('work.direct'));
      expect(t.state(find.byType(DirectPage)), same(page));
      expect(find.text('local-only-draft'), findsOneWidget);
      await _press(t, id('direct.closeTab'));
      await _press(t, find.text('取消'));
      expect(find.text('local-only-draft'), findsOneWidget);
      await _press(t, id('direct.closeTab'));
      await _press(t, find.text('停止并关闭'));
      expect(page.mounted, isFalse);
      await _press(t, id('work.direct'));
      expect(find.text('local-only-draft'), findsNothing);
      expect(id('direct.pick'), findsOneWidget);
      await _press(t, id('work.remote'));
      expect(t.state(find.byType(ServerPage)), same(first));
      await _press(t, id('sessions.close.2'));
      await _press(t, id('sessions.close.1'));
      expect(first.mounted, isFalse);
      expect(second.mounted, isFalse);
      _noConnection(ssh);
    });
  }

  testWidgets('快捷键在三处切换，不把工作台按键传给隐藏页面', (t) async {
    await setup(t, desktop, const Deck(), TestTransport());
    Future<void> select(LogicalKeyboardKey digit, {bool mac = false}) async {
      final modifier =
          mac ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
      await t.sendKeyDownEvent(modifier);
      await t.sendKeyEvent(digit);
      await t.sendKeyUpEvent(modifier);
      await t.pumpAndSettle();
    }

    await select(LogicalKeyboardKey.digit2);
    expect(find.byType(ServerPage), findsOneWidget);
    await select(LogicalKeyboardKey.digit3, mac: true);
    expect(find.byType(DirectPage), findsOneWidget);
    await select(LogicalKeyboardKey.digit1);
    expect(find.text('新建项目'), findsOneWidget);
  });

  testWidgets('桌面快捷键按项目上下文打开页面，子页面快捷键不会穿透到工作台', (t) async {
    final ssh = TestTransport();
    await setup(t, desktop, const Deck(), ssh);
    await _shortcut(t, LogicalKeyboardKey.keyP);
    expect(find.byType(ProjectPage), findsNothing);
    await _shortcut(t, LogicalKeyboardKey.keyF);
    expect(find.byType(DirectPage), findsOneWidget);
    await _back(t);
    await t.pumpWidget(const SizedBox.shrink());
    const deck = Deck(projects: [project]);
    final store = await setup(t, desktop, deck, ssh);
    await store.save(deck);
    await _shortcut(t, LogicalKeyboardKey.keyP);
    expect(find.byType(ProjectPage), findsOneWidget);
    await _shortcut(t, LogicalKeyboardKey.keyF);
    await t.sendKeyEvent(LogicalKeyboardKey.f5);
    await t.pumpAndSettle();
    expect(find.byType(ProjectPage), findsOneWidget);
    expect(find.byType(DirectPage), findsNothing);
    _noConnection(ssh);
    await _back(t);
  });
}
