import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'auth.dart';
import 'deck.dart';
import 'server_preview_redaction.dart';
import 'server_connection.dart';
import 'server_tab.dart';
import 'server_target.dart';
import 'server_target_panel.dart';
import 'interactive_terminal.dart';
import 'terminal_channel.dart';
import 'server_files.dart';
import 'server_batch.dart';
import 'server_batch_dialog.dart';
import 'server_upload.dart';
import 'server_upload_dialog.dart';
import 'server_listing.dart';
import 'server_navigation.dart';
import 'server_preview.dart';
import 'server_checksum.dart';
import 'server_checksum_dialog.dart';
import 'server_overview.dart';
import 'server_overview_panel.dart';
import 'server_preview_dialog.dart';
import 'server_draft.dart';
import 'server_draft_dialog.dart';
import 'server_compare_dialog.dart';
import 'server_files_widgets.dart';
import 'server_progress.dart';
import 'server_entries.dart';
import 'server_permissions.dart';
import 'server_permissions_dialog.dart';
import 'server_entry_widgets.dart';
import 'server_logs.dart';
import 'server_log_view.dart';
import 'server_bookmarks.dart';
import 'server_bookmarks_widgets.dart';
import 'transport.dart';

/// 与项目发布隔离的手动服务器会话。关闭会话标签即断开并清空输出。
class ServerPage extends StatefulWidget {
  const ServerPage(
      {super.key,
      required this.store,
      this.transport = const ServerTransport(),
      this.knownOnly = false,
      this.source,
      this.initial});
  final DeckStore store;
  final ServerTransport transport;
  final bool knownOnly;
  final Target? source;
  final Service? initial;
  @override
  State<ServerPage> createState() => _ServerPageState();
}

class _ServerPageState extends State<ServerPage> with WidgetsBindingObserver {
  // 项目入口固定到发起排障时的实例。即使连接端点相同，也不采用独立
  // 主机的别名或其他现场的目录。新建标签仍按普通主机簿的规则运行。
  late final ServerTarget? _source =
      widget.source == null ? null : ServerTarget(widget.source!);
  late final TargetPrompt? _prompt =
      widget.source == null ? null : TargetPrompt(widget.source!);
  StreamSubscription<void>? _projectChanges;
  int _targetEpoch = 0;
  bool _retired = false;
  bool _checkingSource = false;
  Timer? _watchSource;
  String? _sessionPin;
  bool _openingRoot = false, _directoryTools = false, _listOnly = false;
  String? _targetDirectory;
  bool Function()? _sameDeck;
  String? _projectPin;

  bool _matchesSource() {
    final source = _source;
    if (source == null) return true;
    if (_retired) return false;
    try {
      final key = source.target.service.pinKey;
      // 一个目录可能涉及多次 SFTP 往返。只复用完全相同配置的解析
      // 结果，主机簿信任、撤权事件和会话代次仍独立复核。
      if (_sameDeck?.call() != true) {
        final deck = widget.store.load();
        if (!source.matches(deck)) return false;
        _projectPin = deck.pins[key];
        _sameDeck = widget.store.configurationGuard();
      }
      if (_session == null) return true;
      final local = _repository!.pins[key];
      return _sessionPin != null &&
          (_projectPin ?? local) == _sessionPin &&
          (local == null || local == _sessionPin);
    } catch (_) {
      return false;
    }
  }

  void _retireSource() {
    if (!mounted || _retired || _source == null) return;
    _retired = true;
    _prompt?.invalidate();
    _watchSource?.cancel();
    _hosts = [];
    _selected = null;
    _loading = false;
    _disconnect(
        preserveLogCursor: false,
        reason: '实例配置或主机授权已变化。请返回项目核对后重新打开，未切换到其他主机。');
  }

  void _checkSource() {
    if (!mounted || _retired || _source == null) return;
    if (!_matchesSource()) _retireSource();
  }

  Future<void> _pollSource() async {
    final repo = _repository;
    if (_retired || _checkingSource || !mounted || repo == null || _loading) {
      return;
    }
    final generation = _generation;
    _checkingSource = true;
    try {
      await repo.preferences.reload();
      if (mounted && generation == _generation) _checkSource();
    } catch (_) {
      if (mounted && generation == _generation) _retireSource();
    } finally {
      _checkingSource = false;
    }
  }

  Timer? _follow;
  final _logs = ServerLogFollower();
  DateTime? _readAt;
  bool _visible = true, _startingFollow = false;
  int _followEpoch = 0, _logView = 0;
  ServerLogLevel _logLevel = ServerLogLevel.all;
  bool get _following => _startingFollow || _follow != null;

  void _resetLogView() {
    _logFilter.clear();
    _logLevel = ServerLogLevel.all;
    _logView++;
  }

  void _stopFollowing() {
    if (_following) {
      _followEpoch++;
      _logs.cancelPending();
    }
    _startingFollow = false;
    _follow?.cancel();
    _follow = null;
  }

  void _inspectLog() {
    if (_following) setState(_stopFollowing);
  }

