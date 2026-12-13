import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'deck.dart';
import 'ssh_key_input.dart';

/// 仅供当前会话使用。认证材料与可保存、导出的服务定义分开。
class Auth {
  final String password;
  final String? privateKey;

  const Auth(this.password, {this.privateKey});
}

/// 项目标签失效时只撤回本次认证，不能误关别的标签或后来的弹窗。
class TargetPrompt {
  TargetPrompt(this.target);
  final Target target;
  Route<dynamic>? _route;
  bool _invalid = false;

  Future<T?> show<T>(BuildContext context, WidgetBuilder builder) async {
    if (_invalid || _route != null) return null;
    final route = DialogRoute<T>(context: context, builder: builder);
    _route = route;
    try {
      final value =
          await Navigator.of(context, rootNavigator: true).push<T>(route);
      return _invalid ? null : value;
    } finally {
      _route = null;
    }
  }

  void invalidate() {
    _invalid = true;
    final route = _route;
    if (route == null || !route.isActive) return;
    if (route.isCurrent) {
      route.navigator?.pop();
    } else {
      route.navigator?.removeRoute(route);
    }
  }
}

Future<T?> _show<T>(
        BuildContext context, TargetPrompt? prompt, WidgetBuilder builder) =>
    prompt == null
        ? showDialog<T>(context: context, builder: builder)
        : prompt.show<T>(context, builder);

Future<Auth?> askAuth(BuildContext context, Service service,
    {TargetPrompt? prompt, int? rememberMinutes, VoidCallback? onRemember}) {
  return _show<Auth>(context, prompt,
      (_) => _AuthDialog(service, prompt?.target, rememberMinutes, onRemember));
}

class _AuthDialog extends StatefulWidget {
  final Service service;
  final Target? target;
  final int? rememberMinutes;
  final VoidCallback? onRemember;
  const _AuthDialog(
      this.service, this.target, this.rememberMinutes, this.onRemember);

  @override
  State<_AuthDialog> createState() => _AuthDialogState();
}

