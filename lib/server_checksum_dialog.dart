import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'server_bookmarks.dart';
import 'server_checksum.dart';
import 'server_checksum_local.dart';
import 'server_connection.dart';
import 'server_entry_widgets.dart';
import 'server_files.dart';

/// One explicit read in the current SFTP session. Only the digests reach
/// the UI. A comparison result is a point-in-time observation, never a token
/// to authorize an upload, rename, download or deployment.
class ServerChecksumDialog extends StatefulWidget {
  const ServerChecksumDialog({
    super.key,
    required this.file,
    required this.endpoint,
    required this.session,
    required this.isCurrent,
    required this.checkIdentity,
    this.pinKey,
    this.pickLocal,
  });
  final ServerFile file;
  final String endpoint;
  final String? pinKey;
  final ServerChecksumSession session;
  final bool Function() isCurrent;
  final Future<void> Function() checkIdentity;
  final Future<File?> Function()? pickLocal;

  @override
  State<ServerChecksumDialog> createState() => _ServerChecksumDialogState();
}

class _ServerChecksumDialogState extends State<ServerChecksumDialog> {
  static final _hex = RegExp(r'^[a-f0-9]{64}$');
  final _expected = TextEditingController();
  Timer? _guard;
  StreamSubscription<String?>? _trust;
  StreamSubscription<void>? _definitions;
  bool _checking = false, _revoked = false, _picking = false, _copying = false;
  String? _result, _reference, _error, _notice;
  ServerChecksumLocal? _local;
  ServerTransferCancel? _pending;
  int _received = 0;
  bool _localPhase = false;

  bool get _active => mounted && !_revoked && widget.isCurrent();
  bool get _busy => _pending != null || _picking || _copying;
  String get _input => _expected.text.trim().toLowerCase();
  bool get _invalid => _input.isNotEmpty && !_hex.hasMatch(_input);

  void _reset() {
    _result = _reference = _error = _notice = null;
    _received = 0;
    _localPhase = false;
  }

