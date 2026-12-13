import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/core_engine.dart';

enum _Case {
  preOrder(false),
  preChanged(false),
  postOrder(true),
  postChanged(true),
  postCancel(true);

  const _Case(this.post);
  final bool post;
}

Future<void> _exercise(_Case scenario, bool deployment) async {
  final tmp = await Directory.systemTemp.createTemp('rd-parallel-');
  addTearDown(() => tmp.delete(recursive: true));
  final root = Directory(await tmp.resolveSymbolicLinks());
  final samples = [
    for (var i = 0; i < 9; i++) [i, 17, 42, 99]
  ];
  final files = [
    for (final (i, data) in samples.indexed)
      await File.fromUri(root.uri.resolve('PRIVATE-$i.bin')).writeAsBytes(data)
  ];
  final index = {for (final (i, file) in files.indexed) file.path: i};
  final counts = List.filled(files.length, 0);
  final starts = List.filled(files.length, 0);
  final phase = scenario.post ? 2 : 1;
  final cancel = Completer<void>();
  final fourEntered = Completer<void>();
  final releaseFirst = Completer<void>();
  final releasePeers = Completer<void>();
  final peersFinished = Completer<void>();
  var active = 0, peak = 0, finished = 0;
  final owner = Zone.current;

  // Only delay the selected metadata calls. Canonical paths, native hashing,
  // file contents and the final metadata all come from the real filesystem.
  Future<FileStat> stat(String path) async {
    final i = index[path];
    if (i == null || ++counts[i] != phase) {
      return owner.run(() => FileStat.stat(path));
    }
    active++;
    if (active > peak) peak = active;
    if (active == 4 && !fourEntered.isCompleted) fourEntered.complete();
    try {
      await (i == 0 ? releaseFirst.future : releasePeers.future);
      return await owner.run(() => FileStat.stat(path));
    } finally {
      active--;
      if (i > 0 && i < 4 && ++finished == 3) peersFinished.complete();
    }
  }

  const core = ReleaseCore.instance;
  Future<List<String>> request() async {
    if (!deployment) {
      return core.digests([for (final file in files) (file: file, size: 4)],
          cancel: cancel.future);
    }
    final checks = await core.deployment([
      for (final (i, file) in files.indexed)
        (file: file, size: 4, archive: i.isOdd)
    ], cancel: cancel.future);
    // Invalid ZIPs should be reported against the original selected indices.
    expect(checks.map((e) => e.archive?.problem),
        [for (var i = 0; i < samples.length; i++) i.isOdd ? 'format' : null]);
    return [for (final check in checks) check.sha256];
  }

  var settled = false;
  final outcome =
      IOOverrides.runZoned(request, stat: stat, fseGetType: (path, follow) {
    final i = index[path];
    if (i != null) starts[i]++;
    return owner.run(() => FileSystemEntity.type(path, followLinks: follow));
  })
          .then<Object>((value) => value, onError: (Object error) => error)
          .whenComplete(() => settled = true);
  final firstGroup = [
    for (var i = 0; i < files.length; i++) i < 4 ? phase : phase - 1
  ];
  try {
    await fourEntered.future.timeout(const Duration(seconds: 5));
    expect(counts, firstGroup);
    if (scenario == _Case.preChanged) {
      await files[1].writeAsBytes([7]);
    } else if (scenario == _Case.postChanged) {
      final before = await files[1].lastModified();
      await files[1].writeAsBytes([8, 8, 8, 8], flush: true);
      await files[1]
          .setLastModified(before.subtract(const Duration(minutes: 1)));
      expect(await files[1].length(), 4);
    } else if (scenario == _Case.postCancel) {
      cancel.complete();
    }
    releasePeers.complete();
    await peersFinished.future.timeout(const Duration(seconds: 5));
    // Drain the consumers of all three stat results while file zero is held.
    await Future<void>.delayed(Duration.zero);
    expect(settled, isFalse, reason: '首件还在读取，错误或取消也必须等该组收尾');
    expect(active, 1);
    expect(starts, firstGroup, reason: '下一组不能提前访问路径');
  } finally {
    if (!releasePeers.isCompleted) releasePeers.complete();
    releaseFirst.complete();
    await outcome;
  }
  final result = await outcome;
  expect(active, 0);
  expect(peak, 4);
  if (scenario == _Case.preOrder || scenario == _Case.postOrder) {
    expect(
        result, [for (final data in samples) sha256.convert(data).toString()]);
    expect(counts, List.filled(files.length, 2));
  } else {
    final message = scenario == _Case.postCancel ? '操作已取消' : '读取期间制品已改变';
    expect(
        result,
        isA<FormatException>()
            .having((e) => e.message, 'message', message)
            .having((e) => e.source, 'source', isNull));
    expect(counts, firstGroup);
    expect(starts, firstGroup);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final deployment in [false, true]) {
    for (final scenario in _Case.values) {
      test(
          '${deployment ? 'deployment' : 'digests'} · ${scenario.name} · 元数据每组四件，等齐且保序',
          () => _exercise(scenario, deployment));
    }
  }
}
