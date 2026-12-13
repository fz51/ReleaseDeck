import 'dart:async';

import 'package:flutter/material.dart';

import 'library_page.dart' show libraryBytes;

/// Only the small status panel listens to transfer ticks, not the project tree.
final class BundleCopyProgress extends ChangeNotifier {
  BundleCopyProgress(this.label, [this.total = 0]);

  String label;
  int total, copied = 0;
  final _cancel = Completer<void>();
  final _clock = Stopwatch()..start();
  bool _disposed = false;

  Future<void> get cancelled => _cancel.future;
  bool get stopping => _cancel.isCompleted;
  bool get checking => total > 0 && copied == total;

  void cancel() {
    if (stopping) return;
    _cancel.complete();
    if (!_disposed) notifyListeners();
  }

  void begin(String title, int bytes) {
    if (_disposed || stopping) return;
    label = title;
    total = bytes;
    copied = 0;
    _clock.reset();
    notifyListeners();
  }

  void update(int bytes) {
    if (_disposed || stopping) return;
    final first = copied == 0;
    copied = bytes;
    if (first || checking || _clock.elapsedMilliseconds >= 100) {
      _clock.reset();
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _clock.stop();
    cancel();
    super.dispose();
  }
}

class BundleCopyPanel extends StatelessWidget {
  const BundleCopyPanel(this.progress, {super.key});
  final BundleCopyProgress progress;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: progress,
      builder: (context, _) {
        final p = progress;
        final fraction = p.total > 0 ? p.copied / p.total : null;
        final status = p.stopping
            ? '正在取消，等待本次读写结束'
            : p.checking
                ? '复制完成，正在复核原件与落盘文件'
                : p.label;
        return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(children: [
                Expanded(
                    child: Text(status,
                        key: const ValueKey('bundle.phase'),
                        style: Theme.of(context).textTheme.titleSmall)),
                const SizedBox(width: 8),
                TextButton(
                  key: const ValueKey('bundle.cancel'),
                  onPressed: p.stopping ? null : p.cancel,
                  child: const Text('取消'),
                ),
              ]),
              LinearProgressIndicator(
                  key: const ValueKey('bundle.progress'),
                  semanticsLabel: status,
                  value: p.checking || p.stopping ? null : fraction),
              if (fraction != null)
                Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                        '已复制 ${libraryBytes(p.copied)} / ${libraryBytes(p.total)}   ${(fraction * 100).floor()}%',
                        key: const ValueKey('bundle.bytes'),
                        style: Theme.of(context).textTheme.bodySmall)),
            ]);
      });
}
