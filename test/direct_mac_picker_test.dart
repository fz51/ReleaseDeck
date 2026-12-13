import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/dialogs.dart';
import 'package:releasedeck/direct_transfer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('macOS 直传原生通道允许批选，取消不报错，重选拒绝多值、异常路径与超限', () async {
    const channel = MethodChannel('dev.releasedeck.app/files');
    final service =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <bool>[];
    List<String>? result;
    service.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickTransferFiles');
      calls.add(call.arguments as bool);
      return result;
    });
    addTearDown(() => service.setMockMethodCallHandler(channel, null));
    expect(await pickMacTransferFiles(single: false), isEmpty);
    result = ['/a', '/b'];
    expect(await pickMacTransferFiles(single: false), result);
    await expectLater(
        pickMacTransferFiles(single: true), throwsA(isA<TransferFailure>()));
    expect(calls, [true, true, false]);
    for (final invalid in [
      [''],
      ['relative'],
      ['/a\x00'],
      List.filled(directMaxFiles + 1, '/a')
    ]) {
      result = invalid;
      await expectLater(
          pickMacTransferFiles(single: false), throwsA(isA<TransferFailure>()));
    }
  });
}
