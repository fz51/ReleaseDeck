import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FontFeature;

import 'package:crypto/crypto.dart' show sha256;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'dialogs.dart';
import 'direct_folder.dart';
import 'direct_nickname.dart';
import 'direct_progress.dart';
import 'direct_transfer.dart';

part 'direct_queue_widgets.dart';
part 'direct_receive_name.dart';
part 'direct_history.dart';
part 'direct_history_widgets.dart';
part 'direct_progress_widgets.dart';
part 'direct_folder_widgets.dart';
part 'direct_text_widgets.dart';

// 标签栏只接收状态和数量，不持有路径、文件名、配对凭据或消息正文。
typedef DirectStatus = ({String label, bool attention, bool dirty});

/// 每次配对只传一批文件，关闭标签才清空。配对码和接收请求不写入偏好。
class DirectPage extends StatefulWidget {
  const DirectPage(
      {super.key,
      this.onHome,
      this.onClose,
      this.onStatus,
      this.createTransfer = DirectTransfer.new,
      this.createNearby = NearbyTransfer.new,
      this.discover = NearbyTransfer.discover,
      this.addresses = DirectTransfer.addresses});
  final VoidCallback? onHome, onClose;
  final ValueChanged<DirectStatus>? onStatus;
  final DirectTransfer Function() createTransfer;
  final NearbyTransfer Function() createNearby;
  final Stream<List<NearbyPeer>> Function() discover;
  final Future<List<InternetAddress>> Function() addresses;

  @override
  State<DirectPage> createState() => _DirectPageState();
}

class _DirectPageState extends State<DirectPage> with WidgetsBindingObserver {
  final _code = TextEditingController();
  final _peerFilter = TextEditingController();
  String _nickname = '';
  bool receiving = false;
  bool _textMode = false;
  final _draft = TextEditingController();
  String? _draftIssue, _textValue;
  DirectTextOffer? _textOffer;
  ({int size, String digest})? _sendingText;
  Completer<bool>? _textDecision;
  bool choosing = false;
  bool finding = false;
  final _scroll = ScrollController();
  final selected = <_Selected>[];
  List<_Selected> _lastSent = const [];
  final _history = <_FileHistory>[];
  // 原件校验能力和本机位置仅由本页持有，不写入记录，也不传给记录界面。
  final _localSources = <_FileKey, _Selected>{};
  final _localFolders = <int, String>{};
  int _nextBatch = 0;
  int? _quickBatch;
  final _snapshots = <DirectFolderSnapshot>{};
  String? _folderStatus;
  bool _abortFolder = false, _cleanupWarning = false;
  bool get _needsSelection => _pending.any((item) => item.check.needsSelection);
  // 当次发送索引只映射到点击发送时的快照。旧回执不参与新的一次配对。
  List<_Selected> _sending = const [];
  Iterable<_Selected> get _pending => selected.where((item) => item.pending);
  DirectProgress? _meter;
  DirectProgress? get meter => _meter;
  set meter(DirectProgress? value) {
    _meter = value;
    if (widget.onStatus != null) value?.addListener(_report);
  }

  DirectStatus? _last;
  bool get _dirty =>
      locked ||
      selected.isNotEmpty ||
      _history.isNotEmpty ||
      _textValue != null ||
      _draft.text.isNotEmpty ||
      _code.text.isNotEmpty ||
      browsing != null;
  void _report() {
    if (!mounted || widget.onStatus == null) return;
    final pending =
        answer != null || verification != null || _textDecision != null;
    final progress = meter;
    final label = pending
        ? '待确认'
        : transfer != null
            ? progress != null && progress.started && progress.total > 0
                ? progress.transferred >= progress.total
                    ? '核验中'
                    : '${progress.transferred * 100 ~/ progress.total}%'
                : pairing != null
                    ? '待配对'
                    : '进行中'
            : choosing
                ? '准备中'
                : error != null
                    ? '需处理'
                    : result != null
                        ? _outcome
                        : _pending.isNotEmpty
                            ? '待发 ${_pending.length}'
                            : '';
    final next =
        (label: label, attention: pending || error != null, dirty: _dirty);
    if (_last == next) return;
    _last = next;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _last == next) widget.onStatus?.call(next);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _closeTab() async {
    if (choosing || finding) return;
    if (_dirty &&
        !await confirm(
            context, '关闭直传标签', '将停止当前传输并清空本页待发队列、文字和记录。已经保存的文件会保留。', '停止并关闭')) {
      return;
    }
    if (mounted) widget.onClose?.call();
  }

  String? _destination, _savedLocation;
  List<InternetAddress> interfaces = [];
  InternetAddress? address;
  DirectTransfer? transfer;
  List<TransferOffer> offers = const [];
  Completer<DirectSavePlan?>? answer;
  DirectSavePlan? _proposal;
  int? _editingName;
  bool _reviewNames = false;

