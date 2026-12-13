import 'core_engine.dart';
import 'transport_failure.dart';

/// 地址与主机指纹的组合在本机区分磁盘，不发送到核心。
typedef DiskIdentity = (String, String, int);

class StorageSnapshot {
  final int target, inbox, targetFree, inboxFree;
  const StorageSnapshot(
      this.target, this.inbox, this.targetFree, this.inboxFree);

  static StorageSnapshot? parse(Map<String, dynamic> report, int reserve) {
    final echo = report['storageReserveBytes'];
    if (reserve > 0 && (echo is! int || echo != reserve)) {
      throw const TransportFailure('未确认磁盘余量设置，请检查执行器并重新预检');
    }
    if (!report.containsKey('storage')) return null;
    final row = report['storage'];
    const names = ['target', 'inbox', 'targetFree', 'inboxFree'];
    if (row is! Map<String, dynamic> ||
        row.length != names.length ||
        names.any((k) => row[k] is! int || row[k] < 0) ||
        (row['target'] == row['inbox'] &&
            row['targetFree'] != row['inboxFree'])) {
      throw const TransportFailure('磁盘容量信息不完整，请重新预检');
    }
    return StorageSnapshot(
        row['target'], row['inbox'], row['targetFree'], row['inboxFree']);
  }
}

typedef StorageOperation = ({
  String host,
  String pin,
  StorageSnapshot volume,
  int size,
  int expanded,
});

class VolumeEstimate {
  final String label;
  final int prior, peak, reserve, margin;
  const VolumeEstimate(
      this.label, this.prior, this.peak, this.reserve, this.margin);
  int get required => prior + peak;
  int get remaining => margin + reserve;
  bool get failed => margin < 0;
  String get detail => '$label卷前序保留 $prior 字节，批次内容峰值 $required 字节'
      '${reserve == 0 ? "" : "，另需保留 $reserve 字节"}'
      '${failed ? "，缺口 ${-margin} 字节" : "，预计剩余 $remaining 字节"}';
}

/// 按发布顺序核对每个收件箱和部署卷的峰值。Go 的单次请求有长度
/// 限制，跨组只延续已经核实的留存量，不累加已经释放的临时文件。
Future<List<List<VolumeEstimate>>> estimateVolumes(
    List<StorageOperation> items, int reserve,
    {bool Function()? cancelled}) async {
  final frozen = List<StorageOperation>.of(items);
  final carry = <DiskIdentity, int>{};
  final result = <List<VolumeEstimate>>[];
  void check() {
    if (cancelled?.call() ?? false) {
      throw const TransportFailure('已取消磁盘预检');
    }
  }

  for (var start = 0; start < frozen.length; start += 256) {
    check();
    final group = frozen.skip(start).take(256);
    final ids = <DiskIdentity, int>{};
    int number(DiskIdentity key) => ids.putIfAbsent(key, () => ids.length + 1);
    final batch = <CoreStorageInput>[];
    final targets = <DiskIdentity>[];
    for (final row in group) {
      final disk = row.volume;
      final target = (row.host, row.pin, disk.target);
      final inbox = (row.host, row.pin, disk.inbox);
      targets.add(target);
      batch.add((
        target: number(target),
        inbox: number(inbox),
        targetFree: disk.targetFree,
        inboxFree: disk.inboxFree,
        size: row.size,
        expanded: row.expanded,
        carryTarget: carry[target] ?? 0,
        carryInbox: carry[inbox] ?? 0
      ));
    }
    final List<CoreStorageResult> rows;
    try {
      rows = await ReleaseCore.instance.storage(batch, reserve: reserve);
    } catch (_) {
      throw const TransportFailure('本机核心未能核实批次空间，请到设置检测后重新预检');
    }
    check();
    for (final (i, row) in rows.indexed) {
      carry[targets[i]] = row.retainedAfter;
      result.add([
        if (row.inboxPeak != 0)
          VolumeEstimate(
              '收件箱', row.priorInbox, row.inboxPeak, reserve, row.inboxMargin),
        VolumeEstimate(
            '部署', row.priorTarget, row.targetPeak, reserve, row.targetMargin),
      ]);
    }
  }
  return result;
}

