import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_draft.dart';
import 'package:releasedeck/server_draft_dialog.dart';

const _before = 'port=8321\n';
const _after = 'port=8322\n';
const _copy = 'app.conf.draft';
String _digest(String value) => sha256.convert(utf8.encode(value)).toString();
Finder _id(String key) => find.byKey(ValueKey('draft.$key'));

ServerFile _file() => ServerFile(
    name: 'app.conf',
    path: '/repo/app.conf',
    size: utf8.encode(_before).length,
    mode: 0x81a4,
    modified: 1700000000,
    uid: 1000,
    gid: 1000);

void main() {
  late bool current, trusted;
  late List<DraftReview> saved;
  late List<List<int>> compared;
  String? occupied;
  Completer<List<int>>? pending;

  setUp(() {
    current = trusted = true;
    saved = [];
    compared = [];
    occupied = null;
    pending = null;
  });

  Future<void> open(WidgetTester t,
      {bool protect = true, bool stale = false, bool phone = false}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = phone ? const Size(320, 780) : const Size(1120, 820);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final file = _file();
    await t.pumpWidget(const MaterialApp(home: Scaffold()));
    unawaited(showDialog<void>(
        context: t.element(find.byType(Scaffold)),
        barrierDismissible: false,
        builder: (_) => ServerDraftDialog(
              file: file,
              endpoint: 'ops@demo.test:22',
              protectedTarget: protect ? '示例现场' : null,
              isCurrent: () => current,
              checkIdentity: () async {
                if (!trusted) throw StateError('IDENTITY_PRIVATE_DETAIL');
              },
              open: () async => ServerDraft.verified(
                  stale ? _file() : file, _before, _digest(_before)),
              taken: (name) => occupied == name,
              confirm: saved.add,
              // 一行普通文本的替换。实际内容检查和摘要仍由 ServerDraft 完成。
              computeSteps: (left, right) {
                compared.addAll([left, right]);
                return pending?.future ?? Future.value(<int>[-1, 1]);
              },
            )));
    await t.pumpAndSettle();
  }

  TextEditingController field(WidgetTester t, String key) =>
      t.widget<TextField>(_id(key)).controller!;
  VoidCallback? save(WidgetTester t) =>
      t.widget<FilledButton>(_id('save')).onPressed;

  Future<void> edit(WidgetTester t, String key, String text) async {
    await t.ensureVisible(_id(key));
    await t.enterText(_id(key), text);
    await t.pumpAndSettle();
  }

  Future<void> review(WidgetTester t) async {
    await t.tap(_id('review'));
    await t.pumpAndSettle();
  }

  Future<void> shortcut(WidgetTester t) async {
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyS);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
  }

  Future<void> proof(WidgetTester t, String value) async {
    await t.scrollUntilVisible(_id('proof'), 180,
        scrollable: find
            .descendant(of: _id('diff'), matching: find.byType(Scrollable))
            .first);
    await edit(t, 'proof', value);
  }

  void expectCleared(WidgetTester t) {
    expect(find.textContaining('草稿已清除'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(_id('diff'), findsNothing);
    expect(_id('save'), findsNothing);
    expect(find.textContaining('IDENTITY_PRIVATE_DETAIL'), findsNothing);
    expect(saved, isEmpty);
    expect(t.takeException(), isNull);
  }

  testWidgets('Ctrl+S 只核对，受保护实例须逐次输入完整副本名，返回编辑后不能沿用', (t) async {
    await open(t);
    expect(field(t, 'name').text, _copy);
    expect(field(t, 'body').text, _before);
    await edit(t, 'body', _after);
    await shortcut(t);
    expect(compared, [
      [1],
      [2],
    ]);
    expect(_id('diff'), findsOneWidget);
    expect(save(t), isNull);
    await proof(t, 'app.conf');
    expect(find.text('受保护实例 · 示例现场'), findsOneWidget);
    expect(save(t), isNull);
    for (final wrong in ['App.conf.draft', '$_copy ', '/repo/$_copy']) {
      await edit(t, 'proof', wrong);
      expect(save(t), isNull);
    }
    await edit(t, 'proof', _copy);
    final previousSave = save(t)!;
    await shortcut(t);
    expect(compared, hasLength(2));
    expect(saved, isEmpty);

    await t.tap(find.text('返回编辑'));
    await t.pumpAndSettle();
    expect(field(t, 'body').text, _after);
    await review(t);
    expect(compared, hasLength(4));
    expect(save(t), isNull);
    previousSave();
    expect(saved, isEmpty);
    await proof(t, _copy);
    await t.tap(_id('save'));
    await t.pumpAndSettle();
    expect(find.byType(ServerDraftDialog), findsNothing);
    expect(saved.single.path, '/repo/$_copy');
    expect(saved.single.text, _after);
    expect(saved.single.sha256, _digest(_after));
    expect(saved.single.original.sha256, _digest(_before));
    expect(t.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('重名不进入差异核对，改名通过后临时出现同名条目也禁止交付', (t) async {
    await open(t, protect: false);
    occupied = _copy;
    await edit(t, 'body', _after);
    await review(t);
    expect(find.textContaining('同名条目已存在'), findsOneWidget);
    expect(compared, isEmpty);
    expect(_id('save'), findsNothing);
    expect(field(t, 'body').text, _after);
    await edit(t, 'name', 'next.draft');
    await review(t);
    expect(save(t), isNotNull);
    expect(_id('proof'), findsNothing);
    occupied = 'next.draft';
    await t.tap(_id('save'));
    await t.pumpAndSettle();
    expectCleared(t);
  });

  testWidgets('授权失效立即阻断旧确认，清空文件名、正文、手输确认后重新授权也不恢复', (t) async {
    await open(t);
    final name = field(t, 'name'), body = field(t, 'body');
    await edit(t, 'body', _after);
    await review(t);
    await proof(t, _copy);
    final entered = field(t, 'proof');
    final submit = save(t)!;
    current = false;
    submit(); // 定时复核还没运行，按钮回调也必须自行判断授权。
    expect(saved, isEmpty);
    await t.pump(const Duration(milliseconds: 800));
    current = true;
    submit();
    await t.pumpAndSettle();
    expect([name.text, body.text, entered.text], everyElement(isEmpty));
    expectCleared(t);
  });

  testWidgets('核对期间切后台清除草稿，恢复前台后迟到的差异结果不能重新打开', (t) async {
    await open(t);
    final body = field(t, 'body');
    await edit(t, 'body', _after);
    final delayed = pending = Completer<List<int>>();
    await t.tap(_id('review'));
    await t.pump();
    expect(compared, hasLength(2));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    addTearDown(() =>
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    expect(body.text, isEmpty);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    delayed.complete([-1, 1]);
    await t.pumpAndSettle();
    expectCleared(t);
  });

  testWidgets('来源路径及属性相同但不属于本次目录快照时不展示原文', (t) async {
    await open(t, stale: true);
    expect(find.textContaining('port=8321'), findsNothing);
    expect(compared, isEmpty);
    expectCleared(t);
  });

  testWidgets('320 窄屏长副本名在键盘上方可确认，主机身份复核失败立即清屏', (t) async {
    await open(t, phone: true);
    final name = '${"example-" * 12}app.conf.draft';
    await edit(t, 'name', name);
    await edit(t, 'body', _after);
    await review(t);
    await proof(t, name);
    t.view.viewInsets = const FakeViewPadding(bottom: 280);
    addTearDown(t.view.resetViewInsets);
    await t.pumpAndSettle();
    await t.ensureVisible(_id('proof'));
    await t.pumpAndSettle();
    expect(_id('proof').hitTestable(), findsOneWidget);
    expect(_id('save').hitTestable(), findsOneWidget);
    expect(save(t), isNotNull);
    expect(t.getBottomRight(_id('save')).dy, lessThanOrEqualTo(500));
    trusted = false;
    await t.pump(const Duration(milliseconds: 800));
    await t.pumpAndSettle();
    expectCleared(t);
  });
}
