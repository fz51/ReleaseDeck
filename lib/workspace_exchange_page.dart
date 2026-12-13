import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'deck.dart';
import 'dialogs.dart';
import 'workspace_exchange.dart';

/// 仅成功新增后返回 true，调用方随后重新读取 Deck。
class WorkspaceExchangePage extends StatefulWidget {
  final DeckStore store;
  const WorkspaceExchangePage({super.key, required this.store});

  @override
  State<WorkspaceExchangePage> createState() => _WorkspaceExchangePageState();
}

class _WorkspaceExchangePageState extends State<WorkspaceExchangePage> {
  final _source = TextEditingController();
  List<Project> _projects = const [];
  int _selected = 0;
  bool _importing = false, _transfer = false, _busy = false;
  WorkspaceExchange? _preview;
  String? _error, _notice;

  @override
  void initState() {
    super.initState();
    try {
      _projects = widget.store.load().projects;
      _importing = _projects.isEmpty;
    } catch (_) {
      _error = '无法读取本机项目，请先检查设备存储。';
    }
  }

  @override
  void dispose() {
    _source.dispose();
    super.dispose();
  }

  void _reset() {
    _notice = _error = null;
    _preview = null;
  }

  Future<void> _run(Future<void> Function() task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = _notice = null;
    });
    try {
      await task();
    } on FormatException catch (e) {
      _error = e.message;
    } on PathExistsException {
      _error = '文件已存在，请使用其他名称。';
    } catch (_) {
      _error = '操作未完成，请检查文件、权限和设备存储后重试。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _generate() => _run(() async {
        _preview = null;
        final selection =
            _selected == _projects.length ? _projects : [_projects[_selected]];
        _preview =
            WorkspaceExchange.export(selection, includeConnections: _transfer);
      });

  Future<void> _copy(WorkspaceExchange value) => _run(() async {
        await Clipboard.setData(ClipboardData(text: value.text));
        _notice = '已复制清单，请仅通过可信渠道传递。';
      });

  Future<void> _save(WorkspaceExchange value) => _run(() async {
        final mode = value.includeConnections ? 'transfer' : 'review';
        final path = await FilePicker.platform.saveFile(
            dialogTitle: '保存项目配置清单', fileName: 'ReleaseDeck-$mode.json');
        if (!mounted || path == null || path.isEmpty) return;
        final output = File(path);
        await output.create(exclusive: true);
        try {
          await output.writeAsString(value.text, flush: true);
        } catch (_) {
          await output.delete();
          rethrow;
        }
        _notice = '清单已保存，请另行传递核对码。';
      });

  Future<void> _choose() => _run(() async {
        final result = await FilePicker.platform
            .pickFiles(dialogTitle: '选择项目配置清单', withData: false);
        if (!mounted || result == null) return;
        _preview = null;
        final path = result.files.single.path;
        if (path == null) throw const FormatException('无法读取该文件，请改用粘贴清单。');
        final data = await WorkspaceExchange.read(File(path));
        if (!mounted) return;
        _source.text = data;
        _preview = WorkspaceExchange.preview(data, widget.store);
      });

  Future<void> _inspect() => _run(() async {
        _preview = null;
        _preview = WorkspaceExchange.preview(_source.text, widget.store);
      });

  Future<void> _apply(WorkspaceExchange value) async {
    if (_busy) return;
    final confirmed = await confirm(
        context,
        '确认新增项目？',
        '请通过另一条可信渠道与发送方核对校验码 ${value.code}，确认主机、账户和目录无误。本次仅新增 ${value.projects.length} 个项目，不会登录服务器。首次连接仍须核对主机指纹。',
        '已核对，确认新增');
    if (!mounted) return;
    if (!confirmed) return;
    if (!identical(_preview, value) ||
        ModalRoute.of(context)?.isCurrent != true) return;
    await _run(() async {
      await value.apply(widget.store);
      if (mounted) Navigator.pop(context, true);
    });
  }

  List<Widget> _exportForm() {
    if (_projects.isEmpty) return [const Text('本机还没有可导出的项目。')];
    return [
      DropdownButtonFormField<int>(
        isExpanded: true,
        value: _selected,
        decoration: const InputDecoration(labelText: '导出范围'),
        items: [
          for (var i = 0; i < _projects.length; i++)
            DropdownMenuItem(
                value: i,
                child:
                    Text(_projects[i].name, overflow: TextOverflow.ellipsis)),
          if (_projects.length > 1)
            DropdownMenuItem(
                value: _projects.length, child: const Text('全部项目')),
        ],
        onChanged: _busy
            ? null
            : (v) => setState(() {
                  _reset();
                  _selected = v ?? 0;
                }),
      ),
      SwitchListTile.adaptive(
        contentPadding: EdgeInsets.zero,
        title: const Text('包含迁移所需的连接配置'),
        subtitle: Text(_transfer
            ? '明文包含主机、端口、用户名、部署目录、服务单元和健康检查地址。请保护文件及剪贴板记录，用完及时清理。'
            : '默认仅供审阅，保留项目、现场、服务名称和标识，隐藏连接配置。跨设备导入需开启此项。'),
        value: _transfer,
        onChanged: _busy
            ? null
            : (v) => setState(() {
                  _reset();
                  _transfer = v;
                }),
      ),
      FilledButton(
          onPressed: _busy ? null : _generate,
          child: Text(_transfer ? '生成迁移清单' : '生成脱敏清单')),
    ];
  }

  List<Widget> _importForm() => [
        const Text('仅导入可信设备生成的迁移清单。先预览并与发送方核对，再新增项目。不会覆盖已有项目或复用已有主机信任。'),
        const SizedBox(height: 12),
        TextField(
          key: const ValueKey('workspace.source'),
          controller: _source,
          enabled: !_busy,
          minLines: 3,
          maxLines: 5,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
              labelText: '粘贴迁移清单', border: OutlineInputBorder()),
          onChanged: (_) => setState(_reset),
        ),
        const SizedBox(height: 12),
        Wrap(spacing: 12, runSpacing: 8, children: [
          OutlinedButton(
              onPressed: _busy ? null : _choose, child: const Text('选择文件')),
          FilledButton(
              onPressed: _busy ? null : _inspect, child: const Text('预览导入')),
        ]),
      ];

  List<Widget> _summary(WorkspaceExchange value) {
    final stages = value.projects.expand((p) => p.stages);
    final count = stages.expand((s) => s.services).length;
    return [
      const Divider(height: 32),
      Text('${value.projects.length} 个项目 · ${stages.length} 个环境 · $count 个实例',
          style: Theme.of(context).textTheme.titleMedium),
      if (value.includeConnections) ...[
        const SizedBox(height: 10),
        SelectableText('校验码  ${value.code}',
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const Text('通过另一渠道核对校验码。文件内摘要只能检查完整性，无法证明发送方身份。'),
      ],
      if (_importing)
        for (final project in value.projects)
          Card(
              margin: const EdgeInsets.only(top: 12),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(project.name,
                          style: Theme.of(context).textTheme.titleMedium),
                      for (final stage in project.stages) ...[
                        const SizedBox(height: 12),
                        Text(
                            [
                              stage.name,
                              if (stage.site.isNotEmpty) stage.site,
                              stage.protected ? '操作保护已开启' : '未开启操作保护'
                            ].join(' · '),
                            style:
                                const TextStyle(fontWeight: FontWeight.bold)),
                        for (final s in stage.services)
                          Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: SelectableText([
                                '${s.displayName} · ${s.template}',
                                s.endpoint,
                                s.root,
                                if (s.unit.isNotEmpty) s.unit,
                                if (s.healthUrl.isNotEmpty) s.healthUrl,
                                if (s.verifyVersion) '核对业务版本',
                                '目录绑定  ${s.targetIdentity.substring(0, 16)}…',
                              ].join('\n'))),
                      ],
                    ]),
              )),
      ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: const Text('查看完整清单'),
        children: [
          ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 300),
              child: SingleChildScrollView(
                  child: SelectableText(value.text,
                      style: const TextStyle(
                          fontFamily: 'monospace', fontSize: 13))))
        ],
      ),
      const SizedBox(height: 12),
      if (_importing)
        FilledButton(
            onPressed: _busy ? null : () => _apply(value),
            child: const Text('核对并新增'))
      else
        Wrap(spacing: 12, runSpacing: 8, children: [
          FilledButton(
              onPressed: _busy ? null : () => _copy(value),
              child: const Text('复制清单')),
          if (Platform.isWindows || Platform.isLinux)
            OutlinedButton(
                onPressed: _busy ? null : () => _save(value),
                child: const Text('另存为文件')),
        ]),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return PopScope(
        canPop: !_busy,
        child: Scaffold(
          appBar: AppBar(title: const Text('项目配置迁移')),
          body: SafeArea(
              child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SegmentedButton<bool>(
                              segments: const [
                                ButtonSegment(value: false, label: Text('导出')),
                                ButtonSegment(value: true, label: Text('导入'))
                              ],
                              selected: {_importing},
                              onSelectionChanged: _busy
                                  ? null
                                  : (v) => setState(() {
                                        _reset();
                                        _importing = v.single;
                                        _transfer = false;
                                        _source.clear();
                                      }),
                            ),
                            const SizedBox(height: 20),
                            const Text(
                                '清单不含密码、私钥、主机指纹、制品、会话、回执或日志。日志路径需在本机单独设置。'),
                            const SizedBox(height: 20),
                            ...(_importing ? _importForm() : _exportForm()),
                            if (_busy) const LinearProgressIndicator(),
                            if (_preview != null) ..._summary(_preview!),
                            if (_error != null || _notice != null)
                              Padding(
                                  padding: const EdgeInsets.only(top: 12),
                                  child: Semantics(
                                      liveRegion: true,
                                      child: Text(_error ?? _notice!,
                                          style: TextStyle(
                                              color: _error != null
                                                  ? scheme.error
                                                  : scheme.primary)))),
                          ]),
                    ),
                  ))),
        ));
  }
}