class _AuthDialogState extends State<_AuthDialog> with WidgetsBindingObserver {
  final _password = TextEditingController();
  bool _useKey = false, _remember = false;
  String? _privateKey;
  String? _error;
  bool _reading = false, _fromFile = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      setState(_reset);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _generation++;
    _password.dispose();
    _privateKey = null;
    super.dispose();
  }

  void _reset() {
    _generation++;
    _reading = false;
    _remember = false;
    _password.clear();
    _privateKey = null;
    _error = null;
    _fromFile = false;
  }

  void _switchMode(Set<bool> choice) {
    if (_useKey == choice.first) return;
    setState(() {
      _reset();
      _useKey = choice.first;
    });
  }

  Future<void> _loadKey({required bool fromFile}) async {
    if (!_useKey || _reading) return;
    final route = ModalRoute.of(context);
    if (route?.isCurrent != true) return;
    setState(() {
      // 替换或取消替换时都不能悄悄沿用上一次选择的身份。
      _reset();
      _reading = true;
    });
    final token = _generation;
    bool sameRequest() => mounted && _generation == token && _useKey;
    bool active() => sameRequest() && route!.isCurrent;
    String? key, error;
    try {
      if (fromFile) {
        key = await SshKeyInput.choose(active: active);
      } else {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        if (!active()) return;
        key = SshKeyInput.envelope(data?.text ?? '');
      }
    } catch (e) {
      if (e is FormatException &&
          e.source == null &&
          SshKeyInput.isInputError(e)) {
        error = e.message;
      } else {
        error = fromFile ? '无法读取私钥，请重新选择' : '无法读取剪贴板，请检查粘贴权限';
      }
    } finally {
      if (sameRequest()) {
        final current = active();
        setState(() {
          _reading = false;
          _privateKey = current ? key : null;
          _fromFile = current && fromFile;
          _error = current ? error : null;
        });
      }
    }
  }

  void _submit() {
    if (_reading || ModalRoute.of(context)?.isCurrent != true) return;
    if (_useKey && _privateKey == null) {
      setState(() => _error =
          SshKeyInput.supportsFiles ? '请先选择或粘贴 SSH 私钥' : '请先粘贴 SSH 私钥');
      return;
    }
    if (!_useKey && _password.text.isEmpty) {
      setState(() => _error = '请输入 SSH 密码');
      return;
    }
    // 密码首尾空格也可能是有效字符，按原值交给传输层。
    final auth = Auth(_password.text, privateKey: _privateKey);
    if (!_useKey && _remember) widget.onRemember?.call();
    _reset();
    Navigator.of(context).pop(auth);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      title: Text('连接服务器',
          style: theme.textTheme.titleLarge
              ?.copyWith(fontWeight: FontWeight.w600)),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.target case final target?) ...[
              Text(target.caption, style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
            ],
            Text(widget.service.endpoint,
                style: theme.textTheme.bodyMedium?.copyWith(
                    fontFamily: 'monospace',
                    color: theme.colorScheme.onSurfaceVariant)),
            const SizedBox(height: 16),
            SegmentedButton<bool>(
              style: ButtonStyle(
                shape: MaterialStatePropertyAll(RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(7))),
                backgroundColor: MaterialStateProperty.resolveWith<Color?>(
                    (states) => states.contains(MaterialState.selected)
                        ? theme.colorScheme.primaryContainer
                        : null),
                foregroundColor: MaterialStateProperty.resolveWith<Color?>(
                    (states) => states.contains(MaterialState.selected)
                        ? theme.colorScheme.onPrimaryContainer
                        : null),
                side: MaterialStatePropertyAll(
                    BorderSide(color: theme.colorScheme.outlineVariant)),
              ),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: false, label: Text('密码')),
                ButtonSegment(value: true, label: Text('私钥')),
              ],
              selected: {_useKey},
              onSelectionChanged: _switchMode,
            ),
            if (_useKey) ...[
              const SizedBox(height: 12),
              Wrap(spacing: 8, runSpacing: 6, children: [
                if (SshKeyInput.supportsFiles)
                  OutlinedButton.icon(
                    key: const ValueKey('auth.pick-key'),
                    onPressed: _reading ? null : () => _loadKey(fromFile: true),
                    icon: const Icon(Icons.file_open_outlined, size: 18),
                    label: const Text('选择私钥文件'),
                  ),
                TextButton.icon(
                  key: const ValueKey('auth.paste-key'),
                  onPressed: _reading ? null : () => _loadKey(fromFile: false),
                  icon: const Icon(Icons.content_paste, size: 18),
                  label: const Text('粘贴私钥'),
                ),
              ]),
              const SizedBox(height: 6),
              if (_reading) ...[
                Semantics(
                    liveRegion: true,
                    child: const Row(children: [
                      Icon(Icons.hourglass_top, size: 18),
                      SizedBox(width: 6),
                      Expanded(child: Text('正在读取私钥…'))
                    ])),
              ] else if (_privateKey != null)
                Row(children: [
                  const Icon(Icons.key_outlined, size: 18),
                  const SizedBox(width: 6),
                  Expanded(
                      child: Text(
                    _fromFile ? '已读取私钥文件' : '已粘贴私钥',
                    key: const ValueKey('auth.key-ready'),
                  )),
                  IconButton(
                    tooltip: '清除私钥和口令',
                    onPressed: () => setState(_reset),
                    icon: const Icon(Icons.close, size: 18),
                  ),
                ])
              else if (_error == null)
                Text('支持 OpenSSH 和 RSA 私钥，最大 64 KiB。',
                    style: theme.textTheme.bodySmall),
              if (_error != null)
                Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
            ],
            const SizedBox(height: 16),
            TextField(
              key: ValueKey(_useKey),
              controller: _password,
              enabled: !_reading,
              autofocus: !_useKey,
              obscureText: true,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              autocorrect: false,
              autofillHints: null,
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                labelText: _useKey ? '私钥口令（可选）' : 'SSH 密码',
                border: const OutlineInputBorder(),
                errorText: _useKey ? null : _error,
              ),
            ),
            const SizedBox(height: 12),
            if (!_useKey && widget.rememberMinutes != null)
              if (widget.rememberMinutes! > 0)
                CheckboxListTile(
                  key: const ValueKey('auth.remember'),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text('在此标签记住密码 ${widget.rememberMinutes} 分钟'),
                  subtitle: const Text('仅在内存中用于手动重连此账号。关闭标签或应用进入后台后清除。'),
                  value: _remember,
                  onChanged: (v) => setState(() => _remember = v == true),
                )
              else
                Text('每次重连都需输入密码。可在设置的「登录会话」中调整。',
                    style: theme.textTheme.bodySmall)
            else
              Text(
                  _useKey ? '私钥仅在内存中使用。粘贴前请留意系统剪贴板同步。' : '凭据仅在本次会话中暂存，可在主界面清除。',
                  style: theme.textTheme.bodySmall),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () {
              _reset();
              Navigator.pop(context);
            },
            child: const Text('取消')),
        FilledButton(
            onPressed: _reading ? null : _submit, child: const Text('连接')),
      ],
    );
  }
}

/// 仅用于首次信任。已记录的指纹发生变化时由调用方直接阻止连接。
Future<bool> confirmPin(
    BuildContext context, Service service, String fingerprint,
    {TargetPrompt? prompt}) async {
  final theme = Theme.of(context);
  return await _show<bool>(
        context,
        prompt,
        (dialog) => AlertDialog(
          scrollable: true,
          insetPadding:
              const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
          title: const Text('核对主机指纹'),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (prompt != null)
                  Text(prompt.target.caption,
                      style: theme.textTheme.titleSmall),
                Text(service.address, style: theme.textTheme.titleSmall),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceVariant,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: SelectableText(fingerprint,
                      style: theme.textTheme.bodyMedium
                          ?.copyWith(fontFamily: 'monospace')),
                ),
                const SizedBox(height: 12),
                const Text('首次连接，请通过可信渠道与服务器管理员核对指纹。确认后将在本机记住此指纹。'),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('已核对，信任')),
          ],
        ),
      ) ??
      false;
}
