import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:dartssh2/dartssh2.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'auth.dart';
import 'deck.dart';
import 'transport.dart';
import 'server_files.dart';
import 'server_entries.dart';
import 'server_permissions.dart';
import 'server_bookmarks.dart';
import 'server_logs.dart';
import 'server_preview.dart';
import 'server_draft.dart';
import 'server_checksum.dart';
import 'server_overview.dart';
import 'server_target.dart' show serverTargetRootAllowed;
import 'terminal_channel.dart';

part 'server_catalog.dart';
part 'server_ssh_worker.dart';
part 'server_sftp_bridge.dart';

/// 独立服务器连接定义，不保存口令、私钥、命令、目录浏览或日志内容。
class ServerHost {
  final String id, name, host, user;
  final int port;
  const ServerHost(
      {required this.id,
      required this.name,
      required this.host,
      required this.user,
      this.port = 22});
  Service get service =>
      Service(name: name, host: host, user: user, root: '', port: port);
  String? get error {
    if (labelError(name, const []) != null) return '请输入有效的主机名称';
    final dns = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
    if (host.isEmpty ||
        host.length > 253 ||
        (InternetAddress.tryParse(host) == null &&
            (RegExp(r'^[\d.]+$').hasMatch(host) ||
                !host.split('.').every(dns.hasMatch)))) {
      return '请输入 IP 地址或域名，不含协议和端口';
    }
    if (!RegExp(r'^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,63}$').hasMatch(user)) {
      return '请输入 SSH 用户名';
    }
    if (port < 1 || port > 65535) return '端口需在 1–65535 之间';
    return null;
  }

  Json toJson() =>
      {'id': id, 'name': name, 'host': host, 'user': user, 'port': port};
  factory ServerHost.fromJson(Json value) {
    final host = ServerHost(
        id: value['id'],
        name: value['name'],
        host: value['host'],
        user: value['user'],
        port: value['port']);
    if (host.error != null || !RegExp(r'^[a-f0-9]{32,64}$').hasMatch(host.id)) {
      throw const FormatException('服务器配置无效');
    }
    return host;
  }
}

class ServerRepository {
  ServerRepository(this.preferences);
  final SharedPreferences preferences;
  static final _definitions = StreamController<void>.broadcast(sync: true);
  static Stream<void> get definitionChanges => _definitions.stream;
  static const hostKey = 'releaseDeck.servers.v1';
  static const pinKey = 'releaseDeck.serverPins.v1';
  List<ServerHost> load() {
    final raw = preferences.getString(hostKey);
    if (raw == null) return [];
    final rows = jsonDecode(raw) as List;
    final hosts = rows.map((row) => ServerHost.fromJson(row as Json)).toList();
    if (hosts.map((h) => h.id).toSet().length != hosts.length) {
      throw const FormatException('服务器标识重复');
    }
    return hosts;
  }

  Map<String, String> get pins {
    final raw = preferences.getString(pinKey);
    return raw == null ? {} : Map<String, String>.from(jsonDecode(raw) as Map);
  }

  Future<void> save(List<ServerHost> hosts) {
    final ids = <String>{}, names = <String>{}, endpoints = <String>{};
    for (final host in hosts) {
      ServerHost.fromJson(host.toJson());
      if (!ids.add(host.id) ||
          !names.add(host.name.toLowerCase()) ||
          !endpoints.add(host.service.endpoint)) {
        throw const FormatException('主机定义重复');
      }
    }
    final encoded = jsonEncode(hosts);
    if (!preferences.containsKey(ServerCatalog.key)) {
      return _write(hostKey, encoded);
    }
    final kept = {for (final h in hosts) (h.id, h.service.endpoint)};
    final retired =
        load().where((h) => !kept.contains((h.id, h.service.endpoint)));
    return _replaceHosts(encoded, retired);
  }

