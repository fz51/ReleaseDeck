import 'dart:async';

import 'package:flutter/foundation.dart';

typedef DirectProgressItem = ({String name, int size});

/// 只消费当前批次的顺序回调。字节送达和最终保存是两个独立的事件。
/// 高频数据块只在采样点刷新界面，阶段变化、回执和最后一块立即可见。
final class DirectProgress extends ChangeNotifier {
  DirectProgress(Iterable<DirectProgressItem> entries,
      {int Function()? elapsedMs})
      : items = entries.toList(growable: false),
        _elapsedMs = elapsedMs ?? _clock();

  static int Function() _clock() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMilliseconds;
  }

  static const _frameMs = 160;
  static const _quietMs = 4000;
  final int Function() _elapsedMs;
  final List<DirectProgressItem> items;
  Timer? _frame, _quiet;
  int _lastFrame = 0, _lastBlock = 0, _sampleBytes = 0, _sampleMs = 0;
  int _current = 0, _done = 0, _completed = 0;
  int? _prepared;
  bool _stalled = false, _closed = false;

  int get current => _current;
  int get done => _done;
  int get completed => _completed;
  int? get prepared => _prepared;
  bool get started => _done > 0;
  bool get stalled => _stalled;
  bool get moving =>
      started && current == completed && done < items[current].size;
  int get total => items.fold(0, (n, item) => n + item.size);
  int get transferred =>
      items.take(current).fold<int>(done, (n, item) => n + item.size);

  // 只用同一文件相邻两次数据回调之间的字节与耗时。首块前的预检、
  // 人工确认和文件之间的校验、保存与回执等待不属于有效传输时段。
  // 保存阶段保留已测得的传输平均值，但不估算无法量化的校验与回执时间。
  double? get bytesPerSecond =>
      !_stalled && _sampleMs >= 250 && _sampleBytes > 0
          ? _sampleBytes * 1000 / _sampleMs
          : null;

  int? get remainingSeconds {
    final speed = bytesPerSecond;
    return !moving || speed == null
        ? null
        : ((total - transferred) / speed).ceil();
  }

  void prepare(int count, int length) {
    if (_closed ||
        started ||
        length != items.length ||
        count <= (_prepared ?? -1) ||
        count > length) return;
    _prepared = count;
    notifyListeners();
  }

  void update(int index, int count, int size) {
    if (_closed ||
        index != completed ||
        index >= items.length ||
        count <= 0 ||
        count > size) return;
    final first = !started || current != index;
    // 第一块用实际大小替换选择器估值。之后不接受回退、重复或改变大小。
    if (!first && (count <= done || items[index].size != size)) return;
    final now = _elapsedMs();
    final gap = now - _lastBlock;
    final interrupted = _stalled || (!first && gap >= _quietMs);
    if (interrupted) {
      _sampleBytes = _sampleMs = 0;
    } else if (!first) {
      _sampleBytes += count - done;
      _sampleMs += gap;
    }
    _stalled = false;
    _lastBlock = now;
    _current = index;
    _done = count;
    if (items[index].size != size) {
      items[index] = (name: items[index].name, size: size);
    }
    final delay = _frameMs - (now - _lastFrame);
    if (first || interrupted || count == size || delay <= 0) {
      _paint();
    } else {
      // 最后一次回调落在采样间隔内时也要刷新，避免进度停在旧位置。
      _frame ??= Timer(Duration(milliseconds: delay), _paint);
    }
  }

  void saved(int index) {
    if (_closed || index != completed || index >= items.length) return;
    _current = index;
    _done = items[index].size;
    _completed++;
    _stalled = false;
    _paint();
  }

  void _paint() {
    _frame?.cancel();
    _frame = null;
    _quiet?.cancel();
    _lastFrame = _elapsedMs();
    if (moving) {
      _quiet = Timer(const Duration(milliseconds: _quietMs), () {
        _stalled = true;
        notifyListeners();
      });
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _closed = true;
    _frame?.cancel();
    _quiet?.cancel();
    super.dispose();
  }
}
