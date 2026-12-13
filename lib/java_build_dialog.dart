import 'dart:io';

import 'package:flutter/material.dart';

import 'java_build.dart';
import 'java_sources.dart';

/// 入口类来自实际选择的源码。项目清单、URL 和导入包不能驱动本机构建。
class JavaBuildDialog extends StatefulWidget {
  const JavaBuildDialog(
      {super.key,
      required this.service,
      required this.sources,
      required this.toolchain});
  final String service;
  final JavaSources sources;
  final JavaToolchain toolchain;
  @override
  State<JavaBuildDialog> createState() => _JavaBuildDialogState();
}

class _JavaBuildDialogState extends State<JavaBuildDialog> {
  late JavaSources source = widget.sources;
  late List<String> names = JavaBuilder.candidates(source);
  bool _scanning = false;
  int revision = 0;
  String? mainClass;
  int release = 17;
  JavaBuilder? _active;
  String? progress, error;
  bool stopping = false;
  bool get busy => _active != null || _scanning;

  @override
  void initState() {
    super.initState();
    _suggest();
  }

  void _suggest() {
    mainClass = null;
    final main = names.where((n) => n == 'Main' || n.endsWith('.Main'));
    if (names.length == 1) {
      mainClass = names.single;
    } else if (main.length == 1) {
      mainClass = main.single;
    }
  }

  @override
  void dispose() {
    _active?.cancel();
    super.dispose();
  }

  Future<void> _rescan() async {
    if (busy) return;
    setState(() {
      _scanning = true;
      error = null;
      progress = '重新扫描源码';
    });
    try {
      final next = await JavaSources.scan(Directory(source.root));
      if (!mounted || stopping) return;
      setState(() {
        source = next;
        names = JavaBuilder.candidates(next);
        revision++;
        if (!names.contains(mainClass)) _suggest();
      });
    } on FormatException catch (e) {
      if (mounted) {
        setState(() => error = e.source == null ? e.message : '无法重新读取源码。');
      }
    } catch (_) {
      if (mounted) setState(() => error = '无法重新读取源码，请检查目录权限。');
    } finally {
      if (mounted) {
        setState(() => _scanning = false);
        if (stopping) Navigator.of(context).pop();
      }
    }
  }

  Future<void> _build() async {
    if (busy || mainClass == null) return;
    final builder = JavaBuilder();
    setState(() {
      _active = builder;
      progress = '核对源码快照';
      error = null;
    });
    JavaArtifact? result;
    try {
      result = await builder.build(
          sources: source,
          toolchain: widget.toolchain,
          mainClass: mainClass!,
          release: release,
          progress: (p) {
            if (!mounted || stopping) return;
            setState(() => progress = switch (p) {
                  JavaBuildPhase.staging => '再次核对源码并创建私有副本',
                  JavaBuildPhase.compiling => '用本机 JDK 编译 Java $release 字节码',
                  JavaBuildPhase.packaging => '构建 app.jar',
                  JavaBuildPhase.verifying => '核验入口方法、字节码与 SHA-256',
                });
          });
      if (!mounted || stopping) return;
      Navigator.of(context).pop(result);
      result = null;
    } on FormatException catch (e) {
      if (mounted) setState(() => error = e.message);
    } catch (_) {
      if (mounted) setState(() => error = '无法构建，请检查本机权限和磁盘空间。');
    } finally {
      _active = null;
      if (mounted && stopping) Navigator.of(context).pop();
      await result?.close();
    }
  }

