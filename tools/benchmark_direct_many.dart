// Standalone desktop Dart AOT, compiled beside ReleaseDeckCore. One fresh
// manual RD1 pairing per batch, both endpoints on IPv4 loopback. Round 0 is
// warmup. Source generation and independent destination reads are not timed.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:releasedeck/direct_transfer.dart';
import 'package:releasedeck/private_workspace.dart';

const _count = 32, _size = 32 * 1024;

void _check(bool ok) {
  if (!ok) throw StateError('Batch verification failed');
}

String _name(int i) => 'item-$i.bin';

Future<void> _trial(int round, Directory root, List<File> sources,
    List<String> expected) async {
  final inbox = await root.createTemp('inbox-');
  final tx = DirectTransfer(), rx = DirectTransfer();
  final watch = Stopwatch();
  var preparedUs = 0, offerUs = 0, savedUs = 0, receiptUs = 0;
  var saved = 0, confirmed = 0;
  try {
    tx.onPrepared = (done, total) {
      _check(total == _count && done >= 0 && done <= total && preparedUs == 0);
      if (done == total) preparedUs = watch.elapsedMicroseconds;
    };
    final code = await rx.listenBatch(InternetAddress.loopbackIPv4,
        accept: (offers) async {
      _check(offerUs == 0 && preparedUs > 0 && offers.length == _count);
      offerUs = watch.elapsedMicroseconds;
      for (final (i, offer) in offers.indexed) {
        _check(offer.name == _name(i) &&
            offer.size == _size &&
            offer.sha256 == expected[i] &&
            offer.peer == InternetAddress.loopbackIPv4.address);
      }
      return inbox;
    }, onSaved: (i) {
      _check(i == saved && confirmed == saved);
      saved++;
      if (saved == _count) savedUs = watch.elapsedMicroseconds;
    });
    _check(code.startsWith('RD1-'));
    watch.start();
    await Future.wait<void>([
      rx.receivedBatch.then<void>((_) {}),
      tx.sendBatch(code, sources, onSaved: (i) {
        _check(i == confirmed && saved == confirmed + 1);
        confirmed++;
        if (confirmed == _count) receiptUs = watch.elapsedMicroseconds;
      }),
    ], eagerError: true)
        .timeout(const Duration(minutes: 2));
    watch.stop();

    final files = await rx.receivedBatch;
    _check(saved == _count &&
        confirmed == _count &&
        files.length == _count &&
        preparedUs > 0 &&
        preparedUs <= offerUs &&
        offerUs <= savedUs &&
        savedUs <= receiptUs &&
        receiptUs <= watch.elapsedMicroseconds);
    final target = Directory(await inbox.resolveSymbolicLinks());
    _check(await target.list(followLinks: false).length == _count);
    for (final (i, file) in files.indexed) {
      _check(file.uri == target.uri.resolve(_name(i)) &&
          await FileSystemEntity.type(file.path, followLinks: false) ==
              FileSystemEntityType.file &&
          await file.length() == _size &&
          (await sha256.bind(file.openRead()).single).toString() ==
              expected[i]);
    }
    stdout.writeln(jsonEncode({
      'round': round,
      'files': _count,
      'bytes': _count * _size,
      'preparedUs': preparedUs,
      'offerUs': offerUs,
      'savedUs': savedUs,
      'receiptUs': receiptUs,
      'us': watch.elapsedMicroseconds,
      'verified': true,
    }));
  } finally {
    tx.cancel();
    rx.cancel();
    await inbox.delete(recursive: true);
  }
}

Future<void> main(List<String> args) async {
  Directory? root;
  try {
    final trials = args.isEmpty ? 1 : int.parse(args.single);
    _check(trials >= 1 && trials <= 20);
    root = privateWorkspace(Directory.systemTemp, 'rd-many-benchmark-');
    final sources = <File>[];
    final expected = <String>[];
    for (var i = 0; i < _count; i++) {
      final data = Uint8List(_size);
      for (var j = 0; j < _size; j++) {
        data[j] = (j * 31 + (j >> 8) + i * 17) & 255;
      }
      expected.add(sha256.convert(data).toString());
      sources.add(await File.fromUri(root.uri.resolve(_name(i)))
          .writeAsBytes(data, flush: true));
    }
    _check(expected.toSet().length == _count);
    for (var round = 0; round <= trials; round++) {
      await _trial(round, root, sources, expected);
    }
  } catch (_) {
    stderr.writeln('{"error":"benchmark_failed"}');
    exitCode = 1;
  } finally {
    try {
      await root?.delete(recursive: true);
    } catch (_) {
      stderr.writeln('{"error":"benchmark_cleanup_failed"}');
      exitCode = 1;
    }
  }
}