/// 额外余量开启后，在实际写入 SSH 连接上、打开任何 SFTP 文件之前
/// 再做一次只读预检。上一实例的占用已体现在实时可用量中，不能重复扣除。
class UploadSpaceCheck {
  final int reserve, size, expanded;
  final String digest;
  const UploadSpaceCheck._(this.reserve, this.size, this.expanded, this.digest);

  static UploadSpaceCheck? fromDeployment(
      Map<String, dynamic> payload, int length, String? sha256) {
    if (!payload.containsKey('storageReserveBytes')) return null;
    final reserve = payload['storageReserveBytes'];
    final bytes = payload.remove('artifactBytes');
    final name = payload['file'];
    final zip = name is String && name.toLowerCase().endsWith('.zip');
    // 这两个本地估算字段不得作为写请求交给执行器。执行器自行检查已上传文件。
    final expanded = zip ? payload.remove('expandedBytes') : -1;
    if (payload['batch'] is! Map ||
        name is! String ||
        name.isEmpty ||
        reserve is! int ||
        reserve <= 0 ||
        reserve > (1 << 40) ||
        bytes is! int ||
        bytes != length ||
        bytes <= 0 ||
        bytes > (2 << 30) ||
        expanded is! int ||
        (zip && expanded < 0) ||
        expanded > (2 << 30) ||
        payload.containsKey('expandedBytes') ||
        sha256 == null ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256)) {
      throw const TransportFailure('预检后的制品或磁盘余量信息已变化，请重新预检');
    }
    return UploadSpaceCheck._(reserve, bytes, expanded, sha256);
  }

  Map<String, dynamic> probe(Map<String, dynamic> request) => {
        for (final key in const [
          'target',
          'root',
          'version',
          'unit',
          'healthUrl',
          'logFile',
          'verifyVersion'
        ])
          if (request.containsKey(key)) key: request[key],
        'action': 'status',
        'preflight': true,
        'lookupRequestId': request['requestId'],
        'artifactSha256': digest,
        'artifactBytes': size,
        'artifactKind': expanded == -1 ? 'file' : 'zip',
        if (expanded >= 0) 'expandedBytes': expanded,
        'storageReserveBytes': reserve
      };

  Future<void> verify(
      Map<String, dynamic> request, Map<String, dynamic> reply) async {
    final report = reply['preflight'];
    if (reply['ok'] != true ||
        reply['busy'] != false ||
        reply['pending'] != false ||
        reply.containsKey('pendingRequestId') ||
        reply.containsKey('pendingVersion') ||
        reply['queriedChange'] != null ||
        reply['current'] != request['expected'] ||
        reply['revision'] != request['expectedRevision'] ||
        report is! Map<String, dynamic> ||
        report['ready'] != true) {
      throw const TransportFailure('上传前目标状态或预检结果已变化，未上传，请重新核对');
    }
    final checks = report['checks'];
    if (checks is! List ||
        checks.isEmpty ||
        checks.any(
            (c) => c is! Map || c['state'] != 'ok' && c['state'] != 'warn')) {
      throw const TransportFailure('上传前未取得完整预检结果，未上传');
    }
    final info = StorageSnapshot.parse(report, reserve);
    if (info == null) {
      throw const TransportFailure('上传前无法确认可用空间，未上传');
    }
    final estimates = await estimateVolumes([
      (host: '', pin: '', volume: info, size: size, expanded: expanded),
    ], reserve);
    for (final volume in estimates.single) {
      if (volume.failed) {
        throw TransportFailure('上传前复核未通过，未上传。${volume.detail}');
      }
    }
  }
}
