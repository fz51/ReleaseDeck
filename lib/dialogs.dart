import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'core_engine.dart';
import 'deck.dart';
import 'deployment_upload.dart';
import 'direct_transfer.dart' show directMaxFiles, TransferFailure;
import 'transport_failure.dart';

// 直传多选与单个制品/私钥选择严格分离。替换一件时拒绝任何多值结果。
Future<List<String>> pickMacTransferFiles({required bool single}) async {
  const channel = MethodChannel('dev.releasedeck.app/files');
  final paths =
      await channel.invokeListMethod<String>('pickTransferFiles', !single);
  if (paths == null || paths.isEmpty) return const [];
  if ((single && paths.length != 1) ||
      paths.length > directMaxFiles ||
      paths.any((path) =>
          path.isEmpty || !path.startsWith('/') || path.contains('\x00'))) {
    throw const TransferFailure('选择结果无效或超出数量限制，请重新选择。');
  }
  return paths;
}

Future<bool> confirm(
        BuildContext context, String title, String body, String action) async =>
    await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
                scrollable: true,
                title: Text(title),
                content: Text(body),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(action))
                ])) ??
    false;

/// 新项目总有四个起始环境，额外的演示、验收、区域环境由用户命名。
Future<Stage?> nameDialog(BuildContext context, Iterable<String> names,
    {bool project = false}) {
  final form = GlobalKey<FormState>();
  var name = '';
  var guarded = false;
  final noun = project ? '项目' : '环境';
  return showDialog<Stage>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, update) {
            void save() {
              if (form.currentState!.validate()) {
                Navigator.pop(ctx, Stage(name.trim(), protected: guarded));
              }
            }

            return AlertDialog(
                scrollable: true,
                title: Text('新建$noun'),
                content: SizedBox(
                    width: 380,
                    child: Form(
                        key: form,
                        child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              TextFormField(
                                  autofocus: true,
                                  decoration: InputDecoration(
                                      labelText: '$noun名称',
                                      hintText:
                                          project ? '例如  订单中心' : '例如  客户验收'),
                                  onFieldSubmitted: (_) => save(),
                                  onChanged: (s) => update(() => name = s),
                                  validator: (s) => labelError(s ?? '', names)),
                              const SizedBox(height: 16),
                              if (project)
                                const Text('自动创建开发、测试、灰度和生产环境。灰度和生产默认开启操作保护。')
                              else
                                SwitchListTile(
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('操作保护'),
                                    subtitle: Text(
                                        Stage.requiresProtection(name)
                                            ? '灰度和生产必须输入环境名确认发布和回退'
                                            : '发布和回退前需输入环境名'),
                                    value: guarded ||
                                        Stage.requiresProtection(name),
                                    onChanged: Stage.requiresProtection(name)
                                        ? null
                                        : (v) => update(() => guarded = v))
                            ]))),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消')),
                  FilledButton(onPressed: save, child: const Text('创建'))
                ]);
          }));
}

class Artifact {
  final String path, name, version, stage;
  final String? digest;
  const Artifact(this.path, this.name, this.version, this.stage, [this.digest]);
}

Future<Artifact?> selectArtifact(
    BuildContext context, Artifact? reusable) async {
  if (reusable != null) {
    final choice = await showDialog<bool>(
        context: context,
        builder: (ctx) => SimpleDialog(title: const Text('选择发布来源'), children: [
              SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: ListTile(
                      leading: const Icon(Icons.verified_outlined),
                      title:
                          Text('复用${reusable.stage}已发布的 ${reusable.version}'),
                      subtitle: Text('${reusable.name}\n将核对原始 SHA-256'))),
              SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const ListTile(
                      leading: Icon(Icons.file_open_outlined),
                      title: Text('从本机选择其他文件'))),
            ]));
    if (choice == null) return null;
    if (choice) return reusable;
  }
  // macOS 沙箱通过原生面板授予当前进程只读权限。
  if (Platform.isMacOS) {
    final path = await const MethodChannel('dev.releasedeck.app/files')
        .invokeMethod<String>('pickFile');
    if (path == null) return null;
    return Artifact(path, path.split('/').last, '', '');
  }
  final result = await FilePicker.platform.pickFiles();
  if (result == null) return null;
  final file = result.files.single;
  if (file.path == null) throw const FileSystemException('此文件不可读');
  return Artifact(file.path!, file.name, '', '');
}