  Future<void> _replaceHosts(
      String encoded, Iterable<ServerHost> retired) async {
    await ServerCatalog.retire(this, retired);
    await _write(hostKey, encoded);
  }

  Future<void> forget(String endpoint) async {
    await ServerBookmarkRepository(preferences).clearEndpoint(endpoint);
    await ServerCatalog.changeTrust(this, endpoint);
    final next = {...pins}..remove(endpoint);
    return _write(pinKey, jsonEncode(next));
  }

  Future<void> trust(String endpoint, String fingerprint,
      {bool Function()? stillCurrent}) async {
    if (pins[endpoint] != fingerprint) {
      await ServerBookmarkRepository(preferences).clearEndpoint(endpoint);
      await ServerCatalog.changeTrust(this, endpoint,
          firstPin: pins[endpoint] == null ? fingerprint : null);
    }
    // 清理收藏与置顶会异步让出执行权，不能让先前的确认覆盖此时已变化的信任。
    if (stillCurrent != null && !stillCurrent()) {
      throw const TransportFailure('授权或主机身份已变化，未保存指纹。');
    }
    await _write(pinKey, jsonEncode({...pins, endpoint: fingerprint}));
  }

  Future<void> _write(String key, String value) async {
    try {
      if (!await preferences.setString(key, value)) throw StateError('保存失败');
      if (key == hostKey) _definitions.add(null);
    } catch (_) {
      await preferences.reload();
      rethrow;
    }
  }
}

class ServerFile {
  final String name, path;
  final bool directory, link;
  final int size;
  final bool regular;
  final int? modified, mode, uid, gid;
  const ServerFile(
      {required this.name,
      required this.path,
      this.directory = false,
      this.link = false,
      this.size = 0,
      this.regular = true,
      this.modified,
      this.mode,
      this.uid,
      this.gid});
  ServerEntrySnapshot get snapshot => downloadSnapshot(null);
  ServerEntrySnapshot downloadSnapshot(String? sha256) => ServerEntrySnapshot(
      sha256: sha256,
      path: path,
      directory: directory,
      size: directory ? null : size,
      modified: modified,
      uid: uid,
      gid: gid,
      mode: mode);
}

class ServerDirectory {
  final String path;
  final List<ServerFile> files;
  const ServerDirectory(this.path, this.files);
}

/// 只读取当前登录和当前列表对象已核验的摘要，不启动新的远程操作。
abstract interface class ServerDownloadHistory {
  String? observedSha256(ServerFile file);
}

/// 已授权 SFTP 会话上独立核对项目部署目录，不把配置路径当作普通浏览输入。
abstract interface class ServerTargetSession {
  Future<ServerDirectory> listTarget(String root,
      {required bool Function() isCurrent});
}

/// 基础会话接口。文件传输通过独立的 ServerFileSession 能力显式调用。
abstract class ServerSession {
  Stream<String> get output;
  Future<void> get done;
  Future<ServerDirectory> list(String path);
  Future<String> read(String path);
  void send(String line);
  void interrupt();
  void close();
}

/// 同一已认证连接上实际协商成功的通道。旧会话仍支持逐行输入和只读浏览。
abstract interface class ServerCapabilities {
  bool get terminalAvailable;
  bool get sftpAvailable;
}

bool serverHasTerminal(ServerSession session) =>
    session is! ServerCapabilities ||
    (session as ServerCapabilities).terminalAvailable;

bool serverHasSftp(ServerSession session) =>
    session is! ServerCapabilities ||
    (session as ServerCapabilities).sftpAvailable;

class ServerCancellation {
  bool cancelled = false;
  void Function()? _close;
  void cancel() {
    if (cancelled) return;
    cancelled = true;
    _close?.call();
  }
}

// 对端强行断线时某一通道写 EOF 会抛错。不得让它跳过其他资源释放或会话完成信号。
void _shutdown(void Function() operation) {
  try {
    operation();
  } catch (_) {
    // 只在关闭通道时忽略底层已经断开的异常，业务操作结果由调用方核对。
  }
}