  Future<void> _toggleFollowing() async {
    if (_following) {
      setState(_stopFollowing);
      return;
    }
    if (!_visible ||
        !_foreground ||
        _tab != 2 ||
        _readAt == null ||
        _fileBusy ||
        _transferBusy) return;
    if (_session is ServerLogSession && _logs.blocked) return;
    final epoch = ++_followEpoch;
    setState(() {
      _resetLogView();
      _startingFollow = true;
    });
    if (_session is ServerLogSession && !_logs.active) {
      await _readIncremental(restart: !_logs.canResume, automatic: true);
      if (!mounted || epoch != _followEpoch) return;
      if (!_logs.active ||
          _logs.blocked ||
          !_foreground ||
          !_visible ||
          _tab != 2) {
        setState(_stopFollowing);
        return;
      }
    }
    setState(() {
      _startingFollow = false;
      _follow = Timer.periodic(const Duration(seconds: 5), (_) {
        if (!_foreground ||
            !_visible ||
            _tab != 2 ||
            _session == null ||
            ModalRoute.of(context)?.isCurrent == false) {
          setState(_stopFollowing);
          return;
        }
        if (!_fileBusy && !_transferBusy) {
          if (_session is ServerLogSession) {
            unawaited(_readIncremental(automatic: true));
          } else {
            unawaited(_read(null, true));
          }
        }
      });
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) _forgetPassword();
    _visible = state == AppLifecycleState.resumed;
    if (!_visible) {
      _permissionEpoch++;
      _targetEpoch++;
      _terminal?.enableInput(false);
      // Native desktop file choosers temporarily take keyboard focus. The
      // active dialog has already cleared its references and result, and
      // cannot perform reads until the app is back and trust is rechecked.
      if (state != AppLifecycleState.inactive ||
          _checksumPicker == null ||
          !identical(_preview, _checksumPicker)) {
        _closePreview();
      }
      if (_batchAvailable != null || _transferCancel?.beforePublish != null) {
        _transferCancel?.cancel();
      }
    }
    if (_visible) {
      _checkSessionTrust();
    }
    if (!_visible && _following) setState(_stopFollowing);
    if (mounted && _terminal != null) setState(() {});
  }

  ServerRepository? _repository;
  List<ServerHost> _saved = [], _hosts = [];
  String? _selected, _error;
  // 断线标记本身不含凭据。密码只由本标签在用户勾选后短时持有。
  late final StreamSubscription<void> _passwordResets;
  ({
    String id,
    String endpoint,
    String pin,
    String password,
    int minutes,
    DateTime since
  })? _password;
  Timer? _timeout;
  int _passwordEpoch = 0;

  void _forgetPassword() {
    _passwordEpoch++;
    _timeout?.cancel();
    _timeout = null;
    if (_password != null) setState(() => _password = null);
  }

  void _rememberPassword(
      ServerHost host, String pin, String password, int minutes) {
    _forgetPassword();
    _password = (
      id: host.id,
      endpoint: host.service.endpoint,
      pin: pin,
      password: password,
      minutes: minutes,
      since: DateTime.now()
    );
    _timeout = Timer(Duration(minutes: minutes), _forgetPassword);
  }

  // 名称或地址相同都不足以授权。重连要复核主机定义、账号、两处指纹和时限。
  bool _passwordValid() {
    final saved = _password;
    final host = _host;
    final repo = _repository;
    if (saved == null || host == null || repo == null) return false;
    try {
      final elapsed = DateTime.now().difference(saved.since);
      final key = host.service.pinKey;
      final project = widget.store.load().pins[key], local = repo.pins[key];
      return !elapsed.isNegative &&
          elapsed < Duration(minutes: saved.minutes) &&
          saved.minutes == widget.store.preferences().sessionMinutes &&
          host.id == saved.id &&
          host.service.endpoint == saved.endpoint &&
          (project ?? local) == saved.pin &&
          (local == null || local == saved.pin) &&
          _stillDefined(host, repo);
    } catch (_) {
      return false;
    }
  }

  void _recheckAuthorization() {
    if (_password != null && !_passwordValid()) _forgetPassword();
    _checkSessionTrust();
  }

  (String, String)? _disconnected;
  bool _mustSelect = false;
  bool get _canReconnect => _disconnected != null && _session == null;

  bool _loading = true, _connecting = false, _fileBusy = false;
  // 授权弹窗仍需独占当前标签，此时还没有连接服务器。
  int? _askingGeneration;
  bool get _awaitingCredentials =>
      _connecting && _askingGeneration == _generation;
  int _generation = 0, _tab = 0;
  ServerSession? _session;
  LiveTerminal? _terminal;
  ModalRoute<dynamic>? _route;
  int? _firstTrustGeneration;
  late final StreamSubscription<String?> _revocations;
  late final StreamSubscription<void> _definitions;
  bool get _canInput =>
      mounted &&
      _visible &&
      _foreground &&
      _route?.isCurrent != false &&
      _session != null &&
      serverHasTerminal(_session!);

  void _freezeInput() {
    _permissionEpoch++;
    _targetEpoch++;
    _foreground = false;
    if (_transferCancel?.beforePublish != null) _transferCancel?.cancel();
    _terminal?.enableInput(false);
  }

  void _revokeSession({bool definitionChanged = false}) {
    if (!mounted || (_session == null && !_connecting)) return;
    if (_source != null) {
      _retireSource();
      return;
    }
    if (definitionChanged) {
      // 刷新列表时，旧 ID 即便还在也不自动选中变更后的账号或地址。
      _mustSelect = true;
      _selected = null;
      _loading = true;
      _disconnect(
          preserveLogCursor: false, reason: '主机配置已变更，连接授权已变化。请重新选择服务器并核对地址。');
      unawaited(_load(disconnectReason: _error));
      return;
    }
    _disconnect(
        preserveLogCursor: false,
        reason: _connecting ? '主机指纹已改变或授权已撤销，请重新核实身份。' : '连接授权已变化或无法核验，请重新连接。');
  }

  // SSH 握手、终端与文件通道共享一次授权。PTY 结束不改变 SFTP 的绑定。
  bool _checkSessionTrust() {
    if (!mounted || _retired) return false;
    _checkSource();
    if (_session == null && !_connecting) return false;
    final host = _host;
    var defined = false;
    try {
      if (host != null && _stillDefined(host, _repository!)) {
        defined = true;
        final pin = _sessionPin;
        final key = host.service.pinKey;
        final project = widget.store.load().pins[key];
        final local = _repository!.pins[key];
        if (pin == null && _connecting && project == null && local == null) {
          return true;
        }
        if (pin != null &&
            pin.isNotEmpty &&
            (project ?? local) == pin &&
            (local == null || local == pin)) return true;
      }
    } catch (_) {
      // 无法核对定义或信任来源时，不能继续沿用已打开的通道。
    }
    _revokeSession(definitionChanged: !defined);
    return false;
  }

  bool _expanded = false, _foreground = true, _split = false;
  bool _shellEnded = false;
  DialogRoute<void>? _preview, _checksumPicker;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    final active = ServerTabScope.maybeOf(context)?.active ?? true;
    if (active &&
        !_foreground &&
        _session == null &&
        !_connecting &&
        !_loading) {
      // 其他页可能更新了本地服务器定义。授权前重新读取，避免沿用旧地址。
      _loading = true;
      unawaited(_load());
    }
    if (active && !_foreground) {
      _checkSessionTrust();
    }
    if (!active || _route?.isCurrent == false) _targetEpoch++;
    if (!active && _foreground) {
      _terminal?.enableInput(false);
      _permissionEpoch++;
      if (_transferCancel?.beforePublish != null) _transferCancel?.cancel();
    }
    _foreground = active;
    if (!active && _preview != null) {
      final old = _preview;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (identical(old, _preview)) _closePreview();
      });
    }
    if (!active || ModalRoute.of(context)?.isCurrent == false) _stopFollowing();
  }

  ServerCancellation? _cancellation;
  StreamSubscription<String>? _outputSubscription;
  String _output = '', _directory = '', _fileText = '';
  List<ServerFile> _files = [];
  final _command = TextEditingController();
  final _path = TextEditingController();
  final _fileFocus = FocusNode(debugLabel: 'SFTP panel');
  final _pathFocus = FocusNode(debugLabel: 'SFTP path');
  final _filterFocus = FocusNode(debugLabel: 'SFTP filter');
  final _logPath = TextEditingController();
  final _fileFilter = TextEditingController();
  ServerListingSort _listingSort = ServerListingSort.name;
  bool _listingAscending = true,
      _listingHidden = true,
      _onlySharedWrites = false;
  final _logFilter = TextEditingController();
  ValueNotifier<bool>? _batchAvailable;
  ServerTransferCancel? _transferCancel;
  Future<void>? _transferTask;
  bool _choosingTransfer = false;
  ServerProgress? _transferView;
  String? _notice;
  Future<void>? _entryTask;
  int _permissionEpoch = 0;
  bool _choosingEntry = false;
  String? _entryUnknownParent;
  String _entryDescription = '';
  final _directoryHistory = ServerDirectoryHistory();
  ServerBookmarkRepository? _bookmarkRepository;
  ServerBookmarkHandle? _bookmarkHandle;
  List<String> _bookmarks = [];
  String? _bookmarkError;
  bool _bookmarkBusy = false, _choosingBookmark = false;
  bool get _entryBusy => _choosingEntry || _entryTask != null;
  bool get _transferBusy =>
      _choosingTransfer || _transferTask != null || _entryBusy;

  ServerHost? get _host => _hosts.where((h) => h.id == _selected).firstOrNull;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _passwordResets =
        widget.store.remotePasswordResets.listen((_) => _forgetPassword());
    _projectChanges = DeckStore.changes.listen((_) => _recheckAuthorization());
    if (_source != null) {
      _watchSource =
          Timer.periodic(const Duration(seconds: 2), (_) => _pollSource());
    }
    _revocations = ServerBookmarkRepository.revocations.listen((key) {
      if (key != null && key != _host?.service.pinKey) return;
      _permissionEpoch++;
      // 首次明确建信时 trust() 自身会先清空此端点一次。仅豁免本轮的
      // 这一次清理，另一个同端点事件或全局撤权均使旧握手永久失效。
      if (key != null && _connecting && _firstTrustGeneration == _generation) {
        _firstTrustGeneration = null;
        return;
      }
      _forgetPassword();
      _revokeSession();
    });
    _definitions = ServerRepository.definitionChanges
        .listen((_) => _recheckAuthorization());
    final state = WidgetsBinding.instance.lifecycleState;
    _visible = state == null || state == AppLifecycleState.resumed;
    unawaited(_load());
  }

  Future<void> _load({String? disconnectReason}) async {
    try {
      final repository =
          ServerRepository(await SharedPreferences.getInstance());
      if (_source != null) {
        await repository.preferences.reload();
        if (!mounted || _retired) return;
        if (!_matchesSource()) {
          _retireSource();
          return;
        }
      }
      final saved = repository.load();
      if (repository.pins.values.any((pin) => pin.isEmpty)) {
        throw const FormatException('指纹记录异常');
      }
      final source = _source;
      if (source != null) {
        final service = source.target.service;
        final selected = ServerHost(
            id: 'instance-${source.target.identity}',
            name: service.instanceName.isEmpty
                ? service.name
                : service.instanceName,
            host: service.host,
            user: service.user,
            port: service.port);
        if (selected.error != null) {
          _retireSource();
          return;
        }
        if (!mounted || _retired) return;
        setState(() {
          _repository = repository;
          _saved = saved;
          _hosts = [selected];
          _selected = selected.id;
          _loading = false;
        });
        return;
      }
      final deck = widget.store.load();
      // 同一 SSH 端点在多个环境出现时只列一次，不绑定到任何发布目标。
      final hosts = [...saved];
      final endpoints = hosts.map((h) => h.service.endpoint).toSet();
      for (final target in deck.targets) {
        final service = target.service;
        if (!endpoints.add(service.endpoint)) continue;
        hosts.add(ServerHost(
            id: 'project-${service.endpoint}',
            name: service.instanceName.isEmpty
                ? service.name
                : service.instanceName,
            host: service.host,
            user: service.user,
            port: service.port));
      }
      final initial = widget.initial;
      if (!widget.knownOnly &&
          initial != null &&
          !hosts.any((h) => h.service.endpoint == initial.endpoint)) {
        hosts.add(ServerHost(
            id: 'initial-${initial.endpoint}',
            name: initial.name,
            host: initial.host,
            user: initial.user,
            port: initial.port));
      }
      if (!mounted) return;
      setState(() {
        if (_disconnected != null &&
            !hosts.any((h) => (h.id, h.service.endpoint) == _disconnected)) {
          // 配置可能在其他标签中被替换。绝不能把重连按钮指向列表中下一台机器。
          _disconnected = null;
          _mustSelect = true;
          _selected = null;
          _logs.invalidate();
        }
        if (!_mustSelect && _selected == null && initial != null) {
          _selected = hosts
              .where((h) => h.service.endpoint == initial.endpoint)
              .firstOrNull
              ?.id;
        }
        _repository = repository;
        _saved = saved;
        _hosts = hosts;
        if (!_mustSelect && !_hosts.any((h) => h.id == _selected)) {
          _selected = _hosts.firstOrNull?.id;
        }
        _loading = false;
        if (_mustSelect) {
          _error = disconnectReason ?? '上次连接的主机配置已变更或移除，请重新选择服务器并核对地址。';
        } else if (!_canReconnect) {
          _error = null;
        }
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _repository = null;
          _disconnected = null;
          _logs.invalidate();
          _hosts = [];
          _saved = [];
          _selected = null;
          _error = '本机连接或发布配置读取失败，已保留原数据。';
        });
      }
    }
  }

  void _disconnect({String? reason, bool preserveLogCursor = true}) {
    if (!preserveLogCursor) _forgetPassword();
    _closePreview();
    _batchAvailable?.value = false;
    final target = _host;
    _disconnected = preserveLogCursor && _session != null && target != null
        ? (target.id, target.service.endpoint)
        : null;
    final unknownEntry = _entryTask != null || _entryUnknownParent != null
        ? _entryDescription
        : null;
    _entryDescription = '';
    _transferView = null;
    _entryTask = null;
    _choosingEntry = false;
    _entryUnknownParent = null;
    _directoryHistory.clear();
    _bookmarkHandle = null;
    _bookmarks = [];
    _bookmarkError = null;
    _bookmarkBusy = false;
    _choosingBookmark = false;
    _stopFollowing();
    if (preserveLogCursor) {
      _logs.suspend();
    } else {
      _logs.invalidate();
    }
    _readAt = null;
    final interrupted = _transferTask != null;
    _generation++;
    _transferCancel?.cancel();
    _transferCancel = null;
    _transferTask = null;
    _choosingTransfer = false;
    final session = _session;
    _session = null;
    _sessionPin = null;
    _openingRoot = _directoryTools = _listOnly = false;
    _targetDirectory = null;
    _terminal?.close();
    _terminal = null;
    _expanded = false;
    _shellEnded = false;
    _split = false;
    _tab = 0;
    _cancellation?.cancel();
    _cancellation = null;
    unawaited(_outputSubscription?.cancel());
    _outputSubscription = null;
    session?.close();
    _command.clear();
    _path.clear();
    _logPath.clear();
    _fileFilter.clear();
    _listingSort = ServerListingSort.name;
    _listingAscending = true;
    _listingHidden = true;
    _onlySharedWrites = false;
    _resetLogView();
    _notice = null;
    _output = _directory = _fileText = '';
    _files = [];
    _fileBusy = false;
    _connecting = false;
    if (mounted) {
      setState(() => _error = reason == null
          ? null
          : '$reason${unknownEntry != null ? ' 目录操作结果未确认：$unknownEntry。请重新连接后刷新目录核对，勿重复提交。' : interrupted ? ' 传输结果未确认，临时文件可能残留，请重新连接后核对。' : ''}');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watchSource?.cancel();
    final prompt = _prompt;
    if (prompt != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => prompt.invalidate());
    }
    _timeout?.cancel();
    _password = null;
    unawaited(_passwordResets.cancel());
    unawaited(_projectChanges?.cancel());
    unawaited(_revocations.cancel());
    unawaited(_definitions.cancel());
    if (_preview != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _closePreview());
    }
    if (_batchAvailable != null) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _batchAvailable?.value = false);
    }
    _stopFollowing();
    _logs.invalidate();
    _terminal?.close();
    _generation++;
    _transferCancel?.cancel();
    unawaited(_outputSubscription?.cancel());
    final session = _session;
    final work = _transferTask;
    if (work != null && session != null) {
      // 页面退出后给本次暂存清理一个有上限的窗口，不再接受命令或认证。
      final timeout = Timer(const Duration(seconds: 25), () {
        _cancellation?.cancel();
        session.close();
      });
      unawaited(work.whenComplete(() {
        timeout.cancel();
        _cancellation?.cancel();
        session.close();
      }));
    } else {
      _cancellation?.cancel();
      session?.close();
    }
    _command.dispose();
    _fileFocus.dispose();
    _pathFocus.dispose();
    _filterFocus.dispose();
    _path.dispose();
    _logPath.dispose();
    _fileFilter.dispose();
    _logFilter.dispose();
    super.dispose();
  }

  Future<bool> _confirm(String title, String message, String action) async =>
      await showDialog<bool>(
          context: context,
          builder: (dialog) =>
              AlertDialog(title: Text(title), content: Text(message), actions: [
                TextButton(
                    onPressed: () => Navigator.pop(dialog, false),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () => Navigator.pop(dialog, true),
                    child: Text(action)),
              ])) ??
      false;

  Future<void> _searchHosts() async {
    var filter = '';
    final id = await showDialog<String>(
        context: context,
        builder: (dialog) => StatefulBuilder(builder: (dialog, update) {
              final matches = _hosts
                  .where((h) => '${h.name} ${h.service.endpoint}'
                      .toLowerCase()
                      .contains(filter))
                  .toList();
              return AlertDialog(
                  title: const Text('查找服务器'),
                  content: SizedBox(
                      width: 520,
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        TextField(
                            autofocus: true,
                            autocorrect: false,
                            enableSuggestions: false,
                            key: const ValueKey('server.search.input'),
                            decoration: const InputDecoration(
                                hintText: '名称、地址或登录用户',
                                prefixIcon: Icon(Icons.search)),
                            onChanged: (v) =>
                                update(() => filter = v.trim().toLowerCase()),
                            onSubmitted: (_) {
                              if (matches.length == 1) {
                                Navigator.pop(dialog, matches.single.id);
                              }
                            }),
                        const SizedBox(height: 8),
                        Flexible(
                            child: matches.isEmpty
                                ? const Padding(
                                    padding: EdgeInsets.all(16),
                                    child: Text('没有匹配的服务器'))
                                : ListView.builder(
                                    shrinkWrap: true,
                                    itemCount: matches.length,
                                    itemBuilder: (context, i) {
                                      final host = matches[i];
                                      return ListTile(
                                          title: Text(host.name),
                                          subtitle: Text(host.service.endpoint),
                                          selected: _selected == host.id,
                                          onTap: () =>
                                              Navigator.pop(dialog, host.id));
                                    }))
                      ])),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(dialog),
                        child: const Text('取消'))
                  ]);
            }));
    if (mounted && id != null && _hosts.any((h) => h.id == id)) {
      await _select(id);
    }
  }

  Future<void> _select(String? id) async {
    if (id == null || id == _selected || _connecting || _entryBusy) return;
    final generation = _generation;
    if (_session != null &&
        !await _confirm(
            '切换服务器',
            _transferBusy
                ? '将取消文件传输并清理本次暂存，再断开会话；未完成的传输不会在另一台主机重试。'
                : '将断开当前终端及文件会话，并清空本页输出。',
            '断开并切换')) return;
    if (!mounted || generation != _generation) return;
    await _stopTransfer();
    if (!mounted || generation != _generation) return;
    _disconnect(preserveLogCursor: false);
    setState(() {
      _mustSelect = false;
      _selected = id;
    });
  }

  // 另一个标签可能修改地址或删除主机，新授权和写入不能覆盖这些更改。
  bool _currentDefinitions() {
    if (_source != null) {
      _checkSource();
      return !_retired && _host != null;
    }
    try {
      final latest = _repository!.load();
      if ((_host == null || _stillDefined(_host!, _repository!)) &&
          latest.length == _saved.length &&
          latest.indexed.every((entry) {
            final before = _saved[entry.$1], now = entry.$2;
            return before.id == now.id &&
                before.name == now.name &&
                before.service.endpoint == now.service.endpoint;
          })) return true;
    } catch (_) {
      // _load 会拒绝加载受损的配置。
    }
    setState(() => _loading = true);
    unawaited(_load().then((_) {
      if (mounted && _repository != null && !_mustSelect) {
        setState(() => _error = '主机配置已变更，请核对最新列表后重试。');
      }
    }));
    return false;
  }

  // 重新授权期间仍可能有其他标签修改主机。只接受原 ID、账号和地址。
  bool _stillDefined(ServerHost host, ServerRepository repository) {
    final endpoint = host.service.endpoint;
    if (_source != null) {
      return !_retired &&
          identical(host, _host) &&
          _source.target.service.endpoint == endpoint &&
          _matchesSource();
    }
    if (host.id.startsWith('project-')) {
      return widget.store
          .load()
          .targets
          .any((t) => t.service.endpoint == endpoint);
    }
    if (host.id.startsWith('initial-')) {
      return !widget.knownOnly && widget.initial?.endpoint == endpoint;
    }
    return repository.load().any(
        (entry) => entry.id == host.id && entry.service.endpoint == endpoint);
  }

  void _cancelOpening() {
    if (!_connecting || _session != null) return;
    _generation++;
    _cancellation?.cancel();
    _cancellation = null;
    _sessionPin = null;
    setState(() {
      _connecting = false;
      _error = '连接已取消。';
    });
  }

  Future<void> _connect() async {
    final host = _host;
    final repository = _repository;
    if (!_foreground ||
        !_visible ||
        _loading ||
        _connecting ||
        _session != null ||
        host == null ||
        repository == null) return;
    if (!_currentDefinitions()) return;
    if (_password != null && !_passwordValid()) _forgetPassword();
    final reuse = _password != null;
    final epoch = _passwordEpoch;
    final minutes = widget.store.preferences().sessionMinutes;
    var remember = false;
    final generation = ++_generation;
    final cancellation = _cancellation = ServerCancellation();
    setState(() {
      _connecting = true;
      _askingGeneration = reuse ? null : generation;
      _error = null;
    });
    var changed = false, targetChanged = false;
    final key = host.service.pinKey;
    String? verified;
    ServerSession? pending;
    bool current() =>
        mounted && generation == _generation && !cancellation.cancelled;
    void checkTarget() {
      if (!_stillDefined(host, repository)) {
        targetChanged = true;
        throw const TransportFailure('主机配置已变更，请核对最新列表后重试。');
      }
    }

    // 每次都核对两个信任来源。首次确认后或握手结束时也不能由其中一方覆盖另一方。
    bool matches(String fingerprint, {bool allowNew = false}) {
      if (!current()) return false;
      checkTarget();
      final project = widget.store.load().pins[key];
      final local = repository.pins[key];
      if (fingerprint.isEmpty ||
          (_sessionPin != null && _sessionPin != fingerprint) ||
          (local != null && local != fingerprint) ||
          (project != null && project != fingerprint) ||
          (verified != null && verified != fingerprint) ||
          ((!allowNew || _sessionPin != null) &&
              project == null &&
              local == null)) {
        changed = true;
      }
      return !changed;
    }

    try {
      _sessionPin = widget.store.load().pins[key] ?? repository.pins[key];
      final provided = reuse
          ? null
          : await askAuth(context, host.service,
              prompt: _prompt,
              rememberMinutes: minutes,
              onRemember: () => remember = true);
      if ((provided == null && !reuse) ||
          !current() ||
          !_foreground ||
          !_visible) {
        return;
      }
      setState(() => _askingGeneration = null);
      await repository.preferences.reload();
      if (!current() || !_foreground || !_visible) return;
      checkTarget();
      if (reuse && (epoch != _passwordEpoch || !_passwordValid())) {
        throw const TransportFailure('临时密码已失效，请重新输入。');
      }
      final auth = provided ?? Auth(_password!.password);

      if (_sessionPin != null && !matches(_sessionPin!)) {
        throw const TransportFailure('主机信任已变化。');
      }
      final session =
          await widget.transport.open(host, auth, (fingerprint) async {
        if (!current()) return false;
        await repository.preferences.reload();
        if (!current()) return false;
        if (verified != null) return matches(fingerprint);
        if (!_foreground ||
            !_visible ||
            !matches(fingerprint, allowNew: true)) {
          return false;
        }
        if (repository.pins[key] == null &&
            widget.store.load().pins[key] == null) {
          if (!mounted ||
              !await confirmPin(context, host.service, fingerprint,
                  prompt: _prompt) ||
              !current() ||
              !_foreground ||
              !_visible) return false;
          await repository.preferences.reload();
          bool mayTrust() =>
              current() &&
              _foreground &&
              _visible &&
              matches(fingerprint, allowNew: true);
          if (!mayTrust()) return false;
          if (repository.pins[key] == null &&
              widget.store.load().pins[key] == null) {
            _firstTrustGeneration = generation;
            try {
              await repository.trust(key, fingerprint, stillCurrent: mayTrust);
            } finally {
              if (_firstTrustGeneration == generation) {
                _firstTrustGeneration = null;
              }
            }
          }
        }
        if (!matches(fingerprint)) return false;
        _sessionPin = fingerprint;
        verified = fingerprint;
        return true;
      }, cancellation: cancellation);
      pending = session;
      var ended = false;
      void finished(String reason) {
        ended = true;
        if (current() && identical(_session, session)) {
          _disconnect(reason: reason);
        }
      }

      unawaited(session.done.then((_) => finished('会话已结束，输出已清除。'),
          onError: (_) => finished('连接已中断，请重新连接。')));
      if (!current()) return;
      final pin = verified;
      if (pin == null) throw const TransportFailure('主机指纹未通过核对。');
      final bookmarks = ServerBookmarkRepository(repository.preferences);
      ServerBookmarkHandle? handle;
      List<String> paths = [];
      String? bookmarkError;
      if (serverHasSftp(session)) {
        try {
          final bound = await bookmarks.bind(
              host: host.host,
              port: host.port,
              user: host.user,
              fingerprint: pin);
          paths = await bookmarks.load(bound);
          handle = bound;
        } on ServerBookmarkFailure catch (error) {
          bookmarkError = error.message;
        }
      }
      // 在完整核验通过前，不把任何新通道、收藏或日志游标交给页面。
      await repository.preferences.reload();
      if (!current()) return;
      if (!_foreground || !_visible) {
        throw const TransportFailure('连接已取消，请返回前台后重新认证。');
      }
      if (ended) throw const TransportFailure('连接在核验期间已中断，请重新连接。');
      if (!matches(pin)) throw const TransportFailure('主机信任已变化。');
      if (!serverHasTerminal(session) && !serverHasSftp(session)) {
        throw const TransportFailure('当前账号未提供可用终端或 SFTP。');
      }
      _bookmarkRepository = bookmarks;
      _bookmarkHandle = handle;
      _bookmarks = paths;
      _bookmarkError = bookmarkError;
      if (serverHasSftp(session)) {
        // 同一密钥被撤销再信任也应开启新的续看范围。记录不可用时仅允许本次读取。
        if (handle == null) _logs.invalidate();
        final scope = serverLogScope(host.host, host.port, host.user, pin);
        _logs.bind('$scope/${handle?.epoch}/${handle?.revision}');
      } else {
        _logs.invalidate();
      }
      _session = session;
      _sessionPin = pin;
      if (remember &&
          minutes > 0 &&
          epoch == _passwordEpoch &&
          auth.privateKey == null &&
          minutes == widget.store.preferences().sessionMinutes) {
        _rememberPassword(host, pin, auth.password, minutes);
      }
      pending = null;
      _disconnected = null;
      if (serverHasTerminal(session) && session is TerminalChannel) {
        _terminal = LiveTerminal(session as TerminalChannel, () {
          if (mounted && generation == _generation) {
            _disconnect(reason: '终端数据处理失败，会话已安全关闭。');
          }
        },
            canWrite: () =>
                _canInput &&
                generation == _generation &&
                identical(_session, session));
      }
      // 仅文件账号可能在接受 PTY 后立即退出。终端退出时保留同一连接的文件会话。
      void shellEnded() {
        if (!mounted ||
            generation != _generation ||
            !identical(_session, session)) return;
        if (!serverHasTerminal(session) && serverHasSftp(session)) {
          setState(() {
            _terminal?.close();
            _terminal = null;
            _expanded = _split = false;
            _shellEnded = true;
            _output = '';
            _command.clear();
            if (_tab == 0) _tab = 1;
          });
        }
      }

      if (serverHasTerminal(session)) {
        _outputSubscription = session.output.listen(
            (text) {
              if (!mounted || generation != _generation) return;
              final live = _terminal;
              if (live != null) {
                live.receive(text);
                return;
              }
              setState(() {
                _output += text;
                if (_output.length > 128 * 1024) {
                  _output = _output.substring(_output.length - 128 * 1024);
                }
              });
            },
            onDone: shellEnded,
            onError: (_) {
              if (mounted && generation == _generation) {
                if (!serverHasTerminal(session) && serverHasSftp(session)) {
                  shellEnded();
                } else {
                  _disconnect(reason: '终端连接已断开。');
                }
              }
            });
      }
      setState(() {
        _connecting = false;
        // 每个新会话独立读取默认值。列表上临时切换不反写设置或传播到其他标签。
        if (serverHasSftp(session)) {
          _listingHidden = widget.store.preferences().showHiddenRemote;
        }
        _tab = serverHasTerminal(session) ? 0 : 1;
      });
    } catch (error) {
      if (current()) {
        _forgetPassword();
        final reason = changed
            ? '主机指纹已改变或信任记录不一致，连接已拒绝。请通过可信渠道核实。'
            : error is TransportFailure
                ? error.message
                : '连接失败，请核实账号、网络与本机配置。';
        if (_session != null) {
          _disconnect(reason: reason);
        } else {
          setState(() => _error = reason);
          if (targetChanged) await _load();
        }
      }
    } finally {
      if (_session == null || generation != _generation) cancellation.cancel();
      pending?.close();
      if (mounted && generation == _generation) {
        if (_session == null) {
          _cancellation = null;
          _sessionPin = null;
        }
        setState(() => _connecting = false);
      }
    }
  }

  Future<void> _manage({bool edit = false}) async {
    if (_connecting || _session != null || _repository == null) return;
    final original = edit ? _host : null;
    if (edit && !_saved.any((h) => h.id == original?.id)) return;
    final host = await showDialog<ServerHost>(
        context: context,
        builder: (_) => _HostDialog(original: original, peers: _saved));
    if (host == null || !mounted) return;
    if (!_currentDefinitions()) return;
    final next = [..._saved];
    final index = next.indexWhere((h) => h.id == host.id);
    if (index < 0) {
      next.add(host);
    } else {
      next[index] = host;
    }
    try {
      await _repository!.save(next);
      if (!mounted) return;
      _mustSelect = false;
      _forgetPassword();
      if (_disconnected != (host.id, host.service.endpoint)) {
        _disconnected = null;
        _logs.invalidate();
      }
      _selected = host.id;
      await _load();
    } catch (_) {
      if (mounted) setState(() => _error = '主机配置保存失败，原定义未修改。');
    }
  }

  Future<void> _remove() async {
    final host = _host;
    if (host == null ||
        _session != null ||
        _connecting ||
        !_saved.any((h) => h.id == host.id)) return;
    if (!await _confirm('移除服务器', '仅移除「${host.name}」的本机连接定义，不修改服务器。', '移除')) {
      return;
    }
    if (!mounted) return;
    if (!_currentDefinitions()) return;
    try {
      await _repository!.save(_saved.where((h) => h.id != host.id).toList());
      if (mounted) await _load();
    } catch (_) {
      if (mounted) setState(() => _error = '移除失败，原定义已保留。');
    }
  }

  Future<void> _forgetPin() async {
    final host = _host;
    final repository = _repository;
    if (host == null || repository == null || _connecting || _session != null) {
      return;
    }
    Map<String, String> projectPins;
    try {
      projectPins = widget.store.load().pins;
    } catch (_) {
      setState(() => _error = '发布配置无法读取，保留已知指纹并停止修改。');
      return;
    }
    if (projectPins.containsKey(host.service.pinKey)) {
      setState(() => _error = '此主机的指纹来自发布配置，请先在对应服务中核实并移除旧指纹。');
      return;
    }
    final pin = repository.pins[host.service.pinKey];
    if (pin == null) return;
    if (!await _confirm(
        '移除已信任的指纹',
        '${host.service.address}\n$pin\n请先通过可信渠道核实密钥变更。下次连接须重新验证。',
        '移除指纹')) return;
    if (!mounted) return;
    try {
      if (!_currentDefinitions()) return;
      if (repository.pins[host.service.pinKey] != pin) {
        setState(() => _error = '指纹记录已变化，请重新核对。');
        return;
      }
      await repository.forget(host.service.pinKey);
      if (mounted) setState(() => _error = null);
    } catch (_) {
      if (mounted) setState(() => _error = '指纹移除失败，连接仍按原指纹核对。');
    }
  }

  Future<void> _openTargetRoot() async {
    final source = _source;
    final session = _session;
    if (source == null ||
        !source.canOpenRoot ||
        session is! ServerTargetSession ||
        _entryUnknownParent != null ||
        _fileBusy ||
        _transferBusy ||
        _choosingBookmark ||
        !_foreground ||
        !_visible ||
        _retired ||
        _route?.isCurrent != true) return;
    final bookmarks = _bookmarkRepository, handle = _bookmarkHandle;
    final generation = _generation, epoch = ++_targetEpoch;
    bool current() =>
        mounted &&
        generation == _generation &&
        epoch == _targetEpoch &&
        _visible &&
        _foreground &&
        _route?.isCurrent == true &&
        _tab == 1 &&
        identical(session, _session) &&
        identical(handle, _bookmarkHandle) &&
        serverHasSftp(session!) &&
        _matchesSource();
    Future<void> authorize() async {
      if (handle == null || bookmarks == null || !current()) {
        throw const TransportFailure('无法核对目录授权，请重新连接。');
      }
      await bookmarks.load(handle);
      if (!current()) throw const TransportFailure('实例授权已变化，请重新连接。');
    }

    setState(() {
      _stopFollowing();
      _fileBusy = _openingRoot = true;
      _directoryTools = false;
      _tab = 1;
      _error = _notice = null;
      // 失败时不能把旧文件列表显示为当前实例的部署目录。
      _directory = '';
      _onlySharedWrites = false;
      _files = [];
      _fileFilter.clear();
      _path.clear();
    });
    try {
      await authorize();
      if (!current()) return;
      final result = await (session as ServerTargetSession)
          .listTarget(source.target.service.root, isCurrent: current);
      await authorize();
      if (!current()) return;
      setState(() {
        _targetDirectory = _directory = _path.text = result.path;
        _files = result.files;
        _directoryHistory.visit(result.path);
      });
    } catch (error) {
      if (current()) {
        setState(() => _error = error is TransportFailure
            ? error.message
            : '无法打开部署目录，请核对服务器路径、权限和连接。');
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _openingRoot = _fileBusy = false);
        _checkSource();
      }
    }
  }

  Future<void> _browse([String? path, int direction = 0]) async {
    final session = _session;
    if (session == null ||
        !serverHasSftp(session) ||
        _fileBusy ||
        _transferBusy ||
        !_foreground ||
        !_visible ||
        ModalRoute.of(context)?.isCurrent == false) return;
    final generation = _generation;
    final requested =
        path ?? (_path.text.trim().isEmpty ? '.' : _path.text.trim());
    final bookmarks = _bookmarkRepository, handle = _bookmarkHandle;
    bool current() =>
        mounted && generation == _generation && identical(_session, session);
    // 本进程撤权通过事件同步断开。目录请求及交付前还要检查持久化的
    // 握手代次，不能只比较撤销后可能再次出现的同一指纹。
    Future<void> authorize() async {
      if (bookmarks == null || handle == null) {
        throw const TransportFailure('无法核对目录授权，请重新连接。');
      }
      try {
        await bookmarks.load(handle);
      } on ServerBookmarkFailure {
        if (current()) _revokeSession();
      }
    }

    setState(() {
      _fileBusy = true;
      _error = null;
    });
    try {
      await authorize();
      if (!current() ||
          !_foreground ||
          !_visible ||
          _route?.isCurrent == false ||
          !_checkSessionTrust()) return;
      final directory = await session.list(requested);
      if (!current()) return;
      await authorize();
      if (!current() || !_checkSessionTrust()) return;
      setState(() {
        if (_directory != directory.path) _onlySharedWrites = false;
        _directory = directory.path;
        _path.text = directory.path;
        _files = directory.files;
        _directoryHistory.visit(directory.path, direction: direction);
        if (!_split &&
            _tab == 1 &&
            _foreground &&
            _visible &&
            _route?.isCurrent == true &&
            !_filterFocus.hasFocus &&
            _fileFocus.context != null) {
          _fileFocus.requestFocus();
        }
        if (_entryUnknownParent == directory.path) {
          _entryUnknownParent = null;
          _notice = '已重新读取目录，请核对源与目标的当前状态后再决定下一步操作。';
        }
      });
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _error = error is TransportFailure ? error.message : '目录读取失败。';
        });
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _fileBusy = false);
      }
    }
  }

  void _goDirectory(int direction) {
    if (!_filePanelActive) return;
    final path =
        direction < 0 ? _directoryHistory.back : _directoryHistory.forward;
    if (path != null) unawaited(_browse(path, direction));
  }

  Future<String?> _setBookmark(String path, bool saved) async {
    final repository = _bookmarkRepository;
    final handle = _bookmarkHandle;
    if (repository == null || handle == null || _bookmarkBusy) {
      return '目录收藏暂不可用，请重新核验连接。';
    }
    final generation = _generation;
    setState(() {
      _bookmarkBusy = true;
      _bookmarkError = null;
    });
    try {
      final paths = await repository.set(handle, path, saved);
      if (!mounted ||
          generation != _generation ||
          !identical(handle, _bookmarkHandle)) return '当前会话已切换。';
      setState(() => _bookmarks = paths);
      return null;
    } on ServerBookmarkFailure catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _bookmarkError = error.message;
          _bookmarks = [];
          _bookmarkHandle = null;
        });
      }
      return error.message;
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _bookmarkBusy = false);
      }
    }
  }

  Future<void> _chooseBookmark() async {
    final repository = _bookmarkRepository;
    final handle = _bookmarkHandle;
    if (repository == null ||
        handle == null ||
        _choosingBookmark ||
        _fileBusy ||
        _transferBusy ||
        _bookmarkBusy ||
        !_foreground ||
        !_visible ||
        ModalRoute.of(context)?.isCurrent == false) return;
    final generation = _generation;
    setState(() => _choosingBookmark = true);
    try {
      // Opening this dialog reads only local preferences; every location is an
      // explicit subsequent click and must still pass the current trust check.
      final paths = await repository.load(handle);
      if (!mounted ||
          generation != _generation ||
          !_foreground ||
          ModalRoute.of(context)?.isCurrent == false) return;
      setState(() => _bookmarks = paths);
      final selected = await chooseServerBookmark(context,
          endpoint: _host!.service.endpoint,
          paths: paths,
          remove: (path) => _setBookmark(path, false));
      if (selected == null ||
          !mounted ||
          generation != _generation ||
          !_foreground ||
          !_visible ||
          !identical(handle, _bookmarkHandle) ||
          ModalRoute.of(context)?.isCurrent == false) return;
      final current = await repository.load(handle);
      if (!mounted ||
          generation != _generation ||
          !_foreground ||
          !_visible ||
          ModalRoute.of(context)?.isCurrent == false ||
          !current.contains(selected)) return;
      await _browse(selected);
    } on ServerBookmarkFailure catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _bookmarkError = error.message;
          _bookmarks = [];
          _bookmarkHandle = null;
        });
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _choosingBookmark = false);
      }
    }
  }

  void _closePreview() {
    final route = _preview;
    _preview = null;
    // 仅关闭所属会话的预览，不能 pop 其他标签或系统对话框。
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

  bool _currentFile(ServerFile file) =>
      mounted &&
      _foreground &&
      _visible &&
      _tab == 1 &&
      _session != null &&
      serverHasSftp(_session!) &&
      _files.any((item) => identical(item, file));

  bool _canChecksum(ServerFile file) {
    if (_session is! ServerChecksumSession) return false;
    try {
      checkServerChecksum(file);
      return true;
    } on ServerChecksumFailure {
      return false;
    }
  }

  void _showPreview(ServerFile file,
      {bool checksum = false, bool compare = false}) {
    final session = _session;
    final host = _host;
    if ((checksum ? !_canChecksum(file) : session is! ServerPreviewSession) ||
        host == null ||
        !_currentFile(file) ||
        _fileBusy ||
        _transferBusy ||
        _entryBusy ||
        _preview != null ||
        ModalRoute.of(context)?.isCurrent != true) return;
    final directory = _directory;
    final snapshot = _files;
    bool pathMatches() =>
        _entryUnknownParent == null &&
        directory.isNotEmpty &&
        directory == _directory &&
        _path.text == directory &&
        identical(snapshot, _files) &&
        file.path == '${directory == '/' ? '' : directory}/${file.name}';
    if (!pathMatches()) {
      setState(() => _error = '目录输入或文件列表已变化，请先读取目录再预览。');
      return;
    }
    final generation = _generation;
    final bookmarks = _bookmarkRepository;
    final handle = _bookmarkHandle;
    late final DialogRoute<void> route;
    bool current() =>
        mounted &&
        _generation == generation &&
        identical(_session, session) &&
        identical(_preview, route) &&
        route.isCurrent &&
        _currentFile(file);

    // 复用 SSH 握手绑定的账号、端点和信任代次。主机被撤销后再信任相同密钥，
    // 旧会话也不能继续预览或复制。
    Future<void> checkIdentity() async {
      const denied = ServerPreviewFailure('连接授权已变化或无法核验，请重新连接。');
      if (!current() || !pathMatches() || bookmarks == null || handle == null) {
        throw denied;
      }
      try {
        await bookmarks.load(handle);
        if (!current() ||
            !pathMatches() ||
            handle != _bookmarkHandle ||
            !_stillDefined(host, _repository!)) throw denied;
      } catch (_) {
        throw denied;
      }
    }

    Future<String> readEntry(ServerFile entry) async {
      checkServerPreview(entry);
      final expected = '${directory == '/' ? '' : directory}/${entry.name}';
      if (!snapshot.any((item) => identical(item, entry)) ||
          entry.path != expected ||
          (compare && !_listingHidden && entry.name.startsWith('.'))) {
        throw const ServerPreviewFailure('文件列表已变化，请刷新目录后重新选择。');
      }
      await checkIdentity();
      final value = await (session as ServerPreviewSession)
          .preview(entry, isCurrent: () => current() && pathMatches());
      await checkIdentity();
      return value;
    }

    Future<File?> pick() async {
      if (!current() || !pathMatches() || _checksumPicker != null) return null;
      _checksumPicker = route;
      try {
        final selection = await FilePicker.platform.pickFiles(
            dialogTitle: '选择本机对照文件', allowMultiple: false, withData: false);
        // A desktop picker can return just before the resumed notification.
        for (var wait = 0;
            wait < 20 && mounted && !_visible && identical(route, _preview);
            wait++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        if (!current() || !pathMatches() || selection == null) return null;
        final path = selection.files.single.path;
        if (path == null || path.isEmpty) throw const FormatException();
        return File(path);
      } finally {
        if (identical(route, _checksumPicker)) _checksumPicker = null;
        if (mounted && !_visible && identical(route, _preview)) _closePreview();
      }
    }

    route = DialogRoute<void>(
        context: context,
        builder: (_) => compare
            ? ServerCompareDialog(
                file: file,
                endpoint: host.service.endpoint,
                files: snapshot
                    .where(
                        (item) => _listingHidden || !item.name.startsWith('.'))
                    .toList(growable: false),
                read: readEntry,
                checkIdentity: checkIdentity,
                isCurrent: () => current() && pathMatches(),
                pickLocal: Platform.isLinux || Platform.isWindows ? pick : null)
            : checksum
                ? ServerChecksumDialog(
                    pinKey: host.service.pinKey,
                    file: file,
                    endpoint: host.service.endpoint,
                    session: session as ServerChecksumSession,
                    isCurrent: () => current() && pathMatches(),
                    checkIdentity: checkIdentity,
                    pickLocal:
                        Platform.isLinux || Platform.isWindows ? pick : null)
                : ServerPreviewDialog(
                    file: file,
                    endpoint: host.service.endpoint,
                    read: () => readEntry(file),
                    checkIdentity: checkIdentity,
                    isCurrent: current));
    _preview = route;
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(Navigator.of(context).push(route));
    unawaited(route.completed.then((_) {
      if (identical(_preview, route)) _preview = null;
    }));
  }

  bool get _filePanelActive =>
      mounted &&
      _visible &&
      _foreground &&
      _tab == 1 &&
      !_expanded &&
      !_connecting &&
      !_fileBusy &&
      !_transferBusy &&
      !_choosingBookmark &&
      _route?.isCurrent == true &&
      _session != null &&
      serverHasSftp(_session!);

  void _fileField({required bool address}) {
    if (!_filePanelActive || (!address && _directory.isEmpty)) return;
    final generation = _generation;
    if (address &&
        (_listOnly || (!_directoryTools && _source?.canOpenRoot == true))) {
      setState(() {
        _directoryTools = true;
        _listOnly = false;
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_filePanelActive ||
          generation != _generation ||
          !_fileFocus.hasFocus) return;
      final focus = address ? _pathFocus : _filterFocus;
      final input = address ? _path : _fileFilter;
      if (focus.context == null) return;
      focus.requestFocus();
      input.selection =
          TextSelection(baseOffset: 0, extentOffset: input.text.length);
      unawaited(Scrollable.ensureVisible(focus.context!, alignment: 0.35));
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void _refreshDirectory() {
    if (!_filePanelActive || _directory.isEmpty) return;
    if (_path.text != _directory) {
      setState(() => _error = '地址尚未读取。按 Enter 进入该目录，或按 Esc 恢复当前路径。');
      return;
    }
    if (_targetDirectory == _directory &&
        _source?.canOpenRoot == true &&
        _session is ServerTargetSession) {
      unawaited(_openTargetRoot());
    } else {
      unawaited(_browse(_directory));
    }
  }

  void _parentDirectory() {
    if (!_filePanelActive ||
        _directory == '/' ||
        !serverBookmarkPath(_directory)) return;
    final end = _directory.lastIndexOf('/');
    unawaited(_browse(end == 0 ? '/' : _directory.substring(0, end)));
  }

  Future<void> _copyRemotePath(
      {ServerFile? file, bool nameOnly = false}) async {
    final host = _host, session = _session, handle = _bookmarkHandle;
    final bookmarks = _bookmarkRepository, repository = _repository;
    final generation = _generation, epoch = _permissionEpoch;
    final directory = _directory, snapshot = _files;
    final path = file?.path ?? directory;
    bool current() =>
        _filePanelActive &&
        _generation == generation &&
        _permissionEpoch == epoch &&
        identical(session, _session) &&
        identical(handle, _bookmarkHandle) &&
        identical(snapshot, _files) &&
        _directory == directory &&
        (file == null || _currentFile(file));
    if (!current()) return;
    bool valid() =>
        _entryUnknownParent == null &&
        _path.text == directory &&
        serverBookmarkPath(directory) &&
        serverBookmarkPath(path) &&
        (file == null ||
            (!file.name.contains('/') &&
                path == '${directory == '/' ? '' : directory}/${file.name}'));
    if (!valid()) {
      setState(() => _error = '目录或文件名无法核实，请刷新当前目录再复制。');
      return;
    }
    try {
      if (host == null ||
          session == null ||
          handle == null ||
          bookmarks == null ||
          repository == null) {
        throw const TransportFailure('连接授权无法核验。');
      }
      await bookmarks.load(handle);
      if (!current()) return;
      if (!valid() || !_stillDefined(host, repository)) {
        throw const TransportFailure('连接或文件列表已变化。');
      }
    } catch (_) {
      if (current()) setState(() => _error = '无法核实目录或连接授权，未复制。请检查地址与主机信任。');
      return;
    }
    final label = nameOnly ? '文件名' : '路径';
    try {
      await Clipboard.setData(
          ClipboardData(text: nameOnly ? file!.name : path));
      if (mounted && current()) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$label已复制。')));
      }
    } catch (_) {
      if (mounted && current()) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法复制$label，请重试。')));
      }
    }
  }

  List<PopupMenuEntry<String>> _entryActions(ServerFile file) =>
      serverFileActions(file,
          preview: _session is ServerPreviewSession,
          draft: _session is ServerDraftSession && canDraft(file),
          checksum: _canChecksum(file),
          permissions: _session is ServerPermissionSession,
          rename: _session is ServerEntrySession,
          canChange: _entryUnknownParent == null);

  void _entryAction(ServerFile file, String action) {
    if (!_filePanelActive || !_currentFile(file)) return;
    switch (action) {
      case 'preview':
        _showPreview(file);
      case 'draft':
        unawaited(_editCopy(file));
      case 'compare':
        _showPreview(file, compare: true);
      case 'checksum':
        _showPreview(file, checksum: true);
      case 'log':
        unawaited(_readLogEntry(file));
      case 'copy-name':
        unawaited(_copyRemotePath(file: file, nameOnly: true));
      case 'copy-path':
        unawaited(_copyRemotePath(file: file));
      case 'permissions':
        unawaited(_restrictPermissions(file));
      case 'rename':
        unawaited(_changeEntry(file));
      case 'details':
        unawaited(serverEntryDetails(context, _host!.service.endpoint, file));
    }
  }

  ShapeBorder get _entryMenuShape => RoundedRectangleBorder(
      side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
      borderRadius: BorderRadius.circular(10));

  Future<void> _contextMenu(ServerFile file, Offset position) async {
    if (!_filePanelActive || !_currentFile(file)) return;
    final overlay = Navigator.of(context).overlay?.context.findRenderObject();
    if (overlay is! RenderBox || !overlay.hasSize) return;
    final generation = _generation, epoch = _permissionEpoch;
    final directory = _directory, snapshot = _files;
    final action = await showMenu<String>(
        context: context,
        shape: _entryMenuShape,
        elevation: 0,
        position: RelativeRect.fromSize(
            overlay.globalToLocal(position) & Size.zero, overlay.size),
        items: _entryActions(file));
    if (action == null ||
        !mounted ||
        _generation != generation ||
        _permissionEpoch != epoch ||
        _directory != directory ||
        !identical(_files, snapshot)) return;
    _entryAction(file, action);
  }

  String? _protectedServer(ServerHost host) {
    final target = _source?.target;
    return target != null && target.stage.protected
        ? target.caption
        : widget.store.load().targets.any((item) =>
                item.service.pinKey == host.service.pinKey &&
                item.stage.protected)
            ? '这台主机也配置了受保护实例'
            : null;
  }

  Future<void> _editCopy(ServerFile file) async {
    final session = _session, host = _host, repo = _repository;
    final bookmarks = _bookmarkRepository, handle = _bookmarkHandle;
    if (session is! ServerDraftSession ||
        !canDraft(file) ||
        host == null ||
        repo == null ||
        _preview != null ||
        !_filePanelActive ||
        _entryUnknownParent != null ||
        !_currentFile(file)) return;
    if (bookmarks == null || handle == null || _sessionPin == null) {
      setState(() => _error = '无法核对主机授权，请重新连接。');
      return;
    }
    final epoch = _permissionEpoch, generation = _generation;
    final snapshot = _files, parent = _directory, pin = _sessionPin;
    bool here() =>
        mounted && generation == _generation && identical(session, _session);
    const invalid = ServerEntryFailure('文件、目录或主机授权已变化，请刷新核对。');
    final editor = session as ServerDraftSession;
    _stopFollowing();
    setState(() {
      _error = _notice = null;
      _choosingEntry = true;
    });
    var dispatched = false, refresh = false;
    try {
      final sameDeck = widget.store.configurationGuard();
      final hosts = repo.preferences.getString(ServerRepository.hostKey);
      final pins = repo.preferences.getString(ServerRepository.pinKey);
      final trust = repo.preferences.getString(ServerBookmarkRepository.key);
      bool current() {
        try {
          return here() &&
              epoch == _permissionEpoch &&
              _currentFile(file) &&
              identical(host, _host) &&
              _sessionPin == pin &&
              identical(handle, _bookmarkHandle) &&
              identical(snapshot, _files) &&
              _entryUnknownParent == null &&
              parent.isNotEmpty &&
              parent == _directory &&
              _path.text == parent &&
              file.path == '$parent/${file.name}' &&
              sameDeck() &&
              repo.preferences.getString(ServerRepository.hostKey) == hosts &&
              repo.preferences.getString(ServerRepository.pinKey) == pins &&
              repo.preferences.getString(ServerBookmarkRepository.key) == trust;
        } catch (_) {
          return false;
        }
      }

      Future<void> verify() async {
        if (!current()) throw invalid;
        await bookmarks.load(handle);
        if (!current() || !_stillDefined(host, repo)) throw invalid;
      }

      await verify();
      if (!mounted || !current() || _route?.isCurrent != true) throw invalid;
      final protected = _protectedServer(host);
      DraftReview? approved;
      late final DialogRoute<void> route;
      bool editing() =>
          current() && identical(_preview, route) && route.isCurrent;
      route = DialogRoute<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => ServerDraftDialog(
              file: file,
              endpoint: host.service.endpoint,
              protectedTarget: protected,
              isCurrent: editing,
              checkIdentity: verify,
              open: () => editor.openDraft(file, isCurrent: editing),
              taken: (name) => snapshot
                  .any((f) => f.name.toLowerCase() == name.toLowerCase()),
              confirm: (value) {
                if (editing()) approved = value;
              }));
      _preview = route;
      FocusManager.instance.primaryFocus?.unfocus();
      try {
        unawaited(Navigator.of(context).push(route));
        // removeRoute on background also disposes the route on Flutter 3.16.
        await route.completed;
      } finally {
        if (identical(_preview, route)) _preview = null;
      }
      final change = approved;
      if (change == null) return;
      bool authorized() => current() && _route?.isCurrent == true;
      await verify();
      if (!authorized() ||
          !identical(file, change.original.file) ||
          _protectedServer(host) != protected) throw invalid;
      _entryDescription = '另存副本 · ${change.path}';
      Future<void> apply() async {
        if (!authorized()) throw invalid;
        dispatched = true;
        final result = await editor.saveDraft(
            change.original, change.name, change.text,
            isCurrent: authorized, checkIdentity: verify);
        // Lost trust or an inconsistent reply after saving must never look
        // like a definite failure that is safe to repeat.
        try {
          await verify();
          if (!authorized() ||
              result.path != change.path ||
              result.size != change.size ||
              result.sha256 != change.sha256) throw invalid;
        } catch (_) {
          throw const ServerEntryFailure('副本回执待核实，请先刷新目录，不要重复提交。',
              uncertain: true);
        }
        if (result.notice.isNotEmpty) {
          throw ServerEntryFailure('副本已保存并核验。${result.notice}',
              uncertain: true);
        }
        setState(() => _notice =
            '副本已保存 · ${change.name} · 0600 · SHA-256 ${change.sha256}');
        refresh = true;
      }

      final task = Future<void>.microtask(apply);
      setState(() {
        _entryTask = task;
      });
      await task;
    } catch (error) {
      if (!here()) return;
      final unknown =
          error is ServerEntryFailure ? error.uncertain : dispatched;
      setState(() {
        _error = error is ServerEntryFailure
            ? error.message
            : unknown
                ? '副本保存结果待核实，请先刷新目录。'
                : '无法核实目录或主机身份，请重新连接。';
        if (unknown) _entryUnknownParent = parent;
      });
    } finally {
      if (here()) {
        setState(() {
          _entryTask = null;
          _choosingEntry = false;
        });
      }
    }
    if (refresh && here()) await _browse(parent);
  }

  Future<void> _restrictPermissions(ServerFile file) async {
    final session = _session;
    final host = _host;
    final parent = _directory;
    final repo = _repository;
    final bookmarks = _bookmarkRepository, handle = _bookmarkHandle;
    if (session is! ServerPermissionSession ||
        host == null ||
        repo == null ||
        !_currentFile(file) ||
        _fileBusy ||
        _transferBusy ||
        _entryUnknownParent != null ||
        _preview != null ||
        _route?.isCurrent != true) {
      return;
    }
    if (bookmarks == null || handle == null || _sessionPin == null) {
      setState(() => _error = '无法核对主机授权，请重新连接后再修改权限。');
      return;
    }
    final generation = _generation, epoch = _permissionEpoch;
    final snapshot = _files;
    final pin = _sessionPin;
    bool samePage() =>
        mounted && generation == _generation && identical(session, _session);
    bool currentEntry() =>
        samePage() &&
        epoch == _permissionEpoch &&
        identical(_host, host) &&
        _sessionPin == pin &&
        identical(handle, _bookmarkHandle) &&
        identical(_files, snapshot) &&
        _entryUnknownParent == null &&
        parent.isNotEmpty &&
        parent == _directory &&
        parent == _path.text &&
        file.path == '${parent == '/' ? '' : parent}/${file.name}' &&
        _currentFile(file);
    if (!currentEntry()) {
      setState(() => _error = '目录输入或文件列表已变化，请先刷新目录。');
      return;
    }
    _stopFollowing();
    setState(() {
      _choosingEntry = true;
      _error = _notice = null;
    });
    const invalid = ServerEntryFailure('文件选择、配置或授权已变更，请重新核实主机和目录。');
    var refresh = false;
    var dispatched = false;
    try {
      // 双来源信任、主机定义和撤权代次必须仍与本次握手一致。
      await bookmarks.load(handle);
      if (!mounted ||
          !currentEntry() ||
          !_stillDefined(host, repo) ||
          _route?.isCurrent != true) throw invalid;
      final sameDeck = widget.store.configurationGuard();
      final savedHosts = repo.preferences.getString(ServerRepository.hostKey);
      final savedPins = repo.preferences.getString(ServerRepository.pinKey);
      final trust = repo.preferences.getString(ServerBookmarkRepository.key);
      bool current() {
        try {
          return currentEntry() &&
              sameDeck() &&
              repo.preferences.getString(ServerRepository.hostKey) ==
                  savedHosts &&
              repo.preferences.getString(ServerRepository.pinKey) ==
                  savedPins &&
              repo.preferences.getString(ServerBookmarkRepository.key) == trust;
        } catch (_) {
          return false;
        }
      }

      // 即便从主机簿、其他账号或非生产实例进入，指向同一 SSH 主机的
      // 受保护实例仍然要求二次核对。不要借别名展示其他项目的名称。
      final protected = _protectedServer(host);
      final mode = await serverPermissionDialog(context,
          file: file,
          endpoint: host.service.endpoint,
          protectedTarget: protected,
          isCurrent: current);
      if (mode == null) {
        if (samePage() && !current()) throw invalid;
        return;
      }
      bool authorized() => current() && _route?.isCurrent == true;
      if (!authorized()) throw invalid;
      final invalidMode = serverPermissionError(file, mode: mode);
      if (invalidMode != null) throw ServerEntryFailure(invalidMode);
      await bookmarks.load(handle);
      if (!authorized() || !_stillDefined(host, repo)) throw invalid;

      final before = serverEntryMode(file.mode);
      final after = mode.toRadixString(8).padLeft(4, '0');
      _entryDescription = '${file.path} · $before → $after';
      Future<void> apply() async {
        if (!authorized()) throw invalid;
        dispatched = true;
        final result = await (session as ServerPermissionSession)
            .restrictPermissions(file, mode, isCurrent: authorized);
        await bookmarks.load(handle);
        if (!mounted ||
            !authorized() ||
            result.directory ||
            result.size != file.size ||
            result.modified != file.modified ||
            result.path != file.path ||
            result.mode != (0x8000 | mode)) {
          throw const ServerEntryFailure('权限修改回执无法核实，请刷新原目录检查文件权限。',
              uncertain: true);
        }
        setState(() {
          _notice = '权限已收紧 · $_entryDescription';
          // 旧权限已失效。即使后续刷新失败也不能再显示或复用原条目。
          _files = _files.where((entry) => !identical(entry, file)).toList();
        });
        refresh = true;
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(_notice!)));
      }

      // 先登记任务，再启动 I/O。断线处理可据此提示“未确认”，不自动重放。
      final task = Future<void>.microtask(apply);
      setState(() {
        _entryTask = task;
      });
      await task;
    } catch (error) {
      if (!samePage()) return;
      final uncertain =
          error is ServerEntryFailure ? error.uncertain : dispatched;
      final message = error is ServerEntryFailure
          ? error.message
          : uncertain
              ? '权限修改结果未确认，请刷新原目录核对，勿重复提交。'
              : '授权或配置无法核实，未修改权限。请重新连接。';
      setState(() {
        _error = message;
        if (uncertain) _entryUnknownParent = parent;
      });
      if (mounted && _foreground && _visible) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      }
    } finally {
      if (samePage()) {
        setState(() {
          _entryTask = null;
          _choosingEntry = false;
        });
      }
    }
    if (refresh && samePage()) await _browse(parent);
  }

  Future<void> _changeEntry([ServerFile? source]) async {
    final session = _session;
    final host = _host;
    final parent = _directory;
    if (session is! ServerEntrySession ||
        host == null ||
        parent.isEmpty ||
        _fileBusy ||
        _transferBusy ||
        _entryUnknownParent != null ||
        !_foreground) return;
    if (source != null &&
        (source.link || (!source.directory && !source.regular))) return;
    final generation = _generation;
    _stopFollowing();
    setState(() {
      _choosingEntry = true;
      _error = _notice = null;
    });
    var refresh = false;
    try {
      final name = await serverEntryTarget(context,
          endpoint: host.service.endpoint, parent: parent, source: source);
      if (name == null ||
          !mounted ||
          generation != _generation ||
          !_foreground ||
          ModalRoute.of(context)?.isCurrent == false ||
          !identical(session, _session)) return;
      final destination = '${parent == '/' ? '' : parent}/$name';
      _entryDescription =
          source == null ? '新建 $destination' : '${source.path} → $destination';
      Future<void> execute() async {
        try {
          final result = source == null
              ? await (session as ServerEntrySession)
                  .createDirectory(parent, name)
              : await (session as ServerEntrySession)
                  .renameEntry(source.snapshot, name);
          if (!mounted || generation != _generation) return;
          setState(() {
            _notice = '${source == null ? '目录已新建' : '条目已重命名'} · ${result.path}';
            if (source != null &&
                (_logPath.text == source.path ||
                    (source.directory &&
                        _logPath.text.startsWith('${source.path}/')))) {
              _logPath.text =
                  '${result.path}${_logPath.text.substring(source.path.length)}';
              _logs.clear();
              _resetLogView();
              _fileText = '';
              _readAt = null;
            }
          });
          if (_foreground) {
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text(_notice!)));
          }
          refresh = true;
        } catch (error) {
          if (mounted && generation == _generation) {
            setState(() {
              if (error is ServerEntryFailure && error.uncertain) {
                _entryUnknownParent = parent;
              }
              _error = error is TransportFailure
                  ? error.message
                  : '目录操作未确认，请刷新核对源和目标。';
            });
          }
          if (mounted && generation == _generation && _foreground) {
            ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('目录操作未确认完成，请查看详情并核对目标。')));
          }
        } finally {
          if (mounted && generation == _generation) {
            setState(() {
              _entryTask = null;
              _choosingEntry = false;
            });
          }
        }
      }

      _entryTask = execute();
      await _entryTask;
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _choosingEntry = false);
      }
    }
    if (refresh && mounted && generation == _generation) await _browse(parent);
  }

  Widget _overview(ServerSession session, ServerHost host) {
    final generation = _generation;
    final handle = _bookmarkHandle;
    final repository = _repository;
    final bookmarks = _bookmarkRepository;
    bool current() =>
        mounted &&
        generation == _generation &&
        _tab == 3 &&
        _visible &&
        _foreground &&
        !_expanded &&
        identical(_session, session) &&
        serverHasSftp(session) &&
        identical(_bookmarkHandle, handle) &&
        identical(_host, host);
    bool defined() {
      try {
        return current() &&
            repository != null &&
            _stillDefined(host, repository);
      } catch (_) {
        return false;
      }
    }

    Future<bool> authorize() async {
      if (!current() || handle == null || bookmarks == null) return false;
      try {
        await bookmarks.load(handle);
        return defined();
      } catch (_) {
        return false;
      }
    }

    return ServerOverviewPanel(
        key: ObjectKey(session),
        session: session as ServerOverviewSession,
        endpoint: host.service.pinKey,
        current: current,
        defined: defined,
        authorize: authorize);
  }

  Future<void> _readLogEntry(ServerFile file) async {
    if (!_currentFile(file) || file.link || !file.regular || file.directory) {
      return;
    }
    if (_path.text != _directory ||
        _directory.isEmpty ||
        _entryUnknownParent != null ||
        file.path != '${_directory == '/' ? '' : _directory}/${file.name}') {
      setState(() => _error = '目录已变化，请先重新读取目录。');
      return;
    }
    await _read(file.path);
  }

  // 手输路径、目录入口、跟随、续看和复制必须属于同一次已核验会话。
  Future<bool> _authorizeLog(String path) async {
    final session = _session;
    final host = _host;
    final generation = _generation;
    final repository = _repository;
    final bookmarks = _bookmarkRepository;
    final handle = _bookmarkHandle;
    bool current() =>
        mounted &&
        generation == _generation &&
        _foreground &&
        _visible &&
        _tab == 2 &&
        identical(session, _session) &&
        _logPath.text == path;
    if (!current()) return false;
    final valid = serverLogPathAllowed(path);
    if (valid &&
        session != null &&
        serverHasSftp(session) &&
        host != null &&
        repository != null &&
        bookmarks != null &&
        handle != null) {
      try {
        await bookmarks.load(handle);
        if (current() &&
            serverHasSftp(session) &&
            identical(handle, _bookmarkHandle) &&
            _stillDefined(host, repository)) return true;
      } catch (_) {
        // 授权无法核验时不保留旧日志或继续使用游标。
      }
    }
    if (current()) {
      setState(() {
        _stopFollowing();
        _logs.clear();
        _fileText = '';
        _readAt = null;
        _resetLogView();
        _error = valid ? '日志授权已变化或无法核验，请重新连接。' : serverLogPathHint;
      });
    }
    return false;
  }

  Future<void> _read([String? path, bool periodic = false]) async {
    final session = _session;
    final selectedPath = path ?? _logPath.text.trim();
    if (!_foreground ||
        !_visible ||
        session == null ||
        !serverHasSftp(session) ||
        _fileBusy ||
        _transferBusy ||
        selectedPath.isEmpty) {
      return;
    }
    final generation = _generation;
    final epoch = _followEpoch;
    if (!periodic) {
      _stopFollowing();
      _logs.clear();
    }
    setState(() {
      _fileBusy = true;
      _error = null;
      if (_logPath.text != selectedPath || path != null) {
        _stopFollowing();
        _resetLogView();
        _readAt = null;
        _fileText = '';
        _logPath.text = selectedPath;
      }
      _tab = 2;
    });
    try {
      if (!await _authorizeLog(selectedPath) ||
          (periodic && epoch != _followEpoch)) return;
      final content = await session.read(selectedPath);
      if (!mounted ||
          generation != _generation ||
          !await _authorizeLog(selectedPath)) return;
      if (mounted &&
          generation == _generation &&
          (!periodic || epoch == _followEpoch)) {
        setState(() {
          _fileText = redactPreviewConfig(serverDisplayText(content));
          _readAt = DateTime.now();
        });
      }
    } catch (error) {
      if (mounted &&
          generation == _generation &&
          (!periodic || epoch == _followEpoch)) {
        setState(() {
          _stopFollowing();
          _error = error is TransportFailure ? error.message : '文件读取失败。';
          if (_readAt != null) _error = '$_error 已停止刷新，下方保留上次读取结果。';
        });
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _fileBusy = false);
      }
    }
  }

  Future<void> _readIncremental(
      {bool restart = false, bool automatic = false}) async {
    final epoch = _followEpoch;
    final session = _session;
    final path =
        _logs.canResume && !restart ? _logs.cursor!.path : _logPath.text.trim();
    if (session is! ServerLogSession ||
        path.isEmpty ||
        _fileBusy ||
        _transferBusy) return;
    final generation = _generation;
    setState(() {
      _fileBusy = true;
      _error = null;
      _tab = 2;
      if (_logPath.text != path) {
        _resetLogView();
        _logPath.text = path;
      }
    });
    try {
      // 等待权限复核时用户也可能已经开始筛选，不能重新发起旧轮询。
      if (!await _authorizeLog(path) || (automatic && epoch != _followEpoch)) {
        return;
      }
      final applied =
          await _logs.poll(session as ServerLogSession, path, restart: restart);
      if (!mounted ||
          generation != _generation ||
          !applied ||
          !await _authorizeLog(path) ||
          !mounted ||
          generation != _generation ||
          (automatic && epoch != _followEpoch)) return;
      setState(() {
        _fileText = redactPreviewConfig(_logs.text);
        _readAt = DateTime.now();
        if (_logs.blocked) _stopFollowing();
      });
    } catch (error) {
      if (mounted &&
          generation == _generation &&
          (!automatic || epoch == _followEpoch)) {
        setState(() {
          _stopFollowing();
          _error =
              error is TransportFailure ? error.message : '增量读取失败，请核实文件和连接。';
        });
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _fileBusy = false);
      }
    }
  }

  Future<void> _stopTransfer() async {
    _transferCancel?.cancel();
    await _transferTask;
  }

  Future<void> _disconnectRequested() async {
    final generation = _generation;
    if (_transferBusy &&
        !await _confirm('取消传输并断开', '将取消本次传输并尝试清理临时文件，再关闭连接。', '取消传输并断开')) {
      return;
    }
    if (!mounted || generation != _generation) return;
    await _stopTransfer();
    // 等待旧传输清理期间 SSH 可能已经断开，用户可能已在本页重连。
    if (mounted && generation == _generation) _disconnect();
  }

  Future<void> _chooseUpload() async {
    final session = _session;
    final host = _host;
    final directory = _directory;
    if (session is! ServerFileSession ||
        host == null ||
        directory.isEmpty ||
        _fileBusy ||
        _transferBusy) return;
    final generation = _generation;
    setState(() {
      _choosingTransfer = true;
      _error = _notice = null;
    });
    try {
      final chosen = await FilePicker.platform
          .pickFiles(allowMultiple: false, withData: false);
      final path = chosen?.files.single.path;
      if (path == null || !mounted || generation != _generation) return;
      final file = File(path);
      final choice = await serverTransferTarget(context,
          upload: true,
          name: file.uri.pathSegments.last,
          source: file.path,
          destination: '${host.service.endpoint}:$directory');
      if (choice == null || !mounted || generation != _generation) return;
      final target = '${directory == '/' ? '' : directory}/${choice.name}';
      await _runTransfer(
          (cancel, progress) => (session as ServerFileSession)
              .upload(file, target, cancel: cancel, onProgress: progress),
          target,
          generation);
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _error = '无法选择上传文件，请检查系统文件选择器。');
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _choosingTransfer = false);
      }
    }
  }

  Future<void> _batchTransfer(List<ServerFile> visible,
      {bool upload = false}) async {
    final session = _session;
    final host = _host;
    final directory = _directory;
    final snapshot = _files;
    if ((upload
            ? session is! ServerUploadSession
            : Platform.isMacOS || session is! ServerFileSession) ||
        host == null ||
        _fileBusy ||
        _transferBusy ||
        _batchAvailable != null ||
        _entryUnknownParent != null ||
        directory.isEmpty ||
        !_foreground ||
        !_visible ||
        _tab != 1 ||
        ModalRoute.of(context)?.isCurrent != true) return;
    if (_path.text != directory) {
      setState(() => _error = '目录输入已变化，请先读取目录再选择文件。');
      return;
    }
    final generation = _generation;
    final handle = _bookmarkHandle;
    final bookmarks = _bookmarkRepository;
    final available = _batchAvailable = ValueNotifier(true);
    bool current() =>
        mounted &&
        available.value &&
        _visible &&
        _foreground &&
        generation == _generation &&
        identical(_session, session) &&
        serverHasSftp(session!) &&
        identical(_files, snapshot) &&
        directory == _directory &&
        directory == _path.text &&
        _tab == 1;
    Future<bool> authorize() async {
      if (!current()) return false;
      try {
        if (bookmarks != null &&
            handle != null &&
            identical(handle, _bookmarkHandle)) {
          await bookmarks.load(handle);
          if (current() && _stillDefined(host, _repository!)) return true;
        }
      } catch (_) {
        // 信任记录损坏、修改或被撤销时，本批不能再发起新文件或发布暂存文件。
      }
      if (mounted && identical(_batchAvailable, available)) {
        available.value = false;
      }
      return false;
    }

    ServerUploadBatch? submitted;
    Future<void> track(
        ServerTransferCancel cancel, Future<void> Function() start) async {
      if (!current() || _transferTask != null) return;
      _transferCancel = cancel;
      final task = _transferTask = start();
      try {
        await task;
      } finally {
        if (mounted && identical(_transferTask, task)) {
          _transferTask = null;
          _transferCancel = null;
        }
      }
    }

    setState(() {
      _choosingTransfer = true;
      _notice = _error = null;
    });
    FocusManager.instance.primaryFocus?.unfocus();
    final route = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => upload
            ? ServerUploadDialog(
                endpoint: host.service.endpoint,
                directory: directory,
                session: session as ServerUploadSession,
                available: available,
                current: current,
                authorize: authorize,
                run: (batch, cancel, refresh) => track(cancel, () {
                      submitted = batch;
                      return batch.run(
                          cancel: cancel,
                          isCurrent: current,
                          onChanged: refresh);
                    }))
            : ServerBatchDialog(
                endpoint: host.service.endpoint,
                directory: directory,
                files: visible,
                session: session as ServerFileSession,
                available: available,
                current: current,
                authorize: authorize,
                run: (batch, folder, cancel, refresh) => track(
                    cancel,
                    () => batch.run(folder,
                        cancel: cancel,
                        isCurrent: current,
                        onChanged: refresh))));
    var refresh = false;
    try {
      await Navigator.of(context).push(route);
      await route.completed;
      if (submitted != null && current()) refresh = await authorize();
    } finally {
      if (identical(_batchAvailable, available)) _batchAvailable = null;
      available.dispose();
      if (mounted && generation == _generation) {
        setState(() {
          _choosingTransfer = false;
          final batch = submitted;
          if (batch != null) {
            _notice = '批量上传 · 已上传 ${batch.saved} / ${batch.items.length} 项'
                "${batch.uncertain > 0 ? ' · ${batch.uncertain} 项待核实，请检查远端目录，勿重复上传。' : ''}";
          }
        });
      }
    }
    if (refresh &&
        mounted &&
        generation == _generation &&
        identical(session, _session)) {
      await _browse(directory);
    }
  }

  Future<void> _chooseDownload(ServerFile remote) async {
    if (Platform.isMacOS) return;
    final session = _session;
    final host = _host;
    if (session is! ServerFileSession ||
        host == null ||
        remote.directory ||
        remote.link ||
        _fileBusy ||
        _transferBusy) return;
    final generation = _generation;
    final listed = _files;
    final folder = _directory;
    final handle = _bookmarkHandle;
    final bookmarks = _bookmarkRepository;
    // Native pickers can temporarily move the application out of focus. A
    // separate epoch below starts when the user sees the in-app confirmation.
    var confirmed = false;
    bool current() =>
        mounted &&
        _visible &&
        _foreground &&
        (confirmed || _tab == 1) &&
        serverHasSftp(session!) &&
        generation == _generation &&
        identical(session, _session) &&
        identical(host, _host) &&
        identical(listed, _files) &&
        folder.isNotEmpty &&
        folder == _directory &&
        folder == _path.text &&
        _entryUnknownParent == null &&
        remote.regular &&
        remote.size >= 0 &&
        remote.path == '${folder == '/' ? '' : folder}/${remote.name}' &&
        listed.any((entry) => identical(entry, remote)) &&
        listed.where((entry) => entry.path == remote.path).length == 1;

    if (!current()) {
      setState(() => _error = '目录输入或文件列表已变化，请先读取目录再下载。');
      return;
    }
    setState(() {
      _choosingTransfer = true;
      _error = _notice = null;
    });
    try {
      final directory =
          await FilePicker.platform.getDirectoryPath(dialogTitle: '选择下载保存目录');
      if (directory == null || !mounted || generation != _generation) return;
      for (var wait = 0; wait < 20 && mounted && !_visible; wait++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final epoch = _permissionEpoch;
      final download = session as ServerFileSession;
      Future<bool> authorized() async {
        if (!current() ||
            epoch != _permissionEpoch ||
            handle == null ||
            bookmarks == null ||
            _route?.isCurrent != true) return false;
        try {
          await bookmarks.load(handle);
          return current() &&
              epoch == _permissionEpoch &&
              _route?.isCurrent == true &&
              identical(handle, _bookmarkHandle) &&
              identical(bookmarks, _bookmarkRepository) &&
              _checkSessionTrust();
        } catch (_) {
          return false;
        }
      }

      const denied = ServerTransferFailure('授权或文件列表已变化，请重新核对下载。');
      if (!await authorized()) throw denied;
      if (!mounted) return;
      final observed = session is ServerDownloadHistory
          ? (session as ServerDownloadHistory).observedSha256(remote)
          : null;
      final choice = await serverTransferTarget(context,
          upload: false,
          name: remote.name,
          size: remote.size,
          observedSha256: observed,
          source: '${host.service.endpoint}:${remote.path}',
          destination: directory);
      if (choice == null || !mounted || generation != _generation) return;
      if (!await authorized()) throw denied;
      if (!mounted) return;
      final file = File.fromUri(Directory(directory)
          .uri
          .resolveUri(Uri(pathSegments: [choice.name])));
      if (observed != null && observed != choice.sha256) throw denied;
      final snapshot = remote.downloadSnapshot(choice.sha256);
      confirmed = true;
      await _runTransfer((cancel, progress) async {
        final result = await download.download(remote.path, file,
            expected: snapshot, cancel: cancel, onProgress: progress);
        if (result.path != file.path ||
            result.size != remote.size ||
            result.sha256.length != 64 ||
            !RegExp(r'^[a-f0-9]{64}$').hasMatch(result.sha256) ||
            (choice.sha256 != null && choice.sha256 != result.sha256)) {
          throw const ServerTransferFailure('保存结果与所选文件不一致，请核实本机目录。',
              uncertain: true);
        }
        return result;
      }, file.path, generation, authorize: authorized);
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() => _error = error is ServerTransferFailure
            ? error.message
            : '无法选择下载目录，请检查系统文件选择器。');
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _choosingTransfer = false);
      }
    }
  }

  Future<void> _runTransfer(
      Future<ServerTransferResult> Function(
              ServerTransferCancel, ServerTransferProgress)
          operation,
      String target,
      int generation,
      {Future<bool> Function()? authorize}) async {
    final cancel = _transferCancel =
        ServerTransferCancel(beforeSave: authorize, beforePublish: authorize);
    final progress = ServerProgress(target);
    setState(() => _transferView = progress);
    Future<void> execute() async {
      try {
        final result = await operation(cancel, (done, total, phase) {
          if (mounted && generation == _generation && !cancel.cancelled) {
            progress.update(done, total, phase);
          }
        });
        if (mounted && generation == _generation) {
          setState(() {
            _notice =
                '文件传输完成 · ${result.size} B\n${result.path}\nSHA-256 ${result.sha256}${result.notice.isEmpty ? '' : '\n${result.notice}'}';
          });
          if (_foreground) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text(
                    result.notice.isEmpty ? '文件传输完成' : '文件传输完成，暂存清理需核对详情')));
          }
        }
      } catch (error) {
        if (mounted && generation == _generation) {
          final cleanCancel = error is ServerTransferFailure &&
              error.cancelled &&
              !error.uncertain &&
              !error.cleanupPending;
          final message =
              error is TransportFailure ? error.message : '传输失败，未确认完成，请核实目标文件。';
          setState(() {
            if (cleanCancel) {
              _notice = message;
            } else {
              _error = message;
            }
          });
          // 文件页原位展示干净取消。已落盘或需处理的情况仍需提醒核对。
          if (_foreground && (!cleanCancel || _tab != 1)) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text(cleanCancel ? message : '传输未确认完成，请查看详情并核对目标文件')));
          }
        }
      } finally {
        if (mounted && generation == _generation) {
          setState(() {
            _transferTask = null;
            _transferCancel = null;
            _transferView = null;
          });
        }
        progress.dispose();
      }
    }

    _transferTask = execute();
    await _transferTask;
  }

  void _send() {
    final session = _session;
    if (!_canInput || session == null || _tab != 0) return;
    final value = _command.text;
    _command.clear();
    try {
      session.send(value);
    } catch (error) {
      setState(
          () => _error = error is TransportFailure ? error.message : '命令发送失败。');
    }
  }

  Widget _textOutput(String value, String empty,
          {required String key, bool latest = false}) =>
      Container(
          key: ValueKey(key),
          height: 300,
          decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.onSurface.withOpacity(0.035),
              borderRadius: BorderRadius.circular(6)),
          padding: const EdgeInsets.all(12),
          child: SingleChildScrollView(
              primary: false,
              reverse: latest,
              child: SelectableText(value.isEmpty ? empty : value,
                  style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 13,
                      height: 1.5,
                      color: Theme.of(context).colorScheme.onSurface))));

  Widget _directoryPathField() => CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): () {
              if (_filePanelActive && _path.text != _directory) {
                _path.value = TextEditingValue(
                    text: _directory,
                    selection:
                        TextSelection.collapsed(offset: _directory.length));
              }
            }
          },
          child: TextField(
              key: const ValueKey('server.path'),
              focusNode: _pathFocus,
              controller: _path,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              enabled: !_fileBusy && !_transferBusy,
              onSubmitted:
                  _fileBusy || _transferBusy ? null : (value) => _browse(value),
              decoration: const InputDecoration(
                  isDense: true, labelText: '远端目录', hintText: '留空为账号主目录')));

  @override
  Widget build(BuildContext context) {
    final connected = _session != null;
    final scope = ServerTabScope.maybeOf(context);
    final selectedHost = _host;
    scope?.report(
        selectedHost?.name ?? '',
        selectedHost?.service.endpoint ?? '',
        _connecting,
        connected,
        _transferBusy,
        disconnected: _canReconnect,
        remembered: _password != null,
        retired: _retired,
        askingForAuth: _awaitingCredentials,
        suspendInput: _freezeInput,
        terminalGeneration: _terminal?.open == true &&
                _tab == 0 &&
                !_split &&
                !_fileBusy &&
                !_openingRoot &&
                !_transferBusy &&
                !_connecting
            ? _generation
            : null);
    // PTY 刚退出时，先撤下旁观画面，不能露出该页的重连或文件操作。
    if (scope != null &&
        scope.tiled &&
        !scope.active &&
        scope.tab.terminalGeneration == null) return const SizedBox.shrink();
    return LayoutBuilder(
        builder: (context, bounds) =>
            _panes(context, bounds, scope, selectedHost));
  }

  Widget _panes(BuildContext context, BoxConstraints bounds,
      ServerTabScope? scope, ServerHost? selectedHost) {
    final session = _session;
    final connected = session != null;
    final hasFiles = session != null && serverHasSftp(session);
    final canPreview = session is ServerPreviewSession;
    final hasShell = session != null && serverHasTerminal(session);
    final terminal = hasShell ? _terminal : null;
    final source = _source;
    Widget instance({bool compact = false}) => ServerTargetPanel(
        source: source!,
        connected: connected,
        compact: compact,
        // 平铺保留项目和保护标记。切回单页才提供项目文件和日志操作。
        files: hasFiles && scope?.tiled != true,
        directory: session is ServerTargetSession,
        blocked: _fileBusy ||
            _transferBusy ||
            _choosingBookmark ||
            _entryUnknownParent != null,
        openRoot: _openTargetRoot,
        readLog: () => _read(source.target.service.logFile));
    final projectFiles =
        source != null && source.canOpenRoot && session is ServerTargetSession;
    final showTools =
        !projectFiles || _directoryTools || _entryUnknownParent != null;
    final collapsed = _listOnly &&
        !projectFiles &&
        _entryUnknownParent == null &&
        serverBookmarkPath(_directory);
    Widget trail() => ServerDirectoryTrail(
        key: const ValueKey('server.directory-current'),
        directory: _directory,
        enabled: !_fileBusy && !_transferBusy,
        copy: () => unawaited(_copyRemotePath()),
        refresh: _refreshDirectory,
        browse: (path) => unawaited(_browse(path)),
        collapsed: collapsed,
        toggleTools: projectFiles || _entryUnknownParent != null
            ? null
            : () {
                if (!_filePanelActive) return;
                if (_path.text != _directory && !collapsed) {
                  setState(() => _error = '地址尚未读取，请先按 Enter 或 Esc 核对目录。');
                  return;
                }
                _fileFocus.requestFocus();
                setState(() => _listOnly = !collapsed);
              });
    final allowSplit = hasFiles &&
        terminal != null &&
        bounds.maxWidth >= 1080 &&
        bounds.maxHeight >= 410;
    final split = allowSplit && _split && !_expanded;
    final showTerminal = _tab == 0 || split || _expanded;
    _terminal?.enableInput(_visible && _foreground && hasShell && showTerminal);
    Widget shell() => InteractiveTerminal(
        live: terminal!,
        endpoint: selectedHost!.service.endpoint,
        expanded: _expanded,
        fontSize: widget.store.preferences().terminalFontSize,
        onExpand: () => setState(() => _expanded = !_expanded));
    Widget forgetPassword() => TextButton.icon(
        key: const ValueKey('server.forgetPassword'),
        onPressed: _connecting ? null : _forgetPassword,
        icon: const Icon(Icons.key_off_outlined, size: 18),
        label: const Text('忘记密码'));

    Widget modes() => Wrap(spacing: 8, runSpacing: 8, children: [
          if (!hasShell && hasFiles) const Chip(label: Text('仅 SFTP')),
          if (hasShell && !hasFiles) const Chip(label: Text('仅终端')),
          for (final (tab, title) in [
            if (hasShell && hasFiles) (0, '终端'),
            if (hasFiles) ...[(1, '文件'), (2, '日志')],
            if (hasFiles && session is ServerOverviewSession) (3, '概况')
          ])
            ChoiceChip(
                label: Text(title),
                selected: _tab == tab,
                showCheckmark: false,
                onSelected: _entryBusy ||
                        _openingRoot ||
                        _choosingTransfer ||
                        (tab == 3 && _fileBusy) ||
                        (_transferBusy && (tab >= 2 || terminal == null))
                    ? null
                    : (_) {
                        setState(() {
                          if (tab != 2) _stopFollowing();
                          if (tab == 0 || !allowSplit) _split = false;
                          _tab = tab;
                        });
                        if (tab == 1 && _directory.isEmpty && !_fileBusy) {
                          unawaited(_browse());
                        }
                      }),
          if (_password != null &&
              (source != null || (showTerminal && !split && terminal != null)))
            forgetPassword(),
          if (allowSplit)
            FilterChip(
              key: const ValueKey('server.split'),
              label: const Text('并排'),
              avatar: const Icon(Icons.vertical_split_outlined, size: 17),
              selected: split,
              onSelected: _entryBusy || _choosingTransfer
                  ? null
                  : (value) {
                      setState(() {
                        _split = value;
                        if (value && _tab == 0) _tab = 1;
                      });
                      if (value &&
                          _tab == 1 &&
                          _directory.isEmpty &&
                          !_fileBusy &&
                          !_transferBusy) {
                        unawaited(_browse());
                      }
                    },
            ),
          if (source != null && (!showTerminal || split || terminal == null))
            TextButton.icon(
                key: const ValueKey('server.connect'),
                style: TextButton.styleFrom(
                    foregroundColor:
                        Theme.of(context).colorScheme.onSurfaceVariant),
                onPressed: _entryBusy ? null : _disconnectRequested,
                icon: const Icon(Icons.link_off, size: 17),
                label: const Text('断开连接')),
          if (_transferView case final view?)
            if (_tab == 0)
              TextButton(
                  key: const ValueKey('server.activeTransfer'),
                  onPressed: () => setState(() => _tab = 1),
                  child: ListenableBuilder(
                      listenable: view,
                      builder: (_, __) => Text(view.summary))),
        ]);
    if ((_tab == 0 || _expanded) &&
        !split &&
        terminal != null &&
        selectedHost != null) {
      return Scaffold(
          appBar: scope == null ? AppBar(title: const Text('远程连接')) : null,
          body: SafeArea(
              child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: LayoutBuilder(builder: (context, box) {
                    final showModes = scope?.tiled != true &&
                        !_expanded &&
                        box.maxHeight > 265;
                    final captionFits =
                        (scope?.tiled == true || box.maxHeight > 330) &&
                            MediaQuery.textScalerOf(context).scale(14) <= 28;
                    final column = Column(children: [
                      if (source != null && captionFits)
                        instance(compact: true),
                      if (showModes)
                        Row(children: [
                          Expanded(
                              child: SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  child: modes())),
                          IconButton(
                              key: const ValueKey('server.connect'),
                              tooltip: '断开连接',
                              onPressed: _disconnectRequested,
                              icon: const Icon(Icons.link_off)),
                        ]),
                      Expanded(child: shell()),
                    ]);
                    if (box.maxHeight >= 176) return column;
                    return SingleChildScrollView(
                        child: SizedBox(height: 176, child: column));
                  }))));
    }
    final saved = _saved.any((h) => h.id == _selected);
    final listing = serverListing(_files,
        query: _fileFilter.text,
        sort: _listingSort,
        ascending: _listingAscending,
        onlySharedWrites: _onlySharedWrites,
        showHidden: _listingHidden);
    final filteredFiles = listing.files;
    final table = connected &&
        _tab == 1 &&
        !split &&
        bounds.maxWidth >= 980 &&
        MediaQuery.textScalerOf(context).scale(14) <= 16;
    List<Widget> tools(Widget? main, Widget? actions,
        {bool firstActions = false, double gap = 8}) {
      if (main == null) return [if (actions != null) actions];
      if (actions == null) return [main];
      if (!table) {
        return [
          firstActions ? actions : main,
          SizedBox(height: gap),
          firstActions ? main : actions
        ];
      }
      final controls = ConstrainedBox(
          constraints:
              BoxConstraints(maxWidth: bounds.maxWidth.clamp(0, 1200) * 0.66),
          child: actions);
      return [
        Row(children: [
          if (firstActions) ...[controls, const SizedBox(width: 12)],
          Expanded(child: main),
          if (!firstActions) ...[const SizedBox(width: 12), controls]
        ])
      ];
    }

    // Keep the SFTP address and filter mounted while a nested file list is scrolled.
    Widget pageList(List<Widget> children) => ListView(
        cacheExtent: _tab == 1 ? 1300 : null,
        padding: const EdgeInsets.all(20),
        children: children);
    final panel = _loading
        ? const Center(child: CircularProgressIndicator())
        : Align(
            key: ValueKey(_canReconnect),
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1200),
              child: pageList([
                if (source != null && selectedHost != null) instance(),
                if (_canReconnect) ...[
                  Text('已断开 · ${selectedHost!.service.endpoint}',
                      key: const ValueKey('server.disconnected'),
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 6),
                  Text(_password == null
                      ? '重新连接需再次认证并核对主机指纹。终端输入和输出已清空，不会重发命令或自动读取文件。'
                      : '点「重新连接」将使用此标签的临时密码，仍会核对主机指纹。不会重发命令或自动读取文件。'),
                  const SizedBox(height: 16),
                ] else if (!connected && source == null) ...[
                  const Text('独立服务器会话',
                      style:
                          TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  const Text('无需创建项目。终端与发布操作相互独立；文件传输须选定目标并确认，输出和输入不写入本机历史。'),
                  const SizedBox(height: 16),
                ],
                ...tools(
                    source != null
                        ? null
                        : _hosts.isNotEmpty
                            ? InputDecorator(
                                decoration: InputDecoration(
                                    labelText: '服务器', isDense: table),
                                child: DropdownButtonHideUnderline(
                                    child: DropdownButton<String>(
                                        key: const ValueKey('server.host'),
                                        value: _selected,
                                        hint: const Text('请选择服务器'),
                                        isDense: true,
                                        isExpanded: true,
                                        items: [
                                          for (final host in _hosts)
                                            DropdownMenuItem(
                                                value: host.id,
                                                child: Text(
                                                    '${host.name} · ${host.service.endpoint}',
                                                    overflow:
                                                        TextOverflow.ellipsis))
                                        ],
                                        onChanged: _connecting || _entryBusy
                                            ? null
                                            : _select)))
                            : const Padding(
                                padding: EdgeInsets.symmetric(vertical: 12),
                                child: Text('尚未配置服务器，请添加主机连接。')),
                    source != null && connected
                        ? null
                        : Wrap(spacing: 8, runSpacing: 8, children: [
                            FilledButton.icon(
                                style: table
                                    ? FilledButton.styleFrom(
                                        backgroundColor: Theme.of(context)
                                            .colorScheme
                                            .surfaceVariant,
                                        foregroundColor: Theme.of(context)
                                            .colorScheme
                                            .onSurfaceVariant)
                                    : null,
                                key: const ValueKey('server.connect'),
                                onPressed:
                                    _connecting || _entryBusy || _host == null
                                        ? null
                                        : connected
                                            ? _disconnectRequested
                                            : _connect,
                                icon: Icon(
                                    connected
                                        ? Icons.link_off
                                        : _canReconnect
                                            ? Icons.refresh
                                            : Icons.link,
                                    size: 18),
                                label: Text(_connecting
                                    ? (_awaitingCredentials ? '等待授权' : '正在连接…')
                                    : connected
                                        ? '断开连接'
                                        : _canReconnect
                                            ? '重新连接'
                                            : '连接服务器')),
                            if (_connecting &&
                                !_awaitingCredentials &&
                                !connected)
                              TextButton(
                                  key: const ValueKey('server.cancel-opening'),
                                  onPressed: _cancelOpening,
                                  child: const Text('取消连接')),
                            if (_password != null) forgetPassword(),
                            if (_hosts.length > 1)
                              TextButton.icon(
                                  key: const ValueKey('server.search'),
                                  onPressed: _connecting || _entryBusy
                                      ? null
                                      : _searchHosts,
                                  icon: const Icon(Icons.search, size: 18),
                                  label: const Text('查找主机')),
                            if (!connected && source == null) ...[
                              OutlinedButton.icon(
                                  onPressed: _connecting || _repository == null
                                      ? null
                                      : () => _manage(),
                                  icon: const Icon(Icons.add, size: 18),
                                  label: const Text('添加主机')),
                              TextButton(
                                  onPressed: connected || _connecting || !saved
                                      ? null
                                      : () => _manage(edit: true),
                                  child: const Text('编辑主机')),
                              TextButton(
                                  onPressed: connected || _connecting || !saved
                                      ? null
                                      : _remove,
                                  child: const Text('移除主机')),
                              if (_host != null &&
                                  _repository?.pins
                                          .containsKey(_host!.service.pinKey) ==
                                      true)
                                TextButton(
                                    onPressed: connected || _connecting
                                        ? null
                                        : _forgetPin,
                                    child: const Text('移除指纹')),
                            ]
                          ]),
                    gap: 12),
                if (_error != null)
                  Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: SelectableText(_error!,
                          key: const ValueKey('server.error'),
                          style: TextStyle(
                              color: Theme.of(context).colorScheme.error))),
                if (_entryTask != null) ...[
                  const SizedBox(height: 12),
                  const LinearProgressIndicator(minHeight: 2),
                  Text('正在执行目录操作 · $_entryDescription',
                      key: const ValueKey('server.entry-progress')),
                  const Text('请等待结果；发出后不能撤销或重复提交。'),
                ],
                if (_entryUnknownParent != null) ...[
                  Text('上次目录操作未确认，请先刷新 $_entryUnknownParent 核对源与目标。',
                      key: const ValueKey('server.entry-review')),
                  Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton(
                          key: const ValueKey('server.entry-review-refresh'),
                          onPressed: _fileBusy || _transferBusy
                              ? null
                              : () => _browse(_entryUnknownParent),
                          child: const Text('刷新并核对目录'))),
                ],
                if (_notice != null)
                  Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: SelectableText(_notice!,
                          key: const ValueKey('server.transfer-result'))),
                if (_transferView case final view?) ...[
                  const SizedBox(height: 12),
                  ServerProgressView(view,
                      cancel: () => _transferCancel?.cancel()),
                ],
                if ((_connecting && !_awaitingCredentials) || _openingRoot)
                  const Padding(
                      padding: EdgeInsets.only(top: 12),
                      child: LinearProgressIndicator(minHeight: 2)),
                if (connected) ...[
                  SizedBox(height: source == null ? (table ? 10 : 20) : 0),
                  if (table)
                    Row(children: [
                      Expanded(child: modes()),
                      if (showTools)
                        Text('Ctrl+L 目录     Ctrl+F 筛选     F5 刷新     右键或长按查看操作',
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant)),
                    ])
                  else
                    modes(),
                  if (_shellEnded)
                    const Padding(
                        padding: EdgeInsets.only(top: 8),
                        child: Text('终端已结束，文件通道仍可使用。如需新终端，请先断开连接，再重新连接并认证。')),
                  const SizedBox(height: 16),
                  if (_tab == 0) ...[
                    const Text('文本交互终端 · 逐行发送，不提供命令历史；全屏终端程序请使用专用终端。'),
                    const SizedBox(height: 8),
                    _textOutput(serverDisplayText(_output), '等待服务器输出…',
                        key: 'server.terminal', latest: true),
                    const SizedBox(height: 12),
                    TextField(
                        key: const ValueKey('server.command'),
                        controller: _command,
                        autocorrect: false,
                        enableSuggestions: false,
                        enableIMEPersonalizedLearning: false,
                        maxLength: 16384,
                        onSubmitted: (_) => _send(),
                        decoration: const InputDecoration(
                            labelText: '终端输入',
                            counterText: '',
                            hintText: '输入后按 Enter 发送')),
                    Wrap(spacing: 8, children: [
                      FilledButton(onPressed: _send, child: const Text('发送')),
                      OutlinedButton(
                          onPressed: () {
                            try {
                              if (_canInput && _tab == 0) _session?.interrupt();
                            } catch (_) {
                              setState(() => _error = '无法发送中断，请断开后重新连接。');
                            }
                          },
                          child: const Text('Ctrl+C')),
                      TextButton(
                          onPressed: () => setState(() => _output = ''),
                          child: const Text('清空输出')),
                    ]),
                  ] else if (_tab == 3 &&
                      session is ServerOverviewSession &&
                      selectedHost != null) ...[
                    _overview(session, selectedHost),
                  ] else if (_tab == 1) ...[
                    if (projectFiles) ...[
                      Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (_directory.isEmpty && !_fileBusy)
                              TextButton.icon(
                                  key: const ValueKey('server.target.home'),
                                  onPressed:
                                      _transferBusy ? null : () => _browse('.'),
                                  icon:
                                      const Icon(Icons.home_outlined, size: 18),
                                  label: const Text('打开主目录')),
                            if (!showTools && _directory.isNotEmpty) ...[
                              Text(_directory,
                                  key: const ValueKey(
                                      'server.directory-current'),
                                  style:
                                      Theme.of(context).textTheme.titleSmall),
                              IconButton(
                                  tooltip: '刷新当前目录',
                                  onPressed: _fileBusy || _transferBusy
                                      ? null
                                      : _targetDirectory == _directory
                                          ? _openTargetRoot
                                          : () => _browse(_directory),
                                  icon: const Icon(Icons.refresh, size: 19)),
                            ],
                            TextButton.icon(
                                key: const ValueKey('server.target.tools'),
                                onPressed: _fileBusy ||
                                        _transferBusy ||
                                        _entryUnknownParent != null
                                    ? null
                                    : () => setState(() {
                                          _directoryTools = !_directoryTools;
                                          if (!_directoryTools) {
                                            _path.text = _directory;
                                          }
                                        }),
                                icon: Icon(
                                    showTools ? Icons.expand_less : Icons.tune,
                                    size: 18),
                                label: Text(showTools ? '收起目录工具' : '路径、收藏与传输')),
                          ]),
                      if (_directory.isEmpty &&
                          !_fileBusy &&
                          !showTools &&
                          _error == null)
                        const Text('尚未读取文件。可打开实例的部署目录，或展开目录工具访问其他位置。'),
                    ],
                    if (collapsed) ...[
                      trail(),
                      const SizedBox(height: 6)
                    ] else if (showTools) ...[
                      if (!table || Platform.isMacOS) ...[
                        Text('SFTP · '
                            '${canPreview ? "点文件只读预览小文本，日志文件可从条目菜单打开。" : "点文件预览日志。"}'
                            '${Platform.isMacOS ? "当前 macOS 沙箱只读本机所选文件，可上传，无法下载。" : "传输不覆盖同名文件。"}'),
                        const SizedBox(height: 12),
                      ],
                      ...tools(
                          _directory.isEmpty ? null : trail(),
                          Wrap(
                              spacing: 8,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                IconButton(
                                    key:
                                        const ValueKey('server.directory-back'),
                                    tooltip: '后退（Alt+←）',
                                    onPressed: _fileBusy ||
                                            _transferBusy ||
                                            _directoryHistory.back == null
                                        ? null
                                        : () => _goDirectory(-1),
                                    icon:
                                        const Icon(Icons.arrow_back, size: 20)),
                                IconButton(
                                    key: const ValueKey(
                                        'server.directory-forward'),
                                    tooltip: '前进（Alt+→）',
                                    onPressed: _fileBusy ||
                                            _transferBusy ||
                                            _directoryHistory.forward == null
                                        ? null
                                        : () => _goDirectory(1),
                                    icon: const Icon(Icons.arrow_forward,
                                        size: 20)),
                                OutlinedButton.icon(
                                    key: const ValueKey(
                                        'server.bookmark-toggle'),
                                    onPressed: _fileBusy ||
                                            _transferBusy ||
                                            _bookmarkBusy ||
                                            _choosingBookmark ||
                                            _bookmarkHandle == null ||
                                            !serverBookmarkPath(_directory)
                                        ? null
                                        : () => _setBookmark(_directory,
                                            !_bookmarks.contains(_directory)),
                                    icon: Icon(
                                        _bookmarks.contains(_directory)
                                            ? Icons.bookmark
                                            : Icons.bookmark_add_outlined,
                                        size: 18),
                                    label: Text(_bookmarks.contains(_directory)
                                        ? '取消收藏'
                                        : '收藏当前目录')),
                                OutlinedButton.icon(
                                    key: const ValueKey('server.bookmarks'),
                                    onPressed: _fileBusy ||
                                            _transferBusy ||
                                            _bookmarkBusy ||
                                            _choosingBookmark ||
                                            _bookmarkHandle == null
                                        ? null
                                        : _chooseBookmark,
                                    icon: const Icon(
                                        Icons.folder_special_outlined,
                                        size: 18),
                                    label: Text('常用目录（${_bookmarks.length}）')),
                              ]),
                          firstActions: true),
                      if (_bookmarkError != null)
                        Text(_bookmarkError!,
                            key: const ValueKey('server.bookmark-error'),
                            style: TextStyle(
                                color: Theme.of(context).colorScheme.error)),
                      if (_bookmarkBusy)
                        const LinearProgressIndicator(minHeight: 2),
                      const SizedBox(height: 8),
                      ...tools(
                          _directoryPathField(),
                          Wrap(spacing: 8, children: [
                            OutlinedButton(
                                onPressed: _fileBusy || _transferBusy
                                    ? null
                                    : () => _browse(),
                                child: const Text('读取目录')),
                            TextButton(
                                onPressed: _fileBusy ||
                                        _transferBusy ||
                                        _directory.isEmpty ||
                                        _directory == '/'
                                    ? null
                                    : _parentDirectory,
                                child: const Text('上级目录')),
                            TextButton(
                                onPressed: _fileBusy || _transferBusy
                                    ? null
                                    : () => _browse('.'),
                                child: const Text('主目录')),
                            if (!Platform.isMacOS &&
                                _session is ServerFileSession)
                              OutlinedButton.icon(
                                  key: const ValueKey('server.batch'),
                                  onPressed: _fileBusy ||
                                          _transferBusy ||
                                          _entryUnknownParent != null ||
                                          _directory.isEmpty ||
                                          !filteredFiles.any((file) =>
                                              batchDownloadable(
                                                  _directory, file))
                                      ? null
                                      : () => _batchTransfer(filteredFiles),
                                  icon: const Icon(Icons.download_outlined,
                                      size: 18),
                                  label: const Text('批量下载')),
                            if (_session is ServerFileSession)
                              OutlinedButton.icon(
                                  key: const ValueKey('server.upload'),
                                  onPressed: _fileBusy ||
                                          _transferBusy ||
                                          _directory.isEmpty ||
                                          _entryUnknownParent != null
                                      ? null
                                      : _chooseUpload,
                                  icon: const Icon(Icons.upload_file, size: 18),
                                  label: const Text('上传文件')),
                            if (_session is ServerUploadSession)
                              OutlinedButton.icon(
                                  key: const ValueKey('server.uploadBatch'),
                                  onPressed: _fileBusy ||
                                          _transferBusy ||
                                          _directory.isEmpty ||
                                          _entryUnknownParent != null
                                      ? null
                                      : () => _batchTransfer(const [],
                                          upload: true),
                                  icon: const Icon(
                                      Icons.drive_folder_upload_outlined,
                                      size: 18),
                                  label: const Text('批量上传')),
                            if (_session is ServerEntrySession)
                              OutlinedButton.icon(
                                  key: const ValueKey('server.mkdir'),
                                  onPressed: _fileBusy ||
                                          _transferBusy ||
                                          _directory.isEmpty ||
                                          _entryUnknownParent != null
                                      ? null
                                      : () => _changeEntry(),
                                  icon: const Icon(
                                      Icons.create_new_folder_outlined,
                                      size: 18),
                                  label: const Text('新建目录')),
                          ]),
                          gap: 6),
                      const SizedBox(height: 6),
                    ],
                    if (!projectFiles || _directory.isNotEmpty) ...[
                      ...tools(
                          CallbackShortcuts(
                              bindings: {
                                const SingleActivator(
                                        LogicalKeyboardKey.escape):
                                    () => setState(_fileFilter.clear),
                              },
                              child: TextField(
                                  key: const ValueKey('server.file-filter'),
                                  focusNode: _filterFocus,
                                  controller: _fileFilter,
                                  maxLength: 256,
                                  autocorrect: false,
                                  enableSuggestions: false,
                                  enableIMEPersonalizedLearning: false,
                                  onChanged: (_) => setState(() {}),
                                  decoration: InputDecoration(
                                      isDense: true,
                                      counterText: '',
                                      labelText: '筛选文件名',
                                      hintText: '空格分隔多个关键词，全部匹配',
                                      suffixIcon: _fileFilter.text.isEmpty
                                          ? null
                                          : IconButton(
                                              key: const ValueKey(
                                                  'server.listing-clear'),
                                              tooltip: '清空筛选',
                                              onPressed: () =>
                                                  setState(_fileFilter.clear),
                                              icon: const Icon(Icons.clear,
                                                  size: 18)),
                                      prefixIcon:
                                          const Icon(Icons.search, size: 18)))),
                          collapsed
                              ? null
                              : Wrap(
                                  spacing: 12,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                      SizedBox(
                                          width: 150,
                                          child: DropdownButtonFormField<
                                                  ServerListingSort>(
                                              key: const ValueKey(
                                                  'server.listing-sort'),
                                              value: _listingSort,
                                              isExpanded: true,
                                              decoration: const InputDecoration(
                                                  isDense: true,
                                                  labelText: '排序'),
                                              items: const [
                                                DropdownMenuItem(
                                                    value:
                                                        ServerListingSort.name,
                                                    child: Text('名称')),
                                                DropdownMenuItem(
                                                    value:
                                                        ServerListingSort.size,
                                                    child: Text('大小')),
                                                DropdownMenuItem(
                                                    value: ServerListingSort
                                                        .modified,
                                                    child: Text('修改时间')),
                                              ],
                                              onChanged: (value) {
                                                if (value != null) {
                                                  setState(() =>
                                                      _listingSort = value);
                                                }
                                              })),
                                      IconButton(
                                          key: const ValueKey(
                                              'server.listing-direction'),
                                          tooltip: _listingAscending
                                              ? '当前升序，改为降序'
                                              : '当前降序，改为升序',
                                          icon: Icon(
                                              _listingAscending
                                                  ? Icons.arrow_upward
                                                  : Icons.arrow_downward,
                                              size: 20),
                                          onPressed: () => setState(() =>
                                              _listingAscending =
                                                  !_listingAscending)),
                                      FilterChip(
                                          key: const ValueKey(
                                              'server.listing-hidden'),
                                          selected: _listingHidden,
                                          label:
                                              Text('显示隐藏项（${listing.hidden}）'),
                                          onSelected: (value) => setState(
                                              () => _listingHidden = value)),
                                      if (listing.sharedWrites != 0 ||
                                          _onlySharedWrites)
                                        FilterChip(
                                            key: const ValueKey(
                                                'server.listing-shared-write'),
                                            selected: _onlySharedWrites,
                                            label: Text(
                                                '同组或其他有写入位（${listing.sharedWrites}）'),
                                            onSelected: (value) => setState(
                                                () =>
                                                    _onlySharedWrites = value)),
                                    ]),
                          gap: 8),
                      const SizedBox(height: 8),
                      Text(
                          '${filteredFiles.length} / ${listing.total} 项 · 已隐藏 ${listing.excludedHidden} 项',
                          key: const ValueKey('server.listing-count'),
                          style: Theme.of(context).textTheme.bodySmall),
                      if (_onlySharedWrites)
                        Text('按当前可见普通文件的权限位筛选。未检查 ACL 和实际写入能力。',
                            style: Theme.of(context).textTheme.bodySmall),
                      if (_fileBusy)
                        const LinearProgressIndicator(minHeight: 2),
                      if (!_fileBusy && filteredFiles.isEmpty)
                        Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(_files.isEmpty
                                      ? '目录为空或尚未读取。'
                                      : '没有匹配的文件。'),
                                  if (_files.isNotEmpty)
                                    TextButton(
                                        key: const ValueKey(
                                            'server.listing-reset'),
                                        onPressed: () => setState(() {
                                              _fileFilter.clear();
                                              _listingHidden = true;
                                              _onlySharedWrites = false;
                                            }),
                                        child: const Text('显示全部项目')),
                                ])),
                      if (table && filteredFiles.isNotEmpty)
                        const ServerFileColumns(),
                      SizedBox(
                          height: filteredFiles.isEmpty ? 0 : 360,
                          child: ListView.builder(
                              primary: false,
                              itemCount: filteredFiles.length,
                              itemBuilder: (context, index) {
                                final file = filteredFiles[index];
                                return GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onSecondaryTapUp: (e) => unawaited(
                                        _contextMenu(file, e.globalPosition)),
                                    onLongPressStart: (e) => unawaited(
                                        _contextMenu(file, e.globalPosition)),
                                    child: ListTile(
                                        key: ValueKey(
                                            'server.file.${file.path}'),
                                        dense: true,
                                        leading: Icon(
                                            file.link
                                                ? Icons.link
                                                : file.directory
                                                    ? Icons.folder_outlined
                                                    : Icons
                                                        .description_outlined,
                                            size: 20),
                                        title: table
                                            ? ServerFileColumns(file: file)
                                            : Text(file.name),
                                        subtitle: table
                                            ? null
                                            : Text(
                                                '${serverEntryType(file)} · ${serverEntrySize(file)}\n'
                                                '${serverEntryTime(file.modified)} · ${serverEntryMode(file.mode)}',
                                                maxLines: 3,
                                                overflow:
                                                    TextOverflow.ellipsis),
                                        contentPadding: table
                                            ? const EdgeInsets.symmetric(
                                                horizontal: 16)
                                            : null,
                                        minLeadingWidth: table ? 24 : null,
                                        horizontalTitleGap: table ? 16 : null,
                                        trailing: SizedBox(
                                            width: table ? 96 : null,
                                            child: Row(
                                                mainAxisAlignment:
                                                    MainAxisAlignment.end,
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  if (!Platform.isMacOS &&
                                                      _session
                                                          is ServerFileSession &&
                                                      !file.directory &&
                                                      !file.link &&
                                                      file.regular)
                                                    IconButton(
                                                        key: ValueKey(
                                                            'server.download.${file.path}'),
                                                        tooltip:
                                                            '下载 ${file.name}',
                                                        icon: const Icon(
                                                            Icons.download,
                                                            size: 18),
                                                        onPressed: _fileBusy ||
                                                                _transferBusy
                                                            ? null
                                                            : () =>
                                                                _chooseDownload(
                                                                    file)),
                                                  PopupMenuButton<String>(
                                                      shape: _entryMenuShape,
                                                      elevation: 0,
                                                      key: ValueKey(
                                                          'server.entry-menu.${file.path}'),
                                                      tooltip: '条目操作',
                                                      enabled: !_fileBusy &&
                                                          !_transferBusy,
                                                      itemBuilder: (_) =>
                                                          _entryActions(file),
                                                      onSelected: (action) =>
                                                          _entryAction(
                                                              file, action)),
                                                ])),
                                        onTap: _fileBusy ||
                                                _transferBusy ||
                                                file.link ||
                                                (!file.directory &&
                                                    !file.regular)
                                            ? null
                                            : () => file.directory
                                                ? _browse(file.path)
                                                : canPreview
                                                    ? _showPreview(file)
                                                    : _readLogEntry(file)));
                              })),
                    ],
                  ] else ...[
                    if (_directory.isNotEmpty)
                      Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                              key: const ValueKey('server.files-return'),
                              onPressed: _fileBusy || _transferBusy
                                  ? null
                                  : () => setState(() {
                                        _stopFollowing();
                                        _tab = 1;
                                      }),
                              icon: const Icon(Icons.folder_outlined, size: 18),
                              label: const Text('返回文件目录'))),
                    if (_directory.isNotEmpty)
                      Text(_directory,
                          key: const ValueKey('server.files-origin')),
                    const Text(
                        '常规读取显示末尾窗口，增量读取只追加完整行。跟随仅限前台，检索、筛选、选取或上滚时暂停。等级只按本机窗口内的标志筛选，不代表服务健康。复制前请复核脱敏内容。'),
                    const SizedBox(height: 12),
                    TextField(
                        key: const ValueKey('server.log-path'),
                        controller: _logPath,
                        readOnly: _fileBusy,
                        onChanged: (_) => setState(() {
                              _stopFollowing();
                              _readAt = null;
                              _fileText = '';
                              _resetLogView();
                              _logs.clear();
                            }),
                        enabled: !_fileBusy && !_transferBusy,
                        onSubmitted: _fileBusy ? null : (_) => _read(),
                        decoration: const InputDecoration(
                            labelText: '远端日志文件', hintText: '/var/log/app.log')),
                    const SizedBox(height: 8),
                    Wrap(
                        spacing: 12,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          OutlinedButton(
                              onPressed: _fileBusy ||
                                      _transferBusy ||
                                      _logPath.text.trim().isEmpty
                                  ? null
                                  : () => _read(),
                              child: const Text('读取日志')),
                          if (_session is ServerLogSession) ...[
                            OutlinedButton(
                                key: const ValueKey('server.log-incremental'),
                                onPressed: _fileBusy ||
                                        _transferBusy ||
                                        _logPath.text.trim().isEmpty
                                    ? null
                                    : () => _readIncremental(restart: true),
                                child: const Text('开始增量读取')),
                            if (_logs.active)
                              TextButton(
                                  key: const ValueKey('server.log-next'),
                                  onPressed: _fileBusy ||
                                          _transferBusy ||
                                          _logs.blocked
                                      ? null
                                      : () => _readIncremental(),
                                  child: const Text('读取新增')),
                            if (_logs.canResume)
                              OutlinedButton(
                                  key: const ValueKey('server.log-resume'),
                                  onPressed: _fileBusy || _transferBusy
                                      ? null
                                      : () => _readIncremental(),
                                  child: const Text('续看上次日志')),
                          ],
                          if (_readAt != null) ...[
                            Tooltip(
                                message: _following
                                    ? '停止自动读取'
                                    : '清空检索和等级筛选，每 5 秒跟随到末尾',
                                child: FilterChip(
                                    key: const ValueKey('server.follow'),
                                    label: Text(_following
                                        ? '停止跟随'
                                        : _logFilter.text.isNotEmpty ||
                                                _logLevel != ServerLogLevel.all
                                            ? '恢复跟随'
                                            : '每 5 秒跟随'),
                                    selected: _following,
                                    onSelected: !_following &&
                                            (_fileBusy ||
                                                _transferBusy ||
                                                (_session is ServerLogSession &&
                                                    _logs.blocked))
                                        ? null
                                        : (_) => _toggleFollowing())),
                            Text(
                                '上次读取 ${_readAt!.toString().substring(11, 19)}',
                                style: Theme.of(context).textTheme.bodySmall),
                          ]
                        ]),
                    if (_logs.canResume)
                      Text('已核验同一账号、端点和指纹；可显式续看 ${_logs.cursor!.path}。不会自动读取。',
                          key: const ValueKey('server.log-resume-notice')),
                    if (_logs.notice.isNotEmpty)
                      Text(_logs.notice,
                          key: const ValueKey('server.log-notice')),
                    if (_logs.active)
                      Text(
                          '已读取偏移 ${_logs.cursor!.offset} B · 待读取 ${_logs.backlog} B',
                          key: const ValueKey('server.log-offset')),
                    if (_fileBusy) const LinearProgressIndicator(minHeight: 2),
                    const SizedBox(height: 8),
                    ServerLogView(
                      key: ValueKey(_logView),
                      filter: _logFilter,
                      level: _logLevel,
                      onLevelChanged: (level) => setState(() {
                        _stopFollowing();
                        _logLevel = level;
                      }),
                      display: _fileText,
                      busy: _fileBusy,
                      onSearch: () => setState(_stopFollowing),
                      onInspect: _inspectLog,
                      authorizeCopy: () => _authorizeLog(_logPath.text),
                    ),
                  ],
                ],
              ]),
            ));
    final content = _tab == 1 && hasFiles && !_expanded
        ? ServerFileKeys(
            node: _fileFocus,
            address: () => _fileField(address: true),
            filter: () => _fileField(address: false),
            refresh: _refreshDirectory,
            back: () => _goDirectory(-1),
            forward: () => _goDirectory(1),
            up: _parentDirectory,
            child: panel)
        : panel;
    return Scaffold(
      appBar: scope == null ? AppBar(title: const Text('远程连接')) : null,
      body: !split
          ? content
          : SafeArea(
              child: Row(key: const ValueKey('server.dualPane'), children: [
              Expanded(
                  flex: 11,
                  child: Padding(
                      padding: const EdgeInsets.only(left: 10, right: 10),
                      child: shell())),
              const VerticalDivider(width: 1),
              Expanded(flex: 10, child: content),
            ])),
    );
  }
}

