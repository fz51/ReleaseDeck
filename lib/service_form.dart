import 'dart:io';

import 'package:flutter/material.dart';

import 'deck.dart';
import 'server_connection.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 返回经过校验的目标定义。调用方负责持久化，取消对话框不会改变原定义。
Future<Service?> editService(
  BuildContext context,
  Deck deck,
  Stage stage, {
  Service? original,
  Service? template,
}) {
  return showDialog<Service>(
    context: context,
    builder: (_) => _ServiceForm(deck, stage, original, template),
  );
}

class _ServiceForm extends StatefulWidget {
  final Deck deck;
  final Stage stage;
  final Service? original;
  final Service? template;

  const _ServiceForm(this.deck, this.stage, this.original, this.template);

  @override
  State<_ServiceForm> createState() => _ServiceFormState();
}

/// 将等价的 IP 地址转为统一表示，便于检查同机上的目录冲突。
String _host(String input) {
  if (input.startsWith('[') && input.endsWith(']')) {
    final ip = InternetAddress.tryParse(input.substring(1, input.length - 1));
    if (ip?.type == InternetAddressType.IPv6) return ip!.address;
  }
  return InternetAddress.tryParse(input)?.address ?? input;
}

bool _validHost(String host) {
  if (host.isEmpty || host.length > 253) return false;
  if (InternetAddress.tryParse(host) != null) return true;
  if (RegExp(r'^[\d.]+$').hasMatch(host)) return false;
  final label = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
  return host.split('.').every(label.hasMatch);
}

bool _validPath(String path, {bool allowHome = false}) {
  if (allowHome && path.startsWith('~/')) path = path.substring(1);
  if (!path.startsWith('/') || RegExp(r'[\\\x00-\x1f]').hasMatch(path)) {
    return false;
  }
  final parts = path.substring(1).split('/');
  return parts.every((part) => part.isNotEmpty && part != '.' && part != '..');
}

bool _validUrl(String text) {
  final uri = Uri.tryParse(text);
  // 地址会保存在本机。认证信息、查询参数和片段都不应出现在服务配置中。
  if (uri == null ||
      !{'http', 'https'}.contains(uri.scheme) ||
      !uri.hasAuthority ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      RegExp(r'[\s\\@\x00-\x1f]').hasMatch(text)) {
    return false;
  }
  return _validHost(uri.host) && uri.port > 0 && uri.port <= 65535;
}

class _ServiceFormState extends State<_ServiceForm> {
  final _inputs = <String, TextEditingController>{};
  final _keys = <String, GlobalKey>{};
  final _errors = <String, String>{};
  late String _deploymentType;
  late bool _verifyVersion, _reuseHost;

  @override
  void initState() {
    super.initState();
    final saved = widget.original;
    final source = saved ?? widget.template;
    // 跨客户现场只复用逻辑服务和模板，避免默认指向另一个客户的主机。
    _reuseHost = saved != null ||
        widget.template == null ||
        widget.deck.targets.any((t) =>
            identical(t.service, widget.template) &&
            t.stage.siteId == widget.stage.siteId);
    _deploymentType = source?.template ?? 'static';
    _verifyVersion = saved?.verifyVersion ?? false;
    // 参考其他环境时只复用登录入口，必须单独指定目标目录及可选的运维参数。
    final values = {
      'name': source?.name ?? '',
      'instanceName': saved?.instanceName ?? '',
      'host': _reuseHost ? source?.host ?? '' : '',
      'user': _reuseHost ? source?.user ?? '' : '',
      'port': (_reuseHost ? source?.port ?? 22 : 22).toString(),
      'root': saved?.root ?? '',
      'unit': saved?.unit ?? '',
      'healthUrl': saved?.healthUrl ?? '',
      'logFile': saved?.logFile ?? '',
    };
    values.forEach((field, value) {
      _inputs[field] = TextEditingController(text: value);
      _keys[field] = GlobalKey();
    });
  }

  @override
  void dispose() {
    for (final input in _inputs.values) {
      input.dispose();
    }
    super.dispose();
  }

  String _value(String field) => _inputs[field]!.text.trim();

  Future<void> _selectHost() async {
    try {
      final hosts =
          ServerRepository(await SharedPreferences.getInstance()).load();
      if (!mounted) return;
      final chosen = await showDialog<ServerHost>(
          context: context,
          builder: (c) =>
              SimpleDialog(title: const Text('从远程连接选择主机'), children: [
                if (hosts.isEmpty)
                  const Padding(
                      padding: EdgeInsets.all(24),
                      child: Text('请先在「远程连接」中添加主机。')),
                for (final host in hosts)
                  ListTile(
                      title: Text(host.name),
                      subtitle: Text(host.service.endpoint),
                      onTap: () => Navigator.pop(c, host)),
                TextButton(
                    onPressed: () => Navigator.pop(c), child: const Text('取消')),
              ]));
      if (chosen == null || !mounted) return;
      setState(() {
        _inputs['host']!.text = chosen.host;
        _inputs['port']!.text = chosen.port.toString();
        _inputs['user']!.text = chosen.user;
        _errors.clear();
      });
    } catch (_) {
      if (mounted) setState(() => _errors['host'] = '无法读取连接库，请检查本机保存的主机');
    }
  }