class ServerTransport {
  const ServerTransport();
  Future<ServerSession> open(ServerHost host, Auth auth,
      Future<bool> Function(String fingerprint) verify,
      {ServerCancellation? cancellation}) {
    if (cancellation?.cancelled == true) return Future.error(_cancelled);
    final error = host.error;
    if (error != null) return Future.error(TransportFailure(error));
    return _SshPeer(verify, cancellation).open(host, auth);
  }
}

// dartssh2 的 sftp() 在子系统确认前就返回。只有收到版本握手才可显示文件入口；
// 对端拒绝子系统时握手可能一直没有结果，限定等待并放弃这个通道。
Future<SftpClient?> _openSftp(SSHClient client) async {
  SftpClient? candidate;
  try {
    candidate = await client.sftp().timeout(const Duration(seconds: 15));
    await candidate.handshake.timeout(const Duration(seconds: 5));
    return candidate;
  } on TimeoutException {
    if (candidate == null) rethrow;
    _shutdown(candidate.close);
    return null;
  } on SSHChannelOpenError {
    return null;
  } on SSHChannelRequestError {
    return null;
  }
}

Future<SSHSession?> _openTerminal(SSHClient client) async {
  try {
    return await client
        .shell(
            pty: const SSHPtyConfig(
                type: 'xterm-256color', width: 120, height: 36))
        .timeout(const Duration(seconds: 15));
  } on SSHChannelOpenError {
    return null;
  } on SSHChannelRequestError {
    return null;
  }
}

abstract class _SshServerSession implements ServerSession, ServerCapabilities {
  _SshServerSession(this.client, this._terminal);
  final _SshPeer client;
  bool _terminal;

  @override
  bool get terminalAvailable => !_closed && !client.isClosed && _terminal;
  @override
  bool get sftpAvailable => false;

  // An account restricted to SFTP can accept a PTY and immediately close it.
  void _endTerminal() {
    if (_closed || !_terminal) return;
    _terminal = false;
    if (!sftpAvailable) return close();
    unawaited(_output.close());
  }

  late final _output = StreamController<String>(
    onListen: _resume,
    onResume: _resume,
    onCancel: _discard,
  );
  final _done = Completer<void>();
  final _held = <int>{};
  int _queued = 0;
  bool _closed = false, _discardOutput = false;

  @override
  Stream<String> get output => _output.stream;
  @override
  Future<void> get done => _done.future;

  void _append(int stream, String value) {
    if (!terminalAvailable) return;
    if (!_discardOutput) _output.add(value);
    // A greeting or a short final line must not block a session whose owner
    // only wants SFTP. Limit pre-listen and paused output, then hold credit.
    if (!_discardOutput && (!_output.hasListener || _output.isPaused)) {
      _queued += value.length;
    }
    if (_queued >= 65536 && !_discardOutput) {
      _held.add(stream);
    } else {
      client._send((_Signal.consumed, stream));
    }
  }

  void _resume() {
    _queued = 0;
    if (terminalAvailable) {
      for (final stream in _held) {
        client._send((_Signal.consumed, stream));
      }
    }
    _held.clear();
  }

  void _discard() {
    _discardOutput = true;
    _resume();
  }

  void _write(String text) {
    if (!terminalAvailable) throw const TransportFailure('当前会话没有可用终端。');
    client._send((_Signal.write, text));
  }

  @override
  void send(String line) {
    if (_closed) throw const TransportFailure('会话已断开。');
    if (line.length > 16384 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(line)) {
      throw const TransportFailure('请逐行输入，单行最多 16384 个字符。');
    }
    _write('$line\n');
  }

  @override
  void interrupt() {
    if (!_closed) _write('\x03');
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _held.clear();
    client.close();
    unawaited(_output.close());
    _done.complete();
  }
}

