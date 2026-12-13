// Linux AOT interoperability check. Compile the same source at two revisions
// and run the intended receiver with --trusted-sender /absolute/path/to/peer.
// The code is passed only to the local child via stdin. Neither process handles
// external files or accepts a network address from command-line arguments.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:releasedeck/direct_transfer.dart';

const _mib = 1024 * 1024, _size = 64 * _mib + 71;
const _name = 'release-fixture.bin';
const _expected =
    'fd8455776ef973bce9aa092dcf76f9bc0e194f84f059415ddb34383a86d85d6e';
const _limit = Duration(minutes: 3);

void _check(bool ok) {
  if (!ok) throw StateError('invalid test result');
}

class _Progress {
  int position = 0, count = 0;
  void record(int value, int total) {
    _check(total == _size && position < total);
    position = (position + 65536).clamp(0, total);
    _check(value == position);
    count++;
  }

  void verify() => _check(position == _size && count == 1025);
}

Future<void> _send(Directory home, DirectTransfer tx) async {
  final code = stdin.readLineSync(encoding: ascii) ?? '';
  _check(RegExp(r'^RD1-[A-Za-z0-9_-]{51}$').hasMatch(code));
  final address = base64Url.decode('${code.substring(4)}=');
  _check(InternetAddress.fromRawAddress(address.sublist(0, 4)).address ==
      InternetAddress.loopbackIPv4.address);

  final file = File.fromUri(home.uri.resolve(_name));
  final sink = await file.open(mode: FileMode.writeOnly);
  try {
    final block = Uint8List(_mib);
    for (var i = 0; i < block.length; i++) {
      block[i] = (i * 31 + (i >> 16)) & 255;
    }
    for (var index = 0; index <= 64; index++) {
      block[0] = index;
      await sink.writeFrom(block, 0, index == 64 ? 71 : _mib);
    }
    await sink.flush();
  } finally {
    await sink.close();
  }
  final progress = _Progress();
  final watch = Stopwatch()..start();
  await tx.send(code, file, onProgress: progress.record).timeout(_limit);
  watch.stop();
  progress.verify();
  stdout.writeln(jsonEncode({
    'acknowledgedFrames': progress.count,
    'us': watch.elapsedMicroseconds,
    'senderMaxRss': ProcessInfo.maxRss,
  }));
}

Future<void> _receive(Directory home, DirectTransfer rx, String sender) async {
  // Run only a separate, explicitly trusted local build, with its own Go core.
  final binary = File(sender);
  _check(binary.isAbsolute &&
      await binary.resolveSymbolicLinks() == sender &&
      await FileSystemEntity.type(sender, followLinks: false) ==
          FileSystemEntityType.file);
  final progress = _Progress();
  final code =
      await rx.listen(InternetAddress.loopbackIPv4, accept: (offer) async {
    _check(offer.peer == InternetAddress.loopbackIPv4.address &&
        offer.name == _name &&
        offer.size == _size &&
        offer.sha256 == _expected);
    return home;
  }, onProgress: progress.record);
  final child = await Process.start(sender, const ['--send-fixture'],
      workingDirectory: binary.parent.path,
      includeParentEnvironment: false,
      environment: {'TMPDIR': home.parent.path});
  var exited = false;
  final exit = child.exitCode.then((status) {
    exited = true;
    return status;
  });
  try {
    final summary = child.stdout.transform(utf8.decoder).join();
    final silent = child.stderr.isEmpty;
    summary.ignore();
    silent.ignore();
    child.stdin.writeln(code);
    await child.stdin.close();
    await Future.wait<void>([
      rx.received.then<void>((_) {}),
      exit.then<void>((status) => _check(status == 0)),
    ], eagerError: true)
        .timeout(_limit);
    _check(await silent);
    final result = jsonDecode(await summary) as Map<String, dynamic>;
    final elapsed = result['us'] as int;
    final memory = result['senderMaxRss'] as int;
    progress.verify();
    _check(result['acknowledgedFrames'] == progress.count &&
        elapsed > 0 &&
        memory > 0);
    final accepted = await rx.received;
    _check(accepted.uri == home.uri.resolve(_name) &&
        await home.list(followLinks: false).length == 1 &&
        await accepted.length() == _size &&
        (await sha256.bind(accepted.openRead()).single).toString() ==
            _expected);
    stdout.writeln(jsonEncode({
      'bytes': _size,
      'frames': progress.count,
      'us': elapsed,
      'senderMaxRss': memory,
      'receiverMaxRss': ProcessInfo.maxRss,
      'verified': true,
    }));
  } finally {
    if (!exited) child.kill(ProcessSignal.sigkill);
    await exit;
  }
}

Future<void> main(List<String> args) async {
  final transfer = DirectTransfer();
  Directory? home;
  try {
    _check(Platform.isLinux);
    home = await Directory.systemTemp.createTemp('rd-peer-');
    if (args.length == 1 && args.single == '--send-fixture') {
      await _send(home, transfer);
    } else {
      _check(args.length == 2 && args.first == '--trusted-sender');
      await _receive(home, transfer, args.last);
    }
  } catch (_) {
    stderr.writeln('Local peer verification failed.');
    exitCode = 1;
  } finally {
    transfer.cancel();
    if (home != null) await home.delete(recursive: true);
  }
}
