import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/transport.dart';

import 'loopback.dart';

void main() {
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  for (final action in ['status', 'deploy']) {
    testWidgets('首次开通道断线，结束 $action 的定时器且不提交任何操作', (t) async {
      // 上一个 testWidgets 的模拟时钟已经结束，不复用其缓存的资产 Future。
      rootBundle.evict('assets/runner.py');
      late Directory home;
      late Map<String, dynamic> ssh;
      await t.runAsync(() async {
        home = await newHome();
        await File('${home.path}/drop-on-channel').create();
        ssh = await startSsh(python!, home);
      });
      var dispatched = false;
      var finished = false;
      Object? problem;
      const SshTransport()
          .run(
              host: '127.0.0.1',
              user: 'release',
              port: ssh['port'],
              password: ssh['password'],
              verify: (fp) async => fp == ssh['fingerprint'],
              request: {'action': action, 'requestId': 'abcd1234abcd1234'},
              localPath:
                  action == 'deploy' ? 'test/fixtures/site-v1.zip' : null,
              onDispatch: () {
                dispatched = true;
              })
          .then<void>((_) {
        finished = true;
      }, onError: (Object e) {
        problem = e;
        finished = true;
      });
      final real = Stopwatch()..start();
      while (!finished && real.elapsed.inSeconds < 65) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)));
        await t.pump(const Duration(milliseconds: 5));
      }
      expect(finished, isTrue, reason: '等待 $action 返回超时');
      expect(problem, isA<TransportFailure>());
      expect(dispatched, isFalse);
      await t.runAsync(() async {
        expect(await File('${home.path}/channel-attempted').exists(), isTrue);
        expect(await Directory('${home.path}/.releasedeck-inbox').exists(),
            isFalse);
      });
    }, skip: python == null);
  }
}
