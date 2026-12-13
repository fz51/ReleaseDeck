import 'dart:async';
import 'dart:convert';

import 'ssh_endpoint.dart';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Only explicit directory bookmarks are persisted. Navigation and log data stay
/// in memory. A handle belongs to one verified endpoint, account and trust era.
class ServerBookmarkHandle {
  const ServerBookmarkHandle._(
      this.endpoint, this.scope, this.pin, this.revision, this.epoch);
  final String endpoint, scope, pin;
  final int revision, epoch;
}

class ServerBookmarkFailure implements Exception {
  const ServerBookmarkFailure(this.message);
  final String message;
}

bool serverBookmarkPath(String path) =>
    path.startsWith('/') &&
    path.length <= 4096 &&
    !RegExp(r'[\x00-\x1f\x7f-\x9f\\\u202a-\u202e\u2066-\u2069]')
        .hasMatch(path) &&
    (path == '/' ||
        path
            .substring(1)
            .split('/')
            .every((part) => part.isNotEmpty && part != '.' && part != '..'));

String _hash(String value) => sha256.convert(utf8.encode(value)).toString();

/// Serializes reload/check/write across every tab in this process. Revocation
/// increments a durable revision so old handles cannot resurrect saved paths.
class ServerBookmarkRepository {
  ServerBookmarkRepository(this.preferences);
  final SharedPreferences preferences;
  static const key = 'releaseDeck.serverBookmarks.v1';
  static Future<void>? _tail;

  // 只通知本进程当前订阅者失效的端点，null 代表全部撤权。无历史、无指纹。
  static final _revoked = StreamController<String?>.broadcast(sync: true);
  static Stream<String?> get revocations => _revoked.stream;

  static Future<T> _locked<T>(Future<T> Function() body) {
    final result = (_tail ?? Future<void>.value()).then((_) => body());
    late final Future<void> pending;
    void release() {
      if (identical(_tail, pending)) _tail = null;
    }

    pending = result.then<void>((_) => release(),
        onError: (Object _, StackTrace __) => release());
    _tail = pending;
    return result;
  }

  (Map, Map) _pinStores() {
    // These are separate trust namespaces; neither is allowed to override a
    // conflicting pin in the other. Never alter either namespace here.
    final localRaw = preferences.getString('releaseDeck.serverPins.v1');
    final deckRaw = preferences.getString('releaseDeck.v1');
    final local =
        localRaw == null ? <String, dynamic>{} : jsonDecode(localRaw) as Map;
    final deck =
        deckRaw == null ? <String, dynamic>{} : jsonDecode(deckRaw) as Map;
    final project = (deck['pins'] ?? <String, dynamic>{}) as Map;
    return (local, project);
  }

  String? _trusted(String endpoint) => _resolve(endpoint, _pinStores());

  String? _resolve(String endpoint, (Map, Map) pins) {
    final (local, project) = pins;
    final a = local[endpoint], b = project[endpoint];
    if ((a != null && (a is! String || a.isEmpty)) ||
        (b != null && (b is! String || b.isEmpty))) {
      throw const FormatException('Invalid trust');
    }
    if (a != null && b != null && a != b) return null;
    return (b ?? a) as String?;
  }

