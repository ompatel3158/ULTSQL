import 'dart:typed_data';

/// Pure-Dart AES-256 Block Cipher and CTR Mode implementation.
class Aes256 {
  static final List<int> sBox = [
    0x63,
    0x7c,
    0x77,
    0x7b,
    0xf2,
    0x6b,
    0x6f,
    0xc5,
    0x30,
    0x01,
    0x67,
    0x2b,
    0xfe,
    0xd7,
    0xab,
    0x76,
    0xca,
    0x82,
    0xc9,
    0x7d,
    0xfa,
    0x59,
    0x47,
    0xf0,
    0xad,
    0xd4,
    0xa2,
    0xaf,
    0x9c,
    0xa4,
    0x72,
    0xc0,
    0xb7,
    0xfd,
    0x93,
    0x26,
    0x36,
    0x3f,
    0xf7,
    0xcc,
    0x34,
    0xa5,
    0xe5,
    0xf1,
    0x71,
    0xd8,
    0x31,
    0x15,
    0x04,
    0xc7,
    0x23,
    0xc3,
    0x18,
    0x96,
    0x05,
    0x9a,
    0x07,
    0x12,
    0x80,
    0xe2,
    0xeb,
    0x27,
    0xb2,
    0x75,
    0x09,
    0x83,
    0x2c,
    0x1a,
    0x1b,
    0x6e,
    0x5a,
    0xa0,
    0x52,
    0x3b,
    0xd6,
    0xb3,
    0x29,
    0xe3,
    0x2f,
    0x84,
    0x53,
    0xd1,
    0x00,
    0xed,
    0x20,
    0xfc,
    0xb1,
    0x5b,
    0x6a,
    0xcb,
    0xbe,
    0x39,
    0x4a,
    0x4c,
    0x58,
    0xcf,
    0xd0,
    0xef,
    0xaa,
    0xfb,
    0x43,
    0x4d,
    0x33,
    0x85,
    0x45,
    0xf9,
    0x02,
    0x7f,
    0x50,
    0x3c,
    0x9f,
    0xa8,
    0x51,
    0xa3,
    0x40,
    0x8f,
    0x92,
    0x9d,
    0x38,
    0xf5,
    0xbc,
    0xb6,
    0xda,
    0x21,
    0x10,
    0xff,
    0xf3,
    0xd2,
    0xcd,
    0x0c,
    0x13,
    0xec,
    0x5f,
    0x97,
    0x44,
    0x17,
    0xc4,
    0xa7,
    0x7e,
    0x3d,
    0x64,
    0x5d,
    0x19,
    0x73,
    0x60,
    0x81,
    0x4f,
    0xdc,
    0x22,
    0x2a,
    0x90,
    0x88,
    0x46,
    0xee,
    0xb8,
    0x14,
    0xde,
    0x5e,
    0x0b,
    0xdb,
    0xe0,
    0x32,
    0x3a,
    0x0a,
    0x49,
    0x06,
    0x24,
    0x5c,
    0xc2,
    0xd3,
    0xac,
    0x62,
    0x91,
    0x95,
    0xe4,
    0x79,
    0xe7,
    0xc8,
    0x37,
    0x6d,
    0x8d,
    0xd5,
    0x4e,
    0xa9,
    0x6c,
    0x56,
    0xf4,
    0xea,
    0x65,
    0x7a,
    0xae,
    0x08,
    0xba,
    0x78,
    0x25,
    0x2e,
    0x1c,
    0xa6,
    0xb4,
    0xc6,
    0xe8,
    0xdd,
    0x74,
    0x1f,
    0x4b,
    0xbd,
    0x8b,
    0x8a,
    0x70,
    0x3e,
    0xb5,
    0x66,
    0x48,
    0x03,
    0xf6,
    0x0e,
    0x61,
    0x35,
    0x57,
    0xb9,
    0x86,
    0xc1,
    0x1d,
    0x9e,
    0xe1,
    0xf8,
    0x98,
    0x11,
    0x69,
    0xd9,
    0x8e,
    0x94,
    0x9b,
    0x1e,
    0x87,
    0xe9,
    0xce,
    0x55,
    0x28,
    0xdf,
    0x8c,
    0xa1,
    0x89,
    0x0d,
    0xbf,
    0xe6,
    0x42,
    0x68,
    0x41,
    0x99,
    0x2d,
    0x0f,
    0xb0,
    0x54,
    0xbb,
    0x16,
  ];