class _HostDialog extends StatefulWidget {
  const _HostDialog({this.original, required this.peers});
  final ServerHost? original;
  final List<ServerHost> peers;
  @override
  State<_HostDialog> createState() => _HostDialogState();
}

class _HostDialogState extends State<_HostDialog> {
  final _inputs = <String, TextEditingController>{};
  String? _error;
  @override
  void initState() {
    super.initState();
    final host = widget.original;
    for (final row in {
      'name': host?.name ?? '',
      'host': host?.host ?? '',
      'user': host?.user ?? '',
      'port': (host?.port ?? 22).toString()
    }.entries) {
      _inputs[row.key] = TextEditingController(text: row.value);
    }
  }

  @override
  void dispose() {
    for (final controller in _inputs.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _save() {
    var address = _inputs['host']!.text.trim();
    if (address.startsWith('[') && address.endsWith(']')) {
      address =
          InternetAddress.tryParse(address.substring(1, address.length - 1))
                  ?.address ??
              address;
    }
    final host = ServerHost(
        id: widget.original?.id ?? requestId(),
        name: _inputs['name']!.text.trim(),
        host: address,
        user: _inputs['user']!.text.trim(),
        port: int.tryParse(_inputs['port']!.text.trim()) ?? 0);
    final peers = widget.peers.where((h) => h.id != host.id);
    final error = host.error ??
        (peers.any((h) => h.name.toLowerCase() == host.name.toLowerCase())
            ? '主机名称已存在'
            : peers.any((h) => h.service.endpoint == host.service.endpoint)
                ? '该账号的服务器连接已存在'
                : null);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(context, host);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
          scrollable: true,
          title: Text(widget.original == null ? '添加主机' : '编辑主机'),
          content: SizedBox(
              width: 440,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                for (final (key, title) in const [
                  ('name', '主机名称'),
                  ('host', 'IP 或域名'),
                  ('user', 'SSH 用户名'),
                  ('port', 'SSH 端口')
                ])
                  Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: TextField(
                          key: ValueKey('server.edit.$key'),
                          controller: _inputs[key],
                          autocorrect: false,
                          enableSuggestions: false,
                          keyboardType: key == 'port'
                              ? TextInputType.number
                              : TextInputType.text,
                          decoration: InputDecoration(labelText: title))),
                if (_error != null)
                  Text(_error!,
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.error)),
                const Text('认证信息仅在连接时输入，不随主机配置保存。'),
              ])),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消')),
            FilledButton(onPressed: _save, child: const Text('保存主机'))
          ]);
}
