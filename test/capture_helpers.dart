import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const captureDirectory = 'build/workbench-captures';

/// 仅在导出截图时通过 setUpAll(loadFonts) 加载本地字体。
Future<void> loadFonts({bool terminal = false}) async {
  final faces = [
    for (final weight in ['Regular', 'Bold'])
      ByteData.sublistView(
          await File('$captureDirectory/NotoSansSC-$weight.otf').readAsBytes())
  ];
  // Flutter 测试默认用方块字。为应用实际使用的字体族提供本地字形。
  for (final family in ['Roboto', 'monospace']) {
    final loader = FontLoader(family);
    if (terminal && family == 'monospace') {
      for (final weight in ['Regular', 'Bold']) {
        final file = File('$captureDirectory/NotoSansMono-$weight.ttf');
        loader.addFont(file.readAsBytes().then(ByteData.sublistView));
      }
    } else {
      for (final bytes in faces) {
        loader.addFont(Future.value(bytes));
      }
    }
    await loader.load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf')))
      .load();
}

/// 等待界面稳定后导出整屏 PNG。请将 key 设在包裹应用的 RepaintBoundary 上，
/// 按测试窗口的像素比记录物理尺寸，先等待网络完成，再在 tester.runAsync 外调用。
Future<void> capture(WidgetTester tester, GlobalKey key, String name) async {
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final ratio = tester.view.devicePixelRatio;
  final size = tester.view.physicalSize;
  expect(boundary.size, size / ratio);
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: ratio);
    try {
      expect(Size(image.width.toDouble(), image.height.toDouble()), size);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('$captureDirectory/$name.png')
          .writeAsBytes(Uint8List.sublistView(bytes!));
    } finally {
      image.dispose();
    }
  });
}