  String? pairing, error, result;
  String _outcome = '';
  String? digits;
  Completer<bool>? verification;
  StreamSubscription<List<NearbyPeer>>? browsing;
  List<NearbyPeer> peers = const [];
  void _top() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  bool get locked => transfer != null || choosing || finding;
  bool _current(DirectTransfer session) =>
      mounted && identical(transfer, session);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _draft.addListener(_report);
    _code.addListener(_report);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.hidden &&
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached) return;
    _pauseNearby();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.of(context) || ModalRoute.of(context)?.isCurrent == false) {
      _pauseNearby();
    }
  }

  void _pauseNearby() {
    if (browsing != null) setState(_stopBrowsing);
    // 页面被覆盖或进入后台立即停止公告与未完成的配对。系统文件选择器可在已核对后打开。
    if (transfer is NearbyTransfer &&
        offers.isEmpty &&
        meter?.started != true) {
      _cancel();
    }
  }

  void _stopBrowsing() {
    final active = browsing;
    browsing = null;
    peers = const [];
    _peerFilter.clear();
    active?.cancel();
  }

  void _browse() {
    if (locked || receiving) return;
    if (browsing != null) {
      setState(_stopBrowsing);
      return;
    }
    setState(() => error = result = null);
    try {
      final subscription = widget.discover().listen(null);
      browsing = subscription;
      bool active() => mounted && identical(subscription, browsing);
      subscription.onData((list) {
        if (active()) setState(() => peers = list);
      });
      subscription.onError((Object _) {
        if (!active()) return;
        setState(() {
          _stopBrowsing();
          error = '无法接收附近设备公告，请检查局域网权限或改用配对码。';
        });
      });
      subscription.onDone(() {
        if (active()) setState(_stopBrowsing);
      });
    } catch (_) {
      setState(() {
        _stopBrowsing();
        error = '无法查找附近设备，请改用配对码。';
      });
    }
  }

  Future<bool> _verify(DirectTransfer session, String value) {
    if (!_current(session) || verification != null) return Future.value(false);
    _top();
    final decision = Completer<bool>();
    setState(() {
      pairing = null;
      digits = value;
      verification = decision;
    });
    return decision.future;
  }

  void _resetProposal() {
    _proposal = null;
    _editingName = null;
    _reviewNames = false;
  }

  void _clear() {
    _stopBrowsing();
    verification?.complete(false);
    verification = null;
    digits = null;
    _textDecision?.complete(false);
    _textDecision = null;
    _textOffer = null;
    _sendingText = null;
    final pending = answer;
    answer = null;
    if (pending != null && !pending.isCompleted) pending.complete(null);
    transfer?.onPrepared = null;
    transfer?.sourceChecks = null;
    transfer = null;
    pairing = null;
    offers = const [];
    _resetProposal();
    meter?.dispose();
    meter = null;
    _sending = const [];
    _destination = null;
    _pruneSnapshots();
  }

  String _interrupted(String title,
      {BatchTransferFailure? failure, bool cancelled = false}) {
    final batch = meter;
    if (batch == null) return title;
    if (receiving && (failure?.completed ?? batch.completed) > 0) {
      _savedLocation = _destination;
    } else if (!receiving) {
      final confirmed = failure?.completed ?? batch.completed;
      final missing = batch.missingReceipt(
          saved: failure?.completed, uncertain: failure?.uncertain ?? false);
      for (final (i, item) in _sending.indexed) {
        item.size = batch.items[i].size;
        if (i < confirmed) {
          item.receipt = _Receipt.confirmed;
        } else if (i == confirmed && missing) {
          item.receipt = _Receipt.unknown;
        }
      }
      if (_sending.any((item) => item.snapshot != null)) {
        // 不留失效的待发 ZIP；无回执项只保留核实入口，不能恢复发送。
        selected.removeWhere((item) =>
            item.snapshot != null && item.receipt != _Receipt.unknown);
        title += '\n文件夹快照已从待发列表移除。如需再发，请重新选择并确认。';
      }
    }
    _recordFiles(
      saved: failure?.completed ?? batch.completed,
      cancelled: cancelled,
      uncertain: batch.missingReceipt(
          saved: failure?.completed, uncertain: failure?.uncertain ?? false),
    );
    return batch.report(title,
        receiving: receiving,
        saved: failure?.completed,
        uncertain: failure?.uncertain ?? false);
  }

  void _cancel() {
    final old = transfer;
    final message = _textMode
        ? (receiving ? '已取消接收文字。' : '已取消发送文字。如已传出，请先向对方核实。')
        : _interrupted('已取消传输。', cancelled: true);
    _top();
    _clear();
    old?.cancel();
    setState(() {
      _outcome = '已取消';
      result = message;
      error = null;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _draft.removeListener(_report);
    _code.removeListener(_report);
    final old = transfer;
    _clear();
    old?.cancel();
    selected.clear();
    _forgetHistory();
    _textValue = null;
    _draft.dispose();
    _code.dispose();
    _peerFilter.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _switch(bool receive) {
    if (locked || receive == receiving) return;
    setState(() {
      _stopBrowsing();
      _eraseText();
      receiving = receive;
      _savedLocation = null;
      error = result = null;
      _code.clear();
    });
    if (receive && !Platform.isMacOS) _find();
  }

  Future<void> _editNickname() async {
    if (locked || !receiving) return;
    setState(() => choosing = true);
    try {
      final name = await editDirectNickname(context, _nickname);
      if (!mounted || name == null) return;
      await DirectNickname.save(name);
      _nickname = name;
      error = null;
    } catch (_) {
      _nickname = '';
      error = '未能保存本机昵称，本次以匿名方式显示。';
    } finally {
      if (mounted) setState(() => choosing = false);
    }
  }

  Future<void> _find() async {
    if (locked) return;
    setState(() {
      finding = true;
      _savedLocation = null;
      interfaces = [];
      address = null;
      error = result = null;
    });
    try {
      _nickname = await DirectNickname.load();
    } catch (_) {
      _nickname = '';
      error = '未能读取本机昵称，本次以匿名方式显示。';
    }
    if (!mounted) return;
    try {
      interfaces = (await widget.addresses()).toSet().toList();
      address = interfaces.firstOrNull;
      if (address == null) error = '未找到可用的局域网 IPv4 地址，请检查网络后刷新。';
    } catch (_) {
      error = '无法读取局域网地址，请检查网络权限后刷新。';
    } finally {
      if (mounted) setState(() => finding = false);
    }
  }

  void _pruneSnapshots() {
    final keep = {
      for (final item in [...selected, ..._lastSent])
        if (item.pending && item.snapshot != null) item.snapshot!
    };
    _cleanupWarning = false;
    _snapshots.removeWhere((snapshot) {
      if (keep.contains(snapshot)) return false;
      if (snapshot.close()) return true;
      _cleanupWarning = true;
      return false;
    });
  }

  Future<void> _pickFolder() async {
    if (!directFoldersSupported ||
        locked ||
        receiving ||
        selected.length >= directMaxFiles) return;
    _top();
    _stopBrowsing();
    setState(() {
      choosing = true;
      _abortFolder = false;
      _folderStatus = '正在选择文件夹…';
      error = result = null;
    });
    bool cancelled() => !mounted || _abortFolder;
    try {
      final path = await FilePicker.platform
          .getDirectoryPath(dialogTitle: '请选择只含可公开文件的本地文件夹');
      if (path == null || path.isEmpty || cancelled()) return;
      setState(() => _folderStatus = '正在核对相对路径和文件内容…');
      final preview = await DirectFolderPreview.scan(Directory(path));
      if (!mounted || _abortFolder) return;
      validateDirectSelection([
        for (final item in selected) (name: item.name, size: item.size),
        (name: preview.name, size: preview.zipBytes),
      ]);
      setState(() => _folderStatus = null);
      if (await _showFolderPreview(context, preview) != true || cancelled()) {
        return;
      }
      setState(() => _folderStatus = '正在创建并复核 ZIP 快照…');
      final snapshot = await preview.build(cancelled: cancelled);
      _snapshots.add(snapshot);
      if (cancelled()) return;
      selected.add(_Selected(snapshot.file, snapshot.size, snapshot: snapshot));
      _lastSent = const [];
    } on TransferFailure catch (e) {
      error = e.message;
    } on FormatException catch (e) {
      error = e.message.replaceAll('发布目录', '文件夹').replaceAll('静态制品', 'ZIP 快照');
    } catch (_) {
      error = '无法创建文件夹快照，请检查目录权限和临时空间。';
    } finally {
      _pruneSnapshots();
      if (mounted) {
        setState(() {
          if (_abortFolder && (error == null || error == '已取消打包。')) {
            error = null;
            _outcome = '已取消';
            result = '已取消打包，未加入待发。';
          }
          choosing = _abortFolder = false;
          _folderStatus = null;
        });
      }
    }
  }

  void _dropRecord(int number) {
    _history.removeWhere((entry) => entry.number == number);
    _localSources.removeWhere((key, _) => key.$1 == number);
    _localFolders.remove(number);
    if (_quickBatch == number) {
      _lastSent = const [];
      _quickBatch = null;
    }
  }

  void _forgetHistory() {
    _history.clear();
    _localSources.clear();
    _localFolders.clear();
    _lastSent = const [];
    _quickBatch = null;
    _savedLocation = null;
    _nextBatch = 0;
    _pruneSnapshots();
    result = error = null;
  }

  void _recordFiles(
      {required int saved, bool uncertain = false, bool cancelled = false}) {
    final progress = meter;
    // 未批准的接收请求、空配对和文字不进入文件记录。
    if (_textMode || progress == null || (receiving && _destination == null)) {
      return;
    }
    final confirmed = saved.clamp(0, progress.items.length);
    final number = ++_nextBatch;
    _history.insert(
        0,
        _FileHistory(
          number: number,
          receiving: receiving,
          nearby: transfer is NearbyTransfer,
          cancelled: cancelled,
          confirmed: confirmed,
          items: progress.items,
          uncertain:
              !receiving && uncertain && confirmed < progress.items.length,
        ));
    if (receiving) {
      if (confirmed > 0) _localFolders[number] = _destination!;
    } else {
      for (var i = 0; i < confirmed && i < _sending.length; i++) {
        final source = _sending[i];
        // 不延长临时 ZIP 寿命。普通文件必须复用最初的校验记录，不能
        // 仅凭文件名和大小重建一次选择，否则同大小替换可绕过原内容核对。
        if (source.snapshot == null && source.check.verified) {
          _localSources[(number, i)] = source;
        }
      }
    }
    if (_history.length > _recentLimit) _dropRecord(_history.last.number);
  }

  _SourceChoice? _sourceChoice(_FileKey key) {
    final item = _localSources[key];
    if (item == null) return null;
    if (!item.check.verified) return _SourceChoice.changed;
    if (item.receipt == _Receipt.unknown) return _SourceChoice.uncertain;
    if (selected
        .any((other) => other.name.toLowerCase() == item.name.toLowerCase())) {
      return _SourceChoice.duplicate;
    }
    if (selected.length >= directMaxFiles) return _SourceChoice.full;
    return _SourceChoice.add;
  }

  Future<void> _openHistory() async {
    if (locked || _textMode) return;
    FocusScope.of(context).unfocus();
    if (browsing != null) setState(_stopBrowsing);
    final action =
        await Navigator.of(context).push<_HistoryAction>(MaterialPageRoute(
            builder: (_) => _HistoryPage(
                  entries: List.unmodifiable(_history),
                  sourceChoice: _sourceChoice,
                  showLocation: (number) {
                    final path = _localFolders[number];
                    if (path != null) _showLocation(path);
                  },
                )));
    if (!mounted || locked || action == null) return;
    final key = action.file;
    if (key == null) {
      setState(_forgetHistory);
      return;
    }
    final source = _localSources[key];
    if (source == null ||
        !source.check.verified ||
        source.receipt == _Receipt.unknown) return;
    _top();
    setState(() {
      choosing = true;
      _code.clear();
      _savedLocation = null;
      result = error = null;
    });
    try {
      validateDirectSelection([
        for (final item in selected) (name: item.name, size: item.size),
        (name: source.name, size: source.size)
      ]);
      // 先拒绝失效的本机选择；真正发送前仍由原直传预检逐字节重算摘要，
      // 在连接接收端之前与已绑定的 DirectSourceCheck 比较。
      if (await FileSystemEntity.type(source.file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await source.file.length() != source.check.size) {
        throw const TransferFailure('原文件已变化或不可用，请重新选择。');
      }
      if (!mounted) return;
      receiving = false;
      source.receipt = _Receipt.pending;
      selected.add(source);
      _lastSent = const [];
      _pruneSnapshots();
      _outcome = '待发送';
      result = '已加入待发。请重新配对，发送前将核对原文件内容。';
    } on TransferFailure catch (e) {
      error = e.message;
    } catch (_) {
      error = '无法访问原文件，请重新选择。';
    } finally {
      if (mounted) setState(() => choosing = false);
    }
  }

  void _restoreLast() {
    if (locked || selected.isNotEmpty || _lastSent.isEmpty) return;
    _top();
    FocusScope.of(context).unfocus();
    setState(() {
      _stopBrowsing();
      _code.clear();
      selected.addAll(_lastSent);
      _lastSent = const [];
      result = error = null;
    });
  }

  void _forgetLast() {
    if (locked) return;
    setState(() {
      if (_quickBatch != null) _dropRecord(_quickBatch!);
      _lastSent = const [];
      _pruneSnapshots();
      result = error = null;
    });
  }

  Future<void> _pick({_Selected? replace}) async {
    if (locked ||
        (replace != null &&
            (!replace.pending || !selected.contains(replace)))) {
      return;
    }
    setState(() {
      choosing = true;
      result = error = null;
    });
    // 确认只对打开选择器时的那份列表有效，包括顺序和回执状态。
    List<(_Selected, int, _Receipt)> queueState() =>
        [for (final file in selected) (file, file.size, file.receipt)];
    final original = queueState();
    void checkQueue() {
      if (!listEquals(original, queueState())) {
        throw const TransferFailure('文件列表已变化，本次未添加，请重新选择。');
      }
    }

    try {
      final additions = <_Selected>[];
      void add(File file, int size) {
        additions.add(_Selected(file, size));
      }

      if (Platform.isMacOS) {
        // 只读取系统面板授权的本批文件，不保留书签，也不扩大沙箱权限。
        final paths = await pickMacTransferFiles(single: replace != null);
        if (!mounted || paths.isEmpty) return;
        for (final path in paths) {
          final file = File(path);
          add(file, await file.length());
        }
      } else {
        final picked = await FilePicker.platform.pickFiles(
            allowMultiple: replace == null,
            allowCompression: false,
            withData: false);
        if (picked == null || picked.files.isEmpty) return;
        if (replace != null && picked.files.length != 1) {
          throw const TransferFailure('重选时请选择一个文件。');
        }
        if (picked.files.length > directMaxFiles) {
          throw const TransferFailure('每次最多选择 $directMaxFiles 个文件');
        }
        for (final entry in picked.files) {
          final path = entry.path;
          if (path == null || path.isEmpty) {
            throw const TransferFailure('无法读取所选文件，请选择本地文件');
          }
          add(File(path), entry.size);
        }
      }
      if (!mounted) return;
      checkQueue();
      final updated = selected.toList();
      final skipped = <_SkippedSelection>[];
      if (replace == null) {
        final queued = {for (final file in selected) file.name.toLowerCase()};
        final seen = <String>{}, repeated = <String>{};
        for (final file in additions) {
          // 重名项也要先通过文件名和大小检查，不能被跳过而掩盖错误。
          validateDirectFile(file.name, file.size);
          final key = file.name.toLowerCase();
          if (!seen.add(key)) repeated.add(key);
        }
        // 先找齐所有冲突，再按原顺序添加，避免默认选中同名组的第一项。
        for (final file in additions) {
          final key = file.name.toLowerCase();
          final exists = queued.contains(key);
          if (exists || repeated.contains(key)) {
            skipped.add((name: file.name, size: file.size, queued: exists));
          } else {
            updated.add(file);
          }
        }
        if (updated.length == selected.length) {
          throw const TransferFailure('所选文件中有同名文件，请先改名或分开发送');
        }
      } else {
        updated[updated.indexOf(replace)] = additions.single;
      }
      final entries = [
        for (final file in updated) (name: file.name, size: file.size)
      ];
      validateDirectSelection(entries);
      if (skipped.isNotEmpty) {
        final accepted = await _confirmPartialSelection(
            context, entries.skip(selected.length).toList(), skipped);
        if (!mounted || accepted != true) return;
        checkQueue();
      }
      selected
        ..clear()
        ..addAll(updated);
      _lastSent = const [];
      _pruneSnapshots();
    } on TransferFailure catch (e) {
      error = e.message;
    } catch (_) {
      error = '无法读取文件，请检查访问权限。';
    } finally {
      if (mounted) setState(() => choosing = false);
    }
  }

  Future<DirectSavePlan?> _confirm(
      DirectTransfer session, List<TransferOffer> incoming) {
    if (!_current(session) || offers.isNotEmpty || incoming.isEmpty) {
      return Future.value();
    }
    _top();
    final response = Completer<DirectSavePlan?>();
    setState(() {
      pairing = null;
      offers = List.unmodifiable(incoming);
      meter = DirectProgress(offers.map((e) => (name: e.name, size: e.size)));
      answer = response;
    });
    return response.future;
  }

  Future<void> _save({bool reviewNames = false}) async {
    final pending = answer;
    if (pending == null || choosing) return;
    setState(() {
      _resetProposal();
      choosing = true;
      error = null;
    });
    try {
      final path = await FilePicker.platform
          .getDirectoryPath(dialogTitle: '选择接收文件的保存目录');
      if (path == null || path.isEmpty || !identical(answer, pending)) return;
      final plan = DirectSavePlan.preview(Directory(path), offers,
          reviewNames: reviewNames);
      _top();
      if (plan.needsConfirmation) {
        _proposal = plan;
        _reviewNames = reviewNames;
        if (reviewNames) _editingName = 0;
      } else {
        _acceptPlan(plan);
      }
    } on TransferFailure catch (e) {
      if (identical(answer, pending)) {
        _resetProposal();
        error = e.message;
        _top();
      }
    } catch (_) {
      if (identical(answer, pending)) {
        _resetProposal();
        error = '无法选择保存目录，请检查文件访问权限或改用其他设备。';
        _top();
      }
    } finally {
      if (mounted) setState(() => choosing = false);
    }
  }

  void _acceptPlan(DirectSavePlan plan) {
    final pending = answer;
    if (pending == null ||
        _editingName != null ||
        (plan.needsConfirmation && (choosing || !identical(plan, _proposal)))) {
      return;
    }
    _top();
    setState(() {
      answer = null;
      _resetProposal();
      _destination = plan.directory.path;
      meter?.dispose();
      meter = DirectProgress([
        for (var i = 0; i < offers.length; i++)
          (name: plan.names[i], size: offers[i].size)
      ]);
    });
    pending.complete(plan.needsConfirmation ? plan.confirm() : plan);
  }

  void _decline() {
    final pending = answer;
    setState(() {
      _resetProposal();
      answer = null;
    });
    pending?.complete(null);
  }

  bool get _canSendText => _draft.text.isNotEmpty && _draftIssue == null;

  void _eraseText() {
    _draft.clear();
    _textValue = _draftIssue = null;
    error = result = null;
  }

  void _changeMode() {
    if (locked) return;
    _top();
    FocusScope.of(context).unfocus();
    setState(() {
      _stopBrowsing();
      _code.clear();
      _eraseText();
      _savedLocation = null;
      _textMode = !_textMode;
    });
  }

  void _editText(String value) {
    String? issue;
    if (value.length > directMaxTextBytes) {
      issue = '超过 32 KiB，未插入。请缩短文字后重试。';
    } else if (value.isNotEmpty) {
      try {
        validateDirectText(value);
      } on TransferFailure catch (e) {
        issue = e.message;
      }
    }
    setState(() {
      result = error = null;
      _draftIssue = issue;
    });
  }

  Future<void> _copyText() async {
    final value = _textValue;
    if (!_textMode || !receiving || value == null || locked) return;
    try {
      await Clipboard.setData(ClipboardData(text: value));
      if (mounted && _textValue == value) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('文字已复制到系统剪贴板。')));
      }
    } catch (_) {
      if (mounted && _textValue == value) {
        setState(() => error = '复制失败，请检查系统剪贴板权限。');
      }
    }
  }

  Future<bool> _confirmText(DirectTransfer session, DirectTextOffer offer) {
    if (!_current(session) || !receiving || !_textMode || _textOffer != null) {
      return Future.value(false);
    }
    _top();
    final decision = Completer<bool>();
    setState(() {
      pairing = null;
      _textOffer = offer;
      _textDecision = decision;
    });
    return decision.future;
  }

  void _decideText(bool accept) {
    final pending = _textDecision;
    if (pending == null) return;
    setState(() => _textDecision = null);
    pending.complete(accept);
  }

  Future<void> _exchangeText(DirectTransfer session, String code,
      NearbyPeer? peer, PairingVerification verify) async {
    if (receiving) {
      Future<bool> accept(DirectTextOffer offer) =>
          _confirmText(session, offer);
      final label = session is NearbyTransfer
          ? await session.advertiseText(address!,
              nickname: _nickname, verify: verify, accept: accept)
          : await session.listenText(address!, accept: accept);
      if (!_current(session)) return;
      if (_textOffer == null && verification == null) {
        setState(() => pairing = label);
      }
      final value = await session.receivedText;
      if (_current(session)) {
        _textValue = value;
        _outcome = '已接收';
        result = '文字已接收，SHA-256 校验通过。';
      }
      return;
    }
    final text = _draft.text;
    // 只展示本次送入传输层的内容摘要，防止输入法延迟更新影响核对。
    final bytes = utf8.encode(text);
    _sendingText =
        (size: bytes.length, digest: sha256.convert(bytes).toString());
    bytes.fillRange(0, bytes.length, 0);
    if (peer != null) {
      await (session as NearbyTransfer)
          .sendNearbyText(peer, text, verify: verify);
    } else {
      await session.sendText(code, text);
    }
    if (_current(session)) {
      _eraseText();
      _outcome = '已发送';
      result = '对方已确认接收并校验文字。';
    }
  }

  Future<void> _start({bool nearby = false, NearbyPeer? peer}) async {
    if (locked) return;
    if (!receiving && !_textMode && _needsSelection) return;
    if (_textMode && receiving && _textValue != null) return;
    if (peer != null && !peers.contains(peer)) {
      setState(() => error = '设备列表已更新，请重新选择接收设备。');
      return;
    }
    final input = _code.text.trim();
    if (receiving
        ? address == null
        : (_textMode ? !_canSendText : _pending.isEmpty) ||
            (!nearby && input.isEmpty) ||
            (nearby && peer == null)) {
      setState(() => error = receiving
          ? '请先选择本机地址。'
          : _textMode
              ? '请填写有效文字和接收设备的配对码。'
              : '请选择文件并输入接收设备的配对码。');
      return;
    }
    _top();
    _stopBrowsing();
    final session = nearby ? widget.createNearby() : widget.createTransfer();
    FocusScope.of(context).unfocus();
    setState(() {
      transfer = session;
      _savedLocation = null;
      if (!receiving && !_textMode) {
        _sending = _pending.toList(growable: false);
        meter =
            DirectProgress(_sending.map((e) => (name: e.name, size: e.size)));
      }
      result = error = null;
      _code.clear();
    });
    void progress(int index, int count, int size) {
      if (_current(session)) meter?.update(index, count, size);
    }

    void saved(int index) {
      if (_current(session)) meter?.saved(index);
    }

    Future<bool> verify(String code) => _verify(session, code);
    try {
      if (_textMode) {
        await _exchangeText(session, input, peer, verify);
        return;
      }
      if (receiving) {
        Future<DirectSavePlan?> accept(List<TransferOffer> requests) =>
            _confirm(session, requests);
        final code = nearby
            ? await (session as NearbyTransfer).advertisePlanned(address!,
                nickname: _nickname,
                verify: verify,
                accept: accept,
                onProgress: progress,
                onSaved: saved)
            : await session.listenPlanned(address!,
                accept: accept, onProgress: progress, onSaved: saved);
        if (!_current(session)) return;
        if (offers.isEmpty && verification == null) {
          setState(() => pairing = code);
        }
        final files = await session.receivedBatch;
        if (_current(session)) {
          _savedLocation = _destination;
          _recordFiles(saved: files.length);
          _outcome = '已接收';
          result = files.length == 1
              ? '接收完成，已校验 SHA-256。\n${files.single.uri.pathSegments.last}'
              : meter!.report('接收完成，已逐项校验 SHA-256。',
                  receiving: true, saved: files.length);
        }
      } else {
        session.sourceChecks = [for (final item in _sending) item.check];
        session.onPrepared = (done, total) {
          if (_current(session)) meter?.prepare(done, total);
        };
        final files = _sending.map((e) => e.file).toList(growable: false);
        if (files.length == 1) {
          void single(int count, int size) => progress(0, count, size);
          if (nearby) {
            await (session as NearbyTransfer).sendNearby(peer!, files.single,
                verify: verify, onProgress: single);
          } else {
            await session.send(input, files.single, onProgress: single);
          }
        } else if (nearby) {
          await (session as NearbyTransfer).sendNearbyBatch(peer!, files,
              verify: verify, onProgress: progress, onSaved: saved);
        } else {
          await session.sendBatch(input, files,
              onProgress: progress, onSaved: saved);
        }
        if (_current(session)) {
          _outcome = '已发送';
          result = files.length == 1
              ? '已发送  ${_sending.single.name}'
              : meter!.report('发送完成。', receiving: false, saved: files.length);
          _recordFiles(saved: files.length);
          // 完成的是本次待发项。旧的回执不明项仍由用户逐项核实。
          selected.removeWhere((item) => item.receipt != _Receipt.unknown);
          // 只复用确实成功、已固定摘要的这一批。不吸收先前未核实的文件。
          if (selected.isEmpty &&
              _sending.every((item) => item.check.verified)) {
            _lastSent = List.unmodifiable(_sending);
            _quickBatch = _nextBatch;
          }
        }
      }
    } on BatchTransferFailure catch (e) {
      if (_current(session)) error = _interrupted(e.message, failure: e);
    } on TransferFailure catch (e) {
      if (_current(session)) error = _interrupted(e.message);
    } on FileSystemException {
      if (_current(session)) error = _interrupted('无法读写文件，请检查权限、空间及同名文件。');
    } catch (_) {
      if (_current(session)) error = _interrupted('传输失败，请检查网络与设备状态后重新配对。');
    } finally {
      if (_current(session)) {
        _top();
        setState(_clear);
      } else if (_cleanupWarning) {
        // Windows 取消时文件句柄可能尚未关闭，待传输收尾后再清理一次。
        if (mounted) {
          setState(_pruneSnapshots);
        } else {
          _pruneSnapshots();
        }
      }
    }
  }

  Future<void> _showLocation([String? previous]) async {
    final location = previous ?? _savedLocation;
    if (location == null) return;
    await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
              title: const Text('保存目录'),
              content: SingleChildScrollView(child: SelectableText(location)),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('关闭'))
              ],
            ));
  }

  Future<void> _copy() async {
    final value = pairing;
    if (value == null) return;
    try {
      await Clipboard.setData(ClipboardData(text: value));
      if (mounted && pairing == value) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已复制配对码，请仅提供给可信设备。')));
      }
    } catch (_) {
      if (mounted && pairing == value) setState(() => error = '请手动选择并复制配对码。');
    }
  }

  void _removeWhere(bool Function(_Selected) matches,
      {bool keepReport = false}) {
    if (locked) return;
    setState(() {
      selected.removeWhere(matches);
      _pruneSnapshots();
      if (!keepReport) result = error = null;
    });
  }

  void _prioritize(_Selected item) {
    if (locked || !item.pending || !selected.contains(item)) return;
    setState(() {
      selected.remove(item);
      selected.insert(0, item);
      error = result = null;
    });
  }

  Future<void> _review(_Selected item) async {
    if (locked || item.receipt != _Receipt.unknown) return;
    final choice = await _reviewReceipt(context, item);
    if (!mounted || choice == null || locked || !selected.contains(item)) {
      return;
    }
    setState(() {
      if (choice == _Reviewed.remove || item.snapshot != null) {
        selected.remove(item);
      } else {
        item.receipt = _Receipt.pending;
      }
      result = error = null;
    });
  }

  Widget _sendForm() {
    final confirmed =
        selected.where((item) => item.receipt == _Receipt.confirmed).length;
    final pending = _pending.length;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (_textMode)
        _TextComposer(
            _draft, _draftIssue, _editText, () => setState(_eraseText))
      else ...[
        if (_cleanupWarning)
          TextButton(
              onPressed: locked ? null : () => setState(_pruneSnapshots),
              child: const Text('临时 ZIP 未能清理，点击重试')),
        if (_folderStatus != null) ...[
          Text(_folderStatus!, key: const ValueKey('direct.folderBusy')),
          TextButton(
              key: const ValueKey('direct.abortFolder'),
              onPressed: _abortFolder
                  ? null
                  : () => setState(() {
                        _abortFolder = true;
                        _folderStatus = '已取消，等待当前步骤结束后清理。';
                      }),
              child: const Text('取消操作')),
        ],
        if (_lastSent.isNotEmpty)
          _LastBatchView(_lastSent,
              onReuse: locked ? null : _restoreLast,
              onForget: locked ? null : _forgetLast),
        Text(
            '一次最多 $directMaxFiles 个非空文件，单个上限 ${_bytes(directMaxFileBytes)}，合计上限 ${_bytes(directMaxBatchBytes)}。'),
        const SizedBox(height: 12),
        Wrap(spacing: 12, children: [
          OutlinedButton.icon(
              key: const ValueKey('direct.pick'),
              onPressed:
                  locked || selected.length >= directMaxFiles ? null : _pick,
              icon: const Icon(Icons.file_open_outlined, size: 18),
              label: Text(selected.isEmpty ? '选择文件' : '继续添加')),
          if (directFoldersSupported)
            OutlinedButton.icon(
                key: const ValueKey('direct.folder'),
                onPressed: locked || selected.length >= directMaxFiles
                    ? null
                    : _pickFolder,
                icon: const Icon(Icons.folder_zip_outlined, size: 18),
                label: const Text('发送文件夹')),
          if (selected.isNotEmpty)
            TextButton(
                key: const ValueKey('direct.clear'),
                onPressed: locked ? null : () => _removeWhere((_) => true),
                child: const Text('清空')),
          if (confirmed > 0)
            TextButton(
                key: const ValueKey('direct.removeConfirmed'),
                onPressed: locked
                    ? null
                    : () => _removeWhere(
                        (item) => item.receipt == _Receipt.confirmed,
                        keepReport: true),
                child: Text('移除已确认的 $confirmed 项')),
        ]),
        if (selected.isNotEmpty) ...[
          const SizedBox(height: 8),
          _SelectionView(selected,
              locked: locked,
              onRemove: (item) => _removeWhere((current) => current == item),
              onPrioritize: _prioritize,
              onReplace: (item) => _pick(replace: item),
              onReview: _review),
        ],
        const SizedBox(height: 12),
      ],
      OutlinedButton.icon(
          key: const ValueKey('direct.discover'),
          onPressed: locked ? null : _browse,
          icon: Icon(
              browsing == null
                  ? Icons.devices_outlined
                  : Icons.stop_circle_outlined,
              size: 18),
          label: Text(browsing == null ? '查找附近设备' : '停止查找')),
      if (browsing != null) ...[
        const SizedBox(height: 8),
        _peerList(),
      ],
      const SizedBox(height: 16),
      TextField(
          key: const ValueKey('direct.code'),
          controller: _code,
          enabled: !locked,
          autocorrect: false,
          enableSuggestions: false,
          obscureText: true,
          decoration:
              const InputDecoration(labelText: '接收设备配对码', hintText: '粘贴完整配对码')),
      const SizedBox(height: 16),
      FilledButton.icon(
          key: const ValueKey('direct.send'),
          onPressed: locked ||
                  (_textMode
                      ? !_canSendText
                      : _needsSelection ||
                          (selected.isNotEmpty && pending == 0))
              ? null
              : _start,
          icon: const Icon(Icons.send_outlined, size: 17),
          label: Text(_textMode
              ? '发送文字'
              : pending == selected.length
                  ? '发送文件'
                  : pending == 0
                      ? '暂无待发文件'
                      : '仅发送待发的 $pending 项')),
    ]);
  }

  Widget _peerList() {
    final canSend = !locked &&
        (_textMode ? _canSendText : _pending.isNotEmpty && !_needsSelection);
    final query = _peerFilter.text.trim().toLowerCase();
    final visible =
        peers.where((p) => p.name.toLowerCase().contains(query)).toList();
    final names =
        peers.map((p) => p.nickname.toLowerCase()).where((v) => v.isNotEmpty);
    final duplicate = names.toSet().length < names.length;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (peers.length > 1 || _peerFilter.text.isNotEmpty) ...[
        TextField(
            key: const ValueKey('direct.filter'),
            controller: _peerFilter,
            autocorrect: false,
            enableSuggestions: false,
            inputFormatters: [LengthLimitingTextInputFormatter(64)],
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
                labelText: '按昵称或编号查找',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清除查找',
                        onPressed: () => setState(_peerFilter.clear),
                        icon: const Icon(Icons.close)))),
        const SizedBox(height: 8),
      ],
      if (peers.isEmpty)
        const Text('等待接收方开启「附近可见」。若同一局域网内未显示设备，可使用配对码。')
      else if (visible.isEmpty)
        const Text('没有匹配的附近设备。')
      else ...[
        if (_textMode && !_canSendText)
          const Text('先填写有效文字，再点选接收设备。')
        else if (!_textMode && selected.isEmpty)
          const Text('先选择文件，再点选接收设备。'),
        if (duplicate)
          Text('有设备使用相同昵称，请先对照临时编号。',
              style: TextStyle(color: Theme.of(context).colorScheme.error)),
        const Text('昵称不能证明身份，昵称和编号都可能被冒用。选择后务必当面核对两端的 12 位数字。'),
        for (final peer in visible)
          ListTile(
              key: ValueKey(
                  (peer.address.address, peer.port, peer.id, peer.nickname)),
              contentPadding: EdgeInsets.zero,
              enabled: canSend,
              title: Text(peer.name),
              subtitle: Text(peer.address.address),
              trailing: const Icon(Icons.chevron_right),
              onTap: !canSend ? null : () => _start(nearby: true, peer: peer)),
      ],
    ]);
  }

  Widget _receiveForm() {
    if (Platform.isMacOS) {
      return const Text('当前 macOS 沙箱只允许主动连接和读取选定文件。请在此设备上发送，在其他支持的设备上接收。');
    }
    if (_textMode && _textValue != null) {
      return _ReceivedText(_textValue!, _copyText, () => setState(_eraseText));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (_textMode) ...[
        Text('接收文字', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 6),
        const Text('只接收 32 KiB 以内的文字。请让对方切换到「发送文字」。你同意后才会接收正文，不写入文件。'),
      ] else
        const Text('选择与发送设备同一局域网的本机地址。收到请求后，核对文件信息再选择保存目录。'),
      const SizedBox(height: 16),
      Row(children: [
        Expanded(
            child: DropdownButtonFormField<InternetAddress>(
          isExpanded: true,
          value: address,
          decoration: const InputDecoration(labelText: '本机地址'),
          items: [
            for (final item in interfaces)
              DropdownMenuItem(
                  value: item,
                  child: Text(item.address, overflow: TextOverflow.ellipsis))
          ],
          onChanged: locked ? null : (value) => setState(() => address = value),
        )),
        IconButton(
            tooltip: '刷新地址',
            onPressed: locked ? null : _find,
            icon: const Icon(Icons.refresh)),
      ]),
      const SizedBox(height: 8),
      Row(children: [
        Expanded(
            child: Text('本机昵称  ${_nickname.isEmpty ? "匿名" : _nickname}',
                key: const ValueKey('direct.localName'))),
        TextButton(
            key: const ValueKey('direct.editNickname'),
            onPressed: locked ? null : _editNickname,
            child: Text(_nickname.isEmpty ? '设置昵称' : '修改昵称')),
      ]),
      const SizedBox(height: 8),
      OutlinedButton.icon(
          key: const ValueKey('direct.visible'),
          onPressed:
              locked || address == null ? null : () => _start(nearby: true),
          icon: const Icon(Icons.devices_outlined, size: 18),
          label: const Text('附近可见 5 分钟')),
      const SizedBox(height: 8),
      Text(_nickname.isEmpty
          ? '开启后向同一局域网公布临时编号和地址。仅生成配对码可保持不可见。'
          : '开启后向同一局域网公开昵称、临时编号和地址。仅生成配对码不会公布昵称。'),
      const SizedBox(height: 12),
      FilledButton.icon(
          key: const ValueKey('direct.listen'),
          onPressed: locked || address == null ? null : _start,
          icon: const Icon(Icons.phonelink_rounded, size: 18),
          label: Text(finding ? '查找本机地址…' : '生成配对码')),
    ]);
  }

  Widget _inbox() {
    final plan = _proposal;
    final pending = answer!;
    bool current() =>
        mounted && identical(answer, pending) && identical(_proposal, plan);
    final editing = _editingName != null;
    final colors = Theme.of(context).colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (plan != null) ...[
        Container(
            width: double.infinity,
            decoration: BoxDecoration(
                color: colors.primaryContainer,
                borderRadius: BorderRadius.circular(8)),
            padding: const EdgeInsets.all(12),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                  plan.hasConflicts
                      ? '有 ${plan.conflictCount} 个文件重名'
                      : '核对本机保存名',
                  key: ValueKey(plan.hasConflicts
                      ? 'direct.conflicts'
                      : 'direct.nameReview'),
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(color: colors.onPrimaryContainer)),
              const SizedBox(height: 4),
              Text(
                  _reviewNames
                      ? '尚未写入。确认接收后才按下列名称保存。改名仅对本批生效，不会告诉发送方。换目录将重新核对。'
                      : '尚未写入。选择「保留两份」将按下列新名称接收，已有文件保持不变。若新名称被占用，传输会停止。',
                  style: TextStyle(color: colors.onPrimaryContainer)),
            ])),
        const SizedBox(height: 12),
      ],
      Text('来自  ${offers.first.peer}',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
      const SizedBox(height: 6),
      Text('共 ${offers.length} 个文件  ·  ${_bytes(meter!.total)}'),
      for (final (i, item) in offers.indexed) ...[
        const Divider(height: 18),
        SelectableText(item.name,
            style: Theme.of(context).textTheme.titleSmall),
        if (plan != null) ...[
          Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                    plan.names[i] == item.name
                        ? '按原名保存'
                        : '另存为  ${plan.names[i]}',
                    key: ValueKey('direct.saveName.$i'),
                    style: TextStyle(
                        color: plan.names[i] == item.name
                            ? colors.onSurfaceVariant
                            : colors.primary,
                        fontWeight: FontWeight.w600)),
                if (_editingName != i)
                  TextButton.icon(
                      key: ValueKey('direct.rename.$i'),
                      onPressed: editing || choosing
                          ? null
                          : () {
                              if (current()) setState(() => _editingName = i);
                            },
                      icon: const Icon(Icons.edit_outlined, size: 17),
                      label: const Text('改名')),
              ]),
          if (_editingName == i)
            _ReceiveNameEditor(
                key: ValueKey((plan, i)),
                plan: plan,
                index: i,
                onDone: (updated) {
                  if (!current() || _editingName != i) return;
                  setState(() {
                    _editingName = null;
                    if (updated != null) {
                      _proposal = updated;
                      _reviewNames = true;
                    }
                  });
                }),
        ],
        Text('${item.size} 字节'),
        const SizedBox(height: 4),
        SelectableText('SHA-256  ${item.sha256}'),
      ],
      const SizedBox(height: 12),
      const Text('请与发送方核对文件和摘要。仅接收可信文件，请在 2 分钟内确认。'),
      const SizedBox(height: 14),
      Wrap(runSpacing: 8, spacing: 10, children: [
        if (plan == null) ...[
          FilledButton.icon(
              key: const ValueKey('direct.accept'),
              onPressed: choosing
                  ? null
                  : () {
                      if (current()) _save();
                    },
              icon: const Icon(Icons.folder_outlined, size: 18),
              label: Text(offers.length == 1 ? '接收并选择目录' : '全部接收并选择目录')),
          OutlinedButton.icon(
              key: const ValueKey('direct.customNames'),
              onPressed: choosing
                  ? null
                  : () {
                      if (current()) _save(reviewNames: true);
                    },
              icon: const Icon(Icons.edit_outlined, size: 18),
              label: const Text('自定义保存名')),
        ] else ...[
          OutlinedButton.icon(
              key: const ValueKey('direct.reselect'),
              onPressed: choosing
                  ? null
                  : () {
                      if (current()) {
                        _save(reviewNames: _reviewNames || editing);
                      }
                    },
              icon: const Icon(Icons.folder_open_outlined, size: 18),
              label: Text(_reviewNames || editing ? '换目录并重置名称' : '换目录接收')),
          FilledButton(
              key: ValueKey(
                  _reviewNames ? 'direct.confirmNames' : 'direct.keepBoth'),
              onPressed: choosing || editing ? null : () => _acceptPlan(plan),
              child: Text(_reviewNames ? '确认接收' : '保留两份')),
        ],
        OutlinedButton(
            onPressed: choosing
                ? null
                : () {
                    if (current()) _decline();
                  },
            child: const Text('拒绝')),
      ]),
    ]);
  }

  Widget _active() {
    if (answer != null) return _inbox();
    if (_textDecision != null) return _TextRequest(_textOffer!, _decideText);
    if (verification != null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('昵称和编号都可能被冒用。请在 2 分钟内当面核对两端屏幕的全部 12 位数字。不同或看不到另一端时，请取消。'),
        const SizedBox(height: 16),
        Text(digits!,
            key: const ValueKey('direct.digits'),
            style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w600)),
        const SizedBox(height: 16),
        Wrap(spacing: 8, runSpacing: 8, children: [
          OutlinedButton(
              key: const ValueKey('direct.mismatch'),
              onPressed: _cancel,
              child: const Text('不一致，取消')),
          FilledButton(
              key: const ValueKey('direct.match'),
              onPressed: () {
                final decision = verification;
                if (decision == null) return;
                setState(() {
                  verification = null;
                  digits = null;
                });
                decision.complete(true);
              },
              child: const Text('两端数字一致'))
        ])
      ]);
    }
    final waiting = pairing != null;
    final batch = meter;
    final cancel =
        OutlinedButton(onPressed: _cancel, child: const Text('取消传输'));
    if (!waiting && batch != null) {
      // 只有进度区域需要随采样刷新，文件选择、配对和确认页面不参与。
      return ListenableBuilder(
        listenable: batch,
        child: cancel,
        builder: (context, cancelButton) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _ProgressView(batch, receiving: receiving),
            const SizedBox(height: 14),
            cancelButton!,
            if (batch.items.length > 1)
              _QueueStatus(batch, receiving: receiving),
          ],
        ),
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (waiting && transfer is NearbyTransfer) ...[
        const Text('附近可见 · 最长 5 分钟',
            style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 10),
        Text(pairing!, key: const ValueKey('direct.label')),
        const SizedBox(height: 10),
        Text(_textMode
            ? '请让发送方按临时编号选择本机。两端核对数字后，仍需单独确认接收文字。'
            : '请让发送方按临时编号选择本机。旧版可能不显示昵称。两端核对数字后，仍需单独确认接收文件。'),
      ] else if (waiting) ...[
        Text(_textMode ? '文字配对 · 5 分钟内有效' : '等待配对 · 5 分钟内有效',
            style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 10),
        SelectableText(pairing!, key: const ValueKey('direct.pairing')),
        TextButton.icon(
            onPressed: _copy,
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('复制配对码')),
      ] else if (_sendingText != null) ...[
        Text('正在发送文字', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text('UTF-8  ·  ${_sendingText!.size} 字节'),
        const SizedBox(height: 8),
        Text('SHA-256  ${_sendingText!.digest}',
            key: const ValueKey('direct.textHash')),
        const SizedBox(height: 12),
        const Text('请与对方核对摘要。对方同意后才会接收正文。'),
      ] else if (_textMode && _textOffer != null)
        const Text('正在处理文字接收请求…')
      else
        const Text('正在准备接收…'),
      const SizedBox(height: 14),
      cancel,
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    _report();
    return Scaffold(
        appBar: AppBar(
            leading: widget.onHome == null
                ? null
                : BackButton(onPressed: widget.onHome),
            toolbarHeight: widget.onHome == null ? null : 46,
            title: const Text('局域网直传'),
            actions: [
              if (!_textMode)
                IconButton(
                    key: const ValueKey('direct.history'),
                    tooltip: '本页文件收发记录',
                    onPressed: locked ? null : _openHistory,
                    icon: Badge.count(
                        count: _history.length,
                        isLabelVisible: _history.isNotEmpty,
                        child: const Icon(Icons.history))),
              if (widget.onClose != null)
                IconButton(
                    key: const ValueKey('direct.closeTab'),
                    tooltip: '关闭直传并清空本页',
                    onPressed: choosing || finding ? null : _closeTab,
                    icon: const Icon(Icons.close)),
              const SizedBox(width: 6)
            ]),
        body: SafeArea(
            child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: SingleChildScrollView(
                      controller: _scroll,
                      padding: const EdgeInsets.all(18),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(spacing: 8, children: [
                              for (final receive in [false, true])
                                ChoiceChip(
                                    label: Text(receive ? '接收' : '发送'),
                                    selected: receiving == receive,
                                    onSelected: locked
                                        ? null
                                        : (_) => _switch(receive)),
                              TextButton.icon(
                                  key: const ValueKey('direct.textMode'),
                                  onPressed: locked ? null : _changeMode,
                                  icon: Icon(
                                      _textMode
                                          ? Icons.insert_drive_file_outlined
                                          : Icons.notes,
                                      size: 18),
                                  label: Text(_textMode
                                      ? '切回文件'
                                      : receiving
                                          ? '接收文字'
                                          : '发送文字')),
                            ]),
                            const SizedBox(height: 14),
                            Material(
                                color: colors.surface,
                                borderRadius: BorderRadius.circular(8),
                                child: Padding(
                                    padding: const EdgeInsets.all(18),
                                    child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          if (error != null ||
                                              result != null) ...[
                                            Semantics(
                                                liveRegion: true,
                                                child: SelectableText(
                                                    error ?? result!,
                                                    style: TextStyle(
                                                        color: error == null
                                                            ? colors.primary
                                                            : colors.error))),
                                            if (_savedLocation != null)
                                              Align(
                                                  alignment:
                                                      Alignment.centerLeft,
                                                  child: TextButton.icon(
                                                      key: const ValueKey(
                                                          'direct.location'),
                                                      onPressed: _showLocation,
                                                      icon: const Icon(
                                                          Icons.folder_outlined,
                                                          size: 18),
                                                      label: const Text(
                                                          '查看保存目录'))),
                                            const SizedBox(height: 14),
                                          ],
                                          if (transfer != null)
                                            _active()
                                          else if (receiving)
                                            _receiveForm()
                                          else
                                            _sendForm(),
                                        ]))),
                            const SizedBox(height: 12),
                            Text(
                                widget.onHome == null
                                    ? '请保持两端页面打开。离开页面将停止当前传输，配对码只应提供给可信设备。'
                                    : '传输中可切换到远程或工作台，请保持应用在前台。切换时停止附近发现和未确认的附近配对。配对码只给可信设备。',
                                style: TextStyle(
                                    fontSize: 13,
                                    color: colors.onSurfaceVariant,
                                    height: 1.6)),
                          ])),
                ))));
  }
}