/// 新选制品在确认前固定内容。跨环境复用时只允许原始字节和原版本。
final class DeploymentReview {
  const DeploymentReview._(this.file, this.size, this.sha256);
  final Artifact file;
  final int size;
  final String sha256;

  static Future<DeploymentReview> inspect(Artifact file) async {
    final local = File(file.path);
    final before = await deploymentUploadSource(local);
    final String digest;
    try {
      digest = await ReleaseCore.instance.digest(local, before.size);
    } catch (_) {
      throw const TransportFailure('无法核验制品，请检查文件是否变化或在设置中检测发布核心。');
    }
    await checkDeploymentSource(local, before);
    if (file.digest != null && file.digest!.toLowerCase() != digest) {
      throw const TransportFailure('制品与原环境发布时的 SHA-256 不一致，已停止复用。请重新选择文件。');
    }
    return DeploymentReview._(file, before.size, digest);
  }
}

/// 保护环境不能只点两次按钮就通过。回退必须确认具体版本，不能动态选择远端最新一条。
Future<String?> confirmChange(BuildContext context, Target target,
    String current, String previous, DeploymentReview? review) {
  final file = review?.file;
  final rollback = file == null;
  final form = GlobalKey<FormState>();
  var version = file?.version ?? previous;
  final s = target.service;
  final verb = rollback ? '回退' : '发布';
  return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
              scrollable: true,
              title: Text('$verb到${target.stage.name}环境'),
              content: SizedBox(
                  width: rollback ? 420 : 548,
                  child: Form(
                      key: form,
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(target.caption,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w700)),
                            const SizedBox(height: 6),
                            SelectableText('${s.endpoint}\n${s.root}'),
                            const Divider(height: 28),
                            Text('当前版本  ${current.isEmpty ? "未发布" : current}'),
                            if (rollback)
                              Text('回退至  $previous',
                                  style: const TextStyle(
                                      fontWeight: FontWeight.bold))
                            else ...[
                              Text('制品  ${file.name}'),
                              if (file.digest != null)
                                Text('来自${file.stage}，将复核 SHA-256'),
                              const SizedBox(height: 8),
                              Text('SHA-256  ·  ${review!.size} 字节',
                                  style: Theme.of(ctx).textTheme.labelMedium),
                              SelectableText(review.sha256,
                                  key: const ValueKey('deploy.review-sha256'),
                                  style: const TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 13,
                                      height: 1.4)),
                              const SizedBox(height: 14),
                              TextFormField(
                                  initialValue: version,
                                  readOnly: file.digest != null,
                                  decoration: const InputDecoration(
                                      labelText: '新版本号', hintText: 'v1.0.0'),
                                  onChanged: (v) => version = v.trim(),
                                  validator: (_) =>
                                      versionError(version) ??
                                      (version == current ? '该版本已部署' : null)),
                            ],
                            const SizedBox(height: 12),
                            if (s.unit.isNotEmpty) Text('将重启 ${s.unit}'),
                            Text(s.healthUrl.isNotEmpty
                                ? '健康检查  ${s.healthUrl}'
                                : s.unit.isEmpty
                                    ? '只校验文件，不重启服务或验证业务可用性。'
                                    : '仅检查 systemd 运行状态。'),
                            if (s.verifyVersion)
                              const Text(
                                  '要求 X-Release-Version 与目标版本一致。首次成功启用后，旧客户端将无法管理该目录。'),
                            if (target.stage.protected) ...[
                              const SizedBox(height: 16),
                              TextFormField(
                                  decoration: InputDecoration(
                                      labelText:
                                          '请输入「${target.stage.displayName}」确认'),
                                  validator: (v) =>
                                      v == target.stage.displayName
                                          ? null
                                          : target.stage.site.isEmpty
                                              ? '环境名不一致'
                                              : '环境或现场名不一致'),
                            ]
                          ]))),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () {
                      if (form.currentState!.validate()) {
                        Navigator.pop(ctx, version);
                      }
                    },
                    child: Text('确认$verb'))
              ]));
}
