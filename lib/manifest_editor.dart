import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'bundle_copy_panel.dart';
import 'deck.dart';
import 'dialogs.dart';
import 'java_build.dart';
import 'java_build_dialog.dart';
import 'java_sources.dart';
import 'release_manifest.dart';
import 'release_revision.dart';
import 'static_site.dart';

/// 非空返回值由调用方持有，替换或清除会话时调用 bundle.close()。
Future<ReleaseBundle?> createProjectRelease(
    BuildContext context, Project project, Stage stage,
    {ReleaseRevision? revision}) {
  // 上一包的导出提示不应跟入新编辑页并遮挡底部的核对按钮。
  ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
  return Navigator.of(context).push<ReleaseBundle>(MaterialPageRoute(
      builder: (_) => _Editor(project, stage, revision),
      fullscreenDialog: true));
}

/// 仅校验、打开离线包。导入不会改写本机目标，也不会连接服务器。
Future<ReleaseBundle?> importProjectRelease(
    BuildContext context, Project project) async {
  try {
    // macOS 必须经现有原生面板获得本次打开的只读权限。
    final source = await selectArtifact(context, null);
    if (source == null || !context.mounted) return null;
    return await showDialog<ReleaseBundle>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _ImportProgress(project, File(source.path)));
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('无法选择项目包，请检查文件访问权限。')));
    }
    return null;
  }
}

String _errorText(Object error) => switch (error) {
      FormatException() => error.message,
      FileSystemException(message: '目标文件已存在') ||
      PathExistsException() =>
        '目录中已有同名项目包，请选择其他目录。',
      FileSystemException() => '无法读写制品，请检查文件是否存在、访问权限及剩余空间。',
      _ => '项目包处理失败，请检查文件后重试。',
    };

class _ImportProgress extends StatefulWidget {
  const _ImportProgress(this.project, this.file);
  final Project project;
  final File file;
  @override
  State<_ImportProgress> createState() => _ImportProgressState();
}

class _ImportProgressState extends State<_ImportProgress> {
  String? error;
  final progress = BundleCopyProgress('正在读取清单');

  @override
  void dispose() {
    progress.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _verify();
  }

  Future<void> _verify() async {
    ReleaseBundle? opened;
    try {
      opened = await ReleaseBundle.open(widget.file,
          expectedProjectId: widget.project.id,
          cancel: progress.cancelled,
          onTotal: (n) => progress.begin('正在导入项目包', n),
          onCopied: progress.update);
      if (!mounted) return;
      if (progress.stopping) {
        await opened.close();
        opened = null;
        if (mounted) Navigator.pop(context);
        return;
      }
      Navigator.pop(context, opened);
      opened = null;
    } catch (e) {
      if (!mounted) return;
      if (progress.stopping && e is FormatException && e.message == '操作已取消') {
        Navigator.pop(context);
      } else {
        setState(() => error = _errorText(e));
      }
    } finally {
      await opened?.close();
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
      canPop: error != null,
      child: AlertDialog(
        scrollable: true,
        title: Text(error == null ? '正在校验项目包' : '无法导入项目包'),
        content: error == null
            ? SizedBox(
                width: 420,
                child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('核对项目归属、清单和各制品的 SHA-256。'),
                      const SizedBox(height: 8),
                      BundleCopyPanel(progress),
                    ]))
            : Text(error!),
        actions: [
          if (error != null)
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('关闭')),
        ],
      ));
}

/// 同一逻辑服务的多个实例共用一份制品。主机、目录、认证信息不入包。
class _Draft {
  _Draft(this.template);
  final String template;
  final key = GlobalKey();
  int instances = 0;
  String version = '', note = '';
  Set<String> dependencies = {};
  List<String> allowedFrom = const [];
  Artifact? file;
  Directory? built;
  int? siteFiles;
  JavaArtifact? java;
  String get compatibility {
    final result = java;
    if (result == null) return note;
    final requirement = 'Java ${result.release} 或更高版本';
    if (note == requirement || note.startsWith('$requirement。')) return note;
    if (RegExp(r'^Java (?:8|11|17|21) 或更高版本(?:。|$)').hasMatch(note)) {
      throw FormatException('兼容说明与构建目标不一致。请确认 $requirement，并修改兼容说明中的旧版本。');
    }
    return note.isEmpty ? requirement : '$requirement。$note';
  }

