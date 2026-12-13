// Public API integration tests. All SSH traffic stays on 127.0.0.1.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/server_connection.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/transport.dart';

const _limit = Duration(seconds: 15);
const _size = 4 * 1024 * 1024 + 43;

Uint8List _bytes(int salt) {
  final data = Uint8List(_size);
  for (var i = 0; i < data.length; i++) {
    data[i] = (i * 19 + (i >> 12) + salt) % 251;
  }
  return data;
}

class _Fixture {
  _Fixture(this.home, this.local, this.port, this.password, this.pin);
  final Directory home, local;
  final int port;
  final String password, pin;
  List<String> get events => File('${home.path}/events').readAsLinesSync();

  ServerHost host([int? proxyPort]) => ServerHost(
      id: 'b' * 32,
      name: '隔离会话工作线程',
      host: '127.0.0.1',
      port: proxyPort ?? port,
      user: 'test');

  Future<ServerSession> open({int? proxyPort}) async {
    var verified = 0;
    final session = await const ServerTransport()
        .open(host(proxyPort), Auth(password), (actual) async {
      verified++;
      return actual == pin;
    });
    addTearDown(session.close);
    expect(verified, 1);
    expect(serverHasSftp(session), isTrue);
    expect(serverHasTerminal(session), isFalse);
    return session;
  }

  static Future<_Fixture> start(String python) async {
    final root = await Directory.systemTemp.createTemp('rd-worker-loopback-');
    addTearDown(() => root.delete(recursive: true));
    final home = await Directory('${root.path}/server').create();
    final local = await Directory('${root.path}/client').create();
    await File('${home.path}/one.bin').writeAsBytes(_bytes(17));
    await File('${home.path}/two.bin').writeAsBytes(_bytes(93));
    final process = await Process.start(python,
        ['-I', 'test/server_capabilities_fixture.py', home.path, 'files']);
    final drained = process.stderr.drain<void>();
    addTearDown(() async {
      await process.stdin.close();
      final code = await process.exitCode.timeout(const Duration(seconds: 8),
          onTimeout: () {
        process.kill();
        return -1;
      });
      await drained;
      expect(code == 0, isTrue, reason: '隔离SFTP夹具退出异常；原始诊断已抑制。');
    });
    final Map<String, dynamic> config;
    try {
      config = jsonDecode(await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(_limit)) as Map<String, dynamic>;
    } catch (_) {
      fail('隔离SFTP夹具未初始化；未输出认证材料。');
    }
    return _Fixture(
        home, local, config['port'], config['password'], config['fingerprint']);
  }

  void safeError(TransportFailure error) {
    expect(error.message.contains(password) || error.message.contains(pin),
        isFalse,
        reason: '错误不可携带临时口令或指纹。');
  }
}

/// A transparent encrypted-byte relay. It never interprets SSH packets or
/// credentials; pausing a response exercises a genuinely pending SFTP request.
class _Bridge {
  _Bridge(this.client, this.upstream) {
    client.done.ignore();
    upstream.done.ignore();
    client.setOption(SocketOption.tcpNoDelay, true);
    upstream.setOption(SocketOption.tcpNoDelay, true);
    fromClient = client.listen((data) {
      if (!closed) {
        try {
          upstream.add(data);
        } catch (_) {
          close();
        }
      }
    }, onError: (Object _) => close(), onDone: close);
    fromServer = upstream.listen((data) {
      if (closed) return;
      if (paused) {
        final copy = Uint8List.fromList(data);
        held.add(copy);
        heldBytes += copy.length;
      } else {
        try {
          client.add(data);
        } catch (_) {
          close();
        }
      }
    }, onError: (Object _) => close(), onDone: close);
  }
  final Socket client, upstream;
  late final StreamSubscription<Uint8List> fromClient, fromServer;
  final held = <Uint8List>[];
  int heldBytes = 0;
  bool paused = false, closed = false;

  Future<void> release() async {
    paused = false;
    if (closed) return;
    final copies = List<Uint8List>.of(held);
    held.clear();
    heldBytes = 0;
    for (final data in copies) {
      client.add(data);
    }
    await client.flush();
  }

  void close() {
    if (closed) return;
    closed = true;
    held.clear();
    heldBytes = 0;
    client.destroy();
    upstream.destroy();
    fromClient.cancel().ignore();
    fromServer.cancel().ignore();
  }
}

