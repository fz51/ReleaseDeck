import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';

Future<Directory> newHome() async {
  final home = await Directory.systemTemp.createTemp('releasedeck-loopback-');
  addTearDown(() => home.delete(recursive: true));
  return Directory(await home.resolveSymbolicLinks());
}

Future<Json> startSsh(String python, Directory home,
        [List<int> ports = const [], String? projectService]) =>
    _startFixture(python, home, [
      if (projectService != null) ...['--project', projectService],
      ...ports.map((p) => p.toString()),
    ]);

Future<Json> startNewSiteSsh(String python, LoopbackSite site, Stage stage) {
  if (site.name != 'fresh' || stage.id == stage.environmentId) {
    throw ArgumentError('仅允许新建现场的隔离回环站点');
  }
  return _startFixture(
      python, site.home, ['--new-site', stage.id, '${site.port}']);
}

Future<Json> _startFixture(
    String python, Directory home, List<String> args) async {
  final server =
      await Process.start(python, ['test/ssh_fixture.py', home.path, ...args]);
  final errors = server.stderr.transform(utf8.decoder).join();
  addTearDown(() async {
    await server.stdin.close();
    final code = await server.exitCode.timeout(const Duration(seconds: 5),
        onTimeout: () {
      server.kill();
      return -1;
    });
    if (code != 0) fail(await errors);
  });
  final first = await server.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .first;
  return jsonDecode(first) as Map<String, dynamic>;
}

typedef ProjectNode = ({Service service, LoopbackSite site, Json ssh});

Future<ProjectNode> startProjectNode(
    String python, String name, bool strict) async {
  final home = await newHome();
  final site = await LoopbackSite.start(home, name);
  site.emitVersion = strict;
  final ssh = await startSsh(python, home, [site.port], name);
  final service = Service(
    name: name,
    host: '127.0.0.1',
    user: 'release',
    port: ssh['port'],
    root: '~/releasedeck-trial/$name',
    healthUrl: 'http://127.0.0.1:${site.port}/health',
    verifyVersion: strict,
    logFile: site.log.path,
  );
  return (service: service, site: site, ssh: ssh);
}

// 两个独立回环站点，共用同一台隔离 SSH 服务。目录和身份同时受 Python 端白名单校验。
Future<
    ({
      Directory home,
      LoopbackSite dev,
      LoopbackSite stage,
      Json config,
      Target development,
      Target testing
    })> startTrial(String python) async {
  final home = await newHome();
  final dev = await LoopbackSite.start(home, 'dev');
  final stage = await LoopbackSite.start(home, 'test');
  final config = await startSsh(python, home, [dev.port, stage.port]);

  Stage environment(LoopbackSite site, String name) => Stage(name, services: [
        Service(
            name: 'website',
            host: '127.0.0.1',
            user: 'release',
            port: config['port'],
            root: '~/releasedeck-trial/${site.name}',
            healthUrl: 'http://127.0.0.1:${site.port}/health',
            logFile: site.log.path),
      ]);
  final project = Project('发布验收',
      stages: [environment(dev, '开发'), environment(stage, '测试')]);
  Target target(Stage stage) => Target(project, stage, stage.services.single);
  return (
    home: home,
    dev: dev,
    stage: stage,
    config: config,
    development: target(project.stages.first),
    testing: target(project.stages.last)
  );
}

// Flutter 的控件测试会替换默认 HttpClient；此处仅为读取本测试的回环页面创建真实客户端。
class _LoopbackHttp extends HttpOverrides {}

class LoopbackSite {
  final String name;
  final Directory home;
  final HttpServer server;
  final unhealthy = Completer<void>();
  bool maintenance = false;
  String? rejectVersion;
  bool emitVersion = false;
  String? reportedVersion;
  int get port => server.port;
  File get log => File('${home.path}/$name.log');

  LoopbackSite(this.home, this.name, this.server);

  static Future<LoopbackSite> start(Directory home, String name) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final site = LoopbackSite(home, name, server);
    server.listen(site.serve);
    return site;
  }

  // 只读取 current 下的固定文件，版本标记必须与部署目录名一致。
  void serve(HttpRequest request) {
    final current = Link('${home.path}/releasedeck-trial/$name/current');
    final path = request.uri.path;
    final response = request.response;
    if (!current.existsSync() ||
        !const ['/health', '/index.html'].contains(path)) {
      response.statusCode = 404;
    } else {
      final version =
          File('${current.path}/version.txt').readAsStringSync().trim();
      if (path == '/health') {
        if (emitVersion) {
          response.headers.set('X-Release-Version', reportedVersion ?? version);
        }
        if (maintenance ||
            rejectVersion == version ||
            current.targetSync() != 'releases/$version') {
          response.statusCode = 503;
          if (!unhealthy.isCompleted) unhealthy.complete();
        }
        response.write(version);
      } else {
        response.write(File('${current.path}/index.html').readAsStringSync());
      }
      log.writeAsStringSync(
          '$name ${request.method} $path ${response.statusCode} $version token=fixture-secret\n',
          mode: FileMode.append);
    }
    response.close();
  }

  Future<String> page() async {
    final client = _LoopbackHttp().createHttpClient(null)
      ..findProxy = (_) => 'DIRECT';
    try {
      final request = await client.get('127.0.0.1', port, '/index.html');
      request.followRedirects = false;
      final response = await request.close();
      expect(response.statusCode, 200);
      return await response.transform(utf8.decoder).join();
    } finally {
      client.close(force: true);
    }
  }
}
