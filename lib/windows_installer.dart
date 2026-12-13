import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:ui' show AppExitType;

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'preferences.dart';
import 'updates.dart';

enum InstallerStatus {
  unsupported('退出安装仅支持 Windows x64。'),
  development('当前构建没有有效的发行标签。请先手动安装官方发行版。'),
  missing('缺少随包更新助手或文件为链接。请重新解压完整的官方安装包。'),
  disabled('更新助手未配置可信更新公钥或版本标签无效。请手动更新。'),
  mismatch('更新助手与当前版本不匹配。请从同一发行包完整解压应用和助手。'),
  unavailable('无法确认更新助手状态。请检查安装目录权限，或重新解压官方安装包。'),
  ready(null);

  const InstallerStatus(this.problem);
  final String? problem;

  // --status 只返回一行固定响应。DISABLED 可能表示无内置公钥或标签无效，
  // 不能从这个状态推断发布者身份，更不能当作对具体更新包的验签结果。
  static InstallerStatus fromResponse(ProcessResult result, String tag) {
    if (result.exitCode != 0 || result.stderr != '') return unavailable;
    final line = result.stdout.toString().replaceFirst(RegExp(r'\r?\n$'), '');
    if (line == 'DISABLED') return disabled;
    if (!line.startsWith('CONFIGURED ')) return unavailable;
    return tag.startsWith('v') &&
            ReleaseUpdates.canCompare(tag) &&
            line == 'CONFIGURED $tag'
        ? ready
        : mismatch;
  }
}

/// 状态只经匿名管道交换。既不把安装路径写入日志，也不让应用配置提供可执行文件。
class WindowsInstaller {
  const WindowsInstaller();

  bool get supported => Abi.current() == Abi.windowsX64;
  File get _helper => File.fromUri(File(Platform.resolvedExecutable)
      .parent
      .absolute
      .uri
      .resolve('ReleaseDeckUpdate.exe'));

  Future<bool> configured() async => await readiness() == InstallerStatus.ready;

  Future<InstallerStatus> readiness() async {
    if (!supported) return InstallerStatus.unsupported;
    if (!releaseTag.startsWith('v') || !ReleaseUpdates.canCompare(releaseTag)) {
      return InstallerStatus.development;
    }
    try {
      final helper = _helper;
      if (await FileSystemEntity.type(helper.path, followLinks: false) !=
          FileSystemEntityType.file) return InstallerStatus.missing;
      final result = await Process.run(helper.path, ['--status'],
              workingDirectory: helper.parent.path, runInShell: false)
          .timeout(const Duration(seconds: 8));
      return InstallerStatus.fromResponse(result, releaseTag);
    } on Exception {
      return InstallerStatus.unavailable;
    }
  }

  Future<void> install({
    required String packagePath,
    required String target,
    required Uint8List signature,
  }) async {
    if (signature.length != 64 ||
        !ReleaseUpdates.newerTag(target, releaseTag) ||
        !await configured()) {
      throw const UpdateFailure('未配置可信发布公钥或更新版本有误，已停止安装。');
    }
    Directory? work;
    Process? child;
    try {
      // 旧目录需在客户端关闭后整体重命名，助手的映像和工作目录均须位于外部。
      work = await Directory.systemTemp.createTemp('ReleaseDeck-update-');
      final original = _helper;
      final helper = await original.copy(
          File.fromUri(work.absolute.uri.resolve('ReleaseDeckUpdate.exe'))
              .path);
      if ((await sha256.bind(original.openRead()).single).toString() !=
          (await sha256.bind(helper.openRead()).single).toString()) {
        throw const UpdateFailure('更新助手复制校验失败，已停止安装。');
      }
      child = await Process.start(helper.path, ['--apply'],
          workingDirectory: work.path,
          mode: ProcessStartMode.detachedWithStdio,
          runInShell: false);
      unawaited(child.stderr.drain<void>().catchError((_) {}));
      child.stdin.writeln(jsonEncode({
        'ParentPID': pid,
        'Executable': Platform.resolvedExecutable,
        'Package': File(packagePath).absolute.path,
        'Target': target,
        'Signature': base64Encode(signature),
      }));
      await child.stdin.flush();
      await confirmInstaller(
          child.stdout.transform(utf8.decoder).transform(const LineSplitter()),
          () async {
        child!.stdin.writeln('COMMIT');
        await child.stdin.flush();
      });
      // 仅助手已经核对签名、版本、目标、旧进程和暂存内容时才可退出。
      await ServicesBinding.instance.exitApplication(AppExitType.required);
    } on UpdateFailure {
      rethrow;
    } on TimeoutException {
      throw const UpdateFailure('等待更新助手超时，未确认替换。请保持当前版本运行。');
    } on Exception {
      throw const UpdateFailure('无法启动更新助手，请核实目录权限、磁盘空间和程序文件。');
    } finally {
      try {
        await child?.stdin.close();
        // 运行中的 EXE 在 Windows 上会被系统锁定。仅尝试清除本次创建的临时副本。
        await work?.delete(recursive: true);
      } on Exception {
        // 失败不影响当前程序或保留的备份。
      }
    }
  }
}

Future<void> confirmInstaller(
    Stream<String> responses, Future<void> Function() commit) async {
  final iterator =
      StreamIterator(responses.timeout(const Duration(minutes: 2)));
  try {
    final reply = await iterator.moveNext() ? iterator.current : '';
    if (reply != 'READY') {
      throw UpdateFailure(switch (reply) {
        'SIGNATURE' => '发布者签名无效，保留当前版本。',
        'VERSION' => '更新版本无效或过旧，保留当前版本。',
        'PRIVILEGE' => '请以普通用户身份运行后再安装。',
        'DISABLED' => '未配置受信发布公钥，已停止安装。',
        'PREPARE' => '无法校验更新包或安装目录。请检查目录内容、写入权限及磁盘空间。',
        _ => '无法确认当前程序或更新助手，保留当前版本。',
      });
    }
    await commit();
    if (!await iterator.moveNext() || iterator.current != 'ARMED') {
      throw const UpdateFailure('更新助手未确认就绪，请保持应用运行。');
    }
  } finally {
    await iterator.cancel();
  }
}
