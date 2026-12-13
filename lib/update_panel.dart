import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'mac_update.dart';
import 'updates.dart';
import 'windows_installer.dart';

const _invalidVersion = '无法识别当前版本，请从官方发布页获取带版本标签的安装包。';

/// 生命周期由工作台管理，关闭设置页后再次打开仍能查看进度。
class UpdateController extends ChangeNotifier {
  UpdateController(
      {required this.currentTag,
      ReleaseUpdates? updates,
      WindowsInstaller? installer,
      MacUpdate? macUpdate,
      this.allowRestart,
      String? previousTag,
      bool previousFailure = false})
      : _updates = updates ?? ReleaseUpdates(),
        mac = macUpdate ?? MacUpdate(),
        _installer = installer ?? const WindowsInstaller() {
    if (mac.supported) {
      mac.addListener(_macChanged);
      unawaited(mac.refresh(currentTag));
    }
    if (previousFailure) {
      notice = '上次检查未成功，请重新检查。';
    }
    if (previousTag != null &&
        ReleaseUpdates.newerTag(previousTag, currentTag)) {
      _reminder = previousTag;
    }
  }

  final String currentTag;
  final MacUpdate mac;
  final bool Function()? allowRestart;
  bool get safeToRestart => allowRestart?.call() ?? true;
  void _macChanged() {
    if (!_disposed) notifyListeners();
  }

  final ReleaseUpdates _updates;
  final WindowsInstaller _installer;
  bool installing = false;
  bool verifying = false;
  InstallerStatus? _installerStatus;
  bool get installerConfigured => _installerStatus == InstallerStatus.ready;
  bool get comparable => ReleaseUpdates.canCompare(currentTag);
  bool get windows => _installer.supported;
  bool get canInstall =>
      windows &&
      installerConfigured &&
      _info?.hasSignature == true &&
      _info!.canDownload &&
      ReleaseUpdates.newerTag(_info!.tag, currentTag) &&
      savedPath != null &&
      !_busy;
  bool _disposed = false;
  bool _cancelCheck = false;
  bool checking = false;
  bool downloading = false;
  bool choosing = false;
  String? error, _savedPath, notice;
  String? get savedPath => _savedPath;
  DateTime? checkedAt;
  UpdateInfo? _info;
  int _received = 0;

  String? _reminder;
  bool get available => _info?.available == true || _reminder != null;
  String? get latestTag => _info?.tag ?? _reminder;
  bool get _busy =>
      checking ||
      choosing ||
      downloading ||
      verifying ||
      installing ||
      mac.active;
  Uri get _page =>
      _info?.page ?? Uri.parse('https://github.com/fz51/ReleaseDeck/releases');

  void _reset() {
    error = notice = _savedPath = null;
    _received = 0;
  }

  void _failed(Object e) {
    if (e is UpdateFailure && e.cancelled) {
      notice = checking ? '已取消检查。' : '已取消下载。';
    } else {
      error = e is UpdateFailure
          ? e.message
          : choosing
              ? '无法选择目录，请检查系统文件选择器。'
              : '更新失败，请稍后重试或查看官方发布页。';
    }
  }

  Future<void> check({bool Function()? installOnQuit}) async {
    if (_disposed || _busy) return;
    _reset();
    checking = true;
    _cancelCheck = false;
    // 失联或取消时仅保留已知的新版本标签。旧附件、签名和安装授权不再可用。
    if (_info?.available == true) _reminder = _info!.tag;
    _info = null;
    _installerStatus = null;
    var deferred = false;
    notifyListeners();
    try {
      if (_cancelCheck) return;
      if (!comparable) throw const UpdateFailure(_invalidVersion);
      final info = await _updates.check(currentTag);
      if (_cancelCheck) return;
      final status =
          windows ? await _installer.readiness() : InstallerStatus.unsupported;
      if (_cancelCheck) return;
      await mac.refresh(currentTag);
      if (_cancelCheck || _disposed) return;
      _info = info;
      _reminder = null;
      _installerStatus = status;
      if (info.macCandidate && mac.trusted && installOnQuit?.call() == true) {
        checking = false;
        await mac.begin(currentTag, info);
      }
    } catch (e) {
      deferred = e is UpdateFailure && e.deferred;
      _failed(e);
    } finally {
      if (!_disposed) {
        if (_cancelCheck) {
          error = null;
          notice = '已取消检查。';
        }
        if (notice == null && !deferred) checkedAt = DateTime.now();
        checking = false;
        notifyListeners();
      }
    }
  }