  final Uint32List _expandedKey;

  Aes256(Uint8List key) : _expandedKey = _expandKey(key);

  static Uint32List _expandKey(Uint8List key) {
    if (key.length != 32) {
      throw ArgumentError.value(
        key.length,
        'key.length',
        'AES-256 requires a 32-byte key.',
      );
    }
    final keyBytes = Uint8List.fromList(key);

    final w = Uint32List(60);
    for (int i = 0; i < 8; i++) {
      w[i] =
          (keyBytes[i * 4] << 24) |
          (keyBytes[i * 4 + 1] << 16) |
          (keyBytes[i * 4 + 2] << 8) |
          keyBytes[i * 4 + 3];
    }

    final rcon = [
      0,
      0x01,
      0x02,
      0x04,
      0x08,
      0x10,
      0x20,
      0x40,
      0x80,
      0x1B,
      0x36,
    ];

    for (int i = 8; i < 60; i++) {
      int temp = w[i - 1];
      if (i % 8 == 0) {
        temp = ((temp << 8) & 0xFFFFFFFF) | (temp >>> 24);
        temp =
            (sBox[(temp >> 24) & 0xFF] << 24) |
            (sBox[(temp >> 16) & 0xFF] << 16) |
            (sBox[(temp >> 8) & 0xFF] << 8) |
            sBox[temp & 0xFF];
        temp ^= (rcon[i ~/ 8] << 24);
      } else if (i % 8 == 4) {
        temp =
            (sBox[(temp >> 24) & 0xFF] << 24) |
            (sBox[(temp >> 16) & 0xFF] << 16) |
            (sBox[(temp >> 8) & 0xFF] << 8) |
            sBox[temp & 0xFF];
      }
      w[i] = w[i - 8] ^ temp;
    }
    keyBytes.fillRange(0, keyBytes.length, 0);
    return w;
  }

  /// Zeroizes the expanded round-key schedule in memory.
  void wipe() {
    _expandedKey.fillRange(0, _expandedKey.length, 0);
  }

  static final Uint32List _te0 = _buildTe(0);
  static final Uint32List _te1 = _buildTe(1);
  static final Uint32List _te2 = _buildTe(2);
  static final Uint32List _te3 = _buildTe(3);

  static Uint32List _buildTe(int idx) {
    final table = Uint32List(256);
    for (int i = 0; i < 256; i++) {
      final s = sBox[i];
      final s2 = _mul2(s);
      final s3 = s2 ^ s;
      switch (idx) {
        case 0:
          table[i] = (s2 << 24) | (s << 16) | (s << 8) | s3;
          break;
        case 1:
          table[i] = (s3 << 24) | (s2 << 16) | (s << 8) | s;
          break;
        case 2:
          table[i] = (s << 24) | (s3 << 16) | (s2 << 8) | s;
          break;
        default:
          table[i] = (s << 24) | (s << 16) | (s3 << 8) | s2;
          break;
      }
    }
    return table;
  }

