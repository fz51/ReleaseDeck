import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_checksum.dart';
import 'package:releasedeck/server_checksum_dialog.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';

class _Source implements ServerChecksumSession {
  String result = sha256.convert([0, 1, 2, 3]).toString();
  int reads = 0;
  Future<void> Function()? beforeReply;
  @override
  Future<String> checksum(ServerFile file,
      {required bool Function() isCurrent,
      required ServerTransferCancel cancel,
      ServerTransferProgress? onProgress}) async {
    expect(isCurrent(), isTrue);
    expect(cancel.cancelled, isFalse);
    expect(file.path, '/srv/release/artifact.bin');
    reads++;
    onProgress?.call(file.size, file.size, '校验');
    await beforeReply?.call();
    return result;
  }
}

Finder _button(String name) => find.byKey(ValueKey('server.checksum.$name'));

Future<void> _tap(WidgetTester t, String name, Finder until) async {
  await t.ensureVisible(_button(name));
  await t.pump();
  await t.runAsync(() async {
    await t.tap(_button(name));
    for (var i = 0; i < 250; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await t.pump();
      if (until.evaluate().isNotEmpty) break;
    }
  });
  await t.pump(const Duration(milliseconds: 300));
  expect(until, findsOneWidget);
  expect(t.takeException(), isNull);
}

void main() {
  for (final action in [
    'match',
    'different',
    'changed',
    'lateChange',
    'restoredTimestamp',
    'revoke',
    'invalid'
  ]) {
    testWidgets('本机文件和远端只读摘要核对 $action', (t) async {
      t.view.physicalSize = const Size(1024, 740);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final dir = (await t.runAsync(() async {
        final temp =
            await Directory.systemTemp.createTemp('rd-local-reference-');
        return Directory(await temp.resolveSymbolicLinks());
      }))!;
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/my-package.bin');
      await t.runAsync(() => file.writeAsBytes([0, 1, 2, 3], flush: true));
      final source = _Source();
      var trusted = true;
      if (action == 'different') source.result = 'a' * 64;
      if (action == 'invalid') source.result = 'BAD_SECRET_DETAIL';
      if (action == 'lateChange') {
        source.beforeReply = () async {
          await file.writeAsBytes([1, 2, 3, 4, 5], flush: true);
        };
      }
      if (action == 'restoredTimestamp') {
        source.beforeReply = () async {
          final stamp = await file.lastModified();
          await file.writeAsBytes([3, 2, 1, 0], flush: true);
          await file.setLastModified(stamp);
        };
      }
      if (action == 'revoke') {
        source.beforeReply = () async {
          trusted = false;
        };
      }
      await t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: ServerChecksumDialog(
        file: const ServerFile(
            name: 'artifact.bin',
            path: '/srv/release/artifact.bin',
            mode: 0x81a4,
            modified: 1700000000,
            uid: 42,
            gid: 42,
            size: 4),
        endpoint: 'ops@demo.test:22',
        session: source,
        isCurrent: () => true,
        checkIdentity: () async {
          if (!trusted) throw StateError('BAD_SECRET_DETAIL');
        },
        pickLocal: () async => file,
      ))));
      expect(source.reads, 0);
      await _tap(t, 'pick', find.text('my-package.bin'));
      expect(source.reads, 0);
      expect(find.textContaining(dir.path), findsNothing);
      if (action == 'changed') {
        await t.runAsync(() => file.writeAsBytes([7], flush: true));
      }
      final target = switch (action) {
        'match' => find.text('摘要一致'),
        'different' => find.text('摘要不一致'),
        'revoke' => find.textContaining('连接授权已变化'),
        'invalid' => find.textContaining('无法核对远端文件'),
        _ => find.textContaining('本机文件已变化')
      };
      await _tap(t, 'start', target);
      expect(source.reads, action == 'changed' ? 0 : 1);
      expect(find.textContaining('BAD_SECRET_DETAIL'), findsNothing);
      if (action == 'different' || action == 'match') {
        expect(_button('copy'), findsOneWidget);
        await t.tap(_button('clear'));
        await t.pump();
        expect(_button('expect'), findsOneWidget);
        expect(_button('copy'), findsNothing);
        expect(find.text(source.result), findsNothing);
      } else {
        expect(_button('copy'), findsNothing);
        expect(find.text(source.result), findsNothing);
      }
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    });
  }
}
