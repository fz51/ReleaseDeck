import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/updates.dart';

const _base = 'https://github.com/fz51/ReleaseDeck/releases';
const _tag = 'v0.1.0-preview-3';
const _old = 'v0.1.0-preview.2';
const _linux = 'ReleaseDeck-linux-x64.tar.gz';
const _windows = 'ReleaseDeck-windows-x64.zip';
const _cdn =
    'https://release-assets.githubusercontent.com/github-production-release-asset/1493621676/part';
const _bytes = [1, 2, 3, 4, 5, 6];
final _hash = sha256.convert(_bytes).toString();
final _manifest = utf8.encode('$_hash  $_linux\n$_hash *$_windows\n');

Map<String, dynamic> _asset(String name, List<int> content,
        {String tag = _tag}) =>
    {
      'state': 'uploaded',
      'name': name,
      'size': content.length,
      'browser_download_url': '$_base/download/$tag/$name',
      'digest': 'sha256:${sha256.convert(content)}',
    };

Map<String, dynamic> _release(String tag, {List? assets}) => {
      'draft': false,
      'prerelease': tag.contains('-preview'),
      'tag_name': tag,
      'html_url': '$_base/tag/$tag',
      'assets': assets ??
          [
            _asset(_linux, _bytes, tag: tag),
            _asset(_windows, _bytes, tag: tag),
            _asset('SHA256SUMS', _manifest, tag: tag),
          ],
    };

