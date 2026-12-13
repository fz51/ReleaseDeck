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
  final Map<String, Object> values;
  _Headers([this.values = const {}]);
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  String? value(String name) {
    final value = values[name.toLowerCase()];
    if (value is List) throw HttpException('More than one value for $name');
    return value as String?;
  }
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  final List<List<int>> chunks;
  @override
  final int statusCode, contentLength;
  @override
  final HttpHeaders headers;
  @override
  final HttpClientResponseCompressionState compressionState;
  _Response(this.chunks,
      {this.statusCode = 200,
      this.contentLength = -1,
      this.compressionState = HttpClientResponseCompressionState.notCompressed,
      String? redirect,
      Map<String, Object> fields = const {}})
      : headers =
            _Headers({...fields, if (redirect != null) 'location': redirect});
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
  final List<Object> responses;
  final seen = <Uri>[];
  @override
  Duration? connectionTimeout;
  @override
  String? userAgent;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    seen.add(url);
    final item = responses.removeAt(0);
    if (item is Exception) throw item;
    return _Request(item as HttpClientResponse);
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

  test('预览序号必须为正整数，与Go签名及安装器版本契约一致', () {
    for (final tag in ['v0.1.0-preview-0', 'v0.1.0-preview.0']) {
      expect(() => select([_release(tag)]), failure);
      expect(() => select([_release(_tag)], current: tag), failure);
      expect(ReleaseUpdates.newerTag(tag, _old), isFalse);
    }
    expect(ReleaseUpdates.newerTag('v0.1.0-preview-402', 'v0.1.0-preview-401'),
        isTrue);
    expect(ReleaseUpdates.newerTag('v0.1.0-preview.401', 'v0.1.0-preview-401'),
        isFalse);
  });

  test('最高同版标签或附件冲突与顺序无关，不拼包也不退到次高版本', () {
    final binary = _asset(_windows, _bytes);
    final sums = _asset('SHA256SUMS', _manifest);
    final signature = _asset('$_windows.sig', List.filled(64, 1));
    final valid = _release(_tag, assets: [binary, sums, signature]);
    final repeated = _release(_tag, assets: [
      signature,
      sums,
      {...binary, 'download_count': 99},
    ]);
    expect(select([valid, repeated], platform: 'windows').hasSignature, isTrue);
    for (final conflict in [
      _release('v0.1.0-preview.3'),
      {...valid, 'id': 123},
      _release(_tag, assets: [binary, sums]),
      _release(_tag, assets: [signature]),
      _release(_tag, assets: [
        binary,
        {...sums, 'id': 123},
        signature
      ]),
      _release(_tag, assets: [
        _asset(_windows, [1, 2, 3, 4, 5, 7]),
        sums,
        signature
      ]),
      _release(_tag,
          assets: [binary, sums, _asset('$_windows.sig', List.filled(64, 2))]),
    ]) {
      final releases = [valid, _release(_old), conflict];
      for (final order in [releases, releases.reversed.toList()]) {
        expect(
            () => select(order, platform: 'windows', current: 'v0.0.1'),
            throwsA(isA<UpdateFailure>()
                .having((e) => e.message, '原因', contains('冲突'))));
        // 即使冲突出现在前面，也不应影响另一个更高且唯一的版本。
        for (final higher in [
          [_release('v0.1.0'), ...order],
          [...order, _release('v0.1.0')],
        ]) {
          expect(select(higher, platform: 'windows').tag, 'v0.1.0');
        }
      }
    }
  });

  test('版本等价或更旧时不可请求 Windows 签名和附件', () async {
    final client = _Client([]);
    final service =
        ReleaseUpdates(platform: 'windows', clientFactory: () => client);
    final release = _release(_tag);
    release['assets'].add(_asset('$_windows.sig', List.filled(64, 1)));
    for (final current in ['v0.1.0-preview.3', _tag, 'v0.1.0']) {
      final info = select([release], current: current, platform: 'windows');
      expect(info.available, isFalse);
      expect(info.canDownload, isFalse);
      expect(info.hasSignature, isFalse);
      await expectLater(service.signature(info), failure);
    }
    expect(client.seen, isEmpty);
  });

  test('Windows下载上限为安装助手同样的128MiB，Linux保留512MiB上限', () {
    final sums = _asset('SHA256SUMS', _manifest);
    UpdateInfo sized(String name, int size, String platform) => select([
          _release(_tag, assets: [
            {..._asset(name, _bytes), 'size': size},
            sums,
          ])
        ], platform: platform);
    expect(sized(_windows, 128 * 1024 * 1024, 'windows').canDownload, isTrue);
    expect(
        sized(_windows, 128 * 1024 * 1024 + 1, 'windows').canDownload, isFalse);
    expect(sized(_linux, 512 * 1024 * 1024, 'linux').canDownload, isTrue);
    expect(sized(_linux, 512 * 1024 * 1024 + 1, 'linux').canDownload, isFalse);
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

  group('GitHub 访问限制与临时故障', () {
    final success = _Response([
      utf8.encode(jsonEncode([_release(_tag)]))
    ]);
    late DateTime now;
    late _Client client;
    late ReleaseUpdates service;
    setUp(() {
      now = DateTime.utc(2026, 5, 1, 12);
      client = _Client([]);
      service = ReleaseUpdates(clientFactory: () => client, now: () => now);
    });
    Matcher errorWith(String part) => throwsA(
        isA<UpdateFailure>().having((e) => e.message, '提示', contains(part)));

    test('429 读取 Retry-After，在恢复时间前再次检查不联网', () async {
      client.responses.addAll([
        _Response([], statusCode: 429, fields: {'retry-after': '90'}),
        success,
      ]);
      await expectLater(service.check(_old), errorWith('90 秒'));
      now = now.add(const Duration(seconds: 89));
      await expectLater(service.check(_old), errorWith('1 秒'));
      expect(client.seen, hasLength(1));
      now = now.add(const Duration(seconds: 1));
      expect((await service.check(_old)).tag, _tag);
      expect(client.seen, hasLength(2));
    });

    test('伪造远期时间最多暂停一个检查周期，重复限流头不会取消节流', () async {
      client.responses.addAll([
        _Response([],
            statusCode: 503,
            fields: {
              'retry-after': ['2', '4']
            }),
        _Response([],
            statusCode: 429,
            fields: {
              'retry-after': '999999999',
              'x-ratelimit-remaining': '0',
              'x-ratelimit-reset': '8640000000000',
            }),
        success,
      ]);
      Matcher deferred(bool expected) => throwsA(
          isA<UpdateFailure>().having((e) => e.deferred, '本机等待', expected));
      await expectLater(service.check(_old), deferred(false));
      await expectLater(service.check(_old), deferred(true));
      expect(client.seen, hasLength(1));
      now = now.add(const Duration(minutes: 1));
      await expectLater(service.check(_old), deferred(false));
      now = now.add(const Duration(hours: 23));
      await expectLater(service.check(_old), deferred(true));
      expect(client.seen, hasLength(2));
      now = now.add(const Duration(hours: 1));
      expect((await service.check(_old)).available, isTrue);
      expect(client.seen, hasLength(3));
    });

    test('分页乱序必须读完整，最高同版冲突、尾页失败和超长页均不可回退', () async {
      _Response page(List records) =>
          _Response([utf8.encode(jsonEncode(records))]);
      final full = page([_release(_tag), ...List.filled(99, null)]);
      client.responses.addAll([
        full,
        page([_release('v0.1.0-preview-10'), _release(_old)]),
        full,
        page([_release('v0.1.0-preview.3')]),
        full,
        _Response([], statusCode: 404),
        page([_release(_tag), ...List.filled(100, null)]),
      ]);
      expect((await service.check(_old)).tag, 'v0.1.0-preview-10');
      await expectLater(service.check(_old), errorWith('冲突'));
      await expectLater(service.check(_old), errorWith('404'));
      await expectLater(service.check(_old), errorWith('格式异常'));
      expect(client.seen, hasLength(7));
    });

    test('403 区分权限与额度耗尽，使用较晚的额度重置时间', () async {
      final reset =
          now.add(const Duration(minutes: 10)).millisecondsSinceEpoch ~/ 1000;
      client.responses.addAll([
        _Response([],
            statusCode: 403,
            fields: {
              'x-ratelimit-remaining': '0',
              'x-ratelimit-reset': '$reset',
              'retry-after': '30',
            }),
        _Response([], statusCode: 403),
      ]);
      await expectLater(service.check(_old), errorWith('10 分钟'));
      await expectLater(service.check(_old), errorWith('限额'));
      now = now.add(const Duration(minutes: 10));
      await expectLater(service.check(_old), errorWith('拒绝访问'));
      expect(client.seen, hasLength(2));
    });

    test('503 尊重 HTTP 日期，异常限流头也不会触发重试', () async {
      client.responses.addAll([
        _Response([],
            statusCode: 503,
            fields: {
              'retry-after':
                  HttpDate.format(now.add(const Duration(minutes: 3))),
            }),
        _Response([],
            statusCode: 429, fields: {'retry-after': 'Fri, not a date'}),
      ]);
      await expectLater(service.check(_old), errorWith('3 分钟'));
      now = now.add(const Duration(minutes: 3));
      await expectLater(service.check(_old), errorWith('60 秒'));
      expect(client.seen, hasLength(2));
    });

    test('列表超时仅重试失败页一次，第二次失败提示超时', () async {
      client.responses.addAll([TimeoutException('slow'), success]);
      expect((await service.check(_old)).available, isTrue);
      expect(client.seen.first, client.seen.last);
      client.responses.addAll([
        _Response([], statusCode: 503),
        const SocketException('HTTP connection timed out after 12s')
      ]);
      await expectLater(service.check(_old), errorWith('超时'));
      expect(client.seen, hasLength(4));
    });

    test('启动列表连接提前断开或 500 只重试一次，TLS、协议和格式错误不重试', () async {
      client.responses.addAll([
        const HttpException(
            'Connection closed before full header was received'),
        success,
        _Response([], statusCode: 500),
        const HttpException('Connection closed while receiving data'),
        const HandshakeException('certificate error'),
        const HttpException('Invalid HTTP response'),
        _Response([utf8.encode('invalid json')]),
        success,
      ]);
      expect((await service.check(_old)).tag, _tag);
      expect(client.seen, hasLength(2));
      await expectLater(service.check(_old), failure);
      expect(client.seen, hasLength(4));
      for (var total = 5; total <= 7; total++) {
        await expectLater(service.check(_old), failure);
        expect(client.seen, hasLength(total));
      }
      expect((await service.check(_old)).tag, _tag);
    });

    test('列表声明长度不符时不采信旧版，透明解压不能误判为缺页', () async {
      final stale = utf8.encode(jsonEncode([_release(_old)]));
      final fresh = utf8.encode(jsonEncode([_release(_tag)]));
      client.responses.addAll([
        _Response([stale], contentLength: stale.length + 10),
        _Response([fresh],
            contentLength: fresh.length ~/ 2,
            compressionState: HttpClientResponseCompressionState.decompressed),
        _Response([stale], contentLength: stale.length + 1),
        _Response([stale], contentLength: stale.length + 1),
      ]);
      expect((await service.check(_old)).tag, _tag);
      expect(client.seen, hasLength(2));
      await expectLater(service.check(_old), errorWith('不完整'));
      expect(client.seen, hasLength(4));
    });

    test('分页共享一次重试机会，取消后不再补发请求', () async {
      client.responses.addAll([
        TimeoutException('slow'),
        _Response([utf8.encode(jsonEncode(List.filled(100, null)))]),
        _Response([], statusCode: 504),
        const SocketException('lost'),
      ]);
      await expectLater(service.check(_old), errorWith('504'));
      expect(client.seen, hasLength(3));
      expect(client.seen.last.queryParameters['page'], '2');
      final pending = service.check(_old);
      await Future<void>.delayed(Duration.zero);
      service.cancel();
      await expectLater(
          pending,
          throwsA(
              isA<UpdateFailure>().having((e) => e.cancelled, '取消', isTrue)));
      expect(client.seen, hasLength(4));
    });
  });

  group('Windows 更新签名', () {
    const name = '$_windows.sig';
    final content = List<int>.generate(64, (i) => 255 - i);
    final signature = _asset(name, content);
    final binary = _asset(_windows, _bytes);
    final sums = _asset('SHA256SUMS', _manifest);
    UpdateInfo windows(List extras) => select([
          _release(_tag, assets: [binary, sums, ...extras])
        ], platform: 'windows');

    test('签名缺失或元数据不合规不影响手动下载，不得获取或跨平台使用', () async {
      final client = _Client([]);
      final service =
          ReleaseUpdates(platform: 'windows', clientFactory: () => client);
      for (final extras in [
        [],
        [signature, signature],
        [_asset(name, content, tag: _old)],
        [
          {
            ...signature,
            'browser_download_url':
                'https://github.com/other/app/releases/download/$_tag/$name'
          }
        ],
        [
          {...signature, 'size': 63}
        ],
        [
          {...signature, 'size': 65}
        ],
        [
          {...signature, 'digest': 'sha1:bad'}
        ],
        [
          {...signature, 'state': 'new'}
        ],
      ]) {
        final info = windows(extras);
        expect(info.canDownload, isTrue);
        expect(info.hasSignature, isFalse);
        await expectLater(service.signature(info), failure);
      }
      final linux = select([
        _release(_tag, assets: [_asset(_linux, _bytes), sums, signature])
      ]);
      expect(linux.hasSignature, isFalse);
      final other =
          ReleaseUpdates(platform: 'linux', clientFactory: () => client);
      await expectLater(other.signature(windows([signature])), failure);
      expect(client.seen, isEmpty);
    });

    test('读取同版 64 字节二进制签名，校验可选摘要，不读取其他附件', () async {
      final client = _Client([
        _Response([], statusCode: 302, redirect: _cdn),
        _Response([content.sublist(0, 1), content.sublist(1)],
            contentLength: 64),
        _Response([content]),
      ]);
      final service =
          ReleaseUpdates(platform: 'windows', clientFactory: () => client);
      final info = windows([signature]);
      expect(info.hasSignature, isTrue);
      expect(await service.signature(info), content);
      expect(
          await service.signature(windows([
            {...signature, 'digest': null}
          ])),
          content);
      const expected = '$_base/download/$_tag/$name';
      expect(client.seen.map((u) => u.toString()), [expected, _cdn, expected]);
    });

    test('拒绝签名正文篡改、截断、超长、异常跳转，附件超时不自动重试', () async {
      final client = _Client([
        _Response([content.reversed.toList()]),
        _Response([content.sublist(1)]),
        _Response([
          content,
          [0]
        ]),
        _Response([content], contentLength: 65),
        _Response([],
            statusCode: 302, redirect: 'https://example.org/signature'),
        TimeoutException('slow'),
      ]);
      final service =
          ReleaseUpdates(platform: 'windows', clientFactory: () => client);
      final info = windows([signature]);
      for (var i = 0; i < 6; i++) {
        await expectLater(service.signature(info), failure);
        expect(client.seen, hasLength(i + 1));
      }
    });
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

    void queueDownload() {
      client.responses.addAll([
        _Response([_manifest]),
        _Response([_bytes])
      ]);
    }

    File pending() {
      final work = folder.listSync().whereType<Directory>().single;
      if (!Platform.isWindows) expect(work.statSync().mode & 0x1ff, 0x1c0);
      return File.fromUri(work.uri.resolve('download.part'));
    }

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

    test('本地核心缺失时拒绝交付，不退回网络摘要；恢复后同一任务入口可重试', () async {
      final info = select([_release(_tag)]);
      final owner = Zone.current;
      queueDownload();
      await expectLater(
          IOOverrides.runZoned(() => service.download(info, folder),
              fseGetType: (path, follow) async {
            if (path.endsWith(Platform.isWindows
                ? 'ReleaseDeckCore.exe'
                : 'ReleaseDeckCore')) {
              return FileSystemEntityType.notFound;
            }
            return owner
                .run(() => FileSystemEntity.type(path, followLinks: follow));
          }),
          throwsA(isA<UpdateFailure>().having((e) => e.message, '诊断',
              allOf(contains('SHA-256'), contains('本地核心')))));
      expect(folder.listSync(), isEmpty);
      queueDownload();
      final retry = await service.download(info, folder);
      expect(retry.readAsBytesSync(), _bytes);
      if (!Platform.isWindows) expect(retry.statSync().mode & 0x1ff, 0x180);
    });

    for (final timeout in [false, true]) {
      test('Go 已启动后${timeout ? '总时限到期' : '取消'}，不交付且清理后可重试', () async {
        final info = select([_release(_tag)]);
        queueDownload();
        late void Function() expire;
        var interrupted = false;
        final operation = runZoned(() => service.download(info, folder),
            zoneSpecification: ZoneSpecification(
                createTimer: (self, parent, zone, duration, callback) {
          if (duration == const Duration(minutes: 15)) expire = callback;
          // 桌面适配器在启动实际 Go 进程并接入流后才创建该定时器。
          if (duration == const Duration(minutes: 5) && !interrupted) {
            interrupted = true;
            scheduleMicrotask(timeout ? expire : service.cancel);
          }
          return parent.createTimer(zone, duration, callback);
        }));
        await expectLater(
            operation,
            throwsA(isA<UpdateFailure>()
                .having((e) => e.cancelled, '用户取消', !timeout)
                .having(
                    (e) => e.message, '诊断', contains(timeout ? '超时' : '取消'))));
        expect(interrupted, isTrue);
        expect(folder.listSync(), isEmpty);
        queueDownload();
        expect(
            (await service.download(info, folder)).readAsBytesSync(), _bytes);
      });
    }

    test('网络字节正确，落盘文件等长篡改、截断或追加都不能通过复核', () async {
      final info = select([_release(_tag)]);
      for (final replacement in [
        _bytes.reversed.toList(),
        [0],
        [..._bytes, 0]
      ]) {
        queueDownload();
        await expectLater(
            service.download(info, folder, onProgress: (_, __) {
              pending().writeAsBytesSync(replacement);
            }),
            throwsA(isA<UpdateFailure>()
                .having((e) => e.message, '落盘校验', contains('SHA-256'))));
        expect(folder.listSync(), isEmpty);
      }
    });

    test('核心读完后等长改写，发布前仍检查文件身份', () async {
      final owner = Zone.current;
      var checked = 0;
      queueDownload();
      await expectLater(
          IOOverrides.runZoned(
              () => service.download(select([_release(_tag)]), folder),
              fseGetType: (path, follow) => owner
                  .run(() => FileSystemEntity.type(path, followLinks: follow)),
              fseGetTypeSync: (path, follow) => owner.run(
                  () => FileSystemEntity.typeSync(path, followLinks: follow)),
              statSync: (path) => owner.run(() {
                    if (path.endsWith('download.part') && ++checked == 2) {
                      File(path)
                        ..writeAsBytesSync(_bytes.reversed.toList())
                        ..setLastModifiedSync(DateTime.utc(2020));
                    }
                    return FileStat.statSync(path);
                  })),
          throwsA(isA<UpdateFailure>()
              .having((e) => e.message, '诊断', contains('更新包已变化'))));
      expect(checked, 2);
      expect(folder.listSync(), isEmpty);
    });

    test('拒绝目录链接和内容相同的暂存链接，最终目标链接也不能覆盖', () async {
      final info = select([_release(_tag)]);
      final other = await Directory.systemTemp.createTemp('rd-update-other-');
      addTearDown(() => other.delete(recursive: true));
      final victim = File.fromUri(other.uri.resolve('keep'))
        ..writeAsBytesSync(_bytes);
      final mode = victim.statSync().mode;
      final link = Link.fromUri(other.uri.resolve('alias'))
        ..createSync(folder.path);
      await expectLater(
          service.download(info, Directory('${link.path}/')), failure);
      expect(client.seen, isEmpty);
      queueDownload();
      await expectLater(
          service.download(info, folder, onProgress: (_, __) {
            final part = pending()..deleteSync();
            Link(part.path).createSync(victim.path);
          }),
          failure);
      expect(folder.listSync(), isEmpty);
      queueDownload();
      await expectLater(
          service.download(info, folder, onProgress: (_, __) {
            Link(output.path).createSync(victim.path);
          }),
          failure);
      expect(Link(output.path).targetSync(), victim.path);
      expect(victim.statSync().mode, mode);
      expect(victim.readAsBytesSync(), _bytes);
    }, skip: Platform.isWindows);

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

    test('暂存目录被调换后，不交付或递归删除替代目录的文件', () async {
      final info = select([_release(_tag)]);
      queueDownload();
      late File foreign;
      await expectLater(
          service.download(info, folder, onProgress: (_, __) {
            final work = pending().parent;
            work.renameSync('${work.path}-moved');
            work.createSync();
            foreign = File.fromUri(work.uri.resolve('download.part'))
              ..writeAsBytesSync(_bytes);
            File.fromUri(work.uri.resolve('keep')).writeAsStringSync('keep');
          }),
          failure);
      expect(output.existsSync(), isFalse);
      expect(foreign.readAsBytesSync(), _bytes);
      expect(
          File.fromUri(foreign.parent.uri.resolve('keep')).readAsStringSync(),
          'keep');
    }, skip: Platform.isWindows);

    test('Linux 原子链接失败且目标不可见时明确提示，绝不退回覆盖式保存', () async {
      final owner = Zone.current;
      final info = select([_release(_tag)]);
      queueDownload();
      // 让 Dart 看不到已有文件，实际系统调用仍会拒绝创建链接。
      output.writeAsStringSync('original');
      await expectLater(
          IOOverrides.runZoned(() => service.download(info, folder),
              fseGetType: (path, follow) => owner
                  .run(() => FileSystemEntity.type(path, followLinks: follow)),
              fseGetTypeSync: (path, follow) => path == output.path
                  ? FileSystemEntityType.notFound
                  : owner.run(() =>
                      FileSystemEntity.typeSync(path, followLinks: follow))),
          throwsA(isA<UpdateFailure>()
              .having((e) => e.message, '目录提示', contains('硬链接'))));
      expect(output.readAsStringSync(), 'original');
      expect(folder.listSync(), hasLength(1));
    }, skip: !Platform.isLinux);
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
