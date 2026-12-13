// 只由 run.ps1 构建的独立 Windows 验收入口；正式 main.dart 不导入此文件。
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
// 验收必须读取真实 Windows Known Folder，不能用 APPDATA 伪造配置隔离。
// ignore: depend_on_referenced_packages
import 'package:path_provider_windows/path_provider_windows.dart';
import 'package:releasedeck/core_engine.dart';
import 'package:releasedeck/main.dart' show ReleaseDeck;
import 'package:releasedeck/preferences.dart';
import 'package:releasedeck/settings.dart';
import 'package:releasedeck/update_panel.dart';
import 'package:releasedeck/updates.dart';
import 'package:releasedeck/workbench.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'configuration.dart';

const _old = 'v0.1.0-preview-401';
const _new = 'v0.1.0-preview-402';
const _older = 'v0.1.0-preview-400';
const _package = 'ReleaseDeck-windows-x64.zip';
const _keys = {
  'releaseDeck.v1',
  'releaseDeck.preferences.v1',
  'releaseDeck.updateChecked',
};

// Windows Known Folder 的稳定 GUID；Dart3.2 分析器会将该包条件导出误判为无常量的 stub。
Future<String?> _knownFolder(String guid) =>
    PathProviderWindows().getPath(guid);

_Harness? _active;
bool _failed = false;

Never _fail() {
  if (!_failed) {
    _failed = true;
    try {
      _active?.event('fail');
    } catch (_) {
      // 未通过路径检查时不尝试写入其他位置，也不输出用户配置或路径。
    }
  }
  exit(1);
}

bool _samePath(String a, String b) => a.toLowerCase() == b.toLowerCase();
String _join(String parent, String child) => '$parent\\$child';

/// 显式检查 Windows reparse 属性，包括 Dart 未归类为 Link 的标签。
class _LocalFiles {
  final _library = DynamicLibrary.open('kernel32.dll');
  late final _heap = _library.lookupFunction<Pointer<Void> Function(),
      Pointer<Void> Function()>('GetProcessHeap')();
  late final _allocate = _library.lookupFunction<
      Pointer<Void> Function(Pointer<Void>, Uint32, IntPtr),
      Pointer<Void> Function(Pointer<Void>, int, int)>('HeapAlloc');
  late final _free = _library.lookupFunction<
      Int32 Function(Pointer<Void>, Uint32, Pointer<Void>),
      int Function(Pointer<Void>, int, Pointer<Void>)>('HeapFree');
  late final _lastError = _library
      .lookupFunction<Uint32 Function(), int Function()>('GetLastError');
  late final _attributes = _library.lookupFunction<
      Uint32 Function(Pointer<Uint16>),
      int Function(Pointer<Uint16>)>('GetFileAttributesW');
  late final _drive = _library.lookupFunction<Uint32 Function(Pointer<Uint16>),
      int Function(Pointer<Uint16>)>('GetDriveTypeW');

  int _withPath(String path, int Function(Pointer<Uint16>) call) {
    final memory = _allocate(_heap, 8, (path.codeUnits.length + 1) * 2);
    if (memory == nullptr) throw StateError('allocation');
    try {
      final pointer = memory.cast<Uint16>();
      pointer.asTypedList(path.codeUnits.length + 1)
        ..setRange(0, path.codeUnits.length, path.codeUnits)
        ..[path.codeUnits.length] = 0;
      return call(pointer);
    } finally {
      _free(_heap, 0, memory);
    }
  }

  bool check(String path, {required bool directory, bool missing = false}) {
    if (!RegExp(r'^[A-Za-z]:\\').hasMatch(path) ||
        path.substring(2).contains(':') ||
        path.contains('\x00') ||
        path.split('\\').any((p) => p == '..' || p == '.')) {
      throw StateError('path');
    }
    if (_withPath(path.substring(0, 3), _drive) != 3) {
      throw StateError('drive');
    }
    var current = path;
    var first = true;
    var found = true;
    while (true) {
      var error = 0;
      final attributes = _withPath(current, (pointer) {
        final value = _attributes(pointer);
        error = _lastError();
        return value;
      });
      if (attributes == 0xffffffff) {
        if (!first || !missing || (error != 2 && error != 3)) {
          throw StateError('missing');
        }
        found = false;
      } else if (attributes & 0x400 != 0 ||
          (attributes & 0x10 != 0) != (first ? directory : true)) {
        throw StateError('reparse');
      }
      final parent = Directory(current).parent.path;
      if (_samePath(parent, current)) break;
      current = parent;
      first = false;
    }
    return found;
  }
}

