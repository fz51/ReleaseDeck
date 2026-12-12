import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'deck.dart';

/// 仅供当前会话使用。认证材料与可保存、导出的服务定义分开。
class Auth {
  final String password;
  final String? privateKey;

  const Auth(this.password, {this.privateKey});
}

Future<Auth?> askAuth(BuildContext context, Service service) {
  return showDialog<Auth>(
    context: context,
    builder: (_) => _AuthDialog(service),
  );
}

class _AuthDialog extends StatefulWidget {
  final Service service;

  const _AuthDialog(this.service);

  @override
  State<_AuthDialog> createState() => _AuthDialogState();
}

class _AuthDialogState extends State<_AuthDialog> {
  final _password = TextEditingController();
  bool _useKey = false;
  String? _privateKey;
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    _privateKey = null;
    super.dispose();
  }

  void _switchMode(Set<bool> choice) {
    if (_useKey == choice.first) return;
    setState(() {
      // 避免把私钥口令留在密码框，或者误用登录密码解密私钥。
      _password.clear();
      _privateKey = null;
      _error = null;
      _useKey = choice.first;
    });
  }

  Future<void> _pasteKey() async {
    // 仅在用户明确按下粘贴按钮后读取一次，私钥正文不放入可回显的文本框。
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted || !_useKey) return;
      final value = data?.text?.trim() ?? '';
      final valid =
          RegExp(r'^-----BEGIN (OPENSSH|RSA) PRIVATE KEY-----').hasMatch(value);
      setState(() {
        _privateKey = valid ? value : null;
        _error = valid ? null : '请复制完整的 OpenSSH 或 RSA 私钥后再粘贴';
      });
    } on PlatformException {
      if (!mounted || !_useKey) return;
      setState(() {
        _privateKey = null;
        _error = '无法读取剪贴板，请检查粘贴权限';
      });
    }
  }

  void _submit() {
    if (_useKey && _privateKey == null) {
      setState(() => _error = '请先粘贴 SSH 私钥');
      return;
    }
    if (!_useKey && _password.text.isEmpty) {
      setState(() => _error = '请输入 SSH 密码');
      return;
    }
    // 密码首尾空格也可能是有效字符，按原值交给传输层。
    Navigator.of(context).pop(Auth(_password.text, privateKey: _privateKey));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
      title: const Text('连接服务器'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(widget.service.endpoint, style: theme.textTheme.titleSmall),
            const SizedBox(height: 16),
            SegmentedButton<bool>(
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
              OutlinedButton.icon(
                onPressed: _pasteKey,
                icon: Icon(
                    _privateKey == null ? Icons.content_paste : Icons.check),
                label: Text(_privateKey == null ? '粘贴私钥' : '已粘贴，点击替换'),
              ),
              if (_error != null)
                Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
            ],
            const SizedBox(height: 16),
            TextField(
              key: ValueKey(_useKey),
              controller: _password,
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
            Text('凭据仅在本次会话中暂存，可在主界面清除。', style: theme.textTheme.bodySmall),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: _submit, child: const Text('连接')),
      ],
    );
  }
}

/// 仅用于首次信任。已记录的指纹发生变化时由调用方直接阻止连接。
Future<bool> confirmPin(
    BuildContext context, Service service, String fingerprint) async {
  final theme = Theme.of(context);
  return await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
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