  Future<void> download({Future<String?> Function()? chooseDirectory}) async {
    final info = _info;
    if (_disposed || _busy || info == null || !info.canDownload) return;
    _reset();
    choosing = true;
    notifyListeners();
    try {
      final path = await (chooseDirectory?.call() ??
          FilePicker.platform.getDirectoryPath(dialogTitle: '选择保存更新包的目录'));
      if (_disposed || path == null || path.isEmpty) return;
      choosing = false;
      downloading = true;
      notifyListeners();
      final file = await _updates.download(info, Directory(path),
          onProgress: (received, total) {
        if (_disposed) return;
        if (received == total ||
            received * 100 ~/ total != _received * 100 ~/ total) {
          _received = received;
          notifyListeners();
        }
      });
      _savedPath = file.path;
    } catch (e) {
      _failed(e);
    } finally {
      choosing = downloading = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _verifyLocal(UpdateInfo info, String path) async {
    try {
      await _updates.verifyDownload(info, path);
    } catch (e) {
      if (e is UpdateFailure && e.cancelled) rethrow;
      // 不删除用户的同名文件。使原有安装授权失效，并给出重新下载入口。
      _savedPath = null;
      if (e is UpdateFailure) rethrow;
      throw const UpdateFailure('无法复核本地更新包，请重新下载。');
    }
  }

  Future<void> recheckDownload() async {
    final info = _info;
    final path = savedPath;
    if (_disposed || _busy || info == null || path == null) return;
    verifying = true;
    error = notice = null;
    notifyListeners();
    try {
      await _verifyLocal(info, path);
      notice = '本地更新包与下载时的 SHA-256 一致。';
    } on UpdateFailure catch (e) {
      if (e.cancelled) {
        notice = '已取消复核。';
      } else {
        error = e.message;
      }
    } finally {
      verifying = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 授权只来自当前设置页的明确确认；网络完成后再次核对路由和保存状态。
  Future<void> install(
      {required Future<bool> Function() confirm,
      required bool Function() allowed}) async {
    final info = _info;
    final path = savedPath;
    if (_disposed ||
        !canInstall ||
        info == null ||
        path == null ||
        !allowed()) {
      return;
    }
    installing = true;
    error = notice = null;
    notifyListeners();
    try {
      if (!await confirm() || _disposed || !allowed()) return;
      _installerStatus = await _installer.readiness();
      if (!installerConfigured) {
        throw UpdateFailure(_installerStatus!.problem!);
      }
      if (_disposed || !allowed()) return;
      await _verifyLocal(info, path);
      if (_disposed || !allowed()) return;
      final signature = await _updates.signature(info);
      if (signature.length != 64) {
        throw const UpdateFailure('Windows 更新签名长度无效，已停止安装。');
      }
      if (_disposed || !allowed()) return;
      // 等待签名时同名文件也可能被替换。助手仍须在同一份内存快照上验签和解包。
      await _verifyLocal(info, path);
      if (_disposed || !allowed()) return;
      await _installer.install(
          packagePath: path, target: info.tag, signature: signature);
      // 安装器负责验证并发起退出；返回不代表文件替换已经成功。
    } catch (e) {
      if (!_disposed) {
        error = e is UpdateFailure ? e.message : '无法启动安装，请稍后重试或手动更新。';
      }
    } finally {
      installing = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> confirmMac({
    required bool restart,
    required Future<bool> Function() confirm,
    required bool Function() allowed,
  }) async {
    final info = _info;
    bool eligible() =>
        !_disposed &&
        allowed() &&
        mac.trusted &&
        info == _info &&
        (restart
            ? mac.prepared && safeToRestart
            : !mac.active && info?.macCandidate == true);
    if (installing || checking || info == null || !eligible()) return;
    installing = true;
    notifyListeners();
    try {
      if (!await confirm() || !eligible()) return;
      if (restart) {
        await mac.restart();
      } else {
        await mac.begin(currentTag, info);
      }
    } finally {
      installing = false;
      if (!_disposed) notifyListeners();
    }
  }

  void cancel() {
    if (checking) _cancelCheck = true;
    if (checking || downloading || verifying) _updates.cancel();
  }

  @override
  void dispose() {
    _disposed = true;
    cancel();
    mac.removeListener(_macChanged);
    mac.dispose();
    super.dispose();
  }
}

class UpdatePanel extends StatelessWidget {
  const UpdatePanel(
      {super.key,
      required this.controller,
      this.chooseDirectory,
      this.canInstall});
  final UpdateController controller;
  final Future<String?> Function()? chooseDirectory;
  final bool Function()? canInstall;

  Future<void> _install(BuildContext context) => controller.install(
      allowed: () =>
          context.mounted &&
          controller.safeToRestart &&
          canInstall?.call() == true,
      confirm: () async =>
          await showDialog<bool>(
              context: context,
              barrierDismissible: false,
              builder: (dialogContext) => AlertDialog(
                    title: const Text('退出并安装更新？'),
                    content: const Text(
                        '应用将退出，未保存的设置会丢失，请先保存需要保留的更改。安装器会核验可信签名并备份当前程序文件，再替换安装目录；不会强制卸载，也不会删除本机项目配置。若替换失败，请保留备份并手动恢复。'),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(dialogContext, false),
                          child: const Text('取消')),
                      FilledButton(
                          onPressed: () => Navigator.pop(dialogContext, true),
                          child: const Text('确认退出并安装')),
                    ],
                  )) ??
          false);

  Future<void> _copy(BuildContext context) async {
    String message;
    try {
      await Clipboard.setData(ClipboardData(text: controller._page.toString()));
      message = '已复制 GitHub 官方发布页地址';
    } catch (_) {
      message = '无法访问剪贴板，请长按或选中地址复制';
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _macAction(BuildContext context, bool restart) =>
      controller.confirmMac(
          restart: restart,
          allowed: () => context.mounted && canInstall?.call() == true,
          confirm: () async =>
              await showDialog<bool>(
                  context: context,
                  barrierDismissible: false,
                  builder: (d) => AlertDialog(
                          title: Text(restart ? '现在安装并重启？' : '下载并在退出时更新？'),
                          content: Text(restart
                              ? '将退出 ReleaseDeck 并安装 ${controller.latestTag}。未保存的设置会丢失，请先保存。'
                              : '将验证 ${controller.latestTag} 的发行清单和安装包。准备好后，正常退出时会自动安装，也可以在这里取消或选择立即重启。'),
                          actions: [
                            TextButton(
                                onPressed: () => Navigator.pop(d, false),
                                child: const Text('取消')),
                            FilledButton(
                                onPressed: () => Navigator.pop(d, true),
                                child: Text(restart ? '确认重启' : '确认下载并更新')),
                          ])) ??
              false);

  String _guide() {
    if (Platform.isWindows && !controller.windows) {
      return '自动安装仅支持 Windows x64。请在官方发布页核对系统架构和可用版本。';
    }
    if (Platform.isIOS) return 'iOS 目前仅提供模拟器构建，无法在 iPhone 上安装。';
    if (Platform.isAndroid) {
      return '请从官方发布页下载 APK，核对 SHA-256 后手动安装。预览版签名可能不同，卸载会清除本机配置。';
    }
    return '此版本没有可直接校验的本机更新包，请查看官方发布页。';
  }

  String? _status(double percent) {
    final c = controller;
    if (c.mac.message != null) return c.mac.message;
    if (c.installing) return '正在准备可信安装…';
    if (c.verifying) return '正在复核本地更新包…';
    if (c.checking) return '正在检查更新…';
    if (c.choosing) return '请选择保存目录…';
    if (c.downloading) {
      return percent == 1
          ? '正在核验 SHA-256…'
          : '正在下载  ${(percent * 100).floor()}%';
    }
    if (c.savedPath != null) return '下载时已通过 SHA-256 校验';
    if (c._reminder != null) return '上次发现 ${c._reminder}，请重新检查后下载。';
    if (c.available) return '有新版本  ${c.latestTag}';
    return c._info == null ? null : '未发现更新';
  }

  Widget _windowsGuide(UpdateInfo info, TextStyle style) {
    final issues = [
      if (!ReleaseUpdates.newerTag(info.tag, controller.currentTag))
        '本机缺少可用于安装的发行标签。请先手动安装官方发行版。',
      if (controller._installerStatus?.problem case final String reason) reason,
      if (info.fileName == null)
        '未找到有效的 Windows x64 更新包，请查看官方发布页。'
      else ...[
        if (!info.canDownload) '缺少有效的 SHA256SUMS，无法核验下载。请等待发布者补齐文件。',
        if (!info.hasSignature) '未找到同版的有效签名附件（.sig）。请等待发布者补齐签名。',
      ],
    ];
    if (issues.isEmpty) {
      return Text('已找到同版签名附件。SHA-256 只校验下载完整性。退出安装前，助手还会用内置公钥验证发布者签名。',
          style: style);
    }
    return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('自动安装暂不可用', style: TextStyle(fontWeight: FontWeight.w600)),
          for (final issue in issues)
            Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.info_outline, color: style.color, size: 17),
                      const SizedBox(width: 8),
                      Expanded(child: Text(issue, style: style)),
                    ])),
          if (info.canDownload) ...[
            const SizedBox(height: 8),
            Text('SHA-256 只校验下载完整性。手动更新前请独立核实发布来源，再退出应用并解压到新目录。', style: style),
          ]
        ]));
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final c = controller;
        final info = c._info;
        final colors = Theme.of(context).colorScheme;
        final percent = c.downloading ? c._received / info!.size! : 0.0;
        final active = c.checking ||
            c.downloading ||
            c.installing ||
            c.verifying ||
            (c.mac.active && !c.mac.prepared);
        final status = _status(percent);
        final secondary = TextStyle(
            fontSize: 13, height: 1.5, color: colors.onSurfaceVariant);
        return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (status != null) ...[
                Row(children: [
                  Icon(
                      c.mac.failed
                          ? Icons.error_outline
                          : c.mac.prepared
                              ? Icons.verified_outlined
                              : c.available && c.savedPath == null
                                  ? Icons.system_update_alt_rounded
                                  : active
                                      ? Icons.sync_rounded
                                      : Icons.check_circle_outline_rounded,
                      size: 19,
                      color: c.mac.failed ? colors.error : colors.primary),
                  const SizedBox(width: 8),
                  Expanded(
                      child: Text(status,
                          style: const TextStyle(fontWeight: FontWeight.w600))),
                ]),
                const SizedBox(height: 10),
              ],
              if (active) ...[
                LinearProgressIndicator(
                    value: c.downloading && c._received > 0 && percent < 1
                        ? percent
                        : c.mac.progress),
                const SizedBox(height: 12),
              ],
              if ((c.error != null && c.error != c._installerStatus?.problem) ||
                  !c.comparable)
                Text(c.error ?? _invalidVersion,
                    style: TextStyle(color: colors.error)),
              if (c.notice != null) Text(c.notice!, style: secondary),
              if (c.savedPath != null)
                SelectableText(c.savedPath!, style: secondary),
              if (c.mac.supported && c.mac.problem != null)
                Text(c.mac.problem!, style: secondary),
              if ((c.canInstall || c.mac.prepared) && !c.safeToRestart)
                Text('有远程会话或直传任务，请先结束并关闭对应标签再重启。', style: secondary),
              if (c.available && info != null) ...[
                if (info.canDownload && c.savedPath == null)
                  Text(
                      '${info.fileName}  ·  ${(info.size! / 1048576).toStringAsFixed(1)} MB',
                      style: secondary),
                if (c.mac.supported) ...[
                  if (!info.macCandidate)
                    Text('该发行缺少有效的 Mac 安装包、SHA256SUMS 或同版签名清单，无法自动安装。',
                        style: secondary)
                  else if (!c.mac.active && c.mac.trusted)
                    Text(
                        'Mac 更新 · ${(info.size! / 1048576).toStringAsFixed(1)} MB · 安装前验证发行签名',
                        style: secondary),
                ] else if (c.windows)
                  _windowsGuide(info, secondary)
                else if (info.canDownload)
                  Text('验证通过后请退出应用，解压到新目录。不会自动安装或覆盖现有文件。', style: secondary)
                else
                  Text(_guide(), style: secondary),
              ],
              Wrap(
                  spacing: 10,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (c.mac.active) ...[
                      if (c.mac.prepared)
                        FilledButton.icon(
                            onPressed: c.safeToRestart &&
                                    !c.installing &&
                                    canInstall?.call() == true
                                ? () => _macAction(context, true)
                                : null,
                            icon: const Icon(Icons.restart_alt),
                            label: const Text('安装并重启')),
                      if (c.mac.canCancel && !c.installing)
                        OutlinedButton(
                            onPressed: c.mac.cancel,
                            child: const Text('取消本次更新')),
                    ] else if (active && !c.installing)
                      OutlinedButton(
                          onPressed: c.cancel,
                          child: Text(c.checking
                              ? '取消检查'
                              : c.verifying
                                  ? '取消复核'
                                  : '取消下载'))
                    else if (!c.choosing && !c.installing) ...[
                      if (info?.macCandidate == true && c.mac.trusted)
                        FilledButton.icon(
                            onPressed: canInstall?.call() == true
                                ? () => _macAction(context, false)
                                : null,
                            icon: const Icon(Icons.system_update_alt_rounded,
                                size: 18),
                            label: const Text('下载并在退出时更新')),
                      if (c.canInstall)
                        FilledButton.icon(
                            onPressed:
                                c.safeToRestart && canInstall?.call() == true
                                    ? () => _install(context)
                                    : null,
                            icon: const Icon(Icons.install_desktop_rounded,
                                size: 18),
                            label: const Text('退出并安装')),
                      if (info?.canDownload == true && c.savedPath == null)
                        FilledButton.icon(
                            onPressed: () =>
                                c.download(chooseDirectory: chooseDirectory),
                            icon: const Icon(Icons.download_rounded, size: 18),
                            label: const Text('选择目录并下载')),
                      if (c.savedPath != null)
                        OutlinedButton.icon(
                            onPressed: c.recheckDownload,
                            icon:
                                const Icon(Icons.fact_check_outlined, size: 18),
                            label: const Text('复核本地包')),
                      if (c.comparable)
                        OutlinedButton.icon(
                            onPressed: c.check,
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            label: const Text('检查更新')),
                      TextButton.icon(
                          onPressed: () => _copy(context),
                          icon: const Icon(Icons.copy_rounded, size: 16),
                          label: const Text('复制发布页地址')),
                    ]
                  ]),
              if (c.available || c.error != null || !c.comparable)
                SelectableText(c._page.toString(), style: secondary),
            ]);
      });
}
