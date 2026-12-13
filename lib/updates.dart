import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'core_engine.dart';
import 'file_publish.dart';
import 'private_workspace.dart';
import 'transport_failure.dart';

const _repo = 'https://github.com/fz51/ReleaseDeck';
const _api = 'https://api.github.com/repos/fz51/ReleaseDeck/releases';
const _packages = {
  'macos': 'ReleaseDeck-macos.zip',
  'linux': 'ReleaseDeck-linux-x64.tar.gz',
  'windows': 'ReleaseDeck-windows-x64.zip',
};

class UpdateFailure implements Exception {
  final String message;
  final bool cancelled;
  // 已在本机等待限流恢复，未发起新请求。不能延后下一次启动检查。
  final bool deferred;
  const UpdateFailure(this.message,
      {this.cancelled = false, this.deferred = false});
  @override
  String toString() => message;
}

class _TemporaryFailure extends UpdateFailure {
  const _TemporaryFailure(super.message);
}

bool _timedOut(Object e) =>
    e is TimeoutException ||
    (e is SocketException && e.message.toLowerCase().contains('timed out'));

// Dart 的 HTTP 解析器会把服务端提前断开包装为 HttpException。
// 仅将明确的中断归为瞬时故障，协议错误、TLS 校验失败等不能笼统重试。
bool _retryableListError(Exception e) =>
    e is SocketException ||
    e is TimeoutException ||
    e is _TemporaryFailure ||
    e is HttpException &&
        const {
          'Socket closed before request was sent',
          'Connection closed before response was received',
          'Connection closed before data was received',
          'Connection closed before full header was received',
          'Connection closed before full body was received',
          'Connection closed while receiving data',
        }.contains(e.message);

// Retry-After 既可能是等待秒数，也可能是 HTTP 日期。仅使用合法的时间值，
// 避免将服务端返回的任意字符串回显到更新面板。
DateTime? _retryDate(String? raw, DateTime now) {
  if (raw == null) return null;
  final value = raw.trim();
  if (RegExp(r'^\d{1,9}$').hasMatch(value)) {
    return now.add(Duration(seconds: int.parse(value)));
  }
  try {
    return HttpDate.parse(value);
  } on HttpException {
    return null;
  } on ArgumentError {
    return null;
  }
}

// 项目先后采用 preview.2 和 preview-3，不能按 GitHub 返回顺序或标签字典序比较。
class _Version implements Comparable<_Version> {
  static final _pattern = RegExp(
      r'^v(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})(?:-preview[.-]([1-9]\d{0,8}))?$');
  final List<int> parts;
  final int? preview;
  _Version(this.parts, this.preview);

  static _Version? parse(String tag) {
    final m = _pattern.firstMatch(tag);
    if (m == null) return null;
    return _Version([for (var i = 1; i <= 3; i++) int.parse(m[i]!)],
        m[4] == null ? null : int.parse(m[4]!));
  }

  @override
  int compareTo(_Version other) {
    for (var i = 0; i < parts.length; i++) {
      final c = parts[i].compareTo(other.parts[i]);
      if (c != 0) return c;
    }
    if (preview == null) return other.preview == null ? 0 : 1;
    return other.preview == null ? -1 : preview!.compareTo(other.preview!);
  }
}

class _Asset {
  final Uri url;
  final int size;
  final String? digest;
  final Object? id;
  const _Asset(this.url, this.size, this.digest, this.id);
  (Uri, int, String?, Object?) get identity => (url, size, digest, id);

  static _Asset? find(List assets, String tag, String name, int limit) {
    final matches = assets.whereType<Map>().where((a) => a['name'] == name);
    if (matches.length != 1) return null;
    final value = matches.single;
    final size = value['size'];
    final digest = value['digest'];
    final expected = '$_repo/releases/download/$tag/$name';
    if (value['state'] != 'uploaded' ||
        value['browser_download_url'] != expected ||
        size is! int ||
        size <= 0 ||
        size > limit) return null;
    if (digest != null &&
        (digest is! String ||
            !RegExp(r'^sha256:[a-fA-F0-9]{64}$').hasMatch(digest))) return null;
    return _Asset(Uri.parse(expected), size,
        (digest as String?)?.substring(7).toLowerCase(), value['id']);
  }
}

final class UpdateInfo {
  final String tag;
  final bool available;
  final _Asset? _package, _sums, _signature, _macFeed;
  const UpdateInfo._(this.tag, this.available, this._package, this._sums,
      [this._signature, this._macFeed]);

