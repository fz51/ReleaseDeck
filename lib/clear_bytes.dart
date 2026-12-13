import 'dart:typed_data';

// Keep the zero page private. Only the supplied view is overwritten. Dart's
// typed setRange copies in bulk, avoiding a byte-by-byte loop on the UI isolate.
final _zeros = Uint8List(64 * 1024);

void clearBytes(Uint8List bytes) {
  if (bytes.length < 256) {
    bytes.fillRange(0, bytes.length, 0);
    return;
  }
  for (var at = 0; at < bytes.length; at += _zeros.length) {
    final end = at + _zeros.length;
    bytes.setRange(at, end < bytes.length ? end : bytes.length, _zeros);
  }
}