  /// Encrypts four big-endian 32-bit state words directly into [dest].
  void encryptWords(int w0, int w1, int w2, int w3, Uint8List dest, int destOff) {
    final rk = _expandedKey;
    final te0 = _te0;
    final te1 = _te1;
    final te2 = _te2;
    final te3 = _te3;
    final sb = sBox;

    int s0 = w0 ^ rk[0];
    int s1 = w1 ^ rk[1];
    int s2 = w2 ^ rk[2];
    int s3 = w3 ^ rk[3];

    for (int r = 1; r < 14; r++) {
      final k = r * 4;
      final t0 =
          te0[(s0 >> 24) & 0xFF] ^
          te1[(s1 >> 16) & 0xFF] ^
          te2[(s2 >> 8) & 0xFF] ^
          te3[s3 & 0xFF] ^
          rk[k];
      final t1 =
          te0[(s1 >> 24) & 0xFF] ^
          te1[(s2 >> 16) & 0xFF] ^
          te2[(s3 >> 8) & 0xFF] ^
          te3[s0 & 0xFF] ^
          rk[k + 1];
      final t2 =
          te0[(s2 >> 24) & 0xFF] ^
          te1[(s3 >> 16) & 0xFF] ^
          te2[(s0 >> 8) & 0xFF] ^
          te3[s1 & 0xFF] ^
          rk[k + 2];
      final t3 =
          te0[(s3 >> 24) & 0xFF] ^
          te1[(s0 >> 16) & 0xFF] ^
          te2[(s1 >> 8) & 0xFF] ^
          te3[s2 & 0xFF] ^
          rk[k + 3];
      s0 = t0;
      s1 = t1;
      s2 = t2;
      s3 = t3;
    }

    final o0 =
        ((sb[(s0 >> 24) & 0xFF] << 24) |
            (sb[(s1 >> 16) & 0xFF] << 16) |
            (sb[(s2 >> 8) & 0xFF] << 8) |
            sb[s3 & 0xFF]) ^
        rk[56];
    final o1 =
        ((sb[(s1 >> 24) & 0xFF] << 24) |
            (sb[(s2 >> 16) & 0xFF] << 16) |
            (sb[(s3 >> 8) & 0xFF] << 8) |
            sb[s0 & 0xFF]) ^
        rk[57];
    final o2 =
        ((sb[(s2 >> 24) & 0xFF] << 24) |
            (sb[(s3 >> 16) & 0xFF] << 16) |
            (sb[(s0 >> 8) & 0xFF] << 8) |
            sb[s1 & 0xFF]) ^
        rk[58];
    final o3 =
        ((sb[(s3 >> 24) & 0xFF] << 24) |
            (sb[(s0 >> 16) & 0xFF] << 16) |
            (sb[(s1 >> 8) & 0xFF] << 8) |
            sb[s2 & 0xFF]) ^
        rk[59];

    dest[destOff] = (o0 >> 24) & 0xFF;
    dest[destOff + 1] = (o0 >> 16) & 0xFF;
    dest[destOff + 2] = (o0 >> 8) & 0xFF;
    dest[destOff + 3] = o0 & 0xFF;

    dest[destOff + 4] = (o1 >> 24) & 0xFF;
    dest[destOff + 5] = (o1 >> 16) & 0xFF;
    dest[destOff + 6] = (o1 >> 8) & 0xFF;
    dest[destOff + 7] = o1 & 0xFF;

    dest[destOff + 8] = (o2 >> 24) & 0xFF;
    dest[destOff + 9] = (o2 >> 16) & 0xFF;
    dest[destOff + 10] = (o2 >> 8) & 0xFF;
    dest[destOff + 11] = o2 & 0xFF;

    dest[destOff + 12] = (o3 >> 24) & 0xFF;
    dest[destOff + 13] = (o3 >> 16) & 0xFF;
    dest[destOff + 14] = (o3 >> 8) & 0xFF;
    dest[destOff + 15] = o3 & 0xFF;
  }

  void encryptBlock(Uint8List src, int srcOff, Uint8List dest, int destOff) {
    final w0 =
        (src[srcOff] << 24) |
        (src[srcOff + 1] << 16) |
        (src[srcOff + 2] << 8) |
        src[srcOff + 3];
    final w1 =
        (src[srcOff + 4] << 24) |
        (src[srcOff + 5] << 16) |
        (src[srcOff + 6] << 8) |
        src[srcOff + 7];
    final w2 =
        (src[srcOff + 8] << 24) |
        (src[srcOff + 9] << 16) |
        (src[srcOff + 10] << 8) |
        src[srcOff + 11];
    final w3 =
        (src[srcOff + 12] << 24) |
        (src[srcOff + 13] << 16) |
        (src[srcOff + 14] << 8) |
        src[srcOff + 15];
    encryptWords(w0, w1, w2, w3, dest, destOff);
  }

  static int _mul2(int b) {
    return ((b << 1) ^ (((b & 0x80) != 0) ? 0x1B : 0)) & 0xFF;
  }
}

/// AES-256 CTR Mode stream/page encryption
class AesCtr {
  final Aes256 aes;

  AesCtr(Uint8List key) : aes = Aes256(key);