  Uri get page => Uri.parse('$_repo/releases/tag/$tag');
  String? get fileName => _package?.url.pathSegments.last;
  int? get size => _package?.size;
  bool get canDownload =>
      available &&
      _package != null &&
      _sums != null &&
      fileName != _packages['macos'];
  // Sparkle verifies both the signed XML and archive. These metadata checks
  // only make a release eligible for that check.
  bool get macCandidate =>
      available &&
      fileName == _packages['macos'] &&
      _sums != null &&
      _macFeed != null;
  // 只表示存在符合要求的附件，不能据此认定签名有效。
  bool get hasSignature => _signature != null;
}

String _platform() => switch (Abi.current()) {
      Abi.linuxX64 => 'linux',
      Abi.windowsX64 => 'windows',
      Abi.macosX64 || Abi.macosArm64 => 'macos',
      _ => 'other',
    };

/// 仅读取项目公开发布，不传递项目、主机、认证信息或本机版本。
class ReleaseUpdates {
  final String _system;
  final HttpClient Function() _clientFactory;
  final DateTime Function() _now;
  ({DateTime until, String reason})? _pause;
  HttpClient? _client;
  Completer<void>? _verification;
  // 仅在本次发行的实际下载校验并成功落盘后登记。不能从同名文件重建。
  ({UpdateInfo info, String path, String digest})? _downloaded;
  bool _cancelled = false;
  bool _expired = false;

  ReleaseUpdates(
      {String? platform,
      HttpClient Function()? clientFactory,
      DateTime Function()? now})
      : _system = platform ?? _platform(),
        _now = now ?? DateTime.now,
        _clientFactory = clientFactory ?? (() => HttpClient());

  static bool newerTag(String tag, String currentTag) {
    final known = _Version.parse(tag);
    final current = _Version.parse(currentTag);
    return known != null && current != null && known.compareTo(current) > 0;
  }

  static _Version? _current(String tag) =>
      _Version.parse(tag.startsWith('v') ? tag : 'v$tag');

  static bool canCompare(String tag) => _current(tag) != null;

  static UpdateInfo select(List<dynamic> releases, String currentTag,
      {String? platform}) {
    final current = _current(currentTag);
    if (current == null) throw const UpdateFailure('无法识别当前版本，无法比较更新。');
    _Version? best;
    final candidates = <Map>[];
    for (final release in releases.whereType<Map>()) {
      final tag = release['tag_name'];
      if (release['draft'] != false || tag is! String) continue;
      final version = _Version.parse(tag);
      if (version == null ||
          release['prerelease'] != (version.preview != null) ||
          release['html_url'] != '$_repo/releases/tag/$tag') continue;
      final order = best == null ? 1 : version.compareTo(best);
      if (order > 0) {
        best = version;
        candidates.clear();
      }
      if (order >= 0) candidates.add(release);
    }
    if (best == null) {
      throw const UpdateFailure('未找到可核实的公开版本，请稍后再试。');
    }
    final name = _packages[platform ?? _platform()];
    final newer = best.compareTo(current) > 0;
    final first = candidates.first;
    final selected = _candidate(first, newer, name);
    // 翻页时可能重复看到同一条发行。附件顺序和下载计数不影响选择，但
    // preview.N 与 preview-N 的签名原文不同，不能按出现顺序任选或拼接。
    for (final release in candidates.skip(1)) {
      final other = _candidate(release, newer, name);
      if (selected.tag != other.tag ||
          first['id'] != release['id'] ||
          selected._package?.identity != other._package?.identity ||
          selected._sums?.identity != other._sums?.identity ||
          selected._signature?.identity != other._signature?.identity ||
          selected._macFeed?.identity != other._macFeed?.identity) {
        throw const UpdateFailure('最高版本的发布记录有冲突，已停止更新。请稍后重新检查或查看官方发布页。');
      }
    }
    return selected;
  }

  static UpdateInfo _candidate(Map release, bool newer, String? name) {
    final tag = release['tag_name'] as String;
    final assets = release['assets'];
    if (!newer || assets is! List || name == null) {
      return UpdateInfo._(tag, newer, null, null);
    }
    // Windows 助手对签名快照限为128 MiB；下载前与安装器保持同一上限。
    final limit =
        name == _packages['windows'] ? 128 * 1024 * 1024 : 512 * 1024 * 1024;
    final package = _Asset.find(assets, tag, name, limit);
    final signature = package != null && name == _packages['windows']
        ? _Asset.find(assets, tag, '$name.sig', 64)
        : null;
    return UpdateInfo._(
        tag,
        newer,
        package,
        _Asset.find(assets, tag, 'SHA256SUMS', 64 * 1024),
        signature?.size == 64 ? signature : null,
        name == _packages['macos']
            ? _Asset.find(assets, tag, 'ReleaseDeck-macos.xml', 128 * 1024)
            : null);
  }