  bool reused = false;
  int revision = 0;

  void restore(ReleaseRevision base, ReleaseItem item) {
    revision++;
    reused = true;
    version = item.version;
    note = item.compatibility;
    allowedFrom = item.allowedFrom;
    dependencies = item.dependsOn.toSet();
    file = Artifact(base.source.files[item.name]!.path, item.fileName,
        item.version, '', item.sha256);
  }

  void replace(Artifact value) {
    if (reused) {
      // 更换制品后默认继承新项目版本，避免把旧服务版本绑定到新字节。
      reused = false;
      version = '';
      revision++;
    }
    file = value;
  }

  Future<void> clearBuild() async {
    final compiled = java;
    java = null;
    if (compiled != null) {
      try {
        await compiled.close();
      } on FileSystemException {
        // 只清理应用本次创建的临时副本，系统可能仍占用文件。
      }
    }
    final owned = built;
    siteFiles = null;
    built = null;
    if (owned == null) return;
    try {
      await owned.delete(recursive: true);
    } on FileSystemException {
      // A locked file can outlive this session. Never remove the source directory.
    }
  }
}

class _Editor extends StatefulWidget {
  const _Editor(this.project, this.stage, this.revision);
  final ReleaseRevision? revision;
  final Project project;
  final Stage stage;
  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  final drafts = <String, _Draft>{};
  final versionKey = GlobalKey();
  final scroll = ScrollController();
  String version = '';
  String? invalidStage, error, operation;
  ReleaseManifest? manifest;
  BundleCopyProgress? _copy;

  bool get busy => operation != null;
  bool get canExport => Platform.isLinux || Platform.isWindows;

  @override
  void initState() {
    super.initState();
    final revision = widget.revision;
    if (revision != null) {
      // 与原包的顺序保持一致。目标中未出现在原包的服务不能自动加入发布范围。
      for (final item in revision.items.values) {
        drafts[item.name] = _Draft(item.template)..restore(revision, item);
      }
    }
    for (final s in widget.stage.services) {
      if (revision != null && !drafts.containsKey(s.name)) continue;
      final draft = drafts.putIfAbsent(s.name, () => _Draft(s.template));
      draft.instances++;
      if (s.template != draft.template) {
        invalidStage = '服务「${s.name}」的实例使用不同模板，请先统一模板。';
      }
    }
    if (drafts.isEmpty) invalidStage = '当前环境没有服务，请先添加服务。';
    if (drafts.length > 64) invalidStage = '每个项目包最多包含 64 个服务。';
  }

  @override
  void dispose() {
    _copy?.dispose();
    for (final draft in drafts.values) {
      unawaited(draft.clearBuild());
    }
    scroll.dispose();
    super.dispose();
  }

  Future<void> _pick(_Draft draft) async {
    if (busy) return;
    setState(() {
      operation = '正在选择制品';
      error = null;
    });
    try {
      final artifact = await selectArtifact(context, null);
      if (artifact != null && mounted) {
        await draft.clearBuild();
        draft.replace(artifact);
      }
    } catch (_) {
      error = '无法读取所选制品，请检查文件权限。';
    } finally {
      if (mounted) setState(() => operation = null);
    }
  }

