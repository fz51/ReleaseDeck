import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/project_storage.dart';
import 'package:releasedeck/transport_failure.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final blocked = throwsA(isA<TransportFailure>());
  const reserve = 256 * 1024 * 1024;
  StorageOperation row(
          {String host = 'h',
          String pin = 'p',
          int target = 1,
          int inbox = 1,
          int size = 1,
          int expanded = -1,
          int free = reserve + 512}) =>
      (
        host: host,
        pin: pin,
        volume: StorageSnapshot(target, inbox, free, free),
        size: size,
        expanded: expanded
      );
  test('513 步分三组，跨账号、组和卷角色追踪已落盘的内容，不重复叠加预留量', () async {
    final inputs = [
      ...List.filled(512, row()),
      row(target: 2, inbox: 1),
    ];
    final pending = estimateVolumes(inputs, reserve);
    inputs.clear();
    final estimates = await pending;
    expect(estimates, hasLength(513));
    for (var i = 0; i < 512; i++) {
      final v = estimates[i].single;
      expect(v.prior, i);
      expect(v.margin, 510 - i);
    }
    expect(estimates.last.first.label, '收件箱');
    expect(estimates.last.first.margin, -1);
    expect(estimates.last.last.margin, 511);
    expect(estimates.last.last.prior, 0);
  });

  test('设备号相同不合并不同 SSH 地址与指纹，保留空 ZIP 的零展开量', () async {
    final result = await estimateVolumes([
      row(size: 6, expanded: 0),
      row(size: 10, expanded: 80),
      row(host: 'other'),
      row(pin: 'other'),
      row(target: 4, inbox: 1, size: 3, free: reserve + 83),
    ], reserve);
    expect(result.first.single.peak, 12);
    expect(result[1].single.peak, 90);
    expect(result.expand((r) => r).map((v) => v.prior), [0, 0, 0, 0, 80, 0]);
    expect(result.last.first.margin, 0);
    expect(result.last.first.failed, isFalse);
  });

  test('计算中撤销不返回已完成前缀', () async {
    var cancel = false;
    final pending = estimateVolumes(List.filled(257, row()), reserve,
        cancelled: () => cancel);
    cancel = true;
    await expectLater(pending, blocked);
  });

  Map<String, dynamic> command() => {
        'action': 'deploy',
        'batch': {'index': 1},
        'expected': 'v1',
        'expectedRevision': 'a' * 32,
        'file': 'app.ZIP',
        'target': 'test',
        'requestId': 'b' * 32,
        'version': 'v2',
        'root': '~/app',
        'storageReserveBytes': reserve,
        'artifactBytes': 40,
        'expandedBytes': 80,
      };
  Map<String, dynamic> snapshot() => {
        'ok': true,
        'busy': false,
        'pending': false,
        'current': 'v1',
        'revision': 'a' * 32,
        'preflight': <String, dynamic>{
          'ready': true,
          'checks': [
            {'state': 'ok'}
          ],
          'storageReserveBytes': reserve,
          'storage': {
            'target': 1,
            'inbox': 2,
            'targetFree': reserve + 120,
            'inboxFree': reserve + 40
          }
        }
      };
  test('上传前仅查询状态，旧容量不能代替当次核验，门槛等于预计余量时通过', () async {
    final req = command();
    final check = UploadSpaceCheck.fromDeployment(req, 40, 'a' * 64)!;
    final query = check.probe(req);
    expect(req.containsKey('artifactBytes'), isFalse);
    expect(req.containsKey('expandedBytes'), isFalse);
    expect(req['storageReserveBytes'], reserve);
    expect(query['action'], 'status');
    expect(query.containsKey('batch'), isFalse);
    expect(query['lookupRequestId'], req['requestId']);
    expect(query['artifactBytes'], 40);
    expect(query['expandedBytes'], 80);
    expect(query['artifactSha256'], 'a' * 64);
    await check.verify(req, snapshot());
    for (final k in ['targetFree', 'inboxFree']) {
      final now = snapshot();
      now['preflight']['storage'][k]--;
      await expectLater(check.verify(req, now), blocked);
    }
    final shared = snapshot();
    shared['preflight']['storage'] = {
      'target': 1,
      'inbox': 1,
      'targetFree': reserve + 120,
      'inboxFree': reserve + 120
    };
    await check.verify(req, shared);
  });
  test('上传前拒绝修订变化、已提交、检查矛盾、门槛缺失、回执不完整与错误类型', () async {
    final req = command();
    final check = UploadSpaceCheck.fromDeployment(req, 40, 'a' * 64)!;
    for (final change in <Map<String, dynamic>>[
      {'current': 'v0'},
      {'revision': 'e' * 32},
      {'queriedChange': {}},
      {'pending': true},
      {'busy': true},
      {'ok': false},
      {'pendingRequestId': 'abc'},
      {'pendingVersion': 'v2'}
    ]) {
      await expectLater(check.verify(req, snapshot()..addAll(change)), blocked);
    }
    for (final change in <Map<String, dynamic>>[
      {'ready': false},
      {'checks': []},
      {
        'checks': [
          {'state': 'fail'}
        ]
      },
      {'storageReserveBytes': null},
      {'storageReserveBytes': reserve.toDouble()},
      {'storageReserveBytes': reserve - 1},
      {'storage': null},
      {'storage': {}},
    ]) {
      final now = snapshot();
      now['preflight'].addAll(change);
      await expectLater(check.verify(req, now), blocked);
    }
    final old = snapshot();
    old['preflight'].remove('storage');
    await expectLater(check.verify(req, old), blocked);
  });
  test('不允许在上传前用不匹配的制品长度或无效余量打开 SFTP', () {
    for (final change in <Map<String, dynamic>>[
      {'storageReserveBytes': null},
      {'storageReserveBytes': false},
      {'storageReserveBytes': 0},
      {'storageReserveBytes': (1 << 40) + 1},
      {'artifactBytes': 41},
      {'expandedBytes': null},
      {'expandedBytes': -1},
      {'file': 'app.jar'},
      {'batch': null}
    ]) {
      expect(
          () => UploadSpaceCheck.fromDeployment(
              command()..addAll(change), 40, 'a' * 64),
          blocked);
    }
    expect(() => UploadSpaceCheck.fromDeployment(command(), 40, null), blocked);
    expect(
        UploadSpaceCheck.fromDeployment({'file': 'app.zip'}, 40, null), isNull);
  });
}
