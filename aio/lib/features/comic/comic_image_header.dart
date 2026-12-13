import 'dart:typed_data';
import 'dart:ui';

/// Fast, zero-dependency binary header dimension parser for PNG, JPEG, WebP, GIF, and BMP.
/// Used by [ComicReaderPage] to lock exact webtoon aspect ratios immediately on load
/// (preventing scroll jitter) and detect wide double-page spreads (`w > h * 1.05`) in
/// smart dual-page mode without waiting for full bitmap decode.
Size? decodeComicImageHeaderSize(Uint8List bytes) {
  if (bytes.length < 10) return null;

  // 1. PNG: 8-byte signature + IHDR chunk (width @ 16..19, height @ 20..23 BE)
  if (bytes.length >= 24 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    final w = _readUint32BE(bytes, 16);
    final h = _readUint32BE(bytes, 20);
    if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
    return null;
  }

  // 2. GIF: "GIF87a" or "GIF89a", width @ 6..7 LE, height @ 8..9 LE
  if (bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38) {
    final w = _readUint16LE(bytes, 6);
    final h = _readUint16LE(bytes, 8);
    if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
    return null;
  }

  // 3. WebP: "RIFF" .... "WEBP"
  if (bytes.length >= 30 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    final c0 = bytes[12];
    final c1 = bytes[13];
    final c2 = bytes[14];
    final c3 = bytes[15];

    // VP8X (extended): width-1 @ 24..26 (24-bit LE), height-1 @ 27..29 (24-bit LE)
    if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x58) {
      final w = 1 + _readUint24LE(bytes, 24);
      final h = 1 + _readUint24LE(bytes, 27);
      if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
      return null;
    }

    // VP8L (lossless): signature byte 0x2F @ 20, 14-bit width-1 & height-1 @ 21..24
    if (c0 == 0x56 &&
        c1 == 0x50 &&
        c2 == 0x38 &&
        c3 == 0x4C &&
        bytes[20] == 0x2F) {
      final b0 = bytes[21];
      final b1 = bytes[22];
      final b2 = bytes[23];
      final b3 = bytes[24];
      final w = 1 + (((b1 & 0x3F) << 8) | b0);
      final h = 1 + (((b3 & 0x0F) << 10) | (b2 << 2) | ((b1 & 0xC0) >> 6));
      if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
      return null;
    }

    // VP8 (lossy): start code 9D 01 2A @ 23..25, 14-bit width @ 26..27, height @ 28..29
    if (c0 == 0x56 &&
        c1 == 0x50 &&
        c2 == 0x38 &&
        c3 == 0x20 &&
        bytes[23] == 0x9D &&
        bytes[24] == 0x01 &&
        bytes[25] == 0x2A) {
      final w = _readUint16LE(bytes, 26) & 0x3FFF;
      final h = _readUint16LE(bytes, 28) & 0x3FFF;
      if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
      return null;
    }
  }

  // 4. JPEG: SOI 0xFF 0xD8, scan markers for SOF0..SOF15 (except DHT/JPG/DAC)
  if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
    int offset = 2;
    while (offset + 4 < bytes.length) {
      if (bytes[offset] != 0xFF) {
        offset++;
        continue;
      }
      while (offset < bytes.length && bytes[offset] == 0xFF) {
        offset++;
      }
      if (offset >= bytes.length) break;
      final marker = bytes[offset++];
      // Standalone markers without length
      if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD9)) {
        if (marker == 0xD9) break; // EOI
        continue;
      }
      if (offset + 2 > bytes.length) break;
      final segLen = _readUint16BE(bytes, offset);
      if (segLen < 2 || offset + segLen > bytes.length) break;

      final isSof = (marker >= 0xC0 && marker <= 0xCF) &&
          marker != 0xC4 &&
          marker != 0xC8 &&
          marker != 0xCC;
      if (isSof && segLen >= 7 && offset + 7 <= bytes.length) {
        final h = _readUint16BE(bytes, offset + 3);
        final w = _readUint16BE(bytes, offset + 5);
        if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
        return null;
      }
      offset += segLen;
    }
  }

  // 5. BMP: "BM" header (14B) + DIB header (width @ 18..21, height @ 22..25 LE)
  if (bytes.length >= 26 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
    final dibSize = _readUint32LE(bytes, 14);
    if (dibSize >= 40) {
      final w = _readInt32LE(bytes, 18).abs();
      final h = _readInt32LE(bytes, 22).abs();
      if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
    } else if (dibSize == 12 && bytes.length >= 22) {
      final w = _readUint16LE(bytes, 18);
      final h = _readUint16LE(bytes, 20);
      if (w > 0 && h > 0) return Size(w.toDouble(), h.toDouble());
    }
    return null;
  }

  return null;
}

int _readUint16BE(Uint8List b, int o) => (b[o] << 8) | b[o + 1];
int _readUint16LE(Uint8List b, int o) => b[o] | (b[o + 1] << 8);
int _readUint24LE(Uint8List b, int o) =>
    b[o] | (b[o + 1] << 8) | (b[o + 2] << 16);
int _readUint32BE(Uint8List b, int o) =>
    (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
int _readUint32LE(Uint8List b, int o) =>
    b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
int _readInt32LE(Uint8List b, int o) {
  final u = _readUint32LE(b, o);
  return u >= 0x80000000 ? u - 0x100000000 : u;
}
