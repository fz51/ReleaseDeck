part of 'direct_page.dart';

const _recentLimit = 20;

enum _FileReceipt { saved, uncertain, incomplete }

typedef _RecordedFile = ({String name, int size, _FileReceipt state});
typedef _FileKey = (int, int);

enum _SourceChoice {
  add('加入待发'),
  changed('请重新选择'),
  uncertain('请先核实'),
  duplicate('列表已有同名项'),
  full('列表已满');

  const _SourceChoice(this.label);
  final String label;
}

/// 只记录该次传输结束时的事实。不能保存远端信息、位置、摘要、文件引用、
/// 协议错误原文或可被后续重试改写的进度对象。
final class _FileHistory {
  _FileHistory({
    required this.number,
    required this.receiving,
    required this.nearby,
    required this.cancelled,
    required this.confirmed,
    required this.uncertain,
    required List<DirectProgressItem> items,
  })  : time = DateTime.now(),
        files = List.unmodifiable([
          for (final (index, item) in items.indexed)
            (
              name: item.name,
              size: item.size,
              state: index < confirmed
                  ? _FileReceipt.saved
                  : index == confirmed && uncertain
                      ? _FileReceipt.uncertain
                      : _FileReceipt.incomplete
            )
        ]);
  final int number, confirmed;
  final bool receiving, nearby, cancelled, uncertain;
  final DateTime time;
  final List<_RecordedFile> files;

  String get outcome {
    if (uncertain) return '待核实';
    if (confirmed == files.length) return '成功';
    if (cancelled) return '已取消';
    return confirmed == 0 ? '失败' : '部分完成';
  }

  String get clock => [time.hour, time.minute, time.second]
      .map((n) => n.toString().padLeft(2, '0'))
      .join(':');
}

/// 各批次以独立编号定位。历史界面只返回选择，不持有路径或操作传输。
final class _HistoryAction {
  const _HistoryAction.use(this.file);
  const _HistoryAction.clear() : file = null;
  final _FileKey? file;
}
