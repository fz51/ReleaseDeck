import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _fingerprint = 'isolated-session-fingerprint';
const _status = <String, dynamic>{
  'ok': true,
  'current': 'v1',
  'revision': '11111111111111111111111111111111',
  'pending': false,
};

class _Call {
  final String password;
  final Json command;
  final response = Completer<Json>();
  _Call(this.password, this.command);
}

// 每次执行仍经过主机核验与 onDispatch，只把响应延迟改为测试可控。
class _DelayedTransport extends SshTransport {
  final calls = <_Call>[];
  var _next = Completer<_Call>();
  Future<void> Function()? beforeVerify;
  int verifications = 0;
  String fingerprint = _fingerprint;
  Future<_Call> get next => _next.future;

  @override
  Future<Json> run({
    required String host,
    required int port,
    required String user,
    required String password,
    required Future<bool> Function(String fingerprint) verify,
    required Json request,
    String? privateKey,
    String? localPath,
    String? expectedSha256,
    void Function(double)? progress,
    FutureOr<void> Function()? onDispatch,
  }) async {
    verifications++;
    if (beforeVerify != null) await beforeVerify!();
    if (!await verify(fingerprint)) {
      throw const TransportFailure('拒绝未知指纹');
    }
    await onDispatch?.call();
    final call = _Call(password, Map.of(request));
    calls.add(call);
    final arrived = _next;
    _next = Completer<_Call>();
    arrived.complete(call);
    return call.response.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DeckStore store;
  late ProjectLink link;
  late Target target;
  late _DelayedTransport transport;
  late Future<Auth?> Function(Service) authenticate;
  var authCount = 0;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = DeckStore(await SharedPreferences.getInstance());
    const service = Service(
        name: 'api', host: 'isolated.invalid', user: 'deploy', root: '~/api');
    const project = Project('隔离认证', stages: [
      Stage('测试', services: [service])
    ]);
    await store.save(
        Deck(projects: const [project], pins: {service.pinKey: _fingerprint}));
    await store.savePreferences(const Preferences(sessionMinutes: 10));
    target = store.load().targets.single;
    authCount = 0;
    authenticate = (_) async => Auth('isolated-auth-${++authCount}');
    transport = _DelayedTransport();
    link = ProjectLink(
        store: store,
        transport: transport,
        auth: (s) => authenticate(s),
        confirm: (_, __) async => throw StateError('已有独立验证的指纹'));
    addTearDown(link.dispose);
  });

  Future<(Future<Json>, _Call)> start() async {
    final arriving = transport.next;
    final result = link.send(target, target.command('status'));
    return (result, await arriving);
  }

  Future<_Call> complete() async {
    final (result, call) = await start();
    call.response.complete(_status);
    expect(await result, _status);
    return call;
  }

  test('正常缓存复用仍逐次核验主机，主动清除后重新授权', () async {
    expect((await complete()).password, 'isolated-auth-1');
    expect((await complete()).password, 'isolated-auth-1');
    expect(authCount, 1);
    expect(transport.verifications, 2);
    link.clear();
    expect((await complete()).password, 'isolated-auth-2');
    expect(authCount, 2);
    transport.fingerprint = 'different-fingerprint';
    await expectLater(link.send(target, target.command('status')),
        throwsA(isA<TransportFailure>()));
    expect(transport.calls, hasLength(3));
    expect(transport.verifications, 4);
  });

  test('清除后迟到的成功响应不能重新缓存旧凭据', () async {
    final (result, call) = await start();
    // 等价于请求途中页面进入后台时的 link.clear()。
    link.clear();
    call.response.complete(_status);
    expect(await result, _status);
    expect((await complete()).password, 'isolated-auth-2');
    expect(authCount, 2);
  });

  test('授权等待期间清除，也不能在请求完成后恢复缓存', () async {
    final prompted = Completer<void>();
    final grant = Completer<Auth?>();
    authenticate = (_) {
      authCount++;
      prompted.complete();
      return grant.future;
    };
    final arriving = transport.next;
    final result = link.send(target, target.command('status'));
    await prompted.future;
    link.clear();
    grant.complete(const Auth('isolated-before-clear'));
    final call = await arriving;
    call.response.complete(_status);
    expect(await result, _status);
    authenticate = (_) async => Auth('isolated-auth-${++authCount}');
    expect((await complete()).password, 'isolated-auth-2');
    expect(authCount, 2);
  });

  for (final failed in [false, true]) {
    test('新会话已建立后，旧请求${failed ? '失败不移除' : '成功不覆盖'}新凭据', () async {
      final (oldResult, oldCall) = await start();
      link.clear();
      expect((await complete()).password, 'isolated-auth-2');
      if (failed) {
        final observed =
            expectLater(oldResult, throwsA(isA<TransportFailure>()));
        oldCall.response.completeError(const TransportFailure('隔离延迟故障'));
        await observed;
      } else {
        oldCall.response.complete(_status);
        expect(await oldResult, _status);
      }
      expect((await complete()).password, 'isolated-auth-2');
      expect(authCount, 2);
    });
  }

  test('清除不撤销在途请求，提交前仍保存原回执且待核对阻止后续变更', () async {
    final guarded = Completer<void>();
    final dispatch = Completer<void>();
    final arriving = transport.next;
    final command = target.command('rollback', version: 'v1', expected: 'v2');
    final result = link.send(target, command, pinned: _fingerprint,
        beforeDispatch: () async {
      guarded.complete();
      await dispatch.future;
    });
    await guarded.future;
    expect(store.load().receiptFor(target), isNull);
    link.clear();
    dispatch.complete();
    final call = await arriving;
    expect(call.command['requestId'], command['requestId']);
    expect(store.load().receiptFor(target), command['requestId']);
    call.response.complete(_status);
    expect(await result, _status);
    // ProjectLink 只传回真实响应，仍由原调用方明确核对并解除本机保护。
    expect(store.load().receiptFor(target), command['requestId']);
    await expectLater(
        link.send(target, target.command('rollback'), pinned: _fingerprint),
        throwsA(isA<TransportFailure>()));
    expect(transport.calls, hasLength(1));
    expect((await complete()).password, 'isolated-auth-2');
    expect(store.load().receiptFor(target), command['requestId']);
    await link.acknowledge(target, command['requestId']);
    expect(store.load().receiptFor(target), isNull);
  });

  test('关闭再开启缓存后，在途授权不能复活', () async {
    expect((await complete()).password, 'isolated-auth-1');
    final (result, call) = await start();
    expect(call.password, 'isolated-auth-1');
    await store.savePreferences(const Preferences(sessionMinutes: 0));
    expect((await complete()).password, 'isolated-auth-2');
    await store.savePreferences(const Preferences(sessionMinutes: 10));
    call.response.complete(_status);
    expect(await result, _status);
    expect((await complete()).password, 'isolated-auth-3');
  });

  test('逐次验证时开始的授权不能在启用缓存后被保留', () async {
    await store.savePreferences(const Preferences(sessionMinutes: 0));
    final (result, call) = await start();
    await store.savePreferences(const Preferences(sessionMinutes: 10));
    call.response.complete(_status);
    expect(await result, _status);
    expect((await complete()).password, 'isolated-auth-2');
  });

  test('取出缓存授权后握手遇到新信任，不能把旧凭据交给新主机', () async {
    expect((await complete()).password, 'isolated-auth-1');
    const next = 'new-host-during-handshake';
    transport.beforeVerify = () async {
      transport.beforeVerify = null;
      transport.fingerprint = next;
      await store.save(store.load().withPin(target.service.pinKey, next));
    };
    await expectLater(link.send(target, target.command('status')),
        throwsA(isA<TransportFailure>()));
    expect(transport.calls, hasLength(1));
    expect((await complete()).password, 'isolated-auth-2');
  });

  test('主机核验完成后替换指纹，丢弃旧结果并隔离新主机授权', () async {
    const next = 'replacement-host';
    final (result, call) = await start();
    await store.save(store.load().withPin(target.service.pinKey, next));
    call.response.complete(_status);
    await expectLater(result, throwsA(isA<TransportFailure>()));
    transport.fingerprint = next;
    expect((await complete()).password, 'isolated-auth-2');
    expect((await complete()).password, 'isolated-auth-2');
  });

  test('关闭缓存或销毁会话仍保持原有约束', () async {
    await store.savePreferences(const Preferences(sessionMinutes: 0));
    await complete();
    await complete();
    expect(authCount, 2);
    final (result, call) = await start();
    link.dispose();
    call.response.complete(_status);
    expect(await result, _status);
    await expectLater(link.send(target, target.command('status')),
        throwsA(isA<TransportFailure>()));
    expect(authCount, 3);
  });
}