  /// Windows 更新程序另行用内置公钥验签。这里只读取同一版本的二进制签名，
  /// 不把附件写入文件，也不把传输摘要当成 Ed25519 验签结果。
  Future<Uint8List> signature(UpdateInfo info) async {
    final asset = info._signature;
    if (_system != 'windows' || asset == null) {
      throw const UpdateFailure('该版本没有可用的 Windows 更新签名。');
    }
    return _run(const Duration(seconds: 45), () async {
      final bytes = await _bytes(asset.url, 64, expected: 64);
      if (asset.digest != null &&
          sha256.convert(bytes).toString() != asset.digest) {
        throw const UpdateFailure('Windows 更新签名附件的 SHA-256 校验失败。');
      }
      return bytes;
    });
  }

  void cancel() {
    _cancelled = true;
    _interrupt();
  }

  void _interrupt() {
    final stop = _verification;
    if (stop != null && !stop.isCompleted) stop.complete();
    _client?.close(force: true);
  }

  void _ensureActive() {
    if (_cancelled) throw const UpdateFailure('已取消。', cancelled: true);
    if (_expired) throw const UpdateFailure('更新请求超时，请稍后重试。');
  }

  void _checkPause({required bool deferred}) {
    final pause = _pause;
    if (pause == null) return;
    final delay = pause.until.difference(_now());
    if (delay <= Duration.zero) {
      _pause = null;
      return;
    }
    final seconds =
        (delay.inMicroseconds / Duration.microsecondsPerSecond).ceil();
    final wait = seconds < 120 ? '$seconds 秒' : '${(seconds / 60).ceil()} 分钟';
    throw UpdateFailure('${pause.reason}，请在 $wait 后重试，或查看官方发布页。',
        deferred: deferred);
  }

  void _respectLimits(HttpClientResponse response) {
    final code = response.statusCode;
    String? field(String name) {
      try {
        return response.headers.value(name)?.trim();
      } on HttpException {
        // 重复字段的值不可信，但仍应按收到过限流头处理，避免自动重试。
        return '';
      }
    }

    final retry = field(HttpHeaders.retryAfterHeader);
    if (code != 403 && code != 429 && retry == null) return;
    final now = _now();
    var until = _retryDate(retry, now);
    final exhausted = field('x-ratelimit-remaining') == '0';
    if (exhausted) {
      final reset = int.tryParse(field('x-ratelimit-reset') ?? '', radix: 10);
      if (reset != null && reset > 0 && reset <= 8640000000000) {
        final date = DateTime.fromMillisecondsSinceEpoch(reset * 1000);
        if (until == null || date.isAfter(until)) until = date;
      }
    }
    final limited = code == 429 || exhausted || (code == 403 && retry != null);
    final reason = limited
        ? 'GitHub 请求已达限额'
        : code == 403
            ? 'GitHub 拒绝访问'
            : 'GitHub 暂时无法响应';
    // 没有有效恢复时间时也暂停一分钟。异常远期时间最多影响一个自动检查周期。
    final limit = now.add(const Duration(days: 1));
    _pause = (
      until: until != null && until.isAfter(now)
          ? (until.isAfter(limit) ? limit : until)
          : now.add(const Duration(minutes: 1)),
      reason: '$reason（HTTP $code）'
    );
    _checkPause(deferred: false);
  }

  Future<T> _run<T>(Duration limit, Future<T> Function() operation) async {
    if (_client != null || _verification != null) {
      throw const UpdateFailure('已有更新任务正在进行。');
    }
    _checkPause(deferred: true);
    _cancelled = _expired = false;
    final client = _clientFactory()
      ..connectionTimeout = const Duration(seconds: 12)
      ..userAgent = 'ReleaseDeck';
    _client = client;
    final timer = Timer(limit, () {
      _expired = true;
      _interrupt();
    });
    try {
      return await operation();
    } on Exception catch (e) {
      _ensureActive();
      if (e is UpdateFailure) rethrow;
      if (_timedOut(e)) throw const UpdateFailure('连接 GitHub 超时，请检查网络后重试。');
      if (e is FileSystemException) {
        throw const UpdateFailure('无法保存更新，请检查目录权限和剩余空间。');
      }
      if (e is FormatException) throw const UpdateFailure('官方发布信息格式异常，已停止更新。');
      throw const UpdateFailure('无法连接 GitHub，请检查网络后重试。');
    } finally {
      timer.cancel();
      client.close(force: true);
      _client = null;
    }
  }