mixin _InteractiveTerminal on _SshServerSession implements TerminalChannel {
  @override
  void input(String data) {
    if (_closed || !safeTerminalInput(data)) {
      throw const TransportFailure('终端已断开或输入包含多个命令。');
    }
    _write(data);
  }

  @override
  void resize(int columns, int rows, int pixelsWide, int pixelsHigh) {
    if (!terminalAvailable ||
        columns < 1 ||
        rows < 1 ||
        pixelsWide < 0 ||
        pixelsHigh < 0) return;
    client._send((_Signal.resize, columns, rows, pixelsWide, pixelsHigh));
  }
}

class _TerminalOnly extends _SshServerSession with _InteractiveTerminal {
  _TerminalOnly(_SshPeer client) : super(client, true);

  @override
  Future<ServerDirectory> list(String path) async =>
      throw const TransportFailure('当前会话没有可用的 SFTP 文件通道。');
  @override
  Future<String> read(String path) async =>
      throw const TransportFailure('当前会话没有可用的 SFTP 文件通道。');
}

class _FilesAndTerminal extends _FileSession with _InteractiveTerminal {
  _FilesAndTerminal(_SshPeer client, SftpClient sftp)
      : super(client, sftp, true);
}

class _FilesOnly extends _FileSession {
  _FilesOnly(_SshPeer client, SftpClient sftp) : super(client, sftp, false);
}

