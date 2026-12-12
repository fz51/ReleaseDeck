import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const _repo = 'https://github.com/fz51/ReleaseDeck';
const _api = 'https://api.github.com/repos/fz51/ReleaseDeck/releases';
const _packages = {
  'linux': 'ReleaseDeck-linux-x64.tar.gz',
  'windows': 'ReleaseDeck-windows-x64.zip',
};

class UpdateFailure implements Exception {
  final String message;
  final bool cancelled;
  const UpdateFailure(this.message, {this.cancelled = false});
  @override
  String toString() => message;
}

class _TemporaryFailure extends UpdateFailure {
  const _TemporaryFailure(super.message);
}

bool _timedOut(Object e) =>
    e is TimeoutException ||
    (e is SocketException && e.message.toLowerCase().contains('timed out'));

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
      r'^v(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})(?:-preview[.-](0|[1-9]\d{0,8}))?$');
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
  const _Asset(this.url, this.size, this.digest);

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
        (digest as String?)?.substring(7).toLowerCase());
  }
}

final class UpdateInfo {
  final String tag;
  final bool available;
  final _Asset? _package, _sums, _signature;
  const UpdateInfo._(this.tag, this.available, this._package, this._sums,
      [this._signature]);

  Uri get page => Uri.parse('$_repo/releases/tag/$tag');
  String? get fileName => _package?.url.pathSegments.last;
  int? get size => _package?.size;
  bool get canDownload => available && _package != null && _sums != null;
  // 只表示存在符合要求的附件，不能据此认定签名有效。
  bool get hasSignature => _signature != null;
}

String _platform() => switch (Abi.current()) {
      Abi.linuxX64 => 'linux',
      Abi.windowsX64 => 'windows',
      _ => 'other',
    };

/// 仅读取项目公开发布，不传递项目、主机、认证信息或本机版本。
class ReleaseUpdates {
  final String _system;
  final HttpClient Function() _clientFactory;
  final DateTime Function() _now;
  ({DateTime until, String reason})? _pause;
  HttpClient? _client;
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

  static UpdateInfo select(List<dynamic> releases, String currentTag,
      {String? platform}) {
    final current = _Version.parse(
        currentTag.startsWith('v') ? currentTag : 'v$currentTag');
    if (current == null) throw const UpdateFailure('无法识别当前版本，无法比较更新。');
    _Version? best;
    Map? selected;
    for (final release in releases.whereType<Map>()) {
      final tag = release['tag_name'];
      if (release['draft'] != false || tag is! String) continue;
      final version = _Version.parse(tag);
      if (version == null ||
          release['prerelease'] != (version.preview != null) ||
          release['html_url'] != '$_repo/releases/tag/$tag') continue;
      if (best == null || version.compareTo(best) > 0) {
        best = version;
        selected = release;
      }
    }
    if (best == null || selected == null) {
      throw const UpdateFailure('未找到可核实的公开版本，请稍后再试。');
    }
    final tag = selected['tag_name'] as String;
    final assets = selected['assets'];
    final name = _packages[platform ?? _platform()];
    final newer = best.compareTo(current) > 0;
    if (assets is! List || name == null) {
      return UpdateInfo._(tag, newer, null, null);
    }
    final package = _Asset.find(assets, tag, name, 512 * 1024 * 1024);
    final signature = package != null && name == _packages['windows']
        ? _Asset.find(assets, tag, '$name.sig', 64)
        : null;
    return UpdateInfo._(
        tag,
        newer,
        package,
        _Asset.find(assets, tag, 'SHA256SUMS', 64 * 1024),
        signature?.size == 64 ? signature : null);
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
    _client?.close(force: true);
  }

  void _ensureActive() {
    if (_cancelled) throw const UpdateFailure('已取消。', cancelled: true);
    if (_expired) throw const UpdateFailure('更新请求超时，请稍后重试。');
  }

