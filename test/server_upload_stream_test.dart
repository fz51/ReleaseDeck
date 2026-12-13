import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/server_files.dart';
import 'package:releasedeck/server_transfer_stream.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late File file;
  setUp(() async {
    final folder = await Directory.systemTemp.createTemp('rd-upload-hash-');
    addTearDown(() => folder.delete(recursive: true));
    file = File.fromUri(folder.uri.resolve('file.bin'));
  });

  test('无清单时整件核验覆盖空件、写入边界和摘要窗口边界', () async {
    for (final length in [
      0,
      1,
      65535,
      65536,
      65537,
      131071,
      131072,
      131073,
      262161
    ]) {
      final data = Uint8List(length);
      for (var i = 0; i < length; i++) {
        data[i] = (17 * i + (i >> 7)) & 255;
      }
      await file.writeAsBytes(data);
      final input = await file.open();
      final output = BytesBuilder();
      final progress = <int>[];
      Uint8List? view;
      try {
        final digest = await sendSftpStream(
            source: input,
            size: length,
            segments: null,
            write: (bytes, offset) async {
              expect(offset, output.length);
              expect(bytes.length, inInclusiveRange(1, 65536));
              view = bytes;
              // Let the caller try to reuse this window before acknowledgement.
              await Future<void>.delayed(Duration.zero);
              output.add(bytes);
            },
            check: () {},
            progress: progress.add);
        expect(digest, sha256.convert(data).toString());
        expect(output.takeBytes(), data);
        expect(progress.length, (length + 65535) ~/ 65536);
        if (length > 0) {
          expect(progress.last, length);
          expect(view!.buffer.asUint8List().every((x) => x == 0), isTrue);
        }
      } finally {
        await input.close();
      }
    }
  });

  for (final failure in ['short source', 'rejected write', 'cancel']) {
    test('发送流停止并清空缓冲 $failure', () async {
      const size = 131072;
      final bytes = Uint8List(failure == 'short source' ? size - 1 : size);
      bytes.fillRange(0, bytes.length, 17);
      await file.writeAsBytes(bytes);
      final input = await file.open();
      var writes = 0;
      var acknowledged = 0;
      Uint8List? view;
      try {
        await expectLater(
            sendSftpStream(
                source: input,
                size: size,
                segments: null,
                write: (bytes, offset) async {
                  writes++;
                  view = bytes;
                  if (failure == 'rejected write') {
                    throw const ServerTransferFailure('fixture');
                  }
                },
                check: () {
                  if (failure == 'cancel' && acknowledged > 0) {
                    throw const ServerTransferFailure('cancel',
                        cancelled: true);
                  }
                },
                progress: (n) => acknowledged = n),
            throwsA(isA<ServerTransferFailure>()));
        expect(acknowledged, failure == 'cancel' ? 65536 : 0);
        expect(writes, failure == 'short source' ? 0 : 1);
        if (view != null) {
          expect(view!.buffer.asUint8List().every((n) => n == 0), isTrue);
        }
      } finally {
        await input.close();
      }
    });
  }
}
