import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_progress.dart';

void main() {
  testWidgets('仅按传输中的采样显示速度和剩余时间，长停顿或复核时隐藏估算', (t) async {
    var now = 0, cancels = 0, calls = 0;
    const mib = 1024 * 1024;
    final status = ServerProgress('sample.bin', elapsedMs: () => now);
    addTearDown(status.dispose);
    status.addListener(() => calls++);
    t.view.physicalSize = const Size(320, 600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(MaterialApp(
        home: Scaffold(
            body: ServerProgressView(status, cancel: () => cancels++))));
    status.update(0, 12 * mib, '下载');
    now = 4000; // Exclude preparation time.
    status.update(mib, 12 * mib, '下载');
    await t.pump();
    expect(status.timing, isNull);
    final before = calls;
    for (var i = 1; i <= 50; i++) {
      now++;
      status.update(mib + i * 100, 12 * mib, '下载');
    }
    expect(calls, before);
    now = 4500;
    status.update(2 * mib, 12 * mib, '下载');
    await t.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('2.0 MiB/s'), findsOneWidget);
    expect(find.textContaining('还需 5 秒'), findsOneWidget);
    expect(status.fraction, 1 / 6);
    now = 9000;
    await t.pump(const Duration(milliseconds: 4500));
    expect(find.text('等待传输继续'), findsOneWidget);
    status.update(3 * mib, 12 * mib, '下载');
    await t.pump();
    expect(status.timing, isNull);
    now = 9500;
    status.update(4 * mib, 12 * mib, '下载');
    await t.pump();
    expect(find.textContaining('还需 4 秒'), findsOneWidget);
    status.update(12 * mib, 12 * mib, '下载');
    status.update(12 * mib, 12 * mib, '核对暂存文件');
    await t.pump();
    expect(find.byKey(const ValueKey('server.transfer-rate')), findsNothing);
    expect(find.textContaining('核对暂存文件'), findsOneWidget);
    expect(status.fraction, isNull);
    final cancel = find.byKey(const ValueKey('server.transfer-cancel'));
    await t.tap(cancel);
    status.update(12 * mib, 12 * mib, '核对本机文件');
    await t.pump();
    expect(cancels, 1);
    expect(t.widget<TextButton>(cancel).onPressed, isNull);
    expect(find.textContaining('正在取消并清理'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('上传后重读进度重置，不沿用网络估算，销毁后禁止更新', (t) async {
    final status = ServerProgress('upload.bin');
    status.update(12, 24, '上传');
    expect(status.fraction, .5);
    status.update(24, 24, '上传');
    status.update(6, 24, '校验');
    expect(status.fraction, .25);
    expect(status.timing, isNull);
    expect(status.summary, contains('6 / 24 B'));
    status.dispose();
    status.update(24, 24, '校验');
    expect(status.fraction, .25);
    await t.pump(const Duration(seconds: 5));
  });
}