  void _stop() {
    if (busy) {
      setState(() {
        stopping = true;
        progress = '正在停止编译并清理临时文件';
      });
      _active?.cancel();
    } else {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final detail = theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.45);
    return PopScope(
        canPop: !busy,
        child: AlertDialog(
            scrollable: true,
            title: Text('构建 JAR · ${widget.service}'),
            content: SizedBox(
                key: ValueKey(revision),
                width: 540,
                child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (revision > 0)
                        Text('源码已重新扫描，请核对新的摘要和入口后再编译。',
                            key: const ValueKey('java.updated'),
                            style: theme.textTheme.titleSmall),
                      const Text('仅支持无外部依赖的 Java 源码。请确认使用可信的本机 JDK 和源码。'),
                      const SizedBox(height: 12),
                      Text('源码根目录', style: theme.textTheme.labelLarge),
                      SelectableText(source.root, style: detail),
                      const SizedBox(height: 8),
                      Text('JDK ${widget.toolchain.major} 启动器',
                          style: theme.textTheme.labelLarge),
                      SelectableText(widget.toolchain.executable,
                          style: detail),
                      const SizedBox(height: 8),
                      Text('源码 SHA-256', style: theme.textTheme.labelLarge),
                      SelectableText(source.digest, style: detail),
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        title: Text(
                            '${source.paths.length} 个源文件 · ${source.bytes} 字节',
                            style: theme.textTheme.titleSmall),
                        children: [
                          SizedBox(
                              height: (source.paths.length * 36.0)
                                  .clamp(42.0, 168.0)
                                  .toDouble(),
                              child: ListView.builder(
                                  primary: false,
                                  itemCount: source.paths.length,
                                  itemBuilder: (context, index) => Padding(
                                      padding: const EdgeInsets.symmetric(
                                          vertical: 6),
                                      child: Text(source.paths[index],
                                          style: detail))))
                        ],
                      ),
                      const SizedBox(height: 14),
                      if (names.isEmpty)
                        Text('未找到可选入口，类名和包名合计最多 120 个字符。',
                            style: TextStyle(color: theme.colorScheme.error)),
                      DropdownButtonFormField<String>(
                          key: const ValueKey('java.main'),
                          isExpanded: true,
                          value: mainClass,
                          decoration: const InputDecoration(labelText: '入口类'),
                          hint: const Text('选择有 main 方法的类'),
                          onChanged: busy
                              ? null
                              : (name) => setState(() {
                                    mainClass = name;
                                    error = null;
                                  }),
                          items: [
                            for (final name in names)
                              DropdownMenuItem(
                                  value: name,
                                  child: Text(name,
                                      overflow: TextOverflow.ellipsis))
                          ]),
                      if (mainClass != null && mainClass!.length > 28)
                        Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(mainClass!, style: detail)),
                      const SizedBox(height: 14),
                      DropdownButtonFormField<int>(
                          key: const ValueKey('java.release'),
                          isExpanded: true,
                          value: release,
                          decoration:
                              const InputDecoration(labelText: '目标 Java 版本'),
                          onChanged: busy
                              ? null
                              : (v) => setState(() {
                                    release = v!;
                                    error = null;
                                  }),
                          items: [
                            for (final v in widget.toolchain.targets)
                              DropdownMenuItem(value: v, child: Text('Java $v'))
                          ]),
                      const SizedBox(height: 12),
                      Text(
                          '仅将编译后的类写入 app.jar。不会运行项目脚本、注解处理器或应用，也不会上传源码。目标主机需提供兼容的 Java 运行环境。',
                          style: detail),
                    ])),
            actions: [
              if (error != null)
                SizedBox(
                    width: 520,
                    child: Text(error!,
                        key: const ValueKey('java.error'),
                        style: TextStyle(color: theme.colorScheme.error))),
              if (!busy && error != null)
                TextButton(
                    key: const ValueKey('java.rescan'),
                    onPressed: _rescan,
                    child: const Text('重新扫描')),
              if (busy)
                SizedBox(
                    width: 520,
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const LinearProgressIndicator(),
                          const SizedBox(height: 8),
                          Text(progress!, style: detail)
                        ])),
              TextButton(
                  key: const ValueKey('java.cancel'),
                  onPressed: stopping ? null : _stop,
                  child: Text(busy ? '停止构建' : '取消')),
              if (!busy)
                FilledButton(
                    key: const ValueKey('java.build'),
                    onPressed: mainClass == null ? null : _build,
                    child: const Text('确认编译')),
            ]));
  }
}
