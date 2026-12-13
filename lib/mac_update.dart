import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'updates.dart';

/// Only sends the expected release identity. The signed native host owns the
/// verification key, endpoint, app bundle and all installation decisions.
class MacUpdate extends ChangeNotifier {
  MacUpdate({MethodChannel? channel})
      : supported = Platform.isMacOS || channel != null,
        _channel =
            channel ?? const MethodChannel('dev.releasedeck.app/macos-update');

  final MethodChannel _channel;
  final bool supported;
  bool _disposed = false;
  Timer? _next;
  String _status = 'unknown', _phase = 'idle';
  int _received = 0, _size = 0;
  bool _canCancel = false, _acting = false;
  int _generation = 0;

  bool get trusted => _status == 'ready';
  bool get prepared => _phase == 'prepared';
  bool get restarting => _phase == 'installing';
  bool get active => const {
        'checking',
        'downloading',
        'verifying',
        'prepared',
        'installing',
        'unknown'
      }.contains(_phase);
  bool get canCancel => _canCancel && !_acting && !restarting;
  double? get progress => _phase == 'downloading' && _size > 0
      ? (_received / _size).clamp(0, 1).toDouble()
      : null;

  String? get problem => switch (_status) {
        'ready' => null,
        'unknown' => '正在核对 Mac 更新条件…',
        'noKey' => '当前 Mac 构建没有内置发行公钥。请先手动安装带更新公钥且已公证的首版。',
        'untrusted' => '未通过 Developer ID、公证或更新安全设置检查，已禁止安装。',
        'unversioned' => '本机发行版本标识不一致，请重新安装官方签名版。',
        _ => '无法连接 Mac 更新服务，请重新检查或查看发布页。',
      };

  String? get message => switch (_phase) {
        'checking' => '正在验证 Mac 发行清单…',
        'downloading' => '正在下载 Mac 更新  ${((progress ?? 0) * 100).floor()}%',
        'verifying' => '正在验签并准备安装…',
        'prepared' => '更新已就绪，正常退出时自动安装。',
        'installing' => '正在退出并安装…',
        'cancelled' => '已取消本次更新。',
        'rejected' => '签名、下载地址、大小或版本核对失败，已拒绝更新。',
        'incompatible' => '没有兼容且构建号更高的 Mac 版本。',
        'failed' => 'Mac 更新未完成，请检查网络、安装位置和写入权限后重试。',
        'unknown' => '暂时无法确认更新进度，正在重新连接安装服务…',
        'finished' => '安装器已完成，请重新打开应用核对版本。',
        _ => null,
      };

  bool get failed =>
      const {'rejected', 'incompatible', 'failed', 'unknown'}.contains(_phase);

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> refresh(String current) async {
    if (!supported || _disposed || active) return;
    final generation = ++_generation;
    String status;
    try {
      status = await _channel
              .invokeMethod<String>('readiness', current)
              .timeout(const Duration(seconds: 15)) ??
          'unavailable';
    } catch (_) {
      status = 'unavailable';
    }
    if (_disposed || generation != _generation) return;
    _status = status;
    _phase = 'idle';
    _notify();
  }

  Future<void> begin(String current, UpdateInfo info) async {
    if (_disposed ||
        !supported ||
        !trusted ||
        active ||
        !info.macCandidate ||
        !ReleaseUpdates.newerTag(info.tag, current)) return;
    ++_generation;
    _phase = 'checking';
    _received = 0;
    _canCancel = false;
    _size = info.size!;
    _notify();
    try {
      final result = await _channel.invokeMethod<String>(
          'begin', {'current': current, 'target': info.tag, 'size': _size});
      if (result != 'started' && result != 'busy') {
        if (const {'noKey', 'untrusted', 'unversioned'}.contains(result)) {
          _status = result!;
        }
        _phase = 'failed';
        _notify();
        return;
      }
    } catch (_) {
      // A lost reply does not authorize a second installation.
      _phase = 'unknown';
    }
    await _read();
  }

  Future<void> cancel() => _action('cancel', canCancel);
  Future<void> restart() => _action('restart', prepared);

  Future<void> _action(String method, bool allowed) async {
    if (!allowed || _disposed || _acting) return;
    _acting = true;
    ++_generation;
    _next?.cancel();
    _notify();
    try {
      await _channel.invokeMethod<bool>(method);
    } catch (_) {
      _phase = 'unknown';
    } finally {
      _acting = false;
    }
    await _read();
  }

  Future<void> _read() async {
    if (_disposed) return;
    final generation = ++_generation;
    _next?.cancel();
    try {
      final state = await _channel
          .invokeMapMethod<String, dynamic>('snapshot')
          .timeout(const Duration(seconds: 5));
      if (_disposed || generation != _generation) return;
      _phase = state?['phase'] as String? ?? 'unknown';
      if (_phase == 'idle') _phase = 'failed';
      _received = state?['received'] as int? ?? 0;
      _canCancel = state?['canCancel'] == true;
    } catch (_) {
      if (_disposed || generation != _generation) return;
      _canCancel = false;
      _phase = 'unknown';
    }
    _notify();
    if (!_disposed && active && !prepared && generation == _generation) {
      _next = Timer(
          Duration(milliseconds: _phase == 'unknown' ? 3000 : 600), _read);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _next?.cancel();
    super.dispose();
  }
}