  Map<String, dynamic> _read() {
    final raw = preferences.getString(key);
    if (raw == null) {
      return {
        'schema': 1,
        'epoch': 0,
        'revisions': <String, dynamic>{},
        'rows': <String, dynamic>{}
      };
    }
    if (raw.length > 512 * 1024) {
      throw const FormatException('Too many bookmarks');
    }
    final value = jsonDecode(raw) as Map<String, dynamic>;
    if (value['schema'] != 1) throw const FormatException('Unknown bookmarks');
    value.putIfAbsent('epoch', () => 0);
    if (value['epoch'] is! int || value['epoch'] < 0) {
      throw const FormatException('Invalid epoch');
    }
    final revisions = value['revisions'] as Map<String, dynamic>;
    final rows = value['rows'] as Map<String, dynamic>;
    if (revisions.length > 2048 || rows.length > 512) {
      throw const FormatException('Too many bookmarks');
    }
    for (final entry in revisions.entries) {
      if (entry.key.isEmpty ||
          entry.key.length > 512 ||
          entry.value is! int ||
          entry.value < 0) throw const FormatException('Invalid revision');
    }
    for (final entry in rows.entries) {
      final row = entry.value as Map;
      final paths = row['paths'] as List;
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(entry.key) ||
          row['endpoint'] is! String ||
          row['endpoint'].isEmpty ||
          row['endpoint'].length > 512 ||
          row['pin'] is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(row['pin']) ||
          row['revision'] is! int ||
          row['revision'] < 0 ||
          paths.length > 50 ||
          paths.toSet().length != paths.length ||
          paths.any((path) => path is! String || !serverBookmarkPath(path))) {
        throw const FormatException('Invalid bookmarks');
      }
    }
    return value;
  }

  Future<void> _write(Map<String, dynamic> document) async {
    final encoded = jsonEncode(document);
    if (encoded.length > 512 * 1024) {
      throw const ServerBookmarkFailure('本机目录收藏记录过大，未修改记录；请先取消不再使用的收藏。');
    }
    if (!await preferences.setString(key, encoded)) {
      throw StateError('Bookmark write failed');
    }
  }

  bool _valid(ServerBookmarkHandle handle, Map<String, dynamic> document) =>
      document['epoch'] == handle.epoch &&
      (document['revisions'][handle.endpoint] ?? 0) == handle.revision &&
      _trusted(handle.endpoint) != null &&
      _hash(_trusted(handle.endpoint)!) == handle.pin;

  Future<T> _run<T>(Future<T> Function(Map<String, dynamic>) action) =>
      _locked(() async {
        try {
          await preferences.reload();
          return await action(_read());
        } on ServerBookmarkFailure {
          rethrow;
        } catch (_) {
          try {
            await preferences.reload();
          } catch (_) {/* Keep the original safe failure. */}
          throw const ServerBookmarkFailure('本机目录收藏无法读取或保存，已停止修改；未读取远端。');
        }
      });

  /// A read-only snapshot for displaying observations, never an SSH handle.
  /// Read both trust stores and the revocation log together once per operation.
  Future<Map<String, (String, int, int)>> projectObservations() =>
      _run((document) async {
        final pins = _pinStores();
        final values = <String, (String, int, int)>{};
        for (final key in pins.$2.keys.cast<String>()) {
          final pin = _resolve(key, pins);
          if (pin == null) continue;
          values[key] = (
            pin,
            document['epoch'] as int,
            (document['revisions'][key] ?? 0) as int
          );
        }
        return Map.unmodifiable(values);
      });

  /// Caller must supply the fingerprint accepted by the current SSH handshake.
  Future<ServerBookmarkHandle> bind(
          {required String host,
          required int port,
          required String user,
          required String fingerprint}) =>
      _run((document) async {
        if (host.isEmpty ||
            user.isEmpty ||
            fingerprint.isEmpty ||
            port < 1 ||
            port > 65535 ||
            host.length > 253 ||
            user.length > 64 ||
            fingerprint.length > 512) {
          throw const ServerBookmarkFailure('连接身份无效，目录收藏不可用。');
        }
        final endpoint = sshPinKey(host, port);
        if (_trusted(endpoint) != fingerprint) {
          throw const ServerBookmarkFailure('主机信任已变化，目录收藏已停用。请重新核验连接。');
        }
        final revision = (document['revisions'][endpoint] ?? 0) as int;
        final pin = _hash(fingerprint);
        // Include the exact endpoint and account; never reuse aliases or a different
        // username merely because the host key is identical.
        return ServerBookmarkHandle._(
            endpoint,
            _hash(jsonEncode([host, port, user, fingerprint])),
            pin,
            revision,
            document['epoch'] as int);
      });

  Future<List<String>> load(ServerBookmarkHandle handle) =>
      _run((document) async {
        if (!_valid(handle, document)) {
          throw const ServerBookmarkFailure('主机信任或收藏授权已变化，请重新核验连接。');
        }
        final row = document['rows'][handle.scope] as Map?;
        if (row == null ||
            row['endpoint'] != handle.endpoint ||
            row['revision'] != handle.revision ||
            row['pin'] != handle.pin) return [];
        return List<String>.from(row['paths'] as List);
      });

  Future<List<String>> set(
          ServerBookmarkHandle handle, String path, bool saved) =>
      _run((document) async {
        if (!serverBookmarkPath(path)) {
          throw const ServerBookmarkFailure('只可收藏不含控制字符或相对段的绝对目录。');
        }
        if (!_valid(handle, document)) {
          throw const ServerBookmarkFailure('主机信任或收藏授权已变化，未修改收藏。请重新核验连接。');
        }
        final rows = document['rows'] as Map<String, dynamic>;
        final previous = rows[handle.scope] as Map?;
        final paths = previous == null ||
                previous['endpoint'] != handle.endpoint ||
                previous['pin'] != handle.pin ||
                previous['revision'] != handle.revision
            ? <String>[]
            : List<String>.from(previous['paths'] as List);
        paths.remove(path);
        if (saved) paths.add(path);
        if (paths.length > 50) {
          throw const ServerBookmarkFailure('每个连接账号最多收藏 50 个目录，请先取消不再使用的收藏。');
        }
        if (paths.isEmpty) {
          rows.remove(handle.scope);
        } else {
          rows[handle.scope] = {
            'endpoint': handle.endpoint,
            'pin': handle.pin,
            'revision': handle.revision,
            'paths': paths
          };
        }
        if (rows.length > 512) {
          throw const ServerBookmarkFailure('本机目录收藏过多，请先清理不再使用的收藏。');
        }
        // Reload immediately before committing, retaining only this document's
        // serialized local edit. Same-process trust hooks share this lock.
        await preferences.reload();
        if (!_valid(handle, document)) {
          throw const ServerBookmarkFailure('主机信任已变化，未修改收藏。');
        }
        await _write(document);
        await preferences.reload();
        if (!_valid(handle, _read())) {
          throw const ServerBookmarkFailure('主机信任已变化，收藏保存结果需重新核对。');
        }
        return paths;
      });

  /// If a damaged previous project configuration hides the old endpoints,
  /// invalidate every existing handle before allowing configuration repair.
  Future<void> clearAll() => _run((document) async {
        document['epoch'] = (document['epoch'] as int) + 1;
        document['rows'] = <String, dynamic>{};
        document['revisions'] = <String, dynamic>{};
        await _write(document);
        _revoked.add(null);
      });

  /// Call before changing either trust namespace. Failure must stop that change.
  /// All accounts at this SSH endpoint are revoked; unrelated endpoints remain.
  Future<void> clearEndpoint(String endpoint) => _run((document) async {
        if (endpoint.isEmpty || endpoint.length > 512) {
          throw const ServerBookmarkFailure('主机端点无效，未清理收藏。');
        }
        final rows = document['rows'] as Map<String, dynamic>;
        rows.removeWhere((_, value) => (value as Map)['endpoint'] == endpoint);
        final revisions = document['revisions'] as Map<String, dynamic>;
        revisions[endpoint] = ((revisions[endpoint] ?? 0) as int) + 1;
        if (revisions.length > 2048) {
          throw const ServerBookmarkFailure('本机信任撤销记录过多，未修改信任。');
        }
        await _write(document);
        _revoked.add(endpoint);
      });
}

/// Browser-style history is memory-only and commits only successful reads.
class ServerDirectoryHistory {
  final _paths = <String>[];
  int _index = -1;
  String? get back => _index > 0 ? _paths[_index - 1] : null;
  String? get forward =>
      _index >= 0 && _index + 1 < _paths.length ? _paths[_index + 1] : null;
  void clear() {
    _paths.clear();
    _index = -1;
  }

  void visit(String path, {int direction = 0}) {
    if (direction != 0 &&
        _index + direction >= 0 &&
        _index + direction < _paths.length &&
        _paths[_index + direction] == path) {
      _index += direction;
      return;
    }
    if (_index >= 0 && _paths[_index] == path) return;
    if (_index + 1 < _paths.length) {
      _paths.removeRange(_index + 1, _paths.length);
    }
    _paths.add(path);
    if (_paths.length > 100) _paths.removeAt(0);
    _index = _paths.length - 1;
  }
}
