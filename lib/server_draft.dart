import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'server_checksum.dart';
import 'server_compare.dart';
import 'server_connection.dart' show ServerFile;
import 'server_entries.dart';
import 'server_files.dart';
import 'server_preview.dart';
import 'server_target.dart' show serverTargetRootAllowed;

abstract interface class ServerDraftSession {
  Future<ServerDraft> openDraft(ServerFile file,
      {required bool Function() isCurrent});
  Future<ServerTransferResult> saveDraft(
      ServerDraft draft, String name, String text,
      {required bool Function() isCurrent,
      required Future<void> Function() checkIdentity});
}

const _sensitive = ServerPreviewFailure('含敏感内容、隐藏字符或脱敏标记，不能编辑或另存。请勿在副本中填写凭据。');
const _format = ServerPreviewFailure('仅支持完整 UTF-8 文本，且须统一使用 LF 或 CRLF 换行。');
const _large = ServerPreviewFailure('副本须为 64 KiB 以内的非空文本，最多 4096 行。');
final _types = RegExp(
    r'\.(?:conf|config|cnf|cfg|ini|txt|md|properties|toml|xml|json|ya?ml|service|draft)$',
    caseSensitive: false);
final _unsafeTree =
    RegExp(r'^/(?:usr/local/(?:bin|sbin|etc|lib|lib64)|var/lib)/');
final _invisible = RegExp(r'[\p{Cf}\p{Zl}\p{Zp}\uFFFD]', unicode: true);
final _masked =
    RegExp(r'\[REDACTED|(?:^|\s)(?:Bearer|Basic)\s+\*+', caseSensitive: false);

bool canDraft(ServerFile file) {
  try {
    checkServerPreview(file);
    checkServerChecksum(file);
  } on ServerPreviewFailure {
    return false;
  } on ServerChecksumFailure {
    return false;
  }
  return file.path.lastIndexOf('/') > 0 &&
      _types.hasMatch(file.name) &&
      (file.mode! & 0xfe00) == 0x8000 &&
      serverTargetRootAllowed(file.path) &&
      !_unsafeTree.hasMatch(file.path) &&
      !file.path
          .substring(1)
          .split('/')
          .any((part) => serverFileNameError(part) != null);
}

void _validateText(String text) {
  if (text.length > serverPreviewLimit ||
      '\n'.allMatches(text).length + (text.endsWith('\n') ? 0 : 1) > 4096) {
    throw _large;
  }
  if (_masked.hasMatch(text) ||
      _invisible.hasMatch(text) ||
      serverPreviewDisplay(text) != text) throw _sensitive;
  if (utf8.decode(utf8.encode(text)) != text) throw _format;
}

/// Editor text uses LF. No unmasked preview bytes leave the SFTP reader.
/// Reconstructing the approved bytes must reproduce the *raw* digest, including
/// the BOM and line endings. Reject mixed endings and any lossy redaction.
final class ServerDraft {
  const ServerDraft._(this.file, this.text, this.sha256, this.crlf, this.bom);
  final ServerFile file;
  final String text, sha256;
  final bool crlf, bom;

  factory ServerDraft.verified(
      ServerFile file, String display, String rawSha256) {
    if (!canDraft(file)) throw const ServerPreviewFailure('当前条目不支持编辑副本。');
    _validateText(display);
    final length = utf8.encode(display).length;
    final lines = '\n'.allMatches(display).length;
    for (final crlf in [false, if (lines != 0) true]) {
      final missing = file.size - length - (crlf ? lines : 0);
      if (missing != 0 && missing != 3) continue;
      final draft = ServerDraft._(file, display, rawSha256, crlf, missing == 3);
      final bytes = draft._encode(display);
      try {
        if (crypto.sha256.convert(bytes).toString() == rawSha256) return draft;
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
    }
    throw _format;
  }

  String get encoding => 'UTF-8${bom ? " BOM" : ""} · ${crlf ? "CRLF" : "LF"}';
  String pathFor(String name) =>
      '${file.path.substring(0, file.path.lastIndexOf("/"))}/$name';

  Uint8List _encode(String value) {
    final raw = crlf ? value.replaceAll('\n', '\r\n') : value;
    return utf8.encode(bom ? '\ufeff$raw' : raw);
  }

  Uint8List checkedBytes(String name, String value) {
    final dest = ServerFile(
        name: name,
        path: pathFor(name),
        mode: 0x8180,
        uid: file.uid,
        gid: file.gid,
        modified: file.modified);
    if (serverFileNameError(name) != null ||
        !name.endsWith('.draft') ||
        file.name.toLowerCase() == name.toLowerCase() ||
        !canDraft(dest)) {
      throw const ServerEntryFailure('请使用同目录下的新文件名，以 .draft 结尾，不含隐藏或敏感名称。');
    }
    if (value == text) throw const ServerEntryFailure('内容没有变化。');
    _validateText(value);
    if (value.trim().isEmpty) throw _large;
    final bytes = _encode(value);
    if (bytes.length > serverPreviewLimit) {
      bytes.fillRange(0, bytes.length, 0);
      throw _large;
    }
    return bytes;
  }

  Future<DraftReview> review(String name, String value,
      {CompareSteps? compute}) async {
    final bytes = checkedBytes(name, value);
    final String digest;
    try {
      digest = crypto.sha256.convert(bytes).toString();
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
    final diff = await ComparedText.forDraft(text, value, compute: compute);
    return DraftReview._(this, name, value, diff, bytes.length, digest);
  }
}

final class DraftReview {
  const DraftReview._(
      this.original, this.name, this.text, this.diff, this.size, this.sha256);
  final ServerDraft original;
  final String name, text, sha256;
  final ComparedText diff;
  final int size;
  String get path => original.pathFor(name);
}