abstract class _FileSession extends _SshServerSession
    implements
        ServerFileSession,
        ServerUploadSession,
        ServerEntrySession,
        ServerPermissionSession,
        ServerLogSession,
        ServerOverviewSession,
        ServerChecksumSession,
        ServerDownloadHistory,
        ServerTargetSession,
        ServerDraftSession,
        ServerPreviewSession {
  _FileSession(_SshPeer client, this.sftp, bool shell) : super(client, shell);
  final SftpClient sftp;
  @override
  bool get sftpAvailable => !_closed && !client.isClosed;

  @override
  void close() {
    if (_closed) return;
    _listing++;
    _listed.clear();
    // The peer shuts down both channels together.
    super.close();
  }

  @override
  Future<ServerOverview> readOverview({required bool Function() isCurrent}) =>
      SftpServerOverview(sftp)
          .readOverview(isCurrent: () => sftpAvailable && isCurrent());

  late final _preview = SftpServerPreview(sftp, isActive: () => sftpAvailable);
  final _listed = Set<ServerFile>.identity();
  int _listing = 0;

  @override
  Future<String> preview(ServerFile file, {bool Function()? isCurrent}) async {
    final listing = _listing;
    if (!_listed.contains(file)) {
      throw const ServerPreviewFailure('当前目录未列出此文件，请刷新目录后重新选择。');
    }
    return _preview.preview(file,
        isCurrent: () =>
            listing == _listing &&
            _listed.contains(file) &&
            (isCurrent?.call() ?? true));
  }

  // The ticket is scoped to this session and the exact current listing.
  // A weak key avoids retaining editor text after the dialog has closed.
  final _drafts = Expando<int>();

  @override
  Future<ServerDraft> openDraft(ServerFile file,
      {required bool Function() isCurrent}) async {
    final listing = _listing;
    bool active() =>
        sftpAvailable &&
        listing == _listing &&
        _listed.contains(file) &&
        isCurrent();
    if (!active() || !canDraft(file)) {
      throw const ServerPreviewFailure('不支持编辑此文件，或当前列表已变化。');
    }
    final display = await preview(file, isCurrent: active);
    final observed = _preview.observedSha256(file);
    if (!active() || observed == null) {
      throw const ServerPreviewFailure('原文件状态无法核实，请刷新后重新选择。');
    }
    final draft = ServerDraft.verified(file, display, observed);
    _drafts[draft] = listing;
    return draft;
  }

  @override
  Future<ServerTransferResult> saveDraft(
      ServerDraft draft, String name, String text,
      {required bool Function() isCurrent,
      required Future<void> Function() checkIdentity}) async {
    const stale = ServerEntryFailure('文件、会话或授权已变化，请刷新目录后重新核对。');
    final file = draft.file;
    final listing = _listing;
    var revoked = false;
    bool active() =>
        !revoked &&
        sftpAvailable &&
        _listing == listing &&
        _listed.contains(file) &&
        isCurrent();
    if (_drafts[draft] != listing || !active()) throw stale;
    final bytes = draft.checkedBytes(name, text);
    _drafts[draft] = null;
    Future<void> authorize() async {
      try {
        if (!active()) throw stale;
        await checkIdentity();
        if (!active()) throw stale;
      } catch (_) {
        revoked = true;
        throw stale;
      }
    }

    Future<void> verify() async {
      await authorize();
      final display = await preview(file, isCurrent: active);
      if (display != draft.text ||
          _preview.observedSha256(file) != draft.sha256) {
        throw stale;
      }
      await authorize();
    }

    try {
      return await _files.writeDraft(file, name, bytes,
          isCurrent: active, recheckSource: verify);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  late final _checksum =
      SftpServerChecksum(sftp, isActive: () => sftpAvailable);

  @override
  String? observedSha256(ServerFile file) {
    if (!sftpAvailable || !_listed.contains(file)) {
      throw const ServerTransferFailure('远端文件列表已变化，请重新选择。');
    }
    return _checksum.observed(file);
  }

  @override
  Future<String> checksum(ServerFile file,
      {required bool Function() isCurrent,
      required ServerTransferCancel cancel,
      ServerTransferProgress? onProgress}) async {
    if (cancel.cancelled) throw const ServerChecksumFailure.cancelled();
    final listing = _listing;
    if (!_listed.contains(file)) throw const ServerChecksumFailure.changed();
    return _checksum.checksum(file,
        isCurrent: () =>
            listing == _listing && _listed.contains(file) && isCurrent(),
        cancel: cancel,
        onProgress: onProgress);
  }

  // 权限变更只接收当前连接亲自列出的唯一条目。不能用路径相同的旧快照
  // 或另一个通道的数据打开文件。发出变更后必须重读，不能复用旧权限。
  bool _editingMode = false;
  @override
  Future<ServerEntryResult> restrictPermissions(ServerFile file, int mode,
      {required bool Function() isCurrent}) async {
    final listing = _listing;
    bool active() =>
        sftpAvailable && listing == _listing && _listed.contains(file);
    if (_editingMode || !active()) {
      throw const ServerEntryFailure('正在修改权限或原目录已变化，请先刷新核对。');
    }
    _editingMode = true;
    try {
      final result = await _files.restrictPermissions(file, mode,
          isCurrent: () => active() && isCurrent() && active());
      _listed.remove(file);
      return result;
    } on ServerEntryFailure catch (failure) {
      if (failure.uncertain) _listed.remove(file);
      rethrow;
    } finally {
      _editingMode = false;
    }
  }

  late final _logs =
      SftpServerLogs(sftp, isActive: () => !_closed && !client.isClosed);
  @override
  Future<ServerLogRead> readLog(String path, {ServerLogCursor? cursor}) async {
    if (!serverLogPathAllowed(path)) {
      throw const TransportFailure(serverLogPathHint);
    }
    return _logs.readLog(path, cursor: cursor);
  }

  late final _files =
      SftpServerFiles(sftp, isActive: () => !_closed && !client.isClosed);
  @override
  Future<ServerEntryResult> createDirectory(String parent, String name) =>
      _files.createDirectory(parent, name);
  @override
  Future<ServerEntryResult> renameEntry(
          ServerEntrySnapshot source, String name) =>
      _files.renameEntry(source, name);
  @override
  Future<ServerEntrySnapshot> inspectUploadDirectory(
          String directory, List<String> names,
          {required ServerTransferCancel cancel}) =>
      _files.inspectUploadDirectory(directory, names, cancel: cancel);
  @override
  Future<ServerTransferResult> uploadVerified(
          ServerUploadSource source, ServerEntrySnapshot directory,
          {required ServerTransferCancel cancel,
          ServerTransferProgress? onProgress}) =>
      _files.uploadVerified(source, directory,
          cancel: cancel, onProgress: onProgress);

  @override
  Future<ServerTransferResult> upload(File local, String destination,
          {required ServerTransferCancel cancel,
          ServerTransferProgress? onProgress}) =>
      _files.upload(local, destination, cancel: cancel, onProgress: onProgress);
  @override
  Future<ServerTransferResult> download(String source, File destination,
          {required ServerTransferCancel cancel,
          ServerEntrySnapshot? expected,
          ServerTransferProgress? onProgress}) =>
      _files.download(source, destination,
          cancel: cancel, expected: expected, onProgress: onProgress);
  static const _wait = Duration(seconds: 15);
  void _checkPath(String path) {
    if (_closed) throw const TransportFailure('会话已断开。');
    if (path.isEmpty ||
        path.length > 4096 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(path)) {
      throw const TransportFailure('远端路径无效。');
    }
  }

  @override
  Future<ServerDirectory> list(String path) => _list(path);

  @override
  Future<ServerDirectory> listTarget(String root,
          {required bool Function() isCurrent}) =>
      _list(root, targetCurrent: isCurrent);

  Future<ServerDirectory> _list(String path,
      {bool Function()? targetCurrent}) async {
    _checkPath(path);
    if (_editingMode) throw const TransportFailure('正在核对权限变更，请等待完成后再刷新。');
    if (targetCurrent != null && !serverTargetRootAllowed(path)) {
      throw const TransportFailure('项目部署目录无效，请核对配置。');
    }
    var generation = _listing;
    bool active() => sftpAvailable && generation == _listing;
    void check() {
      // 回调也可能关闭当前会话或同步发起另一次浏览，回调后再核对代次。
      if (!active() ||
          (targetCurrent != null && (!targetCurrent() || !active()))) {
        throw const TransportFailure('连接、授权或当前目录已变化，请重新选择。');
      }
    }

    Future<T> io<T>(Future<T> Function() operation) async {
      check();
      final value = await operation().timeout(_wait);
      check();
      return value;
    }

    // SFTP v3 不能相对目录句柄逐级打开。读取前后都从已配置的原路径
    // 重新核对，绝不先用 realpath 将可能含链接的路径改成其他目标。
    const changed = TransportFailure('项目目录包含链接、不是目录或已变化，请核对后重试。');
    Future<(String, int?, int?, int?, int?)> targetSnapshot(
        [String? expected]) async {
      var absolute = path;
      if (path.startsWith('~/')) {
        final home = await io(() => sftp.absolute('.'));
        if (!home.startsWith('/')) throw changed;
        absolute = (home == '/' ? '' : home) + path.substring(1);
        if (!serverTargetRootAllowed(absolute)) throw changed;
      }
      if (expected != null && expected != absolute) throw changed;
      var prefix = '';
      SftpFileAttrs? directory;
      for (final part in absolute.substring(1).split('/')) {
        prefix += '/$part';
        final attr = await io(() => sftp.stat(prefix, followLink: false));
        if (!attr.isDirectory || attr.isSymbolicLink) throw changed;
        directory = attr;
      }
      if (directory == null ||
          await io(() => sftp.absolute(absolute)) != absolute) {
        throw changed;
      }
      return (
        absolute,
        directory.mode?.value,
        directory.userID,
        directory.groupID,
        directory.modifyTime
      );
    }

    try {
      check();
      generation = ++_listing;
      _listed.clear();
      final target = targetCurrent == null ? null : await targetSnapshot();
      final absolute = target == null
          ? await io<String>(() => sftp.absolute(path))
          : target.$1;
      check();
      final files = <ServerFile>[];
      await for (final chunk in sftp.readdir(absolute).timeout(_wait)) {
        check();
        for (final entry in chunk) {
          if (entry.filename == '.' || entry.filename == '..') continue;
          if (entry.filename.contains('/') ||
              RegExp(r'[\x00-\x1f\x7f]').hasMatch(entry.filename)) continue;
          files.add(ServerFile(
              name: entry.filename,
              path: '${absolute == '/' ? '' : absolute}/${entry.filename}',
              directory: entry.attr.isDirectory,
              link: entry.attr.isSymbolicLink,
              regular: entry.attr.isFile,
              modified: entry.attr.modifyTime,
              mode: entry.attr.mode?.value,
              uid: entry.attr.userID,
              gid: entry.attr.groupID,
              size: entry.attr.size ?? -1));
          if (files.length > 2000) {
            close();
            throw const TransportFailure('目录超过 2000 项，已断开以释放资源。请重新连接并指定较小目录。');
          }
        }
      }
      files.sort((a, b) => a.directory != b.directory
          ? a.directory
              ? -1
              : 1
          : a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      check();
      if (target != null && await targetSnapshot(absolute) != target) {
        throw changed;
      }
      final unique = <String, ServerFile?>{};
      for (final file in files) {
        unique[file.path] = unique.containsKey(file.path) ? null : file;
      }
      // 快照与“已重新核对目录”必须一起生效，过期列表不能解除其他操作的限制。
      check();
      _listed.addAll(unique.values.whereType<ServerFile>());
      _files.reviewedDirectory(absolute);
      return ServerDirectory(absolute, files);
    } on TransportFailure {
      rethrow;
    } catch (_) {
      throw const TransportFailure('无法读取远端目录，请核实路径、权限和连接。');
    }
  }

  @override
  Future<String> read(String path) async {
    _checkPath(path);
    if (!serverLogPathAllowed(path)) {
      throw const TransportFailure(serverLogPathHint);
    }
    SftpFile? file;
    try {
      if (await sftp.absolute(path).timeout(_wait) != path) {
        throw const TransportFailure('不能通过链接或路径别名读取日志。');
      }
      final attrs = await sftp.stat(path, followLink: false).timeout(_wait);
      if (!attrs.isFile || attrs.isSymbolicLink) {
        throw const TransportFailure('仅支持读取普通文件，不能读取目录、链接或设备。');
      }
      file = await sftp.open(path, mode: SftpFileOpenMode.read).timeout(_wait);
      final meta = await file.stat().timeout(_wait);
      if (!meta.isFile || meta.size == null) {
        throw const TransportFailure('无法确认文件类型或大小。');
      }
      // 多读一个字节确定窗口的第一个字符是否恰好在行首。
      // 不把截断的凭据字段值当成普通文本交给日志显示层。
      final length = meta.size! <= 65536 ? meta.size! : 65537;
      if (length == 0) return '';
      final bytes = await file
          .readBytes(length: length, offset: meta.size! - length)
          .timeout(_wait);
      if (length > 65536) {
        final newline = bytes.indexOf(10);
        if (newline < 0) return '最后一行超过 64 KiB，已隐藏不完整内容。';
        return utf8.decode(bytes.sublist(newline + 1), allowMalformed: true);
      }
      return utf8.decode(bytes, allowMalformed: true);
    } on TransportFailure {
      rethrow;
    } catch (_) {
      throw const TransportFailure('无法读取文件，请核实路径、权限和连接。');
    } finally {
      try {
        await file?.close().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
  }
}

/// 文本终端不执行控制序列，显示内容只在当前页面内存中存在。
String serverDisplayText(String value) => value
    .replaceAll(RegExp(r'\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)'), '')
    .replaceAll(RegExp(r'\x1b\[[0-?]*[ -/]*[@-~]'), '')
    .replaceAll('\r\n', '\n')
    .replaceAll('\r', '\n')
    .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'), '');
