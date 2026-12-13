import 'server_connection.dart';

enum ServerListingSort { name, size, modified }

class ServerListingResult {
  const ServerListingResult(this.files, this.total, this.hidden,
      this.excludedHidden, this.sharedWrites);
  final List<ServerFile> files;
  final int total, hidden, excludedHidden, sharedWrites;
}

/// 只判断上次列表里的普通文件模式位。不能据此推断 ACL、挂载选项
/// 或当前账号对该文件是否有写权限。
bool serverHasSharedWriteBit(ServerFile file) {
  final mode = file.mode;
  return !file.directory &&
      file.regular &&
      !file.link &&
      mode != null &&
      mode >= 0 &&
      mode <= 0xffff &&
      mode & 0xf000 == 0x8000 &&
      mode & 0x12 != 0;
}

int _name(ServerFile a, ServerFile b) {
  var result = a.name.toLowerCase().compareTo(b.name.toLowerCase());
  if (result == 0) result = a.name.compareTo(b.name);
  if (result == 0) result = a.path.compareTo(b.path);
  return result;
}

/// A view over the already-read snapshot. This never resolves paths, reads
/// remote data or mutates the source list; unknown values always sort last.
ServerListingResult serverListing(Iterable<ServerFile> source,
    {String query = '',
    ServerListingSort sort = ServerListingSort.name,
    bool ascending = true,
    bool showHidden = true,
    bool onlySharedWrites = false}) {
  final words = query
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((word) => word.isNotEmpty)
      .toList();
  final files = <ServerFile>[];
  var hidden = 0, total = 0, shared = 0;
  for (final file in source) {
    total++;
    if (file.name.startsWith('.')) {
      hidden++;
      if (!showHidden) continue;
    }
    if (words.isNotEmpty && !words.every(file.name.toLowerCase().contains)) {
      continue;
    }
    final sharedWrite = serverHasSharedWriteBit(file);
    if (sharedWrite) shared++;
    if (!onlySharedWrites || sharedWrite) files.add(file);
  }
  files.sort((a, b) {
    if (a.directory != b.directory) return a.directory ? -1 : 1;
    int? av, bv;
    if (sort == ServerListingSort.size) {
      av = a.regular && !a.directory && !a.link && a.size >= 0 ? a.size : null;
      bv = b.regular && !b.directory && !b.link && b.size >= 0 ? b.size : null;
    } else if (sort == ServerListingSort.modified) {
      av = a.modified;
      bv = b.modified;
    } else {
      final compared = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      if (compared != 0) return ascending ? compared : -compared;
      return _name(a, b);
    }
    if (av == null && bv != null) return 1;
    if (av != null && bv == null) return -1;
    if (av != null && bv != null) {
      final compared = av.compareTo(bv);
      if (compared != 0) return ascending ? compared : -compared;
    }
    return _name(a, b);
  });
  return ServerListingResult(
      List.unmodifiable(files), total, hidden, showHidden ? 0 : hidden, shared);
}
