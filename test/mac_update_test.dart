import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/mac_update.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/update_panel.dart';
import 'package:releasedeck/updates.dart';

const current = 'v0.1.0-preview.9';
const next = 'v0.1.0-preview-10';
const base = 'https://github.com/fz51/ReleaseDeck/releases';
const xml = 'ReleaseDeck-macos.xml';
const zip = 'ReleaseDeck-macos.zip';
const channel = MethodChannel('test/mac-update');

Map<String, dynamic> release(
        {String tag = next,
        List<String> names = const [xml, zip, 'SHA256SUMS']}) =>
    {
      'tag_name': tag,
      'html_url': '$base/tag/$tag',
      'prerelease': true,
      'draft': false,
      'assets': [
        for (final name in names)
          {
            'name': name,
            'size': 400,
            'state': 'uploaded',
            'browser_download_url': '$base/download/$tag/$name'
          }
      ]
    };

class Feed extends ReleaseUpdates {
  Map<String, dynamic> item = release();
  @override
  Future<UpdateInfo> check(String currentTag) async =>
      ReleaseUpdates.select([item], currentTag, platform: 'macos');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Feed feed;
  late UpdateController c;
  late String trust, phase;
  late bool busy;
  final actions = <String>[];

  setUp(() {
    feed = Feed();
    busy = false;
    trust = 'ready';
    phase = 'prepared';
    actions.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'readiness':
          return trust;
        case 'begin':
          expect(call.arguments,
              {'current': current, 'target': next, 'size': 400});
          actions.add('begin');
          return 'started';
        case 'snapshot':
          return {'phase': phase, 'received': 200, 'canCancel': true};
        case 'restart':
          phase = 'installing';
          actions.add('restart');
          return true;
        case 'cancel':
          phase = 'cancelled';
          actions.add('cancel');
          return true;
        default:
          throw MissingPluginException();
      }
    });
    c = UpdateController(
        currentTag: current,
        updates: feed,
        macUpdate: MacUpdate(channel: channel),
        allowRestart: () => !busy);
  });
  tearDown(() {
    c.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('自动安装要求单独、有效、可持久化的授权', () {
    Preferences parse(Map value) => Preferences.parse(jsonEncode(value));
    expect(parse({'autoCheck': true}).macInstallOnQuit, isFalse);
    expect(
        parse({'autoCheck': true, 'macInstallOnQuit': 'true'}).macInstallOnQuit,
        isFalse);
    expect(
        parse({'autoCheck': false, 'macInstallOnQuit': true}).macInstallOnQuit,
        isFalse);
    expect(
        parse(const Preferences(macInstallOnQuit: true).toJson())
            .macInstallOnQuit,
        isTrue);
  });

  test('只接受当前发行的唯一附件，不能拼接同版本的多份清单', () {
    UpdateInfo select(Map item) =>
        ReleaseUpdates.select([item], current, platform: 'macos');
    expect(select(release()).macCandidate, isTrue);
    expect(select(release()).canDownload, isFalse);
    expect(select(release(tag: current)).macCandidate, isFalse);
    for (final names in [
      [zip, xml],
      [zip, 'SHA256SUMS'],
      [zip, xml, xml, 'SHA256SUMS']
    ]) {
      expect(select(release(names: names)).macCandidate, isFalse);
    }
    final wrong = release();
    wrong['assets'][0]['browser_download_url'] = '$base/download/$current/$xml';
    expect(select(wrong).macCandidate, isFalse);
    expect(
        () => ReleaseUpdates.select([release(), wrong], current,
            platform: 'macos'),
        throwsA(isA<UpdateFailure>()));
    for (final size in [0, 128 * 1024 + 1]) {
      final item = release();
      item['assets'][0]['size'] = size;
      expect(select(item).macCandidate, isFalse);
    }
  });

  test('缺公钥、无公证、开发构建、缺发行清单或用户未授权都不会进入安装器', () async {
    for (final status in ['noKey', 'untrusted', 'unversioned', 'unavailable']) {
      trust = status;
      await c.check(installOnQuit: () => true);
      expect(c.mac.trusted, isFalse);
    }
    trust = 'ready';
    await c.check(installOnQuit: () => false);
    await c.check();
    feed.item = release(names: [zip, 'SHA256SUMS']);
    await c.check(installOnQuit: () => true);
    expect(actions, isEmpty);
  });

  test('授权只会准备退出安装，拒绝并发、重复启动与未确认重启', () async {
    await c.check(installOnQuit: () => true);
    await c.check(installOnQuit: () => true);
    expect(c.mac.prepared, isTrue);
    expect(actions, ['begin']);
    await c.confirmMac(
        restart: true,
        allowed: () => true,
        confirm: () async {
          busy = true;
          return true;
        });
    expect(actions, ['begin']);
    busy = false;
    await c.confirmMac(
        restart: true, allowed: () => true, confirm: () async => false);
    expect(actions, ['begin']);
    await c.confirmMac(
        restart: true, allowed: () => true, confirm: () async => true);
    expect(actions, ['begin', 'restart']);
  });

  test('下载有进度，取消后不再重启，签名失败可以重新检查', () async {
    phase = 'downloading';
    await c.check(installOnQuit: () => true);
    expect(c.mac.progress, 0.5);
    await c.mac.cancel();
    expect(c.mac.active, isFalse);
    phase = 'rejected';
    await c.check(installOnQuit: () => true);
    expect(c.mac.failed, isTrue);
    await c.mac.restart();
    expect(actions, ['begin', 'cancel', 'begin']);
  });

  testWidgets('手动检查不触发安装，窄屏能确认、取消，远程工作期间拒绝重启', (tester) async {
    tester.view.physicalSize = const Size(340, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await c.check();
    busy = true;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: UpdatePanel(controller: c, canInstall: () => true)))));
    expect(actions, isEmpty);
    await tester.tap(find.text('下载并在退出时更新'));
    // The underlying panel shows an indeterminate bar while awaiting consent.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('确认下载并更新'));
    await tester.pumpAndSettle();
    expect(actions, ['begin']);
    expect(find.textContaining('请先结束并关闭'), findsOneWidget);
    await tester.tap(find.text('安装并重启'));
    await tester.pumpAndSettle();
    expect(find.text('确认重启'), findsNothing);
    await tester.tap(find.text('取消本次更新'));
    await tester.pumpAndSettle();
    expect(actions, ['begin', 'cancel']);
    expect(tester.takeException(), isNull);
  });
}