  Future<void> _buildJar(String name, _Draft draft) async {
    if (busy || !canExport || draft.template != 'jar') return;
    setState(() {
      operation = '选择 Java 源码根目录';
      error = null;
    });
    JavaArtifact? built;
    try {
      final path = await FilePicker.platform
          .getDirectoryPath(dialogTitle: '选择只含 .java 的源码目录，例如 src/main/java');
      if (path == null || !mounted) return;
      setState(() => operation = '检查 JDK 和源码目录');
      final tool = await JavaToolchain.locate();
      final snapshot = await JavaSources.scan(Directory(path));
      if (!mounted) return;
      setState(() => operation = null);
      built = await showDialog<JavaArtifact>(
          context: context,
          barrierDismissible: false,
          builder: (_) => JavaBuildDialog(
              service: name, sources: snapshot, toolchain: tool));
      if (!mounted || built == null) return;
      setState(() => operation = '保存已核验的 JAR');
      await draft.clearBuild();
      if (!mounted) return;
      draft.replace(Artifact(built.file.path, 'app.jar', '', '', built.sha256));
      draft.java = built;
      built = null;
    } catch (e) {
      error = e is FormatException ? e.message : '构建失败，请检查 JDK、源码和本机临时目录权限。';
    } finally {
      try {
        await built?.close();
      } on FileSystemException {
        error = '临时制品清理失败，请检查本机磁盘权限。';
      }
      if (mounted) setState(() => operation = null);
    }
  }

