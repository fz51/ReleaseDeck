import 'package:flutter/material.dart';

Future<String?> chooseServerBookmark(BuildContext context,
    {required String endpoint,
    required List<String> paths,
    required Future<String?> Function(String) remove}) {
  final items = [...paths];
  var busy = false;
  String? error;
  return showDialog<String>(
      context: context,
      builder: (dialog) => StatefulBuilder(
          builder: (dialog, update) => AlertDialog(
                title: const Text('常用目录'),
                content: SizedBox(
                    width: 520,
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(endpoint),
                          const SizedBox(height: 8),
                          const Text('点击“定位”才读取远端目录；取消收藏只修改本机记录。'),
                          if (error != null)
                            Text(error!,
                                style: TextStyle(
                                    color: Theme.of(dialog).colorScheme.error)),
                          const SizedBox(height: 8),
                          if (items.isEmpty)
                            const Text('尚无收藏。在文件页读取目录后可收藏当前位置。')
                          else
                            ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxHeight: 320),
                                child: ListView(shrinkWrap: true, children: [
                                  for (final path in items)
                                    Padding(
                                        padding: const EdgeInsets.symmetric(
                                            vertical: 4),
                                        child: Row(children: [
                                          Expanded(
                                              child:
                                                  Text(path, softWrap: true)),
                                          TextButton(
                                              key: ValueKey(
                                                  'server.bookmark.locate.$path'),
                                              onPressed: busy
                                                  ? null
                                                  : () => Navigator.pop(
                                                      dialog, path),
                                              child: const Text('定位')),
                                          IconButton(
                                              key: ValueKey(
                                                  'server.bookmark.remove.$path'),
                                              tooltip: '取消收藏 $path',
                                              icon: const Icon(Icons
                                                  .bookmark_remove_outlined),
                                              onPressed: busy
                                                  ? null
                                                  : () async {
                                                      update(() {
                                                        busy = true;
                                                        error = null;
                                                      });
                                                      final problem =
                                                          await remove(path);
                                                      if (!dialog.mounted) {
                                                        return;
                                                      }
                                                      update(() {
                                                        busy = false;
                                                        error = problem;
                                                        if (problem == null) {
                                                          items.remove(path);
                                                        }
                                                      });
                                                    }),
                                        ])),
                                ])),
                          if (busy) const LinearProgressIndicator(minHeight: 2),
                        ])),
                actions: [
                  TextButton(
                      onPressed: busy ? null : () => Navigator.pop(dialog),
                      child: const Text('关闭'))
                ],
              )));
}
