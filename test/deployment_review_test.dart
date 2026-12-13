import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/dialogs.dart';
import 'package:releasedeck/transport.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_helpers.dart';
import 'loopback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final render = Platform.environment['RELEASEDECK_CAPTURE_LIVE'] == '1';
  if (render) setUpAll(loadFonts);
  test('跨环境复用 · 原件缺失、等长换包或符号链接都不能进入确认', () async {
    final home = await newHome();
    final file = File('${home.path}/demo');
    await file.writeAsString('data-v1');
    final artifact = Artifact(file.path, 'app.jar', '', '');
    final review = await DeploymentReview.inspect(artifact);
    expect(review.size, 7);
    expect(review.sha256, sha256.convert(utf8.encode('data-v1')).toString());
    final reused = Artifact(file.path, 'app.jar', '1.0.0', '测试', review.sha256);
    expect((await DeploymentReview.inspect(reused)).sha256, review.sha256);
    final modified = await file.lastModified();
    await file.writeAsString('data-v2');
    await file.setLastModified(modified);
    await expectLater(
        DeploymentReview.inspect(reused),
        throwsA(isA<TransportFailure>()
            .having((e) => e.message, '拒绝复用', contains('停止复用'))));
    await file.delete();
    await expectLater(
        DeploymentReview.inspect(reused), throwsA(isA<TransportFailure>()));
    if (!Platform.isWindows) {
      final other = await File('${home.path}/other').writeAsString('data-v1');
      await Link(file.path).create(other.path);
      await expectLater(
          DeploymentReview.inspect(reused), throwsA(isA<TransportFailure>()));
    }
  });

  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('确认后等长换包并恢复修改时间 · 上传到隔离暂存区后拒绝提交并清理', () async {
    final home = await newHome();
    final ssh = await startSsh(python!, home);
    final source = File('${home.path}/candidate');
    await source.writeAsString('data-a');
    final modified = await source.lastModified();
    final review = await DeploymentReview.inspect(
        Artifact(source.path, 'app.jar', '', ''));
    await source.writeAsString('data-b');
    await source.setLastModified(modified);
    expect(await source.length(), review.size);
    final progress = <double>[];
    var submitted = false;
    await expectLater(
        const SshTransport().run(
            host: '127.0.0.1',
            port: ssh['port'],
            user: 'release',
            password: ssh['password'],
            verify: (pin) async => pin == ssh['fingerprint'],
            request: {
              'action': 'deploy',
              'requestId': 'c' * 32,
              'target': '订单/测试/api',
              'root': "~/服务 'demo'",
              'version': 'v1',
              'file': 'app.jar',
              'expected': '',
              'expectedRevision': '',
            },
            expectedSha256: review.sha256,
            localPath: source.path,
            progress: progress.add,
            onDispatch: () {
              submitted = true;
            }),
        throwsA(isA<TransportFailure>()
            .having((e) => e.message, '核对原始摘要', contains('SHA-256'))));
    expect(submitted, isFalse);
    expect(progress, [1.0]); // 文件已传完，但不能授权执行。
    expect(await Directory('${home.path}/.releasedeck-inbox').list().toList(),
        isEmpty);
    expect(await Directory("${home.path}/服务 'demo'").exists(), isFalse);
    stdout.writeln(jsonEncode({
      'substitutedAfterReview': true,
      'sameSize': true,
      'approved': review.sha256,
      'uploaded': sha256.convert(await source.readAsBytes()).toString(),
      'uploadFinished': true,
      'dispatched': submitted,
      'inboxEmpty': true
    }));
  }, skip: python == null ? '需要隔离 SSH 回环' : false);

  testWidgets('窄屏生产确认保留来源、完整摘要与现场输入保护', (t) async {
    t.view.devicePixelRatio = 2;
    t.view.physicalSize = const Size(780, 1688);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    const service = Service(
        name: '订单站点',
        host: 'orders.test',
        user: 'deploy',
        root: '~/apps/orders');
    const stage = Stage('生产', site: '华南', services: [service]);
    const project = Project('订单系统', stages: [stage]);
    const target = Target(project, stage, service);
    final zip = File('test/fixtures/site-v2.zip');
    final digest = sha256.convert(zip.readAsBytesSync()).toString();
    final review = (await t.runAsync(() => DeploymentReview.inspect(
        Artifact(zip.path, 'site-v2.zip', 'v2', '测试', digest))))!;
    final key = GlobalKey();
    SharedPreferences.setMockInitialValues({});
    final storage = DeckStore(await SharedPreferences.getInstance());
    await t.pumpWidget(RepaintBoundary(
        key: key,
        child: ReleaseDeck(
            store: storage, initial: const Deck(projects: [project]))));
    await t.pumpAndSettle();
    final pending = confirmChange(
        t.element(find.byType(Scaffold).first), target, 'v1', '', review);
    await t.pumpAndSettle();
    expect(find.text('来自测试，将复核 SHA-256'), findsOneWidget);
    expect(
        t
            .widget<SelectableText>(
                find.byKey(const ValueKey('deploy.review-sha256')))
            .data,
        digest);
    expect(t.widget<TextField>(find.byType(TextField).first).readOnly, isTrue);
    expect(find.text('请输入「生产 · 华南」确认'), findsOneWidget);
    if (render) await capture(t, key, 'approved-deploy-phone');
    final input = find.byType(TextFormField).last;
    for (final text in ['生产', '生产 · 华南']) {
      await t.ensureVisible(input);
      await t.enterText(input, text);
      await t.ensureVisible(find.text('确认发布'));
      await t.pumpAndSettle();
      await t.tap(find.text('确认发布'));
      await t.pumpAndSettle();
      if (text == '生产') {
        expect(find.text('环境或现场名不一致'), findsOneWidget);
        expect(find.byType(AlertDialog), findsOneWidget);
      } else {
        expect(find.byType(AlertDialog), findsNothing);
        expect(await pending, 'v2');
      }
    }
    expect(t.takeException(), isNull);
  });
}