  Future<UpdateInfo> check(String currentTag) =>
      _run(const Duration(seconds: 45), () async {
        _downloaded = null;
        if (!canCompare(currentTag)) {
          throw const UpdateFailure('无法识别当前版本，请从官方发布页获取带版本标签的安装包。');
        }
        final releases = <dynamic>[];
        var retried = false;
        for (var page = 1; page <= 10; page++) {
          final suffix = page == 1 ? '' : '&page=$page';
          final uri = Uri.parse('$_api?per_page=100$suffix');
          // 一次检查共享一次重试机会，只重读失败的那一页，不重试附件和限流响应。
          Future<Uint8List> readPage() => _bytes(uri, 4 * 1024 * 1024);
          Uint8List bytes;
          try {
            bytes = await readPage();
          } on Exception catch (e) {
            _ensureActive();
            if (retried || !_retryableListError(e)) rethrow;
            retried = true;
            await Future<void>.delayed(const Duration(milliseconds: 500));
            _ensureActive();
            bytes = await readPage();
          }
          final records = jsonDecode(utf8.decode(bytes));
          if (records is! List || records.length > 100) {
            throw const FormatException();
          }
          releases.addAll(records);
          if (records.length < 100) {
            return select(releases, currentTag, platform: _system);
          }
        }
        throw const UpdateFailure('版本记录过多，无法确认最新版本。');
      });

