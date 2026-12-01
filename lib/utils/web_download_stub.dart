import 'dart:typed_data';

/// Non-web platforms never call this (they use the share sheet).
void downloadBytes(Uint8List bytes, String fileName, String mimeType) {
  throw UnsupportedError('Browser download is only available on web');
}