  Future<void> _buildSite(String name, _Draft draft) async {
    if (busy || !canExport || draft.template != 'static') return;
    setState(() {
      operation = '选择已构建的静态网站目录';
      error = null;
    });
    Directory? workspace;
    try {
      final path = await FilePicker.platform
          .getDirectoryPath(dialogTitle: '选择只含公开网站文件的输出目录，例如 dist');
      if (path == null || !mounted) return;
      setState(() => operation = '正在检查目录并核对文件内容');
      final preview = await StaticSite.scan(Directory(path));
      if (!mounted) return;
      setState(() => operation = null);
      final approved = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
                  scrollable: true,
                  title: Text('为「$name」构建静态 ZIP'),
                  content: SizedBox(
                      width: 520,
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(path,
                                style: Theme.of(ctx).textTheme.bodySmall),
                            const SizedBox(height: 10),
                            Text(
                                '${preview.paths.length} 个文件 · ${preview.bytes} 字节'),
                            const SizedBox(height: 8),
                            const Text(
                                '下列文件将全部打包，保留相对路径。请核对没有密钥、内部配置或源码。这里只生成本机副本，不执行脚本或上传。'),
                            const SizedBox(height: 8),
                            SizedBox(
                                height: (preview.paths.length * 38.0)
                                    .clamp(64.0, 240.0)
                                    .toDouble(),
                                child: ListView.builder(
                                    primary: false,
                                    itemCount: preview.paths.length,
                                    itemBuilder: (_, i) => Padding(
                                        padding: const EdgeInsets.symmetric(
                                            vertical: 5),
                                        child: Text(preview.paths[i])))),
                          ])),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('取消')),
                    FilledButton(
                        key: const ValueKey('manifest.buildConfirm'),
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('确认打包'))
                  ]));
      if (approved != true || !mounted) return;
      setState(() => operation = '正在构建并复核静态制品');
      workspace = await StaticSite.createWorkspace();
      final file = await preview.build(workspace);
      if (!mounted) return;
      await draft.clearBuild();
      if (!mounted) return;
      draft.replace(Artifact(file.path, 'site.zip', '', ''));
      draft.built = workspace;
      draft.siteFiles = preview.paths.length;
      workspace = null;
    } catch (e) {
      error = e is FormatException ? e.message : '静态制品构建失败。请检查源文件、权限与临时空间。';
    } finally {
      if (workspace != null) {
        try {
          await workspace.delete(recursive: true);
        } on FileSystemException {
          error = '暂存目录清理失败，请检查本机临时文件。';
        }
      }
      if (mounted) setState(() => operation = null);
    }
  }

  Future<void> _restore(_Draft draft, ReleaseItem item) async {
    if (busy || widget.revision == null) return;
    setState(() => operation = '正在恢复原包中的服务');
    await draft.clearBuild();
    if (!mounted) return;
    setState(() {
      draft.restore(widget.revision!, item);
      operation = error = null;
    });
  }

  Future<void> _editAllowedFrom(String name, _Draft draft) async {
    var input = draft.allowedFrom.join(', ');
    String? issue;
    final result = await showDialog<List<String>>(
        context: context,
        builder: (ctx) => StatefulBuilder(builder: (ctx, update) {
              void confirm() {
                try {
                  final versions = ReleaseItem.parseAllowedFrom(input);
                  Navigator.pop(ctx, versions);
                } on FormatException catch (e) {
                  update(() => issue = e.message);
                }
              }

              return AlertDialog(
                  scrollable: true,
                  title: Text('「$name」的升级起点'),
                  content: SizedBox(
                      width: 420,
                      child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('允许升级的当前版本'),
                            const SizedBox(height: 8),
                            TextFormField(
                              key: ValueKey('manifest.allowedFrom.$name'),
                              autofocus: true,
                              initialValue: input,
                              enableSuggestions: false,
                              autocorrect: false,
                              maxLines: 3,
                              minLines: 1,
                              textInputAction: TextInputAction.done,
                              decoration: InputDecoration(
                                  hintText: '例如 v1.0, v1.1',
                                  errorText: issue,
                                  errorMaxLines: 4,
                                  border: const OutlineInputBorder(),
                                  isDense: true),
                              onChanged: (v) {
                                input = v;
                                if (issue != null) update(() => issue = null);
                              },
                              onFieldSubmitted: (_) => confirm(),
                            ),
                            const SizedBox(height: 10),
                            Text(
                                '留空不限。最多 16 个版本，用中文或英文逗号分隔。'
                                '设置后按实例精确匹配，区分大小写，不允许首次部署。'
                                '已核实为同版本、同制品的实例可跳过。',
                                style: Theme.of(ctx).textTheme.bodySmall),
                          ])),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('取消')),
                    FilledButton(
                        key: const ValueKey('manifest.limitConfirm'),
                        onPressed: confirm,
                        child: const Text('确定')),
                  ]);
            }));
    if (mounted && result != null) {
      setState(() => draft.allowedFrom = result);
    }
  }

  Future<void> _dependencies(String name, _Draft draft) async {
    final selected = {...draft.dependencies};
    final result = await showDialog<Set<String>>(
        context: context,
        builder: (ctx) => StatefulBuilder(
            builder: (ctx, update) => AlertDialog(
                  scrollable: true,
                  title: Text('「$name」的前置服务'),
                  content: SizedBox(
                      width: 390,
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        const Text('选中的服务排在当前服务之前。不要让服务互相依赖。'),
                        for (final other in drafts.keys.where((s) => s != name))
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(other),
                            value: selected.contains(other),
                            onChanged: (v) => update(() {
                              if (v == true) {
                                selected.add(other);
                              } else {
                                selected.remove(other);
                              }
                            }),
                          ),
                      ])),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('取消')),
                    FilledButton(
                        onPressed: () => Navigator.pop(ctx, selected),
                        child: const Text('确定')),
                  ],
                )));
    if (mounted && result != null) setState(() => draft.dependencies = result);
  }

  void _invalid(String reason, GlobalKey key) {
    setState(() => error = reason);
    final field = key.currentContext;
    if (field != null) Scrollable.ensureVisible(field, alignment: .1);
  }

  Future<void> _check() async {
    if (busy) return;
    final invalid = versionError(version);
    if (invalid != null) return _invalid('项目版本$invalid', versionKey);
    final base = widget.revision;
    if (base?.source.manifest.version == version) {
      return _invalid('请填写与原包不同的新项目版本。', versionKey);
    }
    for (final MapEntry(key: name, value: draft) in drafts.entries) {
      if (draft.file == null) return _invalid('请为「$name」选择制品。', draft.key);
      if (draft.version.isNotEmpty && versionError(draft.version) != null) {
        return _invalid('「$name」的服务版本格式有误。', draft.key);
      }
    }
    FocusScope.of(context).unfocus();
    setState(() => error = null);
    try {
      final items = <ReleaseItem>[];
      for (final MapEntry(key: name, value: draft) in drafts.entries) {
        setState(() => operation =
            '正在计算 SHA-256  ${items.length + 1}/${drafts.length}  $name');
        late final String compatibility;
        try {
          compatibility = draft.compatibility;
        } on FormatException catch (e) {
          return _invalid(e.message, draft.key);
        }
        final item = await ReleaseItem.fromFile(
            name,
            draft.version.isEmpty ? version : draft.version,
            File(draft.file!.path),
            dependsOn: draft.dependencies.toList(),
            compatibility: compatibility,
            allowedFrom: draft.allowedFrom,
            template: draft.template);
        if (!mounted) return;
        // 临时编译结果也不能在确认后被替换成另一份同名文件。
        if (draft.java != null && item.sha256 != draft.java!.sha256) {
          return _invalid('本机编译的 JAR 已改变，请重新构建。', draft.key);
        }
        try {
          base?.check(item, reuse: draft.reused);
        } on FormatException catch (e) {
          _invalid(e.message, draft.key);
          return;
        }
        items.add(item);
      }
      if (base != null &&
          items.every((item) =>
              ReleaseRevision.unchanged(base.items[item.name]!, item))) {
        return _invalid('没有服务变化。跨环境发布可直接切换目标，沿用原项目包。', versionKey);
      }
      manifest = ReleaseManifest(
          project: widget.project.name,
          projectId: widget.project.id,
          version: version,
          items: items);
      scroll.jumpTo(0);
    } catch (e) {
      error = _errorText(e);
    } finally {
      if (mounted) setState(() => operation = null);
    }
  }

  Future<void> _open({required bool export}) async {
    if (busy || manifest == null || (export && !canExport)) return;
    final plan = manifest!;
    final files = {
      for (final entry in drafts.entries)
        entry.key: File(entry.value.file!.path)
    };
    ReleaseBundle? bundle;
    var exported = false;
    final copy =
        BundleCopyProgress(export ? '正在导出项目包' : '正在准备会话制品', plan.payloadBytes);
    setState(() {
      error = null;
      operation = export ? '选择保存目录' : '正在校验并准备会话制品';
      if (!export) _copy = copy;
    });
    try {
      if (export) {
        final folder = await FilePicker.platform
            .getDirectoryPath(dialogTitle: '选择项目包保存目录');
        if (!mounted || folder == null || folder.isEmpty) return;
        final output = File.fromUri(Directory(folder).absolute.uri.resolve(
            'ReleaseDeck-${plan.projectId.substring(0, 8)}-${plan.version}.rdbundle'));
        setState(() => _copy = copy);
        await ReleaseBundle.write(output, plan, files,
            cancel: copy.cancelled, onCopied: copy.update);
        exported = true;
        if (!mounted) return;
        copy.begin('已导出，正在打开项目包', plan.payloadBytes);
        bundle = await ReleaseBundle.open(output,
            cancel: copy.cancelled,
            onCopied: copy.update,
            expectedManifestDigest: plan.digest);
        if (bundle.manifest.digest != plan.digest) {
          throw const FormatException('导出的项目包已变化，请检查保存目录。');
        }
        if (!mounted) return;
        if (copy.stopping) throw const FormatException('操作已取消');
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('已导出  ${output.path}')));
      } else {
        // 不依赖外部目录写权限，也不继续引用文件选择器的临时路径。
        bundle = await ReleaseBundle.fromFiles(plan, files,
            cancel: copy.cancelled, onCopied: copy.update);
      }
      if (!mounted) return;
      if (copy.stopping) throw const FormatException('操作已取消');
      Navigator.pop(context, bundle);
      bundle = null;
    } catch (e) {
      error = exported &&
              copy.stopping &&
              e is FormatException &&
              e.message == '操作已取消'
          ? '已导出项目包，已取消打开。已保存的文件未删除。'
          : _errorText(e);
    } finally {
      if (mounted) {
        setState(() {
          operation = null;
          _copy = null;
        });
        copy.dispose();
      } else if (_copy != copy) {
        copy.dispose();
      }
      await bundle?.close();
    }
  }

  String _template(String type) => switch (type) {
        'jar' => 'JAR · 依赖主机已有的 systemd 单元',
        'quarkus' => 'Quarkus · 运行环境须预先配置',
        'custom' => '自定义制品 · 不执行自定义命令',
        _ => '静态文件',
      };

  Widget _service(String name, _Draft draft, bool narrow) {
    final files = draft.file;
    final original = widget.revision?.items[name];
    final select = OutlinedButton.icon(
        key: ValueKey('manifest.pick.$name'),
        onPressed: busy ? null : () => _pick(draft),
        icon: const Icon(Icons.file_open_outlined, size: 18),
        label: Text(files == null ? '选择制品' : '更换制品'));
    final field = TextFormField(
      key: ValueKey('manifest.version.$name'),
      enabled: !busy,
      initialValue: draft.version,
      readOnly: draft.reused,
      decoration: const InputDecoration(
          labelText: '服务版本', hintText: '留空沿用项目版本', isDense: true),
      onChanged: (v) => draft.version = v.trim(),
    );
    final note = TextFormField(
      key: ValueKey('manifest.note.$name'),
      enabled: !busy,
      initialValue: draft.note,
      decoration: const InputDecoration(
          labelText: '兼容说明（可选）', hintText: '例如  要求数据库已升级至 3.2', isDense: true),
      onChanged: (v) => draft.note = v.trim(),
    );
    return Padding(
        key: draft.key,
        padding: const EdgeInsets.symmetric(vertical: 16),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Wrap(
              alignment: WrapAlignment.spaceBetween,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(name,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  Text(
                      '${draft.instances} 个实例   ·   ${_template(draft.template)}',
                      style: secondary),
                ]),
                Wrap(spacing: 6, runSpacing: 6, children: [
                  select,
                  if (draft.template == 'jar' && canExport)
                    OutlinedButton.icon(
                        key: ValueKey('manifest.java.$name'),
                        onPressed: busy ? null : () => _buildJar(name, draft),
                        icon: const Icon(Icons.code_outlined, size: 18),
                        label: const Text('从源码构建 JAR')),
                  if (draft.template == 'static' && canExport)
                    OutlinedButton.icon(
                        key: ValueKey('manifest.build.$name'),
                        onPressed: busy ? null : () => _buildSite(name, draft),
                        icon: const Icon(Icons.folder_zip_outlined, size: 18),
                        label: const Text('从目录打包')),
                  if (original != null &&
                      (!draft.reused ||
                          !ReleaseRevision.sameAllowedFrom(
                              original.allowedFrom, draft.allowedFrom)))
                    TextButton(
                        key: ValueKey('manifest.restore.$name'),
                        onPressed:
                            busy ? null : () => _restore(draft, original),
                        child: const Text('恢复原服务配置')),
                ]),
              ]),
          if (files != null) ...[
            const SizedBox(height: 8),
            if (draft.java case final jar?) ...[
              Text('Java ${jar.release} · ${jar.mainClass} · ${jar.classes} 个类',
                  key: ValueKey('manifest.compiled.$name'),
                  style: Theme.of(context).textTheme.titleSmall),
              Text(
                  '构建完成 · SHA-256 ${jar.sha256.substring(0, 16)}…   源码变更后需重新构建',
                  style: secondary),
            ],
            if (original != null)
              Text(
                  draft.reused
                      ? '沿用 ${original.version}  ·  SHA-256  ${original.sha256.substring(0, 16)}…'
                      : '原服务版本 ${original.version}  ·  请确认新版本与兼容性',
                  style: secondary),
            Text(
                draft.siteFiles == null
                    ? files.name
                    : '${files.name}  ·  已打包 ${draft.siteFiles} 个文件，重新打包可纳入后续改动',
                style: TextStyle(color: Theme.of(context).colorScheme.primary)),
          ],
          const SizedBox(height: 16),
          KeyedSubtree(
              key: ValueKey(draft.revision),
              child: narrow
                  ? Column(children: [field, const SizedBox(height: 14), note])
                  : Row(children: [
                      Expanded(flex: 2, child: field),
                      const SizedBox(width: 14),
                      Expanded(flex: 3, child: note)
                    ])),
          Wrap(spacing: 8, children: [
            if (drafts.length > 1)
              TextButton.icon(
                key: ValueKey('manifest.dependencies.$name'),
                icon: const Icon(Icons.account_tree_outlined, size: 17),
                onPressed: busy ? null : () => _dependencies(name, draft),
                label: Text(draft.dependencies.isEmpty
                    ? '选择前置服务'
                    : '前置服务  ${draft.dependencies.join('、')}'),
              ),
            TextButton.icon(
                key: ValueKey('manifest.limit.$name'),
                icon: const Icon(Icons.rule_outlined, size: 17),
                onPressed: busy ? null : () => _editAllowedFrom(name, draft),
                label: Text(draft.allowedFrom.isEmpty ? '限制升级起点' : '编辑升级起点')),
          ]),
          if (draft.allowedFrom.isNotEmpty)
            Text('仅允许从 ${draft.allowedFrom.join('、')} 升级', style: secondary)
          else if (original != null && original.allowedFrom.isNotEmpty)
            Text('已解除原包的升级起点限制。', style: secondary),
        ]));
  }

  TextStyle get secondary => TextStyle(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      fontSize: 13,
      height: 1.55);

  Widget _edit(bool narrow) {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (widget.revision case final base?) ...[
        Text('基于 ${base.source.manifest.version} 创建新版本',
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 6),
        Text(
            '只需更换有变动的制品。未更换的服务将保留版本并复核原摘要。可单独调整依赖、升级起点和兼容说明。打开新包会关闭原包的会话副本。若需保留，请先保存到版本库。',
            style: secondary),
        if (widget.stage.services.any((s) => !base.items.containsKey(s.name)))
          Text('本次仅包含原包中的服务。若需加入其他服务，请另行创建项目包。', style: secondary),
        const SizedBox(height: 8),
      ],
      Text('同名实例共用一份制品。说明会随包传递，请勿填写连接地址、路径或凭据。', style: secondary),
      const SizedBox(height: 18),
      Align(
          key: versionKey,
          alignment: Alignment.centerLeft,
          child: SizedBox(
              width: 330,
              child: TextFormField(
                key: const ValueKey('manifest.version'),
                enabled: !busy,
                initialValue: version,
                decoration: const InputDecoration(
                    labelText: '项目版本', hintText: '例如  v2.8.4'),
                onChanged: (value) => version = value.trim(),
              ))),
      const SizedBox(height: 16),
      for (final entry in drafts.entries) ...[
        const Divider(height: 1),
        _service(entry.key, entry.value, narrow),
      ],
    ]);
  }

  Widget _review(ReleaseManifest plan) {
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text('项目版本  ${plan.version}',
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
      const SizedBox(height: 8),
      if (widget.revision case final base?) ...[
        Text(
            '原包  ${base.source.manifest.version}  ·  原 SHA-256  ${base.source.manifest.digest}',
            style: secondary),
        const SizedBox(height: 6),
        Text(
            '更换制品 ${plan.items.where((i) => !ReleaseRevision.sameFile(base.items[i.name]!, i)).length} 件，共 ${plan.items.length} 个服务。是否跳过部署，以目标预检为准。'),
        const SizedBox(height: 8),
      ],
      Text('已按依赖关系排序。跨设备时请通过可信渠道核对清单摘要。', style: secondary),
      const SizedBox(height: 6),
      SelectableText('SHA-256  ${plan.digest}', style: secondary),
      for (final (index, item) in plan.ordered.indexed) ...[
        const Divider(height: 30),
        Text('${index + 1}.  ${item.name}   ·   ${item.version}',
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
        const SizedBox(height: 6),
        if (widget.revision case final base?)
          Text(ReleaseRevision.changes(base.items[item.name]!, item),
              key: ValueKey('manifest.diff.${item.name}'),
              style: TextStyle(color: Theme.of(context).colorScheme.primary)),
        Text('${item.fileName}   ·   ${_template(item.template)}',
            style: secondary),
        if (item.dependsOn.isNotEmpty)
          Text('前置服务  ${item.dependsOn.join('、')}', style: secondary),
        if (item.allowedFrom.isNotEmpty)
          Text('仅允许从 ${item.allowedFrom.join('、')} 升级。'
              '按实例精确匹配，区分大小写，不允许首次部署。'),
        if (widget.revision?.items[item.name] case final old?)
          if (old.allowedFrom.isNotEmpty &&
              !ReleaseRevision.sameAllowedFrom(
                  old.allowedFrom, item.allowedFrom))
            Text(
                '原包仅允许从 ${old.allowedFrom.join('、')} 升级'
                '${item.allowedFrom.isEmpty ? '，本包不限当前版本' : ''}。',
                style: secondary),
        if (item.compatibility.isNotEmpty)
          Text('兼容说明  ${item.compatibility}', style: secondary),
        SelectableText('SHA-256  ${item.sha256}', style: secondary),
      ],
      const Divider(height: 30),
      Text(
          canExport
              ? '本次使用会保存临时副本。跨设备使用请导出 .rdbundle 文件，再在另一设备的同一项目中导入。'
              : '本次使用会保存临时副本。此平台不提供指定目录导出，可导入其他设备生成的 .rdbundle 文件。',
          style: secondary),
    ]);
  }

  Widget _actions() => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (error != null)
              Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Semantics(
                      liveRegion: true,
                      child: Text(error!,
                          key: const ValueKey('manifest.error'),
                          style: TextStyle(
                              color: Theme.of(context).colorScheme.error)))),
            if (_copy != null)
              BundleCopyPanel(_copy!)
            else if (busy) ...[
              Text(operation!, maxLines: 2, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 8),
              const LinearProgressIndicator(minHeight: 3),
            ] else
              Wrap(
                  spacing: 10,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  alignment: WrapAlignment.end,
                  children: [
                    if (manifest == null) ...[
                      TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('取消')),
                      FilledButton(
                          key: const ValueKey('manifest.check'),
                          onPressed: _check,
                          child: const Text('校验清单')),
                    ] else ...[
                      TextButton(
                          onPressed: () {
                            setState(() {
                              manifest = null;
                              error = null;
                            });
                            scroll.jumpTo(0);
                          },
                          child: const Text('修改清单')),
                      if (canExport)
                        OutlinedButton(
                            key: const ValueKey('manifest.export'),
                            onPressed: () => _open(export: true),
                            child: const Text('导出并打开')),
                      FilledButton(
                          key: const ValueKey('manifest.use'),
                          onPressed: () => _open(export: false),
                          child: const Text('本次使用')),
                    ],
                  ]),
          ]);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
        canPop: !busy,
        child: Scaffold(
          appBar: AppBar(
              title: Text(manifest != null
                  ? '核对项目包'
                  : widget.revision == null
                      ? '创建项目包'
                      : '基于原包更新')),
          body: SafeArea(
              child: Center(
                  child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: LayoutBuilder(builder: (context, box) {
              final narrow = box.maxWidth < 630 ||
                  MediaQuery.textScalerOf(context).scale(16) > 20;
              final sticky = box.maxHeight > 450 &&
                  MediaQuery.textScalerOf(context).scale(16) < 26;
              final inset = narrow ? 14.0 : 24.0;
              final footer = Padding(
                  padding:
                      EdgeInsets.symmetric(vertical: 14, horizontal: inset),
                  child: _actions());
              return Column(children: [
                Expanded(
                    child: SingleChildScrollView(
                  controller: scroll,
                  padding: EdgeInsets.all(inset),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                            '${widget.project.name}  /  ${widget.stage.displayName}   ·   ${drafts.length} 个服务',
                            style: const TextStyle(
                                fontSize: 18, fontWeight: FontWeight.w600)),
                        const SizedBox(height: 14),
                        if (invalidStage != null)
                          Text(invalidStage!)
                        else ...[
                          Material(
                              color: theme.colorScheme.surface,
                              borderRadius: BorderRadius.circular(8),
                              child: Padding(
                                  padding: EdgeInsets.all(inset),
                                  child: manifest == null
                                      ? _edit(narrow)
                                      : _review(manifest!))),
                          if (!sticky) footer,
                        ],
                      ]),
                )),
                if (sticky && invalidStage == null) footer,
              ]);
            }),
          ))),
        ));
  }
}