  // 只允许 GitHub 为本项目发布附件签发的 HTTPS 地址，禁止自动跨域跟随。
  Future<HttpClientResponse> _get(Uri uri, {required bool asset}) async {
    const wait = Duration(seconds: 20);
    for (var hop = 0; hop <= 2; hop++) {
      _ensureActive();
      final request = await _client!.getUrl(uri).timeout(wait);
      _ensureActive();
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader,
          asset ? 'application/octet-stream' : 'application/vnd.github+json');
      final response = await request.close().timeout(wait);
      _ensureActive();
      final status = response.statusCode;
      if (status == 200) return response;
      if (status >= 400) _respectLimits(response);
      if (const {408, 500, 502, 503, 504}.contains(status)) {
        await response.listen(null).cancel();
        final reason = status == 408 || status == 504 ? '响应超时' : '服务暂不可用';
        throw _TemporaryFailure('GitHub $reason（HTTP $status），请稍后重试。');
      }
      if (!response.isRedirect || !asset) {
        throw UpdateFailure('GitHub 响应异常（HTTP $status）。');
      }
      final location = response.headers.value(HttpHeaders.locationHeader);
      final next = location == null ? null : Uri.tryParse(location);
      if (next == null ||
          next.scheme != 'https' ||
          next.port != 443 ||
          next.userInfo.isNotEmpty ||
          next.hasFragment ||
          !const {
            'release-assets.githubusercontent.com',
            'objects.githubusercontent.com'
          }.contains(next.host) ||
          !next.path
              .startsWith('/github-production-release-asset/1493621676/')) {
        throw const UpdateFailure('更新包重定向地址不可信，已停止下载。');
      }
      await response.listen(null).cancel();
      uri = next;
    }
    throw const UpdateFailure('更新包重定向次数过多。');
  }

  Stream<List<int>> _chunks(Uri uri, int limit, {int? expected}) async* {
    final response = await _get(uri, asset: expected != null);
    final length = response.contentLength;
    if (length > limit ||
        (expected != null && length >= 0 && length != expected)) {
      throw const UpdateFailure('下载大小与发布信息不符，已停止更新。');
    }
    var received = 0;
    await for (final data in response.timeout(const Duration(seconds: 20))) {
      _ensureActive();
      received += data.length;
      if (received > limit) throw const UpdateFailure('下载内容超出大小限制。');
      yield data;
    }
    _ensureActive();
    if (expected != null && received != expected) {
      throw const UpdateFailure('下载不完整，请重试。');
    }
    // 列表可能是带长度的普通响应，也可能由 HttpClient 透明解压。
    // 仅在流长度与声明长度可直接比较时拒绝缺页，不能采信残缺列表中的旧版。
    if (expected == null &&
        length >= 0 &&
        received != length &&
        response.compressionState !=
            HttpClientResponseCompressionState.decompressed) {
      throw const _TemporaryFailure('GitHub 发布列表读取不完整，请稍后重试。');
    }
  }

  Future<Uint8List> _bytes(Uri uri, int limit, {int? expected}) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in _chunks(uri, limit, expected: expected)) {
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  Future<String> _checksum(_Asset sums, String name) async {
    final bytes = await _bytes(sums.url, sums.size, expected: sums.size);
    if (sums.digest != null &&
        sha256.convert(bytes).toString() != sums.digest) {
      throw const UpdateFailure('SHA256SUMS 文件校验失败。');
    }
    final digests = <String>[];
    for (final line in const LineSplitter().convert(utf8.decode(bytes))) {
      final match = RegExp(r'^([a-fA-F0-9]{64}) [ *](.+)$').firstMatch(line);
      if (match != null && match[2] == name) {
        digests.add(match[1]!.toLowerCase());
      }
    }
    if (digests.length != 1) {
      throw const UpdateFailure('SHA256SUMS 中缺少此更新包或存在重复记录。');
    }
    return digests.single;
  }

  Future<void> _verify(File part, int size, String expected) async {
    _ensureActive();
    final stop = _verification = Completer<void>();
    try {
      final actual =
          await ReleaseCore.instance.digest(part, size, cancel: stop.future);
      _ensureActive();
      if (actual != expected) {
        throw const UpdateFailure('更新包 SHA-256 校验失败。请选择新目录重新下载。');
      }
    } on FormatException catch (e) {
      _ensureActive();
      throw UpdateFailure('更新包 SHA-256 校验未完成。${e.message}');
    } finally {
      _verification = null;
    }
  }

  static FileSystemEntityType _type(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false);

  // 本机复核不发网络请求，不依赖当前 API 是否限流。保存的是原始清单的
  // 摘要，即使 GitHub 附件未提供 digest，也不能用后来下载的清单替代。
  Future<void> verifyDownload(UpdateInfo info, String path) async {
    if (_client != null || _verification != null) {
      throw const UpdateFailure('已有更新任务正在进行。');
    }
    final saved = _downloaded;
    if (saved == null || !identical(saved.info, info) || saved.path != path) {
      throw const UpdateFailure('缺少本次下载的校验记录，请重新下载。');
    }
    final file = File(path);
    final size = info.size!;
    const changed = UpdateFailure('更新包或目录已变化，请选择新目录重新下载。');
    FileStat checkedStat() {
      if (_type(file.parent.path) != FileSystemEntityType.directory ||
          file.parent.resolveSymbolicLinksSync() != file.parent.path) {
        throw changed;
      }
      final type = _type(path);
      if (type == FileSystemEntityType.notFound) {
        throw const UpdateFailure('本地更新包已移除，请重新下载。');
      }
      if (type != FileSystemEntityType.file) throw changed;
      final stat = file.statSync();
      if (stat.type != FileSystemEntityType.file || stat.size != size) {
        throw changed;
      }
      return stat;
    }

    _cancelled = _expired = false;
    try {
      final before = checkedStat();
      await _verify(file, size, saved.digest);
      final after = checkedStat();
      if (before.modified != after.modified ||
          before.changed != after.changed ||
          before.mode != after.mode) {
        throw changed;
      }
      _ensureActive();
    } on FileSystemException {
      throw const UpdateFailure('无法读取本地更新包，请检查保存目录或重新下载。');
    }
  }

  static Directory _destination(Directory directory) {
    const invalid = UpdateFailure('请选择本机保存目录，不能使用目录链接。');
    if (directory.path.isEmpty || directory.path.contains('\u0000')) {
      throw invalid;
    }
    final absolute = directory.absolute;
    if (Platform.isWindows &&
        (!RegExp(r'^[a-zA-Z]:[/\\]').hasMatch(absolute.path) ||
            absolute.path.substring(2).contains(':'))) {
      throw invalid;
    }
    // 末尾分隔符会让 lstat 跟随目录链接。固定上级路径后不再经过其别名。
    final path = absolute.parent.path == absolute.path
        ? absolute.path
        : absolute.path.replaceFirst(
            Platform.isWindows ? RegExp(r'[/\\]+$') : RegExp(r'/+$'), '');
    if (_type(path) != FileSystemEntityType.directory) throw invalid;
    return Directory(Directory(path).resolveSymbolicLinksSync());
  }

  Future<File> download(UpdateInfo info, Directory directory,
          {void Function(int received, int total)? onProgress}) =>
      _run(const Duration(minutes: 15), () async {
        _downloaded = null;
        if (!info.canDownload || info.fileName != _packages[_system]) {
          throw const UpdateFailure('此平台暂不支持直接下载，请查看官方发布页。');
        }
        final asset = info._package!;
        final name = info.fileName!;
        final folder = _destination(directory);
        final output = File.fromUri(folder.uri.resolve(name));
        const exists = UpdateFailure('所选目录中已存在同名文件，请更换目录。');
        if (_type(output.path) != FileSystemEntityType.notFound) throw exists;
        final expected = await _checksum(info._sums!, name);
        if (asset.digest != null && asset.digest != expected) {
          throw const UpdateFailure('GitHub 与 SHA256SUMS 的摘要不一致，已停止下载。');
        }
        _ensureActive();
        const changed = UpdateFailure('保存目录或更新包已变化，未通过 SHA-256 校验。');
        bool safeFolder() =>
            _type(folder.path) == FileSystemEntityType.directory &&
            folder.resolveSymbolicLinksSync() == folder.path;
        if (!safeFolder()) throw changed;
        final work = privateWorkspace(folder, '.releasedeck-');
        final part = File.fromUri(work.uri.resolve('download.part'));
        bool safeWorkspace() =>
            safeFolder() &&
            _type(work.path) == FileSystemEntityType.directory &&
            work.resolveSymbolicLinksSync() == work.path;
        FileStat? createdIn;
        bool sameWorkspace() {
          final before = createdIn;
          if (before == null) return false;
          final after = work.statSync();
          // 唯一的目录项在写入前已建好。Windows 的 changed 为创建时间。
          return after.type == FileSystemEntityType.directory &&
              after.mode == before.mode &&
              after.changed == before.changed &&
              (Platform.isWindows || after.modified == before.modified);
        }

        FileStat checkedStat() {
          _ensureActive();
          if (!safeWorkspace() ||
              !sameWorkspace() ||
              _type(part.path) != FileSystemEntityType.file) {
            throw changed;
          }
          final stat = part.statSync();
          if (stat.type != FileSystemEntityType.file ||
              stat.size != asset.size) {
            throw changed;
          }
          return stat;
        }

        try {
          if (!safeWorkspace()) throw changed;
          part.createSync(exclusive: true);
          createdIn = work.statSync();
          final handle = await part.open(mode: FileMode.writeOnlyAppend);
          try {
            var received = 0;
            await for (final chunk
                in _chunks(asset.url, asset.size, expected: asset.size)) {
              await handle.writeFrom(chunk);
              received += chunk.length;
              onProgress?.call(received, asset.size);
            }
            await handle.flush();
            if (await handle.length() != asset.size) throw changed;
          } finally {
            await handle.close();
          }
          // Go 通过文件句柄核对身份和实际内容，返回后再核对待发布的路径。
          final before = checkedStat();
          await _verify(part, asset.size, expected);
          final after = checkedStat();
          if (before.modified != after.modified ||
              before.changed != after.changed ||
              before.mode != after.mode) {
            throw changed;
          }
          _ensureActive();
          // 最终发布由系统原子拒绝同名目标，不占位、不替换，也不删除竞争者。
          try {
            publishReceivedFile(part, output);
          } on TransportFailure catch (e) {
            if (_type(output.path) != FileSystemEntityType.notFound) {
              throw exists;
            }
            if (Platform.isLinux) {
              throw const UpdateFailure('无法安全保存更新包，请选择有写入权限且支持硬链接的本机目录。');
            }
            throw UpdateFailure(e.message);
          }
          _downloaded = (info: info, path: output.path, digest: expected);
          return output;
        } finally {
          // 不递归清理被替换的目录，也不能因清理失败把已交付文件报告为失败。
          try {
            if (safeWorkspace()) {
              final type = createdIn == null
                  ? FileSystemEntityType.notFound
                  : _type(part.path);
              if (type == FileSystemEntityType.link) {
                Link(part.path).deleteSync();
              } else if (type == FileSystemEntityType.file && sameWorkspace()) {
                part.deleteSync();
              }
              work.deleteSync();
            }
          } on FileSystemException {
            // 临时文件已被移除、仍被占用，或目录内有其他文件。
          }
        }
      });
}
