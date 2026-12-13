import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/transport.dart';

import 'loopback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  test('制品上传 · 认证等待时被等长替换不能派发，重新选择后核实字节与远端记录', () async {
    final home = await newHome();
    final ssh = await startSsh(python!, home);
    final source = File('${home.path}/local');
    final live = File("${home.path}/服务 'demo'/current/app.jar");
    final inbox = Directory('${home.path}/.releasedeck-inbox');
    const n = 2 * 1024 * 1024 + 17;
    final data = Uint8List(n);
    for (var i = 0; i < n; i++) {
      data[i] = (i + (i >> 16) * 37) & 255;
    }
    await source.writeAsBytes(data, flush: true);
    await source.setLastModified(DateTime.utc(2020));
    var writes = 0, prompts = 0;
    final progress = <double>[];
    Future<Map<String, dynamic>> send({required bool replace}) {
      return const SshTransport().run(
        host: '127.0.0.1',
        port: ssh['port'],
        user: 'release',
        password: ssh['password'],
        verify: (fingerprint) async {
          if (fingerprint != ssh['fingerprint']) return false;
          prompts++;
          if (replace) {
            data[n - 1] ^= 1;
            await source.writeAsBytes(data, flush: true);
            await source.setLastModified(DateTime.utc(2021));
          }
          return true;
        },
        request: {
          'root': "~/服务 'demo'",
          'target': '订单/测试/api',
          'action': 'deploy',
          'version': 'v1',
          'file': 'app.jar',
          'requestId': (replace ? '1' : '2') * 32,
          'expected': '',
          'expectedRevision': '',
        },
        localPath: source.path,
        onDispatch: () {
          writes++;
        },
        progress: progress.add,
      );
    }

    // 单实例入口可以没有上一次批准的摘要，仍不得发布认证期间替换的制品。
    await expectLater(
        send(replace: true),
        throwsA(isA<TransportFailure>()
            .having((e) => e.message, '原因', contains('制品内容发生变化'))));
    expect(prompts, 1);
    expect(writes, 0);
    expect(progress, isEmpty);
    expect(await live.exists(), isFalse);
    if (await inbox.exists()) expect(await inbox.list().toList(), isEmpty);
    final reply = await send(replace: false);
    expect(prompts, 2);
    expect(writes, 1);
    expect(progress, [for (var i = 1; i <= 4; i++) i * (512 * 1024) / n, 1.0]);
    expect(reply['ok'], isTrue, reason: reply['error']);
    expect(reply['current'], 'v1');
    final digest = sha256.convert(data).toString();
    final installed = (await sha256.bind(live.openRead()).single).toString();
    expect(installed, digest);
    expect(reply['history'].first['sha256'], digest);
    expect(await inbox.list().toList(), isEmpty);
    stdout.writeln(jsonEncode({
      'uploadDigestLive': true,
      'changedDuringAuthRejected': true,
      'writesBeforeNewSelection': 0,
      'dispatches': writes,
      'bytes': n,
      'confirmedBatches': progress.length,
      'installed': installed,
      'recorded': reply['history'].first['sha256'],
      'inboxEmpty': true,
    }));
  }, skip: python == null, timeout: const Timeout(Duration(minutes: 2)));
}
