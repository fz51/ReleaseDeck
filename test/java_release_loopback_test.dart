import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/auth.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/java_build.dart';
import 'package:releasedeck/java_sources.dart';
import 'package:releasedeck/project_release.dart';
import 'package:releasedeck/release_manifest.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'loopback.dart';

// 只运行这里从固定示例源码编译出的本机副本，不运行 SSH 目录或外部项目包中的文件。
Future<Process> _launch(String java, File jar, Directory workspace,
        {bool http = false}) =>
    Process.start(
        java,
        [
          '-Xmx32m',
          '-XX:-UsePerfData',
          '-Duser.home=.',
          '-Djava.io.tmpdir=.',
          '-jar',
          jar.absolute.path,
          if (http) 'http',
        ],
        workingDirectory: workspace.path,
        includeParentEnvironment: false,
        environment: const {'LANG': 'C.UTF-8'},
        runInShell: false);

Future<void> _checkOutput(
    String java, File jar, Directory workspace, String expected) async {
  final child = await _launch(java, jar, workspace);
  final output = child.stdout.transform(utf8.decoder).join();
  final errors = child.stderr.drain<void>();
  var exited = false;
  try {
    await child.stdin.close();
    final code = await child.exitCode.timeout(const Duration(seconds: 20));
    exited = true;
    expect(code, 0, reason: '本机合成 JAR 必须可执行');
    expect(await output, '$expected\n');
  } finally {
    if (!exited) child.kill(ProcessSignal.sigkill);
    await child.exitCode;
    await errors;
  }
}

typedef _Sample = ({List<int> bytes, int port});

Future<int> _startJvm(String java, List<int> bytes, String digest) async {
  final runtime = await newHome();
  final copy = await File('${runtime.path}/app.jar').create(exclusive: true);
  await copy.writeAsBytes(bytes, flush: true);
  expect(sha256.convert(await copy.readAsBytes()).toString(), digest);
  final child = await _launch(java, copy, runtime, http: true);
  final errors = child.stderr.drain<void>();
  var stopped = false;
  var exited = false;
  final completed = child.exitCode.then<void>((_) => exited = true);
  Future<void> stop() async {
    if (stopped) return;
    stopped = true;
    if (!exited) child.kill(ProcessSignal.sigkill);
    await completed;
    await child.stdin.close();
    await errors;
  }

  addTearDown(stop);
  try {
    final line = await child.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 20));
    final port = int.parse(line);
    expect(port, inInclusiveRange(1, 65535));
    return port;
  } catch (_) {
    await stop();
    rethrow;
  }
}

// 与 loopback.dart 一样，仅为本测试的固定回环地址创建真实 HTTP 客户端。
class _LocalHttp extends HttpOverrides {}

Future<(int, String?)> _probe(int port) async {
  final client = _LocalHttp().createHttpClient(null)
    ..findProxy = (_) => 'DIRECT';
  try {
    final request = await client
        .get('127.0.0.1', port, '/health')
        .timeout(const Duration(seconds: 1));
    request.followRedirects = false;
    final response = await request.close().timeout(const Duration(seconds: 1));
    final version = response.headers.value('X-Release-Version');
    await response.drain<void>().timeout(const Duration(seconds: 1));
    return (response.statusCode, version);
  } finally {
    client.close(force: true);
  }
}

