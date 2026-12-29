import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'aes_crypt.dart';

/// Specifies how page authentication (HMAC-SHA256) tags are persisted.
enum AuthEnvelopeMode {
  /// Stores a 32-byte HMAC-SHA256 tag in the last 32 bytes of the 4096-byte page
  /// (payload restricted to 4064 bytes). Self-contained, crash-safe, atomic.
  inPage,

  /// Preserves full 4096 bytes per page for data; HMAC-SHA256 tags are written
  /// to a companion `$tableName.auth` file indexed by `pageId * 32`.
  companion,
}

/// Thrown when encrypted database pages fail cryptographic authentication
/// (detecting unauthorized disk tampering, bit corruption, or page manipulation).
class DatabaseIntegrityException implements Exception {
  final String message;
  final int? pageId;
  final String? filePath;

  DatabaseIntegrityException(this.message, {this.pageId, this.filePath});

  @override
  String toString() =>
      'DatabaseIntegrityException: $message' +
      (pageId != null ? ' (Page ID: $pageId)' : '') +
      (filePath != null ? ' in $filePath' : '');
}

/// Holds derived AES-256 encryption key and HMAC-SHA256 authentication key.
class DerivedKeys {
  final Uint8List encKey;
  final Uint8List authKey;

  DerivedKeys({required this.encKey, required this.authKey});

  /// Cryptographically wipes keys from memory.
  void wipe() {
    encKey.fillRange(0, encKey.length, 0);
    authKey.fillRange(0, authKey.length, 0);
  }
}

/// Application-layer page encryption and authenticated envelopes for ULTSQL.
///
/// Implements:
/// - PBKDF2-HMAC-SHA256 Key Derivation with salt (default 100,000 rounds).
/// - Authenticated Page Envelopes (AES-256-CTR + HMAC-SHA256).
/// - Active bit-tamper detection and page-swap replay prevention.
/// - Memory zeroization.
class CryptoSecurity {
  /// Default PBKDF2 key derivation iterations.
  static const int defaultIterations = 100000;

  /// Generates cryptographically secure pseudo-random salt.
  static Uint8List generateSalt([int length = 16]) {
    final rng = Random.secure();
    final salt = Uint8List(length);
    for (int i = 0; i < length; i++) {
      salt[i] = rng.nextInt(256);
    }
    return salt;
  }

  /// Derives 64 bytes (32-byte encKey + 32-byte authKey) using PBKDF2-HMAC-SHA256.
  static DerivedKeys pbkdf2DeriveKeys(
    String passphrase,
    Uint8List salt, {
    int iterations = defaultIterations,
  }) {
    final passwordBytes = utf8.encode(passphrase);
    final hmacSha256 = Hmac(sha256, passwordBytes);

    // Block 1: 32 bytes for AES-256 Encryption Key
    final block1 = _pbkdf2Block(hmacSha256, salt, iterations, 1);
    // Block 2: 32 bytes for HMAC-SHA256 Authentication Key
    final block2 = _pbkdf2Block(hmacSha256, salt, iterations, 2);

    return DerivedKeys(encKey: block1, authKey: block2);
  }

  static Uint8List _pbkdf2Block(
    Hmac prf,
    Uint8List salt,
    int iterations,
    int blockIndex,
  ) {
    // Salt || INT_32_BE(blockIndex)
    final input = Uint8List(salt.length + 4);
    input.setRange(0, salt.length, salt);
    final bd = ByteData.sublistView(input, salt.length, salt.length + 4);
    bd.setUint32(0, blockIndex, Endian.big);

    // U_1 = PRF(P, Salt || INT(i))
    var u = Uint8List.fromList(prf.convert(input).bytes);
    final result = Uint8List.fromList(u);

    // U_2 ... U_c
    for (int c = 1; c < iterations; c++) {
      u = Uint8List.fromList(prf.convert(u).bytes);
      for (int k = 0; k < result.length; k++) {
        result[k] ^= u[k];
      }
    }
    return result;
  }

  /// Generates a cryptographically secure random IV/nonce.
  static Uint8List generateIv([int length = 16]) => generateSalt(length);

  /// Derives a domain-separated 32-byte subkey using HMAC-SHA256.
  /// Prevents keystream/MAC reuse across files (`security.meta`, `catalog.db`,
  /// `wal.log`, table files, index files).
  static Uint8List deriveSubkey(Uint8List masterKey, String domain) {
    final hmac = Hmac(sha256, masterKey);
    return Uint8List.fromList(hmac.convert(utf8.encode(domain)).bytes);
  }

  static final Uint8List _hmacHeader4 = Uint8List(4);
  static final ByteData _hmacHeader4Bd = ByteData.sublistView(_hmacHeader4);

  /// Computes a 32-byte HMAC-SHA256 tag over `pageId || iv || ciphertext`.
  /// Including both `pageId` and the per-write `iv` prevents cross-page swap
  /// attacks and IV tampering/removal.
  /// Streams the three segments directly into HMAC-SHA256 without allocating
  /// or copying a combined page-sized buffer.
  static Uint8List computePageHmacWithIv(
    Uint8List authKey,
    int pageId,
    Uint8List iv,
    Uint8List ciphertext, [
    Hmac? cachedHmac,
  ]) {
    final hmac = cachedHmac ?? Hmac(sha256, authKey);
    Digest? result;
    final sink = hmac.startChunkedConversion(_SingleDigestSink((d) => result = d));
    _hmacHeader4Bd.setUint32(0, pageId, Endian.big);
    sink.add(_hmacHeader4);
    sink.add(iv);
    sink.add(ciphertext);
    sink.close();
    final b = result!.bytes;
    return b is Uint8List ? b : Uint8List.fromList(b);
  }

