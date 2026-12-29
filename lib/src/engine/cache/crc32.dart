import 'dart:typed_data';

/// High-Performance IEEE 802.3 CRC32 using Slicing-by-8 (Kounavis & Berry 2005).
/// Processes 8 bytes per loop iteration from an 8 KB L1-resident table set.
class Crc32 {
  static final List<Uint32List> _tables = _generateTables();

  static List<Uint32List> _generateTables() {
    final t0 = Uint32List(256);
    for (int i = 0; i < 256; i++) {
      int c = i;
      for (int k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
      }
      t0[i] = c;
    }
    final tables = List<Uint32List>.generate(8, (idx) => idx == 0 ? t0 : Uint32List(256));
    for (int i = 0; i < 256; i++) {
      int c = t0[i];
      for (int t = 1; t < 8; t++) {
        c = (c >>> 8) ^ t0[c & 0xff];
        tables[t][i] = c;
      }
    }
    return tables;
  }

  /// Calculates the 32-bit IEEE 802.3 CRC checksum of a byte buffer.
  static int compute(Uint8List buffer, [int offset = 0, int? length]) {
    final end = offset + (length ?? (buffer.length - offset));
    final t0 = _tables[0];
    final t1 = _tables[1];
    final t2 = _tables[2];
    final t3 = _tables[3];
    final t4 = _tables[4];
    final t5 = _tables[5];
    final t6 = _tables[6];
    final t7 = _tables[7];

    int crc = 0xffffffff;
    int i = offset;
    final limit8 = end - 7;
    while (i < limit8) {
      crc ^= buffer[i] |
          (buffer[i + 1] << 8) |
          (buffer[i + 2] << 16) |
          (buffer[i + 3] << 24);
      crc = t7[crc & 0xff] ^
          t6[(crc >>> 8) & 0xff] ^
          t5[(crc >>> 16) & 0xff] ^
          t4[(crc >>> 24) & 0xff] ^
          t3[buffer[i + 4]] ^
          t2[buffer[i + 5]] ^
          t1[buffer[i + 6]] ^
          t0[buffer[i + 7]];
      i += 8;
    }
    while (i < end) {
      crc = (crc >>> 8) ^ t0[(crc ^ buffer[i]) & 0xff];
      i++;
    }
    return (crc ^ 0xffffffff) & 0xffffffff;
  }
}
