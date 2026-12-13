import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core_engine.dart';
import 'direct_codec.dart';
import 'private_workspace.dart';

/// 点击后才读写固定测试内容。没有真实主机、项目、典型用户文件或网络参与。
class CoreDiagnostic extends StatefulWidget {
  final bool enabled;
  const CoreDiagnostic({super.key, required this.enabled});
  @override
  State<CoreDiagnostic> createState() => _DiagnosticState();
}

class _DiagnosticState extends State<CoreDiagnostic> {
  bool running = false;
  String? message;
  bool failed = false;

  Future<void> _check() async {
    if (running || !widget.enabled) return;
    setState(() {
      running = true;
      message = null;
      failed = false;
    });
    var failure = '发布核心检测未通过。请确认安装包完整，再重新打开应用。';
    try {
      const engine = ReleaseCore.instance;
      final plan = await engine.plan(const [
        [1],
        []
      ], const [
        3,
        1
      ]);
      if (plan.order.first != 1 ||
          plan.order.last != 0 ||
          plan.dependencies.first.single != 1 ||
          plan.total != 4) throw const FormatException();
      if (!mounted) return;
      failure = '磁盘余量检测失败。请确认本机核心与客户端来自同一安装包。';
      final disk = await engine.storage(const [
        (
          target: 1,
          inbox: 1,
          targetFree: 12,
          inboxFree: 12,
          size: 3,
          expanded: -1,
          carryTarget: 0,
          carryInbox: 0
        ),
        (
          target: 2,
          inbox: 1,
          targetFree: 12,
          inboxFree: 6,
          size: 3,
          expanded: 4,
          carryTarget: 0,
          carryInbox: 0
        ),
      ], reserve: 1);
      if (disk.first.targetMargin != 5 || disk.last.inboxMargin != -1) {
        throw const FormatException();
      }
      if (!mounted) return;
      failure = '文本差异检测失败。请确认本机核心与客户端来自同一安装包。';
      final steps = await engine.lineChanges(const [1, 2], const [2, 3]);
      if (steps.length != 3 ||
          steps[0] != -1 ||
          steps[1] != 0 ||
          steps[2] != 1) {
        throw const FormatException();
      }
      if (!mounted) return;
      failure = '无法完成校验。请检查本机临时目录权限和安装包完整性。';
      final folder = privateWorkspace(Directory.systemTemp, 'rd-check-');
      try {
        final file = File.fromUri(folder.uri.resolve('sample.bin'));
        await file.create(exclusive: true);
        await file.writeAsBytes(const [97, 98, 99], flush: true);
        const expected =
            'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
        final value = await engine.digest(file, 3);
        failure = '远端文件流式校验检测失败。请恢复与客户端同版的本地核心。';
        final stream = CoreStreamDigest(3);
        try {
          await stream.add([
            Uint8List.fromList([97, 98, 99])
          ]);
          if (stream.result != expected) throw const FormatException();
        } finally {
          stream.close();
        }
        failure = '项目制品检测失败。请恢复与客户端同版的本地核心。';
        // 使用同一个无害样本检查普通文件和损坏 ZIP 两种回执。
        final checked = await engine.deployment([
          (file: file, size: 3, archive: false),
          (file: file, size: 3, archive: true),
        ]);
        if (checked.first.archive != null ||
            checked.last.archive?.problem != 'format' ||
            checked.any((item) => item.sha256 != expected)) {
          throw const FormatException();
        }
        failure = '无法验证直传分段摘要。请检查客户端与本地核心版本是否一致。';
        final index = await engine.segments(file, 3);
        if (value != expected ||
            index.sha256 != expected ||
            index.count != 1 ||
            index.digestAt(0) != expected) {
          failure = '校验摘要异常。请暂停发布并核实客户端来源。';
          throw const FormatException();
        }
      } finally {
        await folder.delete(recursive: true);
      }
      if (!mounted) return;
      failure = '直传加密组件检测失败。请恢复与应用同版的 Go 核心，再重新打开应用。';
      await _checkTransform();
      message =
          '检测通过 · 发布顺序、磁盘余量、文本差异、SHA-256、远端文件流式校验和直传分段校验正常。已拦截损坏的 ZIP。加解密和整件摘要正常，已拒绝改动的测试帧。';
    } catch (_) {
      message = failure;
      failed = true;
    } finally {
      if (mounted) setState(() => running = false);
    }
  }

  Future<void> _license() async {
    String license;
    try {
      license = await rootBundle.loadString('assets/go-LICENSE.txt');
    } catch (_) {
      license = '无法读取本机组件许可，请检查客户端文件。';
    }
    if (!mounted || !widget.enabled) return;
    await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
              title: const Text('Go 组件许可'),
              content: SingleChildScrollView(
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    const Text('Go · golang.org/x/crypto · golang.org/x/sys'),
                    const SizedBox(height: 16),
                    SelectableText(license),
                  ])),
              actions: [
                TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: const Text('关闭'))
              ],
            ));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(
          'Go 本地核心 · ${Platform.isLinux || Platform.isWindows ? "独立进程" : "应用内运行"} · 协议 v1'),
      const SizedBox(height: 8),
      const Text('检查发布顺序、文件摘要和直传加密。仅用本机测试数据，不连接服务器。'),
      const SizedBox(height: 8),
      Wrap(
          spacing: 10,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
                key: const ValueKey('settings.checkCore'),
                onPressed: running || !widget.enabled ? null : _check,
                icon: const Icon(Icons.fact_check_outlined),
                label: Text(running ? '正在检测…' : '检测发布核心')),
            TextButton(
                onPressed: running || !widget.enabled ? null : _license,
                child: const Text('Go 组件许可'))
          ]),
      if (message != null)
        Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Semantics(
                liveRegion: true,
                child: Text(message!,
                    style: TextStyle(
                        color: failed ? scheme.error : scheme.onSurface)))),
    ]);
  }
}

// 实际调用本次安装的二进制入口。只用合成输入和本次的一次性随机会话。
Future<void> _checkTransform() async {
  final random = Random.secure();
  final key = Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
  final codec = DirectCodec(key);
  key.fillRange(0, key.length, 0);
  try {
    final nonce = Uint8List(24);
    final send = DirectFileDigest(3), receive = DirectFileDigest(3);
    final encrypted =
        await codec.seal(Uint8List.fromList([97, 98, 99]), nonce, file: send);
    final opened = await codec.open(encrypted, nonce, file: receive);
    if (opened.length != 3 ||
        opened[0] != 97 ||
        opened[1] != 98 ||
        opened[2] != 99 ||
        send.result !=
            'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' ||
        send.result != receive.result) throw const FormatException();
    encrypted[0] ^= 1;
    try {
      await codec.open(encrypted, nonce, file: DirectFileDigest(3));
    } on StateError {
      return;
    }
    throw const FormatException();
  } finally {
    codec.close();
  }
}