class _Proxy {
  _Proxy(this.server, this.backendPort) {
    subscription = server.listen((client) {
      final job = () async {
        try {
          final upstream =
              await Socket.connect(InternetAddress.loopbackIPv4, backendPort);
          if (closed) {
            client.destroy();
            upstream.destroy();
          } else {
            bridges.add(_Bridge(client, upstream));
          }
        } catch (_) {
          client.destroy();
        }
      }();
      jobs.add(job);
      job.ignore();
    });
  }
  final ServerSocket server;
  final int backendPort;
  late final StreamSubscription<Socket> subscription;
  final bridges = <_Bridge>[];
  final jobs = <Future<void>>[];
  bool closed = false;
  int get port => server.port;

  static Future<_Proxy> start(int port) async =>
      _Proxy(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0), port);

  Future<void> close() async {
    if (closed) return;
    closed = true;
    for (final bridge in bridges) {
      bridge.close();
    }
    await subscription.cancel();
    await server.close();
    await Future.wait(jobs);
  }
}

Future<void> _until(String stage, bool Function() ready) async {
  final clock = Stopwatch()..start();
  while (!ready()) {
    if (clock.elapsed > _limit) fail('隔离会话工作线程等待$stage超时。');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<(ServerTransferResult?, TransportFailure?)> _download(
    ServerSession session,
    String remote,
    File destination,
    void Function(int, int, String) progress) async {
  try {
    return (
      await (session as ServerFileSession).download(remote, destination,
          cancel: ServerTransferCancel(), onProgress: progress),
      null
    );
  } on TransportFailure catch (error) {
    return (null, error);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  group('每会话SSH工作线程 · 真实隔离SFTP', () {
    late _Fixture f;
    setUp(() async => f = await _Fixture.start(python!));

    test('同一事件内撤销连接，后台不得继续连接或请求主机确认', () async {
      var challenges = 0;
      final cancellation = ServerCancellation();
      final attempt =
          const ServerTransport().open(f.host(), Auth(f.password), (_) async {
        challenges++;
        return true;
      }, cancellation: cancellation);
      cancellation.cancel();
      await expectLater(
          attempt.timeout(const Duration(seconds: 2)),
          throwsA(isA<TransportFailure>()
              .having((e) => e.message, 'reason', contains('取消'))));
      final fresh = await f.open();
      expect(await fresh.read('/test.log'), 'only fixture\n');
      expect(challenges, 0);
      expect(f.events, ['connect', 'password', 'sftp']);
    });

    test('指纹确认挂起时撤销，旧确认随后放行也不能认证；新会话独立授权', () async {
      final cancellation = ServerCancellation();
      final requested = Completer<void>();
      final answer = Completer<bool>();
      int oldVerifications = 0;
      final opening = () async {
        try {
          final session = await const ServerTransport()
              .open(f.host(), Auth(f.password), (actual) async {
            oldVerifications++;
            expect(actual == f.pin, isTrue, reason: '回环握手仍需核对实际主机身份。');
            requested.complete();
            return answer.future;
          }, cancellation: cancellation);
          addTearDown(session.close);
          return (session, null);
        } on TransportFailure catch (error) {
          return (null, error);
        }
      }();
      opening.ignore();
      await requested.future.timeout(_limit);
      expect(f.events.where((e) => e == 'password'), isEmpty);
      expect(f.events.where((e) => e == 'sftp'), isEmpty);
      cancellation.cancel();
      answer.complete(true);
      final (session, failure) =
          await opening.timeout(const Duration(seconds: 5));
      expect(session, isNull, reason: '已撤销请求的迟到指纹同意不能开启旧会话。');
      expect(failure, isA<TransportFailure>());
      f.safeError(failure!);
      expect(oldVerifications, 1);
      expect(f.events.where((e) => e == 'password'), isEmpty);
      expect(f.events.where((e) => e == 'sftp'), isEmpty);
      final fresh = await f.open();
      expect(await fresh.read('/test.log'), 'only fixture\n');
      expect(f.events.where((e) => e == 'connect'), hasLength(2));
      expect(f.events.where((e) => e == 'password'), hasLength(1));
      expect(f.events.where((e) => e == 'sftp'), hasLength(1));
    });

    for (final same in [true, false]) {
      test('同主机双会话并行下载${same ? '同一文件' : '不同文件'}，挂起时关闭一端不影响另一端', () async {
        final proxy = await _Proxy.start(f.port);
        addTearDown(proxy.close);
        // Sequential opens assign relay indices, then downloads run in parallel.
        final a = await f.open(proxyPort: proxy.port);
        final b = await f.open(proxyPort: proxy.port);
        await _until('两个独立SSH连接', () => proxy.bridges.length == 2);
        final relayA = proxy.bridges[0], relayB = proxy.bridges[1];
        final folderA = await Directory('${f.local.path}/a').create();
        final folderB = await Directory('${f.local.path}/b').create();
        final destinationA = File('${folderA.path}/result.bin');
        final destinationB = File('${folderB.path}/result.bin');
        final progressA = <int>[], progressB = <int>[];
        var pausedA = false, pausedB = false, doneB = false;
        final taskA =
            _download(a, '/one.bin', destinationA, (done, total, phase) {
          if (phase != '下载') return;
          expect(total, _size);
          progressA.add(done);
          if (!pausedA && done > 0 && done < total) {
            pausedA = true;
            relayA.paused = true;
          }
        });
        final taskB = _download(b, same ? '/one.bin' : '/two.bin', destinationB,
            (done, total, phase) {
          if (phase != '下载') return;
          expect(total, _size);
          progressB.add(done);
          if (!pausedB && done > 0 && done < total) {
            pausedB = true;
            relayB.paused = true;
          }
        }).whenComplete(() => doneB = true);
        taskA.ignore();
        taskB.ignore();
        await _until(
            '两端均已收到正文且真实返回数据被扣住',
            () =>
                pausedA &&
                pausedB &&
                relayA.heldBytes > 0 &&
                relayB.heldBytes > 0);
        expect(progressA.last, inExclusiveRange(0, _size));
        expect(progressB.last, inExclusiveRange(0, _size));
        expect(destinationA.existsSync(), isFalse);
        expect(destinationB.existsSync(), isFalse);
        final lastA = List<int>.of(progressA);
        a.close();
        final (savedA, failedA) =
            await taskA.timeout(const Duration(seconds: 5));
        expect(savedA, isNull);
        expect(failedA, isA<TransportFailure>());
        f.safeError(failedA!);
        expect(doneB, isFalse, reason: 'A关闭不能替B解除挂起、完成或失败另一个请求。');
        expect(serverHasSftp(b), isTrue);
        expect(destinationA.existsSync(), isFalse);
        final clean = folderA.listSync().isEmpty;
        stdout.writeln(jsonEncode({
          'disconnectCleanup': same ? 'same-file' : 'different-files',
          'localStagingClean': clean,
          'reportedCleanupPending':
              failedA is ServerTransferFailure && failedA.cleanupPending,
          'targetAbsent': !destinationA.existsSync(),
          'otherDownloadWaiting': !doneB,
        }));
        expect(clean, isTrue, reason: '关闭会话时仍须清理本机下载暂存。');
        expect(
            failedA,
            isA<ServerTransferFailure>()
                .having((e) => e.cleanupPending, '本机暂存已清理', isFalse));
        await expectLater(a.list('/').timeout(const Duration(seconds: 2)),
            throwsA(isA<TransportFailure>()));
        await relayB.release();
        final (savedB, failedB) = await taskB.timeout(_limit);
        if (failedB != null) f.safeError(failedB);
        expect(failedB == null, isTrue, reason: '另一会话必须独立完成；失败原文不写入测试日志。');
        expect(savedB, isNotNull);
        final expected = _bytes(same ? 17 : 93);
        expect(savedB!.size, _size);
        expect(savedB.sha256, sha256.convert(expected).toString());
        expect(savedB.notice, isEmpty);
        expect(listEquals(await destinationB.readAsBytes(), expected), isTrue);
        expect(progressB.last, _size);
        expect(progressA, lastA, reason: '关闭后不得把旧/其他会话的进度交付到A。');
        expect(folderB.listSync().whereType<Directory>(), isEmpty);
        final listing = await b.list('/');
        expect(listing.files.any((file) => file.name == 'two.bin'), isTrue);
        expect(await b.read('/test.log'), 'only fixture\n');
        expect(serverHasSftp(b), isTrue);
        expect(f.events.where((e) => e == 'connect'), hasLength(2));
        expect(f.events.where((e) => e == 'password'), hasLength(2));
        expect(f.events.where((e) => e == 'sftp'), hasLength(2));
        for (final (name, salt) in [('one.bin', 17), ('two.bin', 93)]) {
          expect(
              listEquals(await File('${f.home.path}/$name').readAsBytes(),
                  _bytes(salt)),
              isTrue);
        }
        stdout.writeln(jsonEncode({
          'serverWorkerLoopback': same ? 'same-file' : 'different-files',
          'authenticatedSessions': 2,
          'bothReadsHeld': true,
          'closedRequestFinished': true,
          'otherDigestVerified': true,
          'noReauthentication': true,
          'noLateProgress': true,
        }));
      }, timeout: const Timeout(Duration(minutes: 2)));
    }
  }, skip: python == null ? '需显式配置隔离SSH测试Python' : false);
}
