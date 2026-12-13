// Standalone desktop AOT. Only the IPv4 loopback interface and a temporary
// synthetic source are used. No peer, session code or path is recorded.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:releasedeck/direct_transfer.dart';

const _size = 8 * 1024 * 1024 + 71;

Future<void> main(List<String> args) async {
  final trials = args.isEmpty ? 3 : int.parse(args.single);
  if (trials < 1 || trials > 20) throw ArgumentError('1..20 trials');
  final root = await Directory.systemTemp.createTemp('rd-local-bench-');
  try {
    final data = Uint8List(_size);
    for (var i = 0; i < data.length; i++) {
      data[i] = (i * 31 + (i >> 16)) & 255;
    }
    final expected = sha256.convert(data).toString();
    final source = await File.fromUri(root.uri.resolve('local.bin'))
        .writeAsBytes(data, flush: true);
    for (var round = 0; round <= trials; round++) {
      final folder = await root.createTemp('inbox-');
      final tx = DirectTransfer(), rx = DirectTransfer();
      final watch = Stopwatch();
      var offerUs = 0, lastDataUs = 0, sent = 0, received = 0;
      var last = 0, gap = 0;
      void tick() {
        final now = watch.elapsedMicroseconds;
        if (now - last > gap) gap = now - last;
        last = now;
      }

      final code =
          await rx.listen(InternetAddress.loopbackIPv4, accept: (offer) async {
        offerUs = watch.elapsedMicroseconds;
        if (offer.size != _size || offer.sha256 != expected) {
          throw StateError('Wrong offer');
        }
        return folder;
      }, onProgress: (n, _) {
        received = n;
        if (n == _size) lastDataUs = watch.elapsedMicroseconds;
      });
      watch.start();
      final timer =
          Timer.periodic(const Duration(milliseconds: 4), (_) => tick());
      try {
        await Future.wait<void>([
          rx.received.then((_) {}),
          tx.send(code, source, onProgress: (n, _) => sent = n)
        ], eagerError: true)
            .timeout(const Duration(minutes: 2));
        watch.stop();
        timer.cancel();
        tick();
        final result = await rx.received;
        if (received != _size ||
            sent != _size ||
            offerUs <= 0 ||
            lastDataUs < offerUs ||
            await result.length() != _size ||
            (await sha256.bind(result.openRead()).single).toString() !=
                expected) {
          throw StateError('Transfer verification failed');
        }
        stdout.writeln(jsonEncode({
          'round': round,
          'bytes': _size,
          'offerUs': offerUs,
          'lastDataUs': lastDataUs,
          'us': watch.elapsedMicroseconds,
          'longestTimerGapUs': gap,
          'verified': true
        }));
      } finally {
        timer.cancel();
        tx.cancel();
        rx.cancel();
        await folder.delete(recursive: true);
      }
    }
  } finally {
    await root.delete(recursive: true);
  }
}