class _Harness {
  _Harness(this.root, this.name, this.origin, this.files, this.previous,
      {required this.successor, required this.restored});
  final String root, name;
  final Uri origin;
  final _LocalFiles files;
  final List<({String event, int process, String tag})> previous;
  final bool successor, restored;
  String get folder => _join(root, name);
  String get downloads => _join(folder, 'downloads');
  String get events => _join(folder, 'events.txt');
  String get manifest => _join(root, 'configuration.json');
  late final void Function() verifyDisk;

  void event(String value) {
    files.check(events, directory: false, missing: true);
    File(events).writeAsStringSync('$value $pid $releaseTag\n',
        mode: FileMode.append, flush: true);
  }

  static Future<_Harness> open() async {
    if (!Platform.isWindows ||
        Abi.current() != Abi.windowsX64 ||
        !const {_old, _new}.contains(releaseTag) ||
        buildRef != (releaseTag == _old ? 'isolated401' : 'isolated402')) {
      throw StateError('build');
    }
    final root = Platform.environment['RELEASEDECK_E2E_ROOT'] ?? '';
    final name = Platform.environment['RELEASEDECK_E2E_CASE'] ?? '';
    final rawOrigin = Platform.environment['RELEASEDECK_E2E_ORIGIN'] ?? '';
    if (!const {'success', 'rollback', 'tamper', 'forgery', 'downgrade'}
            .contains(name) ||
        !RegExp(r'^http://127\.0\.0\.1:[1-9][0-9]{0,4}$').hasMatch(rawOrigin)) {
      throw StateError('environment');
    }
    final origin = Uri.parse(rawOrigin);
    if (origin.port > 65535) throw StateError('port');
    final local = await _knownFolder('{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}');
    if (local == null ||
        !RegExp(r'^ReleaseDeck-e2e-[0-9a-f]{32}$')
            .hasMatch(root.split('\\').last) ||
        !_samePath(Directory(root).parent.path, _join(local, 'Temp'))) {
      throw StateError('root');
    }
    final files = _LocalFiles();
    files.check(root, directory: true);
    final temp = _join(root, 'app-temp');
    files.check(temp, directory: true);
    if (!_samePath(
        Directory.systemTemp.path.replaceFirst(RegExp(r'\\+$'), ''), temp)) {
      throw StateError('temporary directory');
    }
    files.check(_join(root, 'harness.exe'), directory: false);
    final folder = _join(root, name);
    files.check(folder, directory: true);
    files.check(_join(folder, 'app'), directory: true);
    files.check(_join(folder, 'downloads'), directory: true);
    final expected = _join(folder, 'app\\ReleaseDeck.exe');
    files.check(expected, directory: false);
    files.check(_join(folder, 'app\\ReleaseDeckCore.exe'), directory: false);
    if (!_samePath(Platform.resolvedExecutable, expected)) {
      throw StateError('executable');
    }
    final events = _join(folder, 'events.txt');
    final previous = <({String event, int process, String tag})>[];
    if (files.check(events, directory: false, missing: true)) {
      if (File(events).lengthSync() > 16384) throw StateError('trace');
      for (final line
          in const LineSplitter().convert(File(events).readAsStringSync())) {
        final match = RegExp(
                r'^([A-Za-z]+) ([1-9][0-9]*) (v0\.1\.0-preview-(?:401|402))$')
            .firstMatch(line);
        if (match == null) throw StateError('trace');
        previous.add(
            (event: match[1]!, process: int.parse(match[2]!), tag: match[3]!));
      }
    }
    final before = previous.map((p) => p.event).join(' ');
    const successor = releaseTag == _new;
    final restored = releaseTag == _old && previous.isNotEmpty;
    const ready = 'start config detected downloaded confirmed';
    if (successor) {
      if (!const {'success', 'rollback'}.contains(name) || before != ready) {
        throw StateError('phase');
      }
    } else if (restored) {
      if (name != 'rollback' || before != '$ready start crash') {
        throw StateError('phase');
      }
    } else if (before.isNotEmpty) {
      throw StateError('phase');
    }
    for (var i = 0; i < previous.length; i++) {
      if (previous[i].process == pid ||
          previous[i].tag != (i < 5 ? _old : _new)) {
        throw StateError('trace identity');
      }
    }
    if (!successor &&
        !restored &&
        Directory(_join(folder, 'downloads')).listSync().isNotEmpty) {
      throw StateError('downloads not empty');
    }
    return _Harness(root, name, origin, files, previous,
        successor: successor, restored: restored);
  }

