part of 'direct_page.dart';

Future<bool?> _showFolderPreview(
    BuildContext context, DirectFolderPreview preview) {
  return showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: const Text('核对文件夹快照'),
      content: SizedBox(
        width: 520,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(children: [
              Icon(Icons.folder_zip_outlined,
                  color: Theme.of(context).colorScheme.primary),
              const SizedBox(width: 8),
              Expanded(
                  child: Text(preview.name,
                      style: Theme.of(context).textTheme.titleMedium)),
            ]),
            const SizedBox(height: 6),
            Text('${preview.files} 个文件 · ${preview.directories} 个目录'),
            Text('文件内容 ${preview.bytes} 字节 · ZIP ${preview.zipBytes} 字节'),
            const SizedBox(height: 12),
            const Text('按下列相对路径发送 ZIP 快照。接收端不会自动解压。'),
            const Divider(),
            SizedBox(
              height: (preview.paths.length * 36.0).clamp(64, 208).toDouble(),
              child: ListView.builder(
                primary: false,
                itemCount: preview.paths.length,
                itemBuilder: (context, index) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                              preview.paths[index].endsWith('/')
                                  ? Icons.folder_outlined
                                  : Icons.description_outlined,
                              size: 18,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant),
                          const SizedBox(width: 8),
                          Expanded(child: Text(preview.paths[index])),
                        ])),
              ),
            ),
            const Divider(),
            const Text('请确认不含敏感信息，自动检查无法识别所有凭据。打包期间请勿修改文件。'),
            const SizedBox(height: 8),
            const Text('确认只会加入待发列表，发送仍需配对和接收方同意。'),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('direct.cancelFolder'),
          onPressed: () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('direct.confirmFolder'),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('确认打包并加入'),
        ),
      ],
    ),
  );
}