  /// Constant-time verification of HMAC-SHA256 tag over `pageId || iv || ciphertext`.
  static bool verifyPageHmacWithIv(
    Uint8List authKey,
    int pageId,
    Uint8List iv,
    Uint8List ciphertext,
    List<int> expectedTag, [
    Hmac? cachedHmac,
  ]) {
    if (expectedTag.length != 32) return false;
    final calculated = computePageHmacWithIv(authKey, pageId, iv, ciphertext, cachedHmac);
    return constantTimeEquals(calculated, expectedTag);
  }

  /// Computes a 32-byte HMAC-SHA256 tag over `pageId || ciphertext`.
  /// Including `pageId` prevents cross-page swap attacks.
  static Uint8List computePageHmac(
    Uint8List authKey,
    int pageId,
    Uint8List ciphertext,
  ) {
    final hmac = Hmac(sha256, authKey);
    final pageHeader = ByteData(4)..setUint32(0, pageId, Endian.big);
    final payload = Uint8List(4 + ciphertext.length);
    payload.setRange(0, 4, pageHeader.buffer.asUint8List());
    payload.setRange(4, 4 + ciphertext.length, ciphertext);
    return Uint8List.fromList(hmac.convert(payload).bytes);
  }

  /// Constant-time verification of HMAC-SHA256 tag.
  static bool verifyPageHmac(
    Uint8List authKey,
    int pageId,
    Uint8List ciphertext,
    List<int> expectedTag,
  ) {
    if (expectedTag.length != 32) return false;
    final calculated = computePageHmac(authKey, pageId, ciphertext);
    return constantTimeEquals(calculated, expectedTag);
  }

  /// Compares two byte lists in constant time to prevent timing side-channel leaks.
  static bool constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    int diff = 0;
    for (int i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  /// Cryptographically zeroes a buffer in memory.
  static void wipe(Uint8List buffer) {
    buffer.fillRange(0, buffer.length, 0);
  }

  static const List<int> _envMagic = [
    0x55, 0x4c, 0x54, 0x45, 0x4e, 0x56, 0x32, 0x00, // "ULTENV2\0"
  ];

  /// Encrypts an auxiliary file payload using AES-256-CTR (fresh random 16B IV)
  /// and HMAC-SHA256 authentication with domain-separated subkeys.
  /// Wire format: `ULTENV2\0 (8B) || iv (16B) || ciphertext || mac (32B)`.
  static Uint8List encryptEnvelopeBytes(
    Uint8List plaintext,
    Uint8List masterEncKey,
    Uint8List masterAuthKey,
    String domain,
  ) {
    final encSub = deriveSubkey(masterEncKey, '$domain:enc');
    final authSub = deriveSubkey(masterAuthKey, '$domain:auth');
    final aes = AesCtr(encSub);
    try {
      final iv = generateIv(16);
      final ciphertext = Uint8List.fromList(plaintext);
      aes.cryptWithIv(iv, ciphertext);

      final body = Uint8List(_envMagic.length + 16 + ciphertext.length);
      body.setRange(0, _envMagic.length, _envMagic);
      body.setRange(_envMagic.length, _envMagic.length + 16, iv);
      body.setRange(_envMagic.length + 16, body.length, ciphertext);

      final mac = Hmac(sha256, authSub).convert(body).bytes;
      final out = Uint8List(body.length + 32);
      out.setRange(0, body.length, body);
      out.setRange(body.length, out.length, mac);
      return out;
    } finally {
      aes.wipe();
      wipe(encSub);
      wipe(authSub);
    }
  }

  /// Verifies and decrypts a file produced by [encryptEnvelopeBytes].
  /// Throws [DatabaseIntegrityException] on format mismatch, tampering, or wrong key.
  static Uint8List decryptEnvelopeBytes(
    Uint8List fileBytes,
    Uint8List masterEncKey,
    Uint8List masterAuthKey,
    String domain, {
    String? filePath,
  }) {
    if (fileBytes.length < _envMagic.length + 16 + 32) {
      throw DatabaseIntegrityException(
        'Encrypted auxiliary file truncated or missing envelope header.',
        filePath: filePath,
      );
    }
    for (int i = 0; i < _envMagic.length; i++) {
      if (fileBytes[i] != _envMagic[i]) {
        throw DatabaseIntegrityException(
          'Auxiliary file is missing authenticated encryption envelope.',
          filePath: filePath,
        );
      }
    }
    final encSub = deriveSubkey(masterEncKey, '$domain:enc');
    final authSub = deriveSubkey(masterAuthKey, '$domain:auth');
    final aes = AesCtr(encSub);
    try {
      final body = Uint8List.sublistView(fileBytes, 0, fileBytes.length - 32);
      final expectedMac = Uint8List.sublistView(
        fileBytes,
        fileBytes.length - 32,
        fileBytes.length,
      );
      final computedMac = Hmac(sha256, authSub).convert(body).bytes;
      if (!constantTimeEquals(computedMac, expectedMac)) {
        throw DatabaseIntegrityException(
          'Auxiliary file authentication failed (tampered or wrong passphrase).',
          filePath: filePath,
        );
      }
      final iv = Uint8List.sublistView(
        fileBytes,
        _envMagic.length,
        _envMagic.length + 16,
      );
      final plaintext = Uint8List.fromList(
        fileBytes.sublist(_envMagic.length + 16, fileBytes.length - 32),
      );
      aes.cryptWithIv(iv, plaintext);
      return plaintext;
    } finally {
      aes.wipe();
      wipe(encSub);
      wipe(authSub);
    }
  }
}

class _SingleDigestSink implements Sink<Digest> {
  final void Function(Digest) onDigest;
  _SingleDigestSink(this.onDigest);

  @override
  void add(Digest data) => onDigest(data);

  @override
  void close() {}
}