  Future<AcceptanceStore> configuration() async {
    final provider = PathProviderWindows();
    final roaming =
        await _knownFolder('{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}');
    if (roaming == null) throw StateError('profile');
    files.check(roaming, directory: true);
    final support = _join(roaming, 'dev.releasedeck\\ReleaseDeck');
    final fallback = _join(roaming, 'ReleaseDeck');
    final known = files.check(manifest, directory: false, missing: true);
    for (final path in [support, fallback]) {
      // 父 company 目录也可能还未创建，先逐级检查已存在的部分。
      final parent = Directory(path).parent;
      if (FileSystemEntity.typeSync(parent.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        files.check(parent.parent.path, directory: true);
        if (Directory(path).existsSync()) throw StateError('profile');
        continue;
      }
      if (files.check(path, directory: true, missing: true)) {
        final entries = Directory(path).listSync(followLinks: false);
        if (!known || path == fallback) {
          if (entries.isNotEmpty) throw StateError('existing profile');
        } else {
          for (final entry in entries) {
            files.check(entry.path, directory: false);
            if (!_samePath(
                entry.path, _join(support, 'shared_preferences.json'))) {
              throw StateError('unexpected profile');
            }
          }
        }
      }
    }
    if (!known && (name != 'success' || successor || restored)) {
      throw StateError('missing configuration');
    }
    final actualSupport = await provider.getApplicationSupportPath();
    if (actualSupport == null || !_samePath(actualSupport, support)) {
      throw StateError('profile namespace');
    }
    files.check(support, directory: true);
    final preferences = await SharedPreferences.getInstance();
    final store = AcceptanceStore(preferences);
    String deckJSON, preferencesJSON;
    if (!known) {
      if (preferences.getKeys().isNotEmpty) {
        throw StateError('existing preferences');
      }
      final fixture = createConfigurationFixture();
      final deck = fixture.deck;
      final options = fixture.preferences;
      deckJSON = jsonEncode(deck);
      preferencesJSON = jsonEncode(options.toJson());
      await store.save(deck);
      await store.savePreferences(options);
      File(manifest).createSync(exclusive: true);
      File(manifest).writeAsStringSync(
          jsonEncode({'deck': deckJSON, 'preferences': preferencesJSON}),
          flush: true);
    } else {
      if (File(manifest).lengthSync() > 65536) throw StateError('manifest');
      final record = jsonDecode(File(manifest).readAsStringSync());
      if (record is! Map<String, dynamic> ||
          record.length != 2 ||
          record['deck'] is! String ||
          record['preferences'] is! String) throw StateError('manifest');
      deckJSON = record['deck'] as String;
      preferencesJSON = record['preferences'] as String;
    }
    await preferences.reload();
    final disk = File(_join(support, 'shared_preferences.json'));
    verifyDisk = () {
      files.check(disk.path, directory: false);
      if (disk.lengthSync() > 65536) throw StateError('profile size');
      final persisted = jsonDecode(disk.readAsStringSync());
      if (persisted is! Map<String, dynamic> ||
          persisted.keys
              .toSet()
              .difference(_keys.map((k) => 'flutter.$k').toSet())
              .isNotEmpty ||
          persisted['flutter.releaseDeck.v1'] != deckJSON ||
          persisted['flutter.releaseDeck.preferences.v1'] != preferencesJSON ||
          persisted['flutter.releaseDeck.updateChecked'] !=
              preferences.getString('releaseDeck.updateChecked')) {
        throw StateError('configuration not persisted');
      }
    };
    verifyDisk();
    if (preferences.getKeys().difference(_keys).isNotEmpty ||
        preferences.getString('releaseDeck.v1') != deckJSON ||
        preferences.getString('releaseDeck.preferences.v1') !=
            preferencesJSON ||
        !matchesConfigurationSnapshot(
            deck: store.load(),
            preferences: store.preferences(),
            deckJSON: deckJSON,
            preferencesJSON: preferencesJSON)) {
      throw StateError('configuration changed');
    }
    configurationTarget(store.load(), store.preferences());
    event('config');
    return store;
  }
}

class _Picker extends FilePicker {
  _Picker(this.harness);
  final _Harness harness;
  @override
  Future<String?> getDirectoryPath(
      {String? dialogTitle,
      bool lockParentWindow = false,
      String? initialDirectory}) async {
    harness.files.check(harness.downloads, directory: true);
    if (Directory(harness.downloads).listSync().isNotEmpty) {
      throw StateError('download directory reused');
    }
    return harness.downloads;
  }
}

/// 只替换连接目的地址，响应和生产请求的路径、查询及校验逻辑保持原样。
class _LocalClient implements HttpClient {
  _LocalClient(this.origin) {
    _inner.findProxy = (_) => 'DIRECT';
  }
  final Uri origin;
  final HttpClient _inner = HttpClient();
  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;
  @override
  String? get userAgent => _inner.userAgent;
  @override
  set userAgent(String? value) => _inner.userAgent = value;
  @override
  Future<HttpClientRequest> getUrl(Uri url) {
    final list = url.host == 'api.github.com' &&
        url.path == '/repos/fz51/ReleaseDeck/releases' &&
        url.query == 'per_page=100';
    final asset = url.host == 'github.com' &&
        url.query.isEmpty &&
        RegExp(r'^/fz51/ReleaseDeck/releases/download/v0\.1\.0-preview-(?:400|402)/(?:SHA256SUMS|ReleaseDeck-windows-x64\.zip(?:\.sig)?)$')
            .hasMatch(url.path);
    if (url.scheme != 'https' ||
        url.port != 443 ||
        url.userInfo.isNotEmpty ||
        url.hasFragment ||
        !(list || asset)) throw StateError('unexpected request');
    return _inner.getUrl(
        origin.replace(path: url.path, query: url.hasQuery ? url.query : null));
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('unexpected HTTP operation');
}

Iterable<Element> _elements([Element? root]) sync* {
  final first = root ?? WidgetsBinding.instance.rootElement;
  if (first == null) return;
  final pending = <Element>[first];
  while (pending.isNotEmpty) {
    final current = pending.removeLast();
    if (!current.mounted) continue;
    yield current;
    current.visitChildren(pending.add);
  }
}

Future<T> _wait<T>(T? Function() probe,
    {Duration timeout = const Duration(seconds: 40)}) async {
  final until = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(until)) {
    final value = probe();
    if (value != null) return value;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  throw StateError('timeout');
}

// 与离线 widget 回归共享同一查找逻辑。展开的工作区把设置放在侧栏；
// 窄窗和收起工作区时，设置才是标题栏的图标按钮。
VoidCallback? settingsAction() {
  for (final element in _elements()) {
    final widget = element.widget;
    if (widget is IconButton &&
        widget.tooltip == '设置' &&
        widget.onPressed != null &&
        ModalRoute.of(element)?.isCurrent == true) {
      return widget.onPressed;
    }
    if (widget is InkWell &&
        widget.onTap != null &&
        _elements(element).any(
            (e) => e.widget is Text && (e.widget as Text).data == '设置与更新') &&
        ModalRoute.of(element)?.isCurrent == true) {
      return widget.onTap;
    }
  }
  return null;
}

Element? actionButton(String label) {
  for (final element in _elements()) {
    if (element.widget case FilledButton(onPressed: final callback)
        when callback != null && ModalRoute.of(element)?.isCurrent == true) {
      if (_elements(element)
          .any((e) => e.widget is Text && (e.widget as Text).data == label)) {
        return element;
      }
    }
  }
  return null;
}

Future<void> scrollToUpdates() async {
  for (var i = 0; i < 30; i++) {
    final panel = _elements().where((e) => e.widget is UpdatePanel).firstOrNull;
    if (panel != null) {
      await Scrollable.ensureVisible(panel, alignment: 0.9);
      await WidgetsBinding.instance.endOfFrame;
      return;
    }
    final scroll = _elements()
        .where((e) =>
            e is StatefulElement &&
            e.state is ScrollableState &&
            e.findAncestorWidgetOfExactType<SettingsPage>() != null)
        .firstOrNull;
    if (scroll == null) throw StateError('settings scroll');
    final position =
        ((scroll as StatefulElement).state as ScrollableState).position;
    position.jumpTo((position.pixels + position.viewportDimension * 0.7)
        .clamp(position.minScrollExtent, position.maxScrollExtent));
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }
  throw StateError('updates panel');
}

Future<void> _exercise(_Harness harness, AcceptanceStore store) async {
  final before = store.lastCheck;
  final autoDue = before == null ||
      DateTime.now().difference(before).inHours >= 24 ||
      before.isAfter(DateTime.now());
  FilePicker.platform = _Picker(harness);
  runApp(ReleaseDeck(
      store: store,
      initial: store.load(),
      checkOnLaunch: true,
      updates:
          ReleaseUpdates(clientFactory: () => _LocalClient(harness.origin))));
  await WidgetsBinding.instance.waitUntilFirstFrameRasterized
      .timeout(const Duration(seconds: 25));
  final summary = await _wait(() => _elements()
      .map((e) => e.widget)
      .whereType<WorkbenchSummary>()
      .firstOrNull);
  final deck = store.load();
  final expected = configurationTarget(deck, store.preferences());
  if (summary.target.destination != expected.destination ||
      summary.target.caption != expected.caption ||
      !summary.trusted ||
      summary.waiting != deck.receiptFor(expected)) {
    throw StateError('workbench configuration');
  }
  // 验证安装、切换及恢复后均能从主程序同目录调用真实 Go 后端。
  final plan = await ReleaseCore.instance.plan(const [
    [1],
    []
  ], const [
    7,
    5
  ]);
  if (plan.order.first != 1 || plan.order.last != 0 || plan.total != 12) {
    throw StateError('core');
  }
  if (harness.successor || harness.restored) {
    harness.event(harness.successor ? 'upgraded' : 'restored');
    if (harness.successor) {
      await Future<void>.delayed(const Duration(seconds: 6));
      if (!WidgetsBinding.instance.firstFrameRasterized) {
        throw StateError('window');
      }
    }
    harness.event('pass');
    exit(0);
  }
  final openSettings = await _wait(settingsAction);
  openSettings();
  final page = await _wait(() =>
      _elements().map((e) => e.widget).whereType<SettingsPage>().firstOrNull);
  final controller = page.updates;
  if (autoDue) {
    await _wait(() =>
        !controller.checking && controller.checkedAt != null ? true : null);
  } else {
    await controller.check();
  }
  if (controller.error != null) throw StateError('check');
  await store.waitForCheck(controller.checkedAt, controller.latestTag);
  harness.verifyDisk();
  if (harness.name == 'downgrade') {
    if (controller.latestTag != _older ||
        controller.available ||
        controller.canInstall ||
        controller.savedPath != null) {
      throw StateError('downgrade');
    }
    harness.event('downgradeRejected');
    harness.event('pass');
    exit(0);
  }
  if (!controller.available ||
      controller.latestTag != _new ||
      !controller.installerConfigured) {
    throw StateError('detection');
  }
  harness.event('detected');
  await scrollToUpdates();
  final download = await _wait(() => actionButton('选择目录并下载'));
  (download.widget as FilledButton).onPressed!();
  await _wait(
      () => !controller.downloading &&
              !controller.choosing &&
              (controller.savedPath != null || controller.error != null)
          ? true
          : null,
      timeout: const Duration(seconds: 70));
  if (harness.name == 'tamper') {
    if (controller.savedPath != null ||
        controller.canInstall ||
        controller.error?.contains('SHA-256') != true ||
        Directory(harness.downloads).listSync().isNotEmpty) {
      throw StateError('tamper');
    }
    harness.event('tamperRejected');
    harness.event('pass');
    exit(0);
  }
  final downloaded = _join(harness.downloads, _package);
  if (controller.error != null ||
      controller.savedPath == null ||
      !_samePath(controller.savedPath!, downloaded) ||
      !controller.canInstall) {
    throw StateError('download');
  }
  harness.files.check(downloaded, directory: false);
  harness.event('downloaded');
  await scrollToUpdates();
  final install = await _wait(() => actionButton('退出并安装'));
  (install.widget as FilledButton).onPressed!();
  final confirm = await _wait(() => actionButton('确认退出并安装'));
  harness.event('confirmed');
  (confirm.widget as FilledButton).onPressed!();
  // 正常安装会通过真实 WindowsInstaller/exitApplication 结束进程。
  // 不把平台回传的异步退出响应误判为失败，也不直接代替它调用 exit。
  await _wait(() => controller.error != null ? true : null,
      timeout: const Duration(seconds: 70));
  if (harness.name != 'forgery' ||
      controller.error?.contains('发布者签名无效') != true ||
      controller.installing) {
    throw StateError('signature');
  }
  harness.event('signatureRejected');
  harness.event('pass');
  exit(0);
}

Future<void> _run() async {
  final harness = await _Harness.open();
  _active = harness;
  harness.event('start');
  if (harness.successor && harness.name == 'rollback') {
    harness.event('crash');
    exit(74); // 故意在首帧之前失败，必须由真实更新助手恢复旧目录。
  }
  Timer(const Duration(seconds: 150), _fail);
  WidgetsFlutterBinding.ensureInitialized();
  final store = await harness.configuration();
  await _exercise(harness, store);
}

void main() {
  FlutterError.onError = (_) => _fail();
  PlatformDispatcher.instance.onError = (_, __) {
    _fail();
  };
  runZonedGuarded(_run, (_, __) => _fail());
}
