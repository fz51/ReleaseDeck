import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/updates.dart';
import 'package:releasedeck/windows_installer.dart';

void main() {
  test('未建立信任时拒绝自动替换', () async {
    const installer = WindowsInstaller();
    expect(await installer.configured(), isFalse);
    await expectLater(
        installer.install(
            packagePath: 'test-only',
            target: 'v9.0.0',
            signature: Uint8List(64)),
        throwsA(isA<UpdateFailure>()));
  });

  test('未通过更新助手预检时不发送安装确认', () async {
    for (final status in [
      '',
      'DISABLED',
      'PRIVILEGE',
      'SIGNATURE',
      'PREPARE',
      'VERSION',
      'PARENT'
    ]) {
      var confirmed = false;
      await expectLater(
          confirmInstaller(Stream.value(status), () async {
            confirmed = true;
          }),
          throwsA(isA<UpdateFailure>()));
      expect(confirmed, isFalse);
    }
  });

  test('双向握手必须先 READY 后 ARMED，断流时不退出', () async {
    var count = 0;
    Future<void> commit() async {
      count++;
    }

    await expectLater(confirmInstaller(Stream.value('READY'), commit),
        throwsA(isA<UpdateFailure>()));
    expect(count, 1);
    await confirmInstaller(Stream.fromIterable(['READY', 'ARMED']), commit);
    expect(count, 2);
  });
}
