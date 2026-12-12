import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'updates.dart';

/// 生命周期由工作台管理，关闭设置页后再次打开仍能查看进度。
class UpdateController extends ChangeNotifier {
  UpdateController(
      {required this.currentTag,
      ReleaseUpdates? updates,
      String? previousTag,
      bool previousFailure = false})
      : _updates = updates ?? ReleaseUpdates() {
    if (previousFailure) {
      notice = '上次检查未成功，请重新检查。';
    } else if (previousTag != null &&
        ReleaseUpdates.newerTag(previousTag, currentTag)) {
      _reminder = previousTag;
    }
  }

  final String currentTag;
  final ReleaseUpdates _updates;
  bool _disposed = false;
  bool checking = false;
  bool downloading = false;
  bool choosing = false;
  String? error, savedPath, notice;
  DateTime? checkedAt;
  UpdateInfo? _info;
  int _received = 0;

  String? _reminder;
  bool get available => _info?.available == true || _reminder != null;
  String? get latestTag => _info?.tag;
  bool get _busy => checking || choosing || downloading;
  Uri get _page =>
      _info?.page ?? Uri.parse('https://github.com/fz51/ReleaseDeck/releases');

  void _reset() {
    error = notice = savedPath = null;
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

  Future<void> check() async {
    if (_disposed || _busy) return;
    _reset();
    checking = true;
    _info = null;
    _reminder = null;
    notifyListeners();
    try {
      _info = await _updates.check(currentTag);
    } catch (e) {
      _failed(e);
    } finally {
      if (!_disposed) {
        if (notice == null) checkedAt = DateTime.now();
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
      savedPath = file.path;
    } catch (e) {
      _failed(e);
    } finally {
      choosing = downloading = false;
      if (!_disposed) notifyListeners();
    }
  }

  void cancel() {
    if (checking || downloading) _updates.cancel();
  }

  @override
  void dispose() {
    _disposed = true;
    cancel();
    super.dispose();
  }
}

class UpdatePanel extends StatelessWidget {
  const UpdatePanel(
      {super.key, required this.controller, this.chooseDirectory});
  final UpdateController controller;
  final Future<String?> Function()? chooseDirectory;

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

  String _guide() {
    if (Platform.isIOS) return 'iOS 目前仅提供模拟器构建，无法在 iPhone 上安装。';
    if (Platform.isAndroid) {
      return '请从官方发布页下载 APK，核对 SHA-256 后手动安装。预览版签名可能不同，卸载会清除本机配置。';
    }
    if (Platform.isMacOS) {
      return '请从官方发布页下载 macOS 压缩包，用 shasum -a 256 核对 SHA256SUMS 后解压。预览版未公证。';
    }
    return '此版本没有可直接校验的本机更新包，请查看官方发布页。';
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final c = controller;
        final info = c._info;
        final colors = Theme.of(context).colorScheme;
        final percent = c.downloading ? c._received / info!.size! : 0.0;
        final active = c.checking || c.downloading;
        final status = c.checking
            ? '正在检查更新…'
            : c.choosing
                ? '请选择保存目录…'
                : c.downloading
                    ? (percent == 1
                        ? '正在核验 SHA-256…'
                        : '正在下载  ${(percent * 100).floor()}%')
                    : c.savedPath != null
                        ? '已下载并通过 SHA-256 校验'
                        : c.available
                            ? c._reminder == null
                                ? '有新版本  ${info!.tag}'
                                : '上次发现 ${c._reminder}，请重新检查后下载。'
                            : info != null
                                ? '未发现更新'
                                : null;
        final secondary = TextStyle(
            fontSize: 13, height: 1.5, color: colors.onSurfaceVariant);
        return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (status != null) ...[
                Row(children: [
                  Icon(
                      c.available && c.savedPath == null
                          ? Icons.system_update_alt_rounded
                          : active
                              ? Icons.sync_rounded
                              : Icons.check_circle_outline_rounded,
                      size: 19,
                      color: colors.primary),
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
                        : null),
                const SizedBox(height: 12),
              ],
              if (c.error != null)
                Text(c.error!, style: TextStyle(color: colors.error)),
              if (c.notice != null) Text(c.notice!, style: secondary),
              if (c.savedPath != null)
                SelectableText(c.savedPath!, style: secondary),
              if (c.available && info != null) ...[
                if (info.canDownload) ...[
                  if (c.savedPath == null)
                    Text(
                        '${info.fileName}  ·  ${(info.size! / 1048576).toStringAsFixed(1)} MB',
                        style: secondary),
                  Text('验证通过后请退出应用，解压到新目录。不会自动安装或覆盖现有文件。', style: secondary),
                ] else
                  Text(_guide(), style: secondary),
              ],
              Wrap(
                  spacing: 10,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (active)
                      OutlinedButton(
                          onPressed: c.cancel,
                          child: Text(c.checking ? '取消检查' : '取消下载'))
                    else if (!c.choosing) ...[
                      if (info?.canDownload == true && c.savedPath == null)
                        FilledButton.icon(
                            onPressed: () =>
                                c.download(chooseDirectory: chooseDirectory),
                            icon: const Icon(Icons.download_rounded, size: 18),
                            label: const Text('选择目录并下载')),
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
              if (c.available || c.error != null)
                SelectableText(c._page.toString(), style: secondary),
            ]);
      });
}
