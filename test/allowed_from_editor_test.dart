import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/manifest_editor.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/release_revision.dart';

import 'manifest_editor_test.dart' show FixturePicker, press, waitForUi;

const _stage = Stage('测试', services: [
  Service(name: 'web', host: 'a.test', user: 'deploy', root: '~/web'),
  Service(
      name: 'web',
      instanceName: '副本',
      host: 'b.test',
      user: 'deploy',
      root: '~/web'),
]);
const _project = Project('订单中心', stages: [_stage]);
Finder _id(String label) => find.byKey(ValueKey('manifest.$label'));

Future<void> _openLimits(WidgetTester t) async {
  await press(t, _id('limit.web'));
  await t.pumpAndSettle();
  expect(find.text('允许升级的当前版本'), findsOneWidget);
  expect(find.textContaining('不允许首次部署'), findsOneWidget);
}

Future<void> _setLimits(WidgetTester t, String input) async {
  await t.enterText(_id('allowedFrom.web'), input);
  await press(t, _id('limitConfirm'));
  await t.pumpAndSettle();
}

void main() {
  test('沿用同一制品时，升级起点按集合精确比较，区分大小写', () {
    ReleaseItem item(List<String> versions) => ReleaseItem(
        name: 'web',
        fileName: 'index.zip',
        version: 'v2',
        sha256: '0' * 64,
        size: 1,
        allowedFrom: versions);
    final a = item(['v1', 'v1.1']);
    final reordered = item(['v1.1', 'v1']);
    final changed = item(['V1', 'v1.1']);
    final any = item([]);
    expect(ReleaseRevision.unchanged(a, reordered), isTrue);
    expect(ReleaseRevision.changes(a, reordered), '沿用原版');
    expect(ReleaseRevision.unchanged(a, changed), isFalse);
    expect(ReleaseRevision.changes(a, changed), '升级起点变化');
    expect(ReleaseRevision.changes(a, any), '解除升级起点限制');
    expect(ReleaseRevision.changes(any, a), '新增升级起点限制');
  });

  testWidgets('窄屏编辑升级起点，非法输入可改，取消保留原值，不影响兼容说明', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(360, 740);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    await t.pumpWidget(MaterialApp(
      builder: (ctx, child) => MediaQuery(
          data: MediaQuery.of(ctx)
              .copyWith(textScaler: const TextScaler.linear(1.25)),
          child: child!),
      home: Scaffold(
          body: Builder(
              builder: (ctx) => TextButton(
                  onPressed: () => createProjectRelease(ctx, _project, _stage),
                  child: const Text('新建')))),
    ));
    await press(t, find.text('新建'));
    await t.pumpAndSettle();
    expect(_id('limit.web'), findsOneWidget);
    await t.enterText(_id('note.web'), '保留接口兼容');
    await _openLimits(t);
    for (final invalid in [
      'v1,../v2',
      List.generate(17, (i) => 'v$i').join(',')
    ]) {
      await _setLimits(t, invalid);
      expect(find.byType(AlertDialog), findsOneWidget);
      final field = find.descendant(
          of: _id('allowedFrom.web'), matching: find.byType(InputDecorator));
      final issue = t.widget<InputDecorator>(field).decoration.errorText;
      expect(issue, isNotEmpty);
      expect(find.text(issue!), findsOneWidget);
    }
    await _setLimits(t, 'v1，V1, v1.1');
    expect(find.text('仅允许从 v1、V1、v1.1 升级'), findsOneWidget);
    await _openLimits(t);
    await t.enterText(_id('allowedFrom.web'), '');
    await press(
        t,
        find.descendant(
            of: find.byType(AlertDialog), matching: find.text('取消')));
    await t.pumpAndSettle();
    expect(find.text('仅允许从 v1、V1、v1.1 升级'), findsOneWidget);
    expect(find.text('保留接口兼容'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('导出项目包再重开，未更换制品也能恢复、单独解除升级起点限制', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 720);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final temp = Directory.systemTemp.createTempSync('rd-allowed-from-');
    final picker = FixturePicker()..folder = temp.path;
    final original = FilePicker.platform;
    FilePicker.platform = picker;
    ReleaseBundle? opened, base;
    addTearDown(() async {
      FilePicker.platform = original;
      await opened?.close();
      await base?.close();
      temp.deleteSync(recursive: true);
    });
    await t.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (ctx) => TextButton(
                    onPressed: () async {
                      opened = await createProjectRelease(ctx, _project, _stage,
                          revision: base == null
                              ? null
                              : ReleaseRevision(base, _project, _stage));
                    },
                    child: const Text('编辑'))))));
    await press(t, find.text('编辑'));
    await t.pumpAndSettle();
    await t.enterText(_id('version'), 'v2');
    await t.enterText(_id('note.web'), '需要数据库迁移');
    picker.files.add(File('test/fixtures/site-v2.zip'));
    await press(t, _id('pick.web'));
    await t.pumpAndSettle();
    await _openLimits(t);
    await _setLimits(t, ' v1.0， v1.1 ');
    await press(t, _id('check'));
    await waitForUi(t, () => _id('export').evaluate().isNotEmpty);
    expect(find.textContaining('仅允许从 v1.0、v1.1 升级'), findsOneWidget);
    expect(find.textContaining('不允许首次部署'), findsOneWidget);
    await press(t, _id('export'));
    await waitForUi(t, () => opened != null);
    final digest = opened!.manifest.digest;
    final output = temp
        .listSync()
        .whereType<File>()
        .singleWhere((f) => f.path.endsWith('.rdbundle'));
    await t.runAsync(opened!.close);
    opened = null;
    base = await t.runAsync(
        () => ReleaseBundle.open(output, expectedManifestDigest: digest));
    final before = base!.manifest.items.single;
    expect(before.allowedFrom, ['v1.0', 'v1.1']);
    expect(before.compatibility, '需要数据库迁移');

    await press(t, find.text('编辑'));
    await t.pumpAndSettle();
    await t.enterText(_id('version'), 'v3');
    await _openLimits(t);
    expect(t.widget<TextFormField>(_id('allowedFrom.web')).initialValue,
        'v1.0, v1.1');
    await _setLimits(t, 'v1.2');
    await press(t, _id('restore.web'));
    await t.pumpAndSettle();
    expect(_id('restore.web'), findsNothing);
    expect(find.text('仅允许从 v1.0、v1.1 升级'), findsOneWidget);

    await _openLimits(t);
    await _setLimits(t, '');
    await press(t, _id('check'));
    await waitForUi(t, () => _id('use').evaluate().isNotEmpty);
    expect(find.text('解除升级起点限制'), findsOneWidget);
    expect(find.textContaining('原包仅允许从 v1.0、v1.1 升级，本包不限当前版本'), findsOneWidget);
    await press(t, _id('use'));
    await waitForUi(t, () => opened != null);
    final revised = opened!.manifest.items.single;
    expect(revised.allowedFrom, isEmpty);
    expect(revised.compatibility, before.compatibility);
    expect(revised.version, before.version);
    expect(ReleaseRevision.sameFile(before, revised), isTrue);
    expect(before.allowedFrom, ['v1.0', 'v1.1']);
    expect(base.manifest.digest, digest);
    expect(t.takeException(), isNull);
  },
      skip: !Platform.isLinux && !Platform.isWindows,
      variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