  @override
  void initState() {
    super.initState();
    _trust = ServerBookmarkRepository.revocations.listen((key) {
      if (key == null || key == widget.pinKey) _revoke();
    });
    _definitions = ServerRepository.definitionChanges.listen((_) {
      if (_active) unawaited(_authorized());
    });
    _guard = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_checking || _picking || !_active) return;
      _checking = true;
      try {
        await _authorized();
      } finally {
        _checking = false;
      }
    });
  }

  @override
  void dispose() {
    _guard?.cancel();
    _pending?.cancel();
    _trust?.cancel();
    _definitions?.cancel();
    _expected.dispose();
    super.dispose();
  }

  Future<bool> _authorized() async {
    if (!_active) return false;
    try {
      await widget.checkIdentity();
      return _active;
    } catch (_) {
      _revoke();
      return false;
    }
  }

  void _revoke() {
    if (!mounted || _revoked) return;
    _guard?.cancel();
    _pending?.cancel();
    _expected.clear();
    setState(() {
      _reset();
      _revoked = true;
      _local = null;
      _error = '连接授权已变化或无法核验，请重新连接。';
    });
  }

  Future<void> _pick() async {
    final pick = widget.pickLocal;
    if (!_active || _busy || pick == null) return;
    FocusScope.of(context).unfocus();
    _expected.clear();
    setState(() {
      _reset();
      _local = null;
      _picking = true;
    });
    try {
      if (!await _authorized()) return;
      final file = await pick();
      if (file == null || !await _authorized()) return;
      final local = await ServerChecksumLocal.select(file);
      if (await _authorized()) setState(() => _local = local);
    } catch (_) {
      if (_active) {
        setState(() => _error = '无法选择本机文件。请检查类型、路径、大小与权限。');
      }
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  void _stop() {
    final job = _pending;
    if (job == null || job.cancelled) return;
    job.cancel();
    setState(_reset);
  }

  Future<void> _run() async {
    if (!_active || _busy || _invalid) return;
    FocusScope.of(context).unfocus();
    final local = _local;
    final input = _input;
    final cancel = ServerTransferCancel();
    bool current() =>
        _active && identical(cancel, _pending) && !cancel.cancelled;
    final clock = Stopwatch()..start();
    setState(() {
      _reset();
      _pending = cancel;
      _localPhase = local != null;
    });
    try {
      if (!await _authorized() || !current()) return;
      checkServerChecksum(widget.file);
      final reference = local == null
          ? (input.isEmpty ? null : input)
          : await local.digest(cancel: cancel.stopped, isCurrent: current);
      if (!current()) return;
      if (local != null) {
        if (!await _authorized() || !current()) return;
        setState(() => _localPhase = false);
      }
      final result = await widget.session.checksum(widget.file,
          isCurrent: current, cancel: cancel, onProgress: (n, total, _) {
        if (!current() ||
            total != widget.file.size ||
            n < _received ||
            n > total) return;
        if (n != total && clock.elapsedMilliseconds < 100) return;
        clock.reset();
        setState(() => _received = n);
      });
      if (!current() || !await _authorized() || !current()) return;
      if (local != null) {
        setState(() => _localPhase = true);
        // Windows 的 changed 为创建时间。即使长度和时间戳未变，也要
        // 再次读取内容，避免把慢速 SFTP 期间的本机替换误判成一致。
        final verified =
            await local.digest(cancel: cancel.stopped, isCurrent: current);
        if (verified != reference) throw const FormatException();
        if (!current() || !await _authorized() || !current()) return;
        _localPhase = false;
      }
      if (!_hex.hasMatch(result) ||
          result.length != 64 ||
          (reference != null &&
              (!_hex.hasMatch(reference) || reference.length != 64))) {
        throw const FormatException();
      }
      setState(() {
        _result = result;
        _reference = reference;
      });
    } catch (e) {
      if (!current()) return;
      setState(() {
        _error = _localPhase
            ? '本机文件已变化或无法核验，请重新选择并检查本地核心。'
            : e is ServerChecksumFailure
                ? e.message
                : '无法核对远端文件，请确认读取权限并刷新目录。';
      });
    } finally {
      if (mounted && identical(cancel, _pending)) {
        setState(() {
          _pending = null;
          if (!_revoked && cancel.cancelled) _notice = '已取消，未保留此次结果。';
        });
      }
    }
  }

  Future<void> _copy() async {
    final digest = _result;
    if (!_active || _busy || digest == null) return;
    setState(() {
      _notice = null;
      _copying = true;
    });
    try {
      if (!await _authorized() || _result != digest) return;
      await Clipboard.setData(ClipboardData(text: digest));
      if (_active) setState(() => _notice = '已复制上次读取的远端摘要。');
    } catch (_) {
      if (_active) setState(() => _notice = '未能写入剪贴板。');
    } finally {
      if (mounted) setState(() => _copying = false);
    }
  }

  Widget _summary(ThemeData theme, String digest) {
    final reference = _reference;
    final match = reference == null ? null : reference == digest;
    final color =
        match == false ? theme.colorScheme.error : theme.colorScheme.primary;
    final label = match == null
        ? '已计算远端摘要'
        : match
            ? '摘要一致'
            : '摘要不一致';
    final mono = theme.textTheme.bodyMedium
        ?.copyWith(fontFamily: 'monospace', height: 1.45);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Icon(
            match == null
                ? Icons.fingerprint
                : match
                    ? Icons.check_circle_outline
                    : Icons.error_outline,
            color: color),
        const SizedBox(width: 8),
        Expanded(
            child: Text(label,
                style: theme.textTheme.titleMedium?.copyWith(color: color))),
        IconButton(
            key: const ValueKey('server.checksum.copy'),
            tooltip: '复制远端摘要',
            onPressed: _busy ? null : _copy,
            icon: const Icon(Icons.copy_outlined, size: 18))
      ]),
      Text('远端 SHA-256', style: theme.textTheme.labelMedium),
      Text(digest, style: mono),
      if (_local != null && reference != null) ...[
        const SizedBox(height: 8),
        Text('本机 SHA-256', style: theme.textTheme.labelMedium),
        Text(reference, style: mono)
      ],
      const SizedBox(height: 8),
      Text('结果仅对应本次读取。文件更新后请重新核对。', style: theme.textTheme.bodySmall),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final file = widget.file;
    final local = _local;
    final job = _pending;
    final result = _result;
    final slim = MediaQuery.sizeOf(context).width < 500;
    return AlertDialog(
      insetPadding:
          EdgeInsets.symmetric(horizontal: slim ? 12 : 32, vertical: 16),
      scrollable: true,
      title: const Text('核对 SHA-256'),
      content: SizedBox(
          width: 500,
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!_revoked && !_picking) ...[
                  Text(widget.endpoint, style: theme.textTheme.titleSmall),
                  const SizedBox(height: 4),
                  Text(file.path),
                  const SizedBox(height: 4),
                  Text('${serverEntrySize(file)}  ·  SFTP 只读',
                      style: theme.textTheme.bodySmall),
                  const SizedBox(height: 16),
                  if (local == null) ...[
                    TextField(
                        key: const ValueKey('server.checksum.expect'),
                        controller: _expected,
                        enabled: !_busy,
                        autocorrect: false,
                        enableSuggestions: false,
                        keyboardType: TextInputType.visiblePassword,
                        maxLines: 2,
                        minLines: 1,
                        textInputAction: TextInputAction.done,
                        style: theme.textTheme.bodyMedium
                            ?.copyWith(fontFamily: 'monospace'),
                        decoration: InputDecoration(
                            labelText: '预期 SHA-256（选填）',
                            hintText: '留空只计算远端摘要',
                            errorText: _invalid ? '请输入完整的 64 位十六进制摘要' : null),
                        onChanged: (_) => setState(_reset),
                        onSubmitted: (_) => _run()),
                    if (widget.pickLocal != null)
                      Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                              key: const ValueKey('server.checksum.pick'),
                              onPressed: _busy ? null : _pick,
                              icon: const Icon(Icons.insert_drive_file_outlined,
                                  size: 18),
                              label: const Text('选择本机文件对比')))
                  ] else ...[
                    Row(children: [
                      Expanded(
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                            Text('本机文件  ·  ${local.size} 字节',
                                style: theme.textTheme.labelMedium),
                            Text(local.name),
                          ])),
                      IconButton(
                          key: const ValueKey('server.checksum.clear'),
                          tooltip: '移除本机文件',
                          onPressed: _busy
                              ? null
                              : () => setState(() {
                                    _reset();
                                    _local = null;
                                  }),
                          icon: const Icon(Icons.close))
                    ]),
                    if (local.size != file.size)
                      Text('文件长度不同，仍可核对两边的摘要。',
                          style: TextStyle(color: colors.error))
                  ],
                  const SizedBox(height: 8),
                  if (job != null) ...[
                    Text(job.cancelled
                        ? '正在取消…'
                        : _localPhase
                            ? '正在核验本机文件…'
                            : '正在读取远端文件  ${file.size == 0 ? 0 : (_received * 100 / file.size).floor()}%'),
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                        value: _localPhase || job.cancelled || file.size == 0
                            ? null
                            : _received / file.size)
                  ] else if (result != null)
                    _summary(theme, result)
                  else if (_error == null)
                    Text('将通过当前连接读取整个远端文件，消耗相应流量。内容不保存到本机，本机文件和预期摘要不会发往服务器。',
                        style: theme.textTheme.bodySmall)
                ],
                if (_picking && !_revoked) const Text('正在选择本机文件…'),
                if (_notice case final text?)
                  Text(text, style: theme.textTheme.bodySmall),
                if (_error case final text?)
                  Text(text, style: TextStyle(color: colors.error))
              ])),
      actions: [
        TextButton(
            key: const ValueKey('server.checksum.close'),
            onPressed: () {
              _pending?.cancel();
              Navigator.of(context).pop();
            },
            child: const Text('关闭')),
        if (job != null)
          TextButton(
              key: const ValueKey('server.checksum.stop'),
              onPressed: job.cancelled ? null : _stop,
              child: const Text('取消核对'))
        else if (!_revoked)
          FilledButton(
              key: const ValueKey('server.checksum.start'),
              onPressed: _busy || _invalid ? null : _run,
              child: Text(result != null
                  ? '重新核对'
                  : local != null || _input.isNotEmpty
                      ? '开始核对'
                      : '计算摘要'))
      ],
    );
  }
}