  /// Performs CTR encrypt/decrypt in-place on data.
  void cryptPage(int pageId, Uint8List data) {
    final keystream = Uint8List(16);
    final c0 = (pageId >> 32) & 0xFFFFFFFF;
    final c1 = pageId & 0xFFFFFFFF;
    int c2 = 0;
    int c3 = 0;

    final blocksCount = data.length ~/ 16;
    for (int blockIdx = 0; blockIdx < blocksCount; blockIdx++) {
      aes.encryptWords(c0, c1, c2, c3, keystream, 0);
      final offset = blockIdx * 16;
      data[offset] ^= keystream[0];
      data[offset + 1] ^= keystream[1];
      data[offset + 2] ^= keystream[2];
      data[offset + 3] ^= keystream[3];
      data[offset + 4] ^= keystream[4];
      data[offset + 5] ^= keystream[5];
      data[offset + 6] ^= keystream[6];
      data[offset + 7] ^= keystream[7];
      data[offset + 8] ^= keystream[8];
      data[offset + 9] ^= keystream[9];
      data[offset + 10] ^= keystream[10];
      data[offset + 11] ^= keystream[11];
      data[offset + 12] ^= keystream[12];
      data[offset + 13] ^= keystream[13];
      data[offset + 14] ^= keystream[14];
      data[offset + 15] ^= keystream[15];
      c3 = (c3 + 1) & 0xFFFFFFFF;
      if (c3 == 0) c2 = (c2 + 1) & 0xFFFFFFFF;
    }

    final rem = data.length & 15;
    if (rem > 0) {
      aes.encryptWords(c0, c1, c2, c3, keystream, 0);
      final offset = blocksCount * 16;
      for (int j = 0; j < rem; j++) {
        data[offset + j] ^= keystream[j];
      }
    }
    keystream.fillRange(0, 16, 0);
  }

  /// Performs CTR encrypt/decrypt in-place using a unique 16-byte IV/nonce.
  void cryptWithIv(Uint8List iv, Uint8List data) {
    if (iv.length != 16) {
      throw ArgumentError.value(iv.length, 'iv.length', 'AES-CTR IV must be 16 bytes.');
    }
    int c0 = (iv[0] << 24) | (iv[1] << 16) | (iv[2] << 8) | iv[3];
    int c1 = (iv[4] << 24) | (iv[5] << 16) | (iv[6] << 8) | iv[7];
    int c2 = (iv[8] << 24) | (iv[9] << 16) | (iv[10] << 8) | iv[11];
    int c3 = (iv[12] << 24) | (iv[13] << 16) | (iv[14] << 8) | iv[15];
    final keystream = Uint8List(16);

    final fullBlocks = data.length ~/ 16;
    for (int blockIdx = 0; blockIdx < fullBlocks; blockIdx++) {
      aes.encryptWords(c0, c1, c2, c3, keystream, 0);
      final offset = blockIdx * 16;
      data[offset] ^= keystream[0];
      data[offset + 1] ^= keystream[1];
      data[offset + 2] ^= keystream[2];
      data[offset + 3] ^= keystream[3];
      data[offset + 4] ^= keystream[4];
      data[offset + 5] ^= keystream[5];
      data[offset + 6] ^= keystream[6];
      data[offset + 7] ^= keystream[7];
      data[offset + 8] ^= keystream[8];
      data[offset + 9] ^= keystream[9];
      data[offset + 10] ^= keystream[10];
      data[offset + 11] ^= keystream[11];
      data[offset + 12] ^= keystream[12];
      data[offset + 13] ^= keystream[13];
      data[offset + 14] ^= keystream[14];
      data[offset + 15] ^= keystream[15];
      c3 = (c3 + 1) & 0xFFFFFFFF;
      if (c3 == 0) {
        c2 = (c2 + 1) & 0xFFFFFFFF;
        if (c2 == 0) {
          c1 = (c1 + 1) & 0xFFFFFFFF;
          if (c1 == 0) {
            c0 = (c0 + 1) & 0xFFFFFFFF;
          }
        }
      }
    }

    final rem = data.length & 15;
    if (rem > 0) {
      aes.encryptWords(c0, c1, c2, c3, keystream, 0);
      final offset = fullBlocks * 16;
      for (int j = 0; j < rem; j++) {
        data[offset + j] ^= keystream[j];
      }
    }
    keystream.fillRange(0, 16, 0);
  }

  /// Zeroizes the underlying AES-256 expanded key schedule.
  void wipe() => aes.wipe();
}