class _Headers extends Fake implements HttpHeaders {
  final String? location;
  _Headers([this.location]);
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  String? value(String name) => location;
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  final List<List<int>> chunks;
  @override
  final int statusCode, contentLength;
  @override
  final HttpHeaders headers;
  _Response(this.chunks,
      {this.statusCode = 200, this.contentLength = -1, String? redirect})
      : headers = _Headers(redirect);
  @override
  bool get isRedirect => statusCode == 302;
  @override
  StreamSubscription<List<int>> listen(void Function(List<int>)? onData,
          {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      Stream.fromIterable(chunks).listen(onData,
          onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request extends Fake implements HttpClientRequest {
  final HttpClientResponse response;
  _Request(this.response);
  @override
  final headers = _Headers();
  @override
  bool followRedirects = true;
  @override
  Future<HttpClientResponse> close() async {
    expect(followRedirects, isFalse);
    return response;
  }
}

class _Client extends Fake implements HttpClient {
  _Client(this.responses);
  final List<HttpClientResponse> responses;
  final seen = <Uri>[];
  @override
  Duration? connectionTimeout;
  @override
  String? userAgent;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    seen.add(url);
    return _Request(responses.removeAt(0));
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final failure = throwsA(isA<UpdateFailure>());
  UpdateInfo select(List<dynamic> list,
          {String current = _old, String platform = 'linux'}) =>
      ReleaseUpdates.select(list, current, platform: platform);

  test('忽略草稿、非正式格式和错误来源，按版本比较预览版和稳定版', () {
    final list = [
      _release(_old),
      _release(_tag),
      _release('v0.1.0-preview.10'),
      _release('v0.1.0-preview-09'),
      _release('v9.0.0-nightly'),
      _release('v2.1.0')..['draft'] = true,
      _release('v3.0.0')..['prerelease'] = true,
      _release('v4.0.0')..['html_url'] = 'https://example.com',
      null,
    ];
    expect(select(list).tag, 'v0.1.0-preview.10');
    expect(select(list, current: 'v0.1.0-preview-10').available, isFalse);
    expect(select(list, current: 'v0.1.0').available, isFalse);
    list.add(_release('v0.1.0'));
    expect(select(list).tag, 'v0.1.0');
    list.addAll([_release('v0.10.0-preview-1'), _release('v0.9.99')]);
    expect(select(list).tag, 'v0.10.0-preview-1');
    expect(select(list, current: '0.11.0').canDownload, isFalse);
    expect(() => select([]), failure);
    expect(() => select(list, current: 'dev'), failure);
  });

  test('只选择同次发布的本机附件，禁止跨标签、重复、无清单、超限和损坏的元数据', () {
    final releases = [_release(_tag)];
    expect(select(releases).fileName, _linux);
    expect(select(releases, platform: 'windows').fileName, _windows);
    for (final platform in ['android', 'ios', 'macos', 'other']) {
      final info = select(releases, platform: platform);
      expect(info.canDownload, isFalse);
      expect(info.page.toString(), '$_base/tag/$_tag');
    }
    final binary = _asset(_linux, _bytes);
    final sums = _asset('SHA256SUMS', _manifest);
    for (final assets in [
      [binary],
      [binary, sums, binary],
      [binary, sums, sums],
      [binary, _asset('SHA256SUMS', _manifest, tag: _old)],
      [
        binary,
        {...sums, 'size': 65537}
      ],
      [
        sums,
        {...binary, 'size': 512 * 1024 * 1024 + 1}
      ],
      [
        sums,
        {...binary, 'size': 0}
      ],
      [
        sums,
        {...binary, 'state': 'new'}
      ],
      [
        sums,
        {...binary, 'digest': 'sha1:wrong'}
      ],
      [
        sums,
        {...binary, 'browser_download_url': 'https://example.com/$_linux'}
      ],
    ]) {
      expect(select([_release(_tag, assets: assets)]).canDownload, isFalse);
    }
  });

  group('下载校验', () {
    late Directory folder;
    late File output;
    late _Client client;
    late ReleaseUpdates service;
    setUp(() async {
      folder = await Directory.systemTemp.createTemp('rd-update-');
      output = File.fromUri(folder.uri.resolve(_linux));
      client = _Client([]);
      service = ReleaseUpdates(platform: 'linux', clientFactory: () => client);
    });
    tearDown(() async {
      await folder.delete(recursive: true);
    });

    test('查询官方版本，受信跳转后分块下载，校验通过才交付', () async {
      client.responses.addAll([
        _Response([
          utf8.encode(jsonEncode([_release(_old), _release(_tag)]))
        ]),
        _Response([_manifest]),
        _Response([], statusCode: 302, redirect: _cdn),
        _Response([_bytes.sublist(0, 2), _bytes.sublist(2)]),
      ]);
      final info = await service.check(_old);
      expect(info.available, isTrue);
      final progress = <int>[];
      final file =
          await service.download(info, folder, onProgress: (received, total) {
        expect(output.existsSync(), isFalse);
        expect(total, _bytes.length);
        progress.add(received);
      });
      expect(progress, [2, 6]);
      expect(file.path, output.path);
      expect(await file.readAsBytes(), _bytes);
      expect(folder.listSync(), hasLength(1));
      expect(client.seen.map((uri) => uri.toString()), [
        'https://api.github.com/repos/fz51/ReleaseDeck/releases?per_page=100',
        '$_base/download/$_tag/SHA256SUMS',
        '$_base/download/$_tag/$_linux',
        _cdn,
      ]);
    });

    test('拒绝跨域降级、伪装域、其他仓库、非标准端口和 API 重定向', () async {
      final info = select([_release(_tag)]);
      for (final target in [
        _cdn.replaceFirst('https:', 'http:'),
        _cdn.replaceFirst('.com/', '.com.other.org/'),
        _cdn.replaceFirst('1493621676', '123'),
        _cdn.replaceFirst('.com/', '.com:8888/'),
        _cdn.replaceFirst('https://', 'https://user@'),
      ]) {
        client.responses.add(_Response([], statusCode: 302, redirect: target));
        await expectLater(service.download(info, folder), failure);
      }
      client.responses.add(_Response([], statusCode: 302, redirect: _cdn));
      await expectLater(service.check(_old), failure);
      expect(client.seen, hasLength(6));
      expect(folder.listSync(), isEmpty);
    });

    test('校验文件摘要、包摘要、截断、超长和正文篡改均中止且清理', () async {
      final info = select([_release(_tag)]);
      client.responses.add(_Response([_manifest.reversed.toList()]));
      await expectLater(service.download(info, folder), failure);
      for (final bad in [
        _Response([_bytes.reversed.toList()]),
        _Response([
          [1, 2]
        ]),
        _Response([
          _bytes,
          [7]
        ]),
        _Response([_bytes], contentLength: 900),
      ]) {
        client.responses.addAll([
          _Response([_manifest]),
          bad
        ]);
        await expectLater(service.download(info, folder), failure);
        expect(folder.listSync(), isEmpty);
      }
      for (final sums in [
        utf8.encode('${"0" * 64}  $_linux\n'),
        utf8.encode('$_hash  $_linux.other\n'),
        [..._manifest, ..._manifest]
      ]) {
        client.responses.add(_Response([sums]));
        final invalid = select([
          _release(_tag,
              assets: [_asset(_linux, _bytes), _asset('SHA256SUMS', sums)])
        ]);
        await expectLater(service.download(invalid, folder), failure);
      }
      expect(folder.listSync(), isEmpty);
    });

    test('中断、下载时新建同名文件和已有文件均不覆盖', () async {
      final info = select([_release(_tag)]);
      client.responses.addAll([
        _Response([_manifest]),
        _Response([
          [1, 2],
          _bytes.sublist(2)
        ])
      ]);
      await expectLater(
          service.download(info, folder,
              onProgress: (_, __) => service.cancel()),
          throwsA(
              isA<UpdateFailure>().having((e) => e.cancelled, '取消', isTrue)));
      expect(folder.listSync(), isEmpty);
      client.responses.addAll([
        _Response([_manifest]),
        _Response([_bytes])
      ]);
      await expectLater(
          service.download(info, folder,
              onProgress: (_, __) => output.writeAsStringSync('original')),
          failure);
      await expectLater(service.download(info, folder), failure);
      expect(output.readAsStringSync(), 'original');
      expect(folder.listSync(), hasLength(1));
    });
  });

  if (Platform.environment['RELEASEDECK_LIVE_UPDATE_TEST'] == '1') {
    for (final (platform, digest) in const [
      (
        'linux',
        '72c2d24be8963f58d0d66ea8712509ce2f420e6ff1e410c53d77018fdb0fdf3d'
      ),
      (
        'windows',
        '362a199e8b0cabb23167490b89e1fda0c4e9faa307446e406a1a2877615b5a6f'
      ),
    ]) {
      final fixture = Platform.environment['RELEASEDECK_UPDATE_FIXTURE'];
      final method = fixture == null ? '在线检查' : '已获取的发布元数据';
      test('$method，实际下载 GitHub $platform 包并核对', () async {
        final dir = await Directory.systemTemp.createTemp('rd-live-');
        addTearDown(() => dir.delete(recursive: true));
        final updates = ReleaseUpdates(platform: platform);
        final info = fixture == null
            ? await updates.check(_old)
            : ReleaseUpdates.select(
                [jsonDecode(await File(fixture).readAsString())], _old,
                platform: platform);
        expect(info.canDownload, isTrue);
        final file = await updates.download(info, dir);
        final hash = await sha256.bind(file.openRead()).single;
        expect(await file.length(), info.size);
        if (info.tag == _tag) expect(hash.toString(), digest);
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  }
}