Future<ReleaseBundle> _package(Project project, JavaToolchain tool,
    String version, Map<String, _Sample> expected) async {
  final marker = const {'v1': 'demo-v1', 'v2': 'demo-v2'}[version]!;
  final workspace = await newHome();
  final src = Directory('${workspace.path}/src');
  await Directory('${src.path}/demo').create(recursive: true);
  await File('${src.path}/demo/Main.java').writeAsString('''
package demo;
import com.sun.net.httpserver.HttpServer;
import java.net.InetSocketAddress;

public final class Main {
  public static void main(String[] args) throws Exception {
    if (args.length == 0) {
      System.out.println("$marker");
      return;
    }
    if (args.length != 1 || !"http".equals(args[0])) {
      throw new IllegalArgumentException();
    }
    HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
    server.createContext("/health", req -> {
      try {
        if ("GET".equals(req.getRequestMethod()) &&
            "/health".equals(req.getRequestURI().toString())) {
          req.getResponseHeaders().set("X-Release-Version", "$version");
          req.sendResponseHeaders(200, -1);
        } else {
          req.sendResponseHeaders(404, -1);
        }
      } finally {
        req.close();
      }
    });
    server.start();
    try {
      System.out.println(server.getAddress().getPort());
      System.out.flush();
      System.in.read();
    } finally {
      server.stop(0);
    }
  }
}
''', flush: true);
  final snapshot = await JavaSources.scan(src);
  final build = await JavaBuilder().build(
      sources: snapshot, toolchain: tool, mainClass: 'demo.Main', release: 17);
  final package = File('${workspace.path}/$version.rdbundle');
  try {
    expect(build.file.uri.pathSegments.last, 'app.jar');
    expect(await FileSystemEntity.type(build.file.path, followLinks: false),
        FileSystemEntityType.file);
    final bytes = await build.file.readAsBytes();
    expect(build.sha256, sha256.convert(bytes).toString());
    await _checkOutput(tool.executable, build.file, workspace, marker);
    final item =
        await ReleaseItem.fromFile('api', version, build.file, template: 'jar');
    expect(item.sha256, build.sha256);
    await ReleaseBundle.write(
        package,
        ReleaseManifest(
            project: project.name,
            projectId: project.id,
            version: version,
            items: [item]),
        {'api': build.file});
    final port = await _startJvm(tool.executable, bytes, build.sha256);
    expected[version] = (bytes: bytes, port: port);
  } finally {
    await build.close();
  }
  expect(await build.file.exists(), isFalse);
  final bundle = await ReleaseBundle.open(package);
  addTearDown(bundle.close);
  expect(bundle.manifest.items.single.template, 'jar');
  expect(bundle.manifest.items.single.fileName, 'app.jar');
  expect(await bundle.files['api']!.readAsBytes(), expected[version]!.bytes);
  return bundle;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final python = Platform.environment['RELEASEDECK_SSH_TEST_PYTHON'];
  final java = Platform.environment['RELEASEDECK_TEST_JAVA'];
  test('合成 JAR 经 SSH 发布与按批回退，透传两版回环 JVM 版本头并拒绝错版', () async {
    final explicit = File(java!);
    expect(explicit.isAbsolute, isTrue);
    final trustedJava = await explicit.resolveSymbolicLinks();
    final tool = await JavaToolchain.locate();
    expect(tool.executable, trustedJava);

    // --project api 的健康地址固定。按实际文件切换测试路由，透传 JVM 的真实响应，
    // 不从目录名合成版本头，不启动 systemd，不执行部署目录里的文件。
    final home = await newHome();
    final root = '${home.path}/releasedeck-trial/api';
    final current = Link('$root/current');
    final jar = File('${current.path}/app.jar');
    final expected = <String, _Sample>{};
    final probes = <(String, int, String?)>[];
    var routeToOld = false;
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    http.listen((request) async {
      final response = request.response;
      response.statusCode = 503;
      try {
        if (request.method != 'GET' ||
            request.uri.path != '/health' ||
            !current.existsSync()) return;
        final target = current.targetSync();
        for (final entry in expected.entries) {
          if (target != 'releases/${entry.key}' ||
              FileSystemEntity.typeSync(jar.path, followLinks: false) !=
                  FileSystemEntityType.file ||
              !listEquals(jar.readAsBytesSync(), entry.value.bytes)) continue;
          final jvm = routeToOld ? expected['v1']! : entry.value;
          final (status, header) = await _probe(jvm.port);
          probes.add((entry.key, status, header));
          response.statusCode = status;
          if (header != null) response.headers.set('X-Release-Version', header);
          break;
        }
      } finally {
        await response.close();
      }
    });

    final ssh = await startSsh(python!, home, [http.port], 'api');
    final service = Service(
        name: 'api',
        user: 'release',
        host: '127.0.0.1',
        port: ssh['port'],
        template: 'jar',
        verifyVersion: true,
        root: '~/releasedeck-trial/api',
        healthUrl: 'http://127.0.0.1:${http.port}/health');
    SharedPreferences.setMockInitialValues({});
    final store = DeckStore(await SharedPreferences.getInstance());
    await store.save(Deck(projects: [
      Project('批次验收', stages: [
        Stage('测试', services: [service])
      ])
    ]));
    final project = store.load().projects.single;
    final stage = project.stages.single;
    final link = ProjectLink(
        store: store,
        transport: const SshTransport(),
        auth: (s) async {
          if (s.endpoint != service.endpoint) fail('非本次回环目标');
          return Auth(ssh['password']);
        },
        confirm: (s, fp) async =>
            s.endpoint == service.endpoint && fp == ssh['fingerprint']);
    addTearDown(link.dispose);

    Future<ProjectRun> publish(String version) async {
      final bundle = await _package(project, tool, version, expected);
      final task = ProjectRun(
          project: project,
          stage: stage,
          manifest: bundle.manifest,
          files: bundle.files,
          link: link);
      await task.preflight();
      final step = task.steps.single;
      expect(task.ready, isTrue, reason: step.detail);
      await task.deploy();
      expect(step.state, StepState.changed, reason: step.detail);
      expect(step.runtime, 'version_ok');
      return task;
    }

    Future<List<Json>> inspect(
        ProjectRun task, String action, String version, String from) async {
      final step = task.steps.single;
      final id = task.requestFor(step, action);
      final status = await link.send(
          step.target, step.target.command('status', lookupRequestId: id));
      final bytes = expected[version]!.bytes;
      final hash = sha256.convert(bytes).toString();
      expect(status['ok'], isTrue, reason: status['error']);
      expect(status['pending'], isFalse);
      expect(status['current'], version);
      expect(status['previous'], from);
      expect(status['revision'], id);
      expect(status['runtime'], 'version_ok');
      expect(status['sha256'], hash);
      final history = (status['history'] as List).cast<Json>();
      for (final row in [history.first, status['queriedChange']]) {
        expect(row['action'], action);
        expect(row['ok'], isTrue);
        expect(row['verifyVersion'], isTrue);
        expect(row['verified'], 'http_version');
        expect(row['requestId'], id);
        expect(row['version'], version);
        expect(row['from'], from);
        expect(row['sha256'], hash);
        expect(row['batch'],
            {'id': task.id, 'manifest': task.manifest.digest, 'index': 0});
      }
      expect(await current.target(), 'releases/$version');
      expect(await jar.readAsBytes(), bytes);
      expect(probes.last, (version, 200, version));
      expect(status['versionBound'], isTrue);
      expect(store.load().receipts, isEmpty);
      expect(await Directory('${home.path}/.releasedeck-inbox').list().toList(),
          isEmpty);
      return history;
    }

    final first = await publish('v1');
    final base = await inspect(first, 'deploy', 'v1', '');
    expect(base, hasLength(1));
    expect(first.canRollback, isFalse);

    final second = await publish('v2');
    final next = await inspect(second, 'deploy', 'v2', 'v1');
    expect(next, hasLength(2));
    expect(next.last, base.single);
    expect(next.first['sha256'], isNot(base.single['sha256']));
    expect(second.canRollback, isTrue);
    expect(second.steps.single.beforeSha, base.single['sha256']);

    // v2 文件已生效，但进程仍返回 v1。HTTP 200 必须被判为错版，预检不得放行。
    expect(expected['v1']!.port, isNot(expected['v2']!.port));
    routeToOld = true;
    try {
      final step = second.steps.single;
      final command = step.target.command('status', version: step.item.version)
        ..addAll({
          'preflight': true,
          'artifactBytes': step.item.size,
          'artifactSha256': step.item.sha256
        });
      final mismatch = await link.send(step.target, command);
      expect(probes.last, ('v2', 200, 'v1'));
      expect(mismatch['current'], 'v2');
      expect(mismatch['runtime'], 'version_mismatch');
      expect(mismatch['preflight']['ready'], isFalse);
      expect(mismatch['history'], next);
    } finally {
      routeToOld = false;
    }

    // 按本机保存的原批次复核、回退，不用新制品覆盖旧文件。
    final saved = ProjectRecord.read(store, project, stage)
        .singleWhere((record) => record.id == second.id);
    final undo = ProjectRun(
        project: project,
        stage: stage,
        manifest: saved.manifest,
        files: const {},
        link: link,
        id: saved.id,
        expectedPlan: saved.plan);
    await undo.reconcile();
    expect(undo.canRollback, isTrue);
    await undo.rollback();
    expect(undo.steps.single.state, StepState.rolledBack);
    expect(undo.canRollback, isFalse);
    final back = await inspect(undo, 'rollback', 'v1', 'v2');
    expect(back, hasLength(3));
    expect(back.skip(1), next);
    expect(back.first['batch'], next.first['batch']);
    expect(back.first['sha256'], base.single['sha256']);
    for (final item in expected.entries) {
      expect(await File('$root/releases/${item.key}/app.jar').readAsBytes(),
          item.value.bytes);
    }
  },
      skip: !Platform.isLinux ||
              python == null ||
              python.isEmpty ||
              java == null ||
              java.isEmpty
          ? '需要 Linux、RELEASEDECK_SSH_TEST_PYTHON 和 RELEASEDECK_TEST_JAVA'
          : false,
      timeout: const Timeout(Duration(minutes: 3)));
}
