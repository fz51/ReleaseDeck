import 'package:flutter/material.dart';

import 'direct_progress.dart';
import 'library_page.dart' show libraryBytes;

/// The transport reports every window, but only these labels and the bar listen
/// to the sampled rate. File rows and the terminal stay out of that rebuild.
final class ServerProgress extends ChangeNotifier {
  ServerProgress(this.target, {int Function()? elapsedMs})
      : _meter = DirectProgress([(name: '', size: 0)], elapsedMs: elapsedMs) {
    _meter.addListener(notifyListeners);
  }

  final String target;
  final DirectProgress _meter;
  final _phaseClock = Stopwatch()..start();
  String _phase = '准备';
  int _done = 0, _total = 0;
  bool _closed = false, _stopping = false;
  bool get stopping => _stopping;
  bool get _moving => _phase == '下载' || _phase == '上传';

  void update(int done, int total, String phase) {
    if (_closed || _stopping) return;
    final changed = phase != _phase;
    _phase = phase;
    _done = done;
    _total = total;
    if (_moving && done > 0 && done <= total) {
      _meter.update(0, done, total);
    } else if (changed ||
        done == total ||
        _phaseClock.elapsedMilliseconds >= 160) {
      _phaseClock.reset();
      notifyListeners();
    }
  }

  void stop() {
    if (_closed || _stopping) return;
    _stopping = true;
    _phase = '正在取消并清理';
    notifyListeners();
  }

  String get summary {
    final sizes = _total < 1024
        ? '$_done / $_total B'
        : '${libraryBytes(_done)} / ${libraryBytes(_total)}';
    return '$_phase · $sizes';
  }

  double? get fraction =>
      !_stopping && _total > 0 && _done < _total ? _done / _total : null;
  String? get timing {
    if (!_moving || _done >= _total || _done == 0) return null;
    if (_meter.stalled) return '等待传输继续';
    final rate = _meter.bytesPerSecond;
    final seconds = _meter.remainingSeconds;
    if (rate == null || seconds == null) return null;
    final duration = seconds < 60
        ? '$seconds 秒'
        : seconds < 3600
            ? '${seconds ~/ 60} 分 ${seconds % 60} 秒'
            : '${seconds ~/ 3600} 小时 ${seconds ~/ 60 % 60} 分';
    return '平均 ${libraryBytes(rate.round())}/s  ·  传输预计还需 $duration';
  }

  @override
  void dispose() {
    _closed = true;
    _meter.dispose();
    super.dispose();
  }
}

class ServerProgressView extends StatelessWidget {
  const ServerProgressView(this.progress, {required this.cancel, super.key});
  final ServerProgress progress;
  final VoidCallback cancel;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: progress,
      builder: (context, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(children: [
                  Expanded(
                      child: Text(progress.summary,
                          key: const ValueKey('server.transfer-progress'),
                          style: Theme.of(context).textTheme.titleSmall)),
                  TextButton(
                      key: const ValueKey('server.transfer-cancel'),
                      onPressed: progress.stopping
                          ? null
                          : () {
                              progress.stop();
                              cancel();
                            },
                      child: const Text('取消传输')),
                ]),
                LinearProgressIndicator(
                    semanticsLabel: progress.summary, value: progress.fraction),
                const SizedBox(height: 6),
                if (progress.timing case final timing?)
                  Text(timing, key: const ValueKey('server.transfer-rate')),
                Text(progress.target,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall),
              ]));
}