  void _checkPause() {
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
    throw UpdateFailure('${pause.reason}，请在 $wait 后重试，或查看官方发布页。');
  }

  void _respectLimits(HttpClientResponse response) {
    final code = response.statusCode;
    final headers = response.headers;
    final retry = headers.value(HttpHeaders.retryAfterHeader);
    if (code != 403 && code != 429 && retry == null) return;
    final now = _now();
    var until = _retryDate(retry, now);
    final exhausted = headers.value('x-ratelimit-remaining') == '0';
    if (exhausted) {
      final reset = int.tryParse(headers.value('x-ratelimit-reset') ?? '');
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
    // 没有有效恢复时间时也暂停一分钟，不自动重试限流响应。
    _pause = (
      until: until != null && until.isAfter(now)
          ? until
          : now.add(const Duration(minutes: 1)),
      reason: '$reason（HTTP $code）'
    );
    _checkPause();
  }

  Future<T> _run<T>(Duration limit, Future<T> Function() operation) async {
    if (_client != null) throw const UpdateFailure('已有更新任务正在进行。');
    _checkPause();
    _cancelled = _expired = false;
    final client = _clientFactory()
      ..connectionTimeout = const Duration(seconds: 12)
      ..userAgent = 'ReleaseDeck';
    _client = client;
    final timer = Timer(limit, () {
      _expired = true;
      client.close(force: true);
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
            if (retried ||
                !(e is SocketException ||
                    e is TimeoutException ||
                    e is _TemporaryFailure)) {
              rethrow;
            }
            retried = true;
            await Future<void>.delayed(const Duration(milliseconds: 500));
            _ensureActive();
            bytes = await readPage();
          }
          final records = jsonDecode(utf8.decode(bytes));
          if (records is! List) throw const FormatException();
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
      if (const {408, 502, 503, 504}.contains(status)) {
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

  Future<File> download(UpdateInfo info, Directory directory,
          {void Function(int received, int total)? onProgress}) =>
      _run(const Duration(minutes: 15), () async {
        if (!info.canDownload || info.fileName != _packages[_system]) {
          throw const UpdateFailure('此平台暂不支持直接下载，请查看官方发布页。');
        }
        final asset = info._package!;
        final name = info.fileName!;
        final output = File.fromUri(directory.absolute.uri.resolve(name));
        if (await FileSystemEntity.type(output.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw const UpdateFailure('所选目录中已存在同名文件，请更换目录。');
        }
        final expected = await _checksum(info._sums!, name);
        if (asset.digest != null && asset.digest != expected) {
          throw const UpdateFailure('GitHub 与 SHA256SUMS 的摘要不一致，已停止下载。');
        }
        _ensureActive();
        final work = await directory.createTemp('.releasedeck-');
        try {
          final part = File.fromUri(work.absolute.uri.resolve('download.part'));
          final handle = await part.open(mode: FileMode.write);
          try {
            var received = 0;
            await for (final chunk
                in _chunks(asset.url, asset.size, expected: asset.size)) {
              await handle.writeFrom(chunk);
              received += chunk.length;
              onProgress?.call(received, asset.size);
            }
            await handle.flush();
          } finally {
            await handle.close();
          }
          // 复核实际落盘的文件，校验完成之前不出现可用安装包。
          final actual = await sha256
              .bind(part.openRead().map((chunk) {
                _ensureActive();
                return chunk;
              }))
              .single;
          if (actual.toString() != expected) {
            throw const UpdateFailure('更新包 SHA-256 校验失败。');
          }
          _ensureActive();
          // 下载期间其他程序可能已写入同名文件。排他占位成功后才允许重命名。
          try {
            output.createSync(exclusive: true);
          } on PathExistsException {
            throw const UpdateFailure('所选目录中已存在同名文件，请更换目录。');
          }
          try {
            return part.renameSync(output.path);
          } on FileSystemException {
            output.deleteSync();
            rethrow;
          }
        } finally {
          await work.delete(recursive: true);
        }
      });
}
