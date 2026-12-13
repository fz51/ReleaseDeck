import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_diagnostic.dart';

void main() {
  testWidgets('用户主动触发离线检测，实际调用 Go 核心并显示本机结果', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: CoreDiagnostic(enabled: true))));
    final button = find.byKey(const ValueKey('settings.checkCore'));
    expect(button, findsOneWidget);
    expect(find.textContaining('检测通过'), findsNothing);
    await tester.runAsync(() async {
      await tester.tap(button);
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump();
        if (find.text('正在检测…').evaluate().isEmpty) break;
      }
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('检测通过'), findsOneWidget);
    expect(find.textContaining('文本差异'), findsOneWidget);
    expect(find.textContaining('磁盘余量'), findsOneWidget);
    expect(find.textContaining('远端文件流式校验'), findsOneWidget);
    expect(find.textContaining('直传分段校验正常'), findsOneWidget);
    expect(find.textContaining('已拦截损坏的 ZIP'), findsOneWidget);
    expect(find.textContaining('已拒绝改动的测试帧'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
