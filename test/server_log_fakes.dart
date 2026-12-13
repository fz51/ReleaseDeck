import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:releasedeck/server_logs.dart';

class MemoryLogs implements ServerLogSession {
  MemoryLogs(String text, {this.block = 7})
      : bytes = utf8.encode(text).toList(growable: true);
  List<int> bytes;
  final int block;
  final offsets = <int>[];
  @override
  Future<ServerLogRead> readLog(String path, {ServerLogCursor? cursor}) async {
    final start = cursor?.offset ?? 0;
    offsets.add(start);
    final end = min(bytes.length, start + block);
    final head = min(256, bytes.length);
    return ServerLogRead(
        path: path,
        start: start,
        size: bytes.length,
        bytes: Uint8List.fromList(bytes.sublist(start, end)),
        prefix: Uint8List.fromList(bytes.sublist(max(0, start - 128), start)),
        headLength: head,
        headHash: sha256.convert(bytes.sublist(0, head)).toString());
  }
}