  void _save() {
    final port = _value('port');
    final name = widget.original?.name ?? _value('name');
    final owner = widget.deck.projects
        .where((p) => p.stages.any((s) => identical(s, widget.stage)))
        .firstOrNull;
    final logical = owner?.stages
        .expand((s) => s.services)
        .where((s) => s.name.toLowerCase() == name.toLowerCase())
        .firstOrNull;
    final original = widget.original;
    var binding = original?.targetIdentity ?? '';
    if (original != null &&
        original.instanceName != _value('instanceName') &&
        binding.isEmpty) {
      binding = widget.deck.targets
              .where((t) => identical(t.service, original))
              .firstOrNull
              ?.identity ??
          '';
    }
    final service = Service(
      id: original?.id ??
          logical?.id ??
          (widget.template?.name.toLowerCase() == name.toLowerCase()
              ? widget.template!.id
              : ''),
      // 同一目标在另一台设备独立配置时可重建相同的实例标识。保存后冻结。
      instanceId: original?.instanceId ?? '',
      instanceName: _value('instanceName'),
      template: _deploymentType,
      targetIdentity: binding,
      name: name,
      host: _host(_value('host')),
      user: _value('user'),
      port: int.tryParse(port) ?? 0,
      root: _value('root').replaceFirst(RegExp(r'/+$'), ''),
      unit: _value('unit'),
      healthUrl: _value('healthUrl'),
      verifyVersion: _verifyVersion,
      logFile: _value('logFile'),
    );
    _errors.clear();
    final peers =
        widget.stage.services.where((s) => !identical(s, widget.original));
    final sameName =
        peers.where((s) => s.name.toLowerCase() == service.name.toLowerCase());
    final nameError = labelError(service.name, const []);
    if (nameError != null) _errors['name'] = nameError;
    if (logical != null && logical.name != name && original == null) {
      _errors['name'] = '请与已有服务名称大小写一致：${logical.name}';
    }
    if (sameName.isNotEmpty &&
        service.instanceName.isEmpty &&
        (original == null || original.instanceName.isNotEmpty)) {
      _errors['name'] = '名称已存在';
      _errors['instanceName'] = '同名服务需填写不同的实例名称';
    }
    if (service.instanceName.isNotEmpty) {
      final aliasError =
          labelError(service.instanceName, sameName.map((s) => s.instanceName));
      if (aliasError != null) _errors['instanceName'] = aliasError;
    }
    if (!_validHost(service.host)) {
      _errors['host'] = '请输入 IP 地址或域名，不含协议和端口';
    }
    if (!RegExp(r'^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,63}$').hasMatch(service.user)) {
      _errors['user'] = '请输入 SSH 用户名，不含密码';
    }
    if (!RegExp(r'^\d{1,5}$').hasMatch(port) ||
        service.port < 1 ||
        service.port > 65535) {
      _errors['port'] = '请输入 1–65535';
    }
    if (!_validPath(service.root, allowHome: true)) {
      _errors['root'] = '使用绝对路径或 ~/ 下的子目录，不能含 . 或 .. 路径段';
    }
    if (service.unit.isNotEmpty &&
        !RegExp(r'^[a-zA-Z0-9_][a-zA-Z0-9_@.:-]{0,199}$')
            .hasMatch(service.unit)) {
      _errors['unit'] = '请输入服务名称，不含空格或命令参数';
    }
    if (_verifyVersion && service.healthUrl.isEmpty) {
      _errors['healthUrl'] = '核验运行版本需要健康检查地址';
    } else if (service.healthUrl.isNotEmpty && !_validUrl(service.healthUrl)) {
      _errors['healthUrl'] = '仅接受 HTTP(S) 地址，不能含账号、参数或片段';
    }
    if (service.logFile.isNotEmpty && !_validPath(service.logFile)) {
      _errors['logFile'] = '请输入日志文件的绝对路径';
    }

    // 同主机上不同环境也不能共用部署目录或 systemd 单元，避免误覆盖和误重启。
    if (_errors.isEmpty) {
      for (final target in widget.deck.targets) {
        if (identical(target.service, widget.original)) continue;
        if (service.conflicts(target.service)) {
          _errors['root'] = '目录或服务单元与「${target.caption}」冲突';
          break;
        }
      }
    }
    if (_errors.isEmpty) {
      Navigator.of(context).pop(service);
      return;
    }
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _errors.isEmpty) return;
      final field = _keys[_errors.keys.first]?.currentContext;
      if (field != null) Scrollable.ensureVisible(field, alignment: 0.15);
    });
  }

  Widget _field(
    String field,
    String title, {
    String? hint,
    String? helper,
    TextInputType? keyboard,
    bool enabled = true,
  }) {
    return Padding(
      key: _keys[field],
      padding: const EdgeInsets.only(bottom: 16),
      child: TextField(
        key: ValueKey('service.$field'),
        controller: _inputs[field],
        enabled: enabled,
        keyboardType: keyboard,
        autocorrect: false,
        enableSuggestions: false,
        textInputAction:
            field == 'logFile' ? TextInputAction.done : TextInputAction.next,
        decoration: InputDecoration(
          labelText: title,
          hintText: hint,
          helperText: helper,
          helperMaxLines: 4,
          errorText: _errors[field],
          errorMaxLines: 4,
          border: const OutlineInputBorder(),
        ),
        onChanged: (_) {
          if (_errors.containsKey(field)) setState(() => _errors.remove(field));
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.original != null;
    final theme = Theme.of(context);
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 550),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(editing ? '编辑服务' : '添加服务',
                        style: theme.textTheme.titleLarge),
                    const SizedBox(height: 6),
                    Text(
                      widget.stage.displayName +
                          (widget.template != null && !editing
                              ? _reuseHost
                                  ? ' · 已带入连接信息，请指定本环境的独立目录。'
                                  : ' · 跨现场仅复用服务名称和类型，请指定目标主机。'
                              : ' · 连接时再提供密码或私钥。'),
                      style: theme.textTheme.bodyMedium,
                    ),
                    const SizedBox(height: 20),
                    _field('name', '服务名称', enabled: !editing, hint: '例如 API'),
                    _field('instanceName', '实例名称（可选）',
                        hint: '例如 主节点、worker-02',
                        helper: '同一环境的同名服务需要不同实例名称；名称仅用于区分主机实例。'),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 16),
                      child: DropdownButtonFormField<String>(
                        key: const ValueKey('service.template'),
                        value: _deploymentType,
                        decoration: const InputDecoration(labelText: '部署类型'),
                        items: const [
                          DropdownMenuItem(
                              value: 'static', child: Text('静态制品')),
                          DropdownMenuItem(
                              value: 'jar', child: Text('Java JAR')),
                          DropdownMenuItem(
                              value: 'quarkus', child: Text('Quarkus')),
                          DropdownMenuItem(value: 'custom', child: Text('自定义')),
                        ],
                        onChanged: (value) {
                          if (value != null) {
                            setState(() => _deploymentType = value);
                          }
                        },
                      ),
                    ),
                    if (!editing)
                      TextButton.icon(
                          onPressed: _selectHost,
                          icon: const Icon(Icons.dns_outlined, size: 18),
                          label: const Text('从远程连接选择主机')),
                    _field('host', 'SSH 主机',
                        hint: 'IP 地址或域名', keyboard: TextInputType.url),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(flex: 3, child: _field('user', '用户名')),
                        const SizedBox(width: 12),
                        Expanded(
                            flex: 2,
                            child: _field('port', '端口',
                                keyboard: TextInputType.number)),
                      ],
                    ),
                    _field('root', '部署目录',
                        hint: '~/apps/api',
                        helper: '首次发布需使用独立空目录，服务从其 current 子目录读取文件。'),
                    Text('运行与检查（可选）', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 14),
                    _field('unit', 'systemd 服务',
                        hint: 'api.service', helper: '首次绑定需已安装且未运行，发布成功后不能更换。'),
                    _field('healthUrl', '健康检查地址',
                        hint: 'http://localhost:8080/health',
                        keyboard: TextInputType.url,
                        helper: '由目标主机访问，要求返回 HTTP 2xx。'),
                    SwitchListTile(
                      key: const ValueKey('service.verifyVersion'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('核验运行版本'),
                      subtitle: const Text(
                          '服务端须在健康检查响应头 X-Release-Version 中返回与发布或回退版本完全相同的版本号。'
                          '首次核验成功后，此目标将强制核验，无法关闭。其他设备需升级客户端后才能继续管理。'),
                      value: _verifyVersion,
                      onChanged: (value) => setState(() {
                        _verifyVersion = value;
                        _errors.remove('healthUrl');
                      }),
                    ),
                    const SizedBox(height: 12),
                    _field('logFile', '日志文件',
                        hint: '/var/log/api.log',
                        helper: '留空时读取 systemd 日志，未绑定服务时显示发布历史。'),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: OverflowBar(
                alignment: MainAxisAlignment.end,
                spacing: 12,
                children: [
                  TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('取消')),
                  FilledButton(onPressed: _save, child: const Text('保存服务')),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
