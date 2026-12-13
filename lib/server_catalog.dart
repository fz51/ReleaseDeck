part of 'server_connection.dart';

String _digest(List<String> fields) =>
    crypto.sha256.convert(utf8.encode(jsonEncode(fields))).toString();

/// 只保存名称以外的稳定身份摘要。改名不改变置顶，登录账号和来源不同则不共享。
class CatalogHost {
  final ServerHost host;
  final String binding, _trust;
  final List<String> sources = [];
  CatalogHost._(this.host, this.binding, this._trust);

  String get visit => _digest([binding, _trust]);
  bool matches(List<String> terms) {
    final searchable =
        [host.name, host.service.endpoint, ...sources].join(' ').toLowerCase();
    return terms.every(searchable.contains);
  }
}

class ServerCatalog {
  static const key = 'releaseDeck.serverCatalog.v1';
  final ServerRepository _repository;
  final DeckStore _store;
  final List<CatalogHost> hosts;
  final Map<String, String> _favorites;
  ServerCatalog._(this._repository, this._store, this.hosts, this._favorites);

  static String _saved(ServerHost host) =>
      _digest(['saved', host.id, host.service.endpoint]);

  static Map<String, String> _read(ServerRepository repository) {
    final raw = repository.preferences.getString(key);
    if (raw == null) return {};
    final value = jsonDecode(raw);
    final valid = RegExp(r'^[a-f0-9]{64}$');
    if (value is! Json ||
        value.length != 2 ||
        value['schema'] != 1 ||
        value['pinned'] is! Json) {
      throw const FormatException('置顶记录无效');
    }
    final pins = Map<String, String>.from(value['pinned']);
    if (pins.entries.any((e) =>
        !valid.hasMatch(e.key) ||
        e.value.isNotEmpty && !valid.hasMatch(e.value))) {
      throw const FormatException('置顶记录无效');
    }
    return pins;
  }

  static Future<void> _write(
          ServerRepository repository, Map<String, String> pins) =>
      repository._write(key, jsonEncode({'schema': 1, 'pinned': pins}));

  // 删除及更换端点前撤销旧定义。保留无法识别的旧记录，且不阻碍撤销主机信任。
  static Future<void> retire(
      ServerRepository repository, Iterable<ServerHost> hosts) async {
    if (!repository.preferences.containsKey(key)) return;
    Map<String, String> pins;
    try {
      pins = _read(repository);
    } catch (_) {
      return;
    }
    final count = pins.length;
    for (final host in hosts) {
      pins.remove(_saved(host));
    }
    if (pins.length != count) await _write(repository, pins);
  }

  // 首次手动核实主机后把现有置顶绑定至该指纹。移除或更换信任时，
  // 同一主机所有账号（含从项目读取的账号）的置顶都失效。
  static Future<void> changeTrust(ServerRepository repository, String endpoint,
      {String? firstPin}) async {
    if (!repository.preferences.containsKey(key)) return;
    ServerCatalog catalog;
    try {
      catalog = ServerCatalog(repository, DeckStore(repository.preferences));
    } catch (_) {
      return;
    }
    var changed = false;
    for (final item in catalog.hosts) {
      if (item.host.service.pinKey != endpoint || !catalog.pinned(item)) {
        continue;
      }
      if (firstPin != null && item._trust.isEmpty) {
        catalog._favorites[item.binding] = _digest([firstPin]);
      } else {
        catalog._favorites.remove(item.binding);
      }
      changed = true;
    }
    if (changed) await _write(repository, catalog._favorites);
  }

  factory ServerCatalog(ServerRepository repository, DeckStore store) {
    final deck = store.load();
    final local = repository.pins;
    final hosts = <String, CatalogHost>{};
    String trust(Service service) {
      final k = service.pinKey;
      final a = local[k], b = deck.pins[k];
      if (a == null && b == null) return '';
      return _digest(a != null && b != null && a != b ? [a, b] : [a ?? b!]);
    }

    for (final host in repository.load()) {
      final service = host.service;
      hosts[service.endpoint] =
          CatalogHost._(host, _saved(host), trust(service));
    }
    // 和 ServerPage 使用同一精确登录端点去重，同时保留所有来源供本地查找。
    for (final target in deck.targets) {
      final s = target.service;
      final entry = hosts.putIfAbsent(
          s.endpoint,
          () => CatalogHost._(
              ServerHost(
                  id: 'project-${s.endpoint}',
                  name: s.instanceName.isEmpty ? s.name : s.instanceName,
                  host: s.host,
                  user: s.user,
                  port: s.port),
              _digest([
                'project',
                target.project.id,
                target.stage.id,
                s.instanceId,
                target.identity,
                s.endpoint
              ]),
              trust(s)));
      entry.sources.add(target.caption);
    }
    final saved = _read(repository);
    final selected = <String, String>{};
    for (final host in hosts.values) {
      final previous = saved[host.binding];
      if (previous == host._trust) {
        selected[host.binding] = host._trust;
      }
    }
    return ServerCatalog._(
        repository, store, List.unmodifiable(hosts.values), selected);
  }

  bool pinned(CatalogHost entry) => _favorites.containsKey(entry.binding);

  List<CatalogHost> search(String text,
      {bool pinnedOnly = false, List<String>? recent}) {
    final terms = text.toLowerCase().trim().split(RegExp(r'\s+'));
    final matches =
        hosts.where((h) => (!pinnedOnly || pinned(h)) && h.matches(terms));
    if (recent != null) {
      final byKey = {for (final h in matches) h.visit: h};
      return recent.map((id) => byKey[id]).whereType<CatalogHost>().toList();
    }
    return [...matches.where(pinned), ...matches.where((h) => !pinned(h))];
  }

  // 不能让打开较早的面板覆盖后来修改的主机定义、信任或置顶。
  Future<ServerCatalog> checked(CatalogHost entry) async {
    await _repository.preferences.reload();
    final fresh = ServerCatalog(_repository, _store);
    final current =
        fresh.hosts.where((h) => h.binding == entry.binding).singleOrNull;
    if (current == null ||
        current.host.name != entry.host.name ||
        current._trust != entry._trust ||
        fresh.pinned(current) != pinned(entry)) {
      throw const FormatException('主机记录已变化');
    }
    return fresh;
  }

  Future<ServerCatalog> toggle(CatalogHost entry) async {
    final fresh = await checked(entry);
    if (fresh.pinned(entry)) {
      fresh._favorites.remove(entry.binding);
    } else {
      fresh._favorites[entry.binding] = entry._trust;
    }
    await _write(_repository, fresh._favorites);
    return fresh;
  }
}
