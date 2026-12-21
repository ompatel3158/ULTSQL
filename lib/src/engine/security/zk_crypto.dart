import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import '../cache/aes_crypt.dart';
import '../cache/crypto_security.dart';

/// Authenticated searchable field encryption enclave using AES-256-CTR (with
/// fresh random 16-byte IV per encryption) and domain-separated HMAC-SHA256
/// blind indexing + integrity authentication.
class ZkCryptoEnclave {
  static const String _formatPrefix = 'v2:';

  static ({Uint8List encKey, Uint8List blindKey, Uint8List macKey}) _deriveFieldKeys(
    String secretKey,
  ) {
    final master = Uint8List.fromList(sha256.convert(utf8.encode(secretKey)).bytes);
    final encKey = CryptoSecurity.deriveSubkey(master, 'zk_field_enc');
    final blindKey = CryptoSecurity.deriveSubkey(master, 'zk_field_blind');
    final macKey = CryptoSecurity.deriveSubkey(master, 'zk_field_mac');
    CryptoSecurity.wipe(master);
    return (encKey: encKey, blindKey: blindKey, macKey: macKey);
  }

  static String _toHex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static Uint8List _fromHex(String hexStr) {
    final clean = hexStr.replaceAll(' ', '');
    if (clean.length % 2 != 0 || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(clean)) {
      throw const FormatException('Invalid hex ciphertext.');
    }
    final bytes = Uint8List(clean.length ~/ 2);
    for (int i = 0; i < bytes.length; i++) {
      bytes[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return bytes;
  }

  static Uint8List _computeBlindIndex(Uint8List blindKey, String plaintext) {
    return Uint8List.fromList(Hmac(sha256, blindKey).convert(utf8.encode(plaintext)).bytes);
  }

  /// Encrypts plaintext field into `iv (16B) || blindTag (32B) || ciphertext || mac (32B)`.
  static Uint8List encryptField(String plaintext, String secretKey) {
    final keys = _deriveFieldKeys(secretKey);
    final aes = AesCtr(keys.encKey);
    try {
      final iv = CryptoSecurity.generateIv(16);
      final blindTag = _computeBlindIndex(keys.blindKey, plaintext);
      final ciphertext = Uint8List.fromList(utf8.encode(plaintext));
      aes.cryptWithIv(iv, ciphertext);

      final body = Uint8List(16 + 32 + ciphertext.length);
      body.setRange(0, 16, iv);
      body.setRange(16, 48, blindTag);
      body.setRange(48, body.length, ciphertext);

      final mac = Hmac(sha256, keys.macKey).convert(body).bytes;
      final out = Uint8List(body.length + 32);
      out.setRange(0, body.length, body);
      out.setRange(body.length, out.length, mac);
      return out;
    } finally {
      aes.wipe();
      CryptoSecurity.wipe(keys.encKey);
      CryptoSecurity.wipe(keys.blindKey);
      CryptoSecurity.wipe(keys.macKey);
    }
  }

  /// Encrypts plaintext field to a versioned hex-encoded string.
  static String encryptFieldToHex(String plaintext, String secretKey) {
    return '$_formatPrefix${_toHex(encryptField(plaintext, secretKey))}';
  }

  /// Verifies HMAC integrity and decrypts a versioned hex-encoded ciphertext back to plaintext.
  static String decryptHexField(String hexStr, String secretKey) {
    final rawHex = hexStr.startsWith(_formatPrefix)
        ? hexStr.substring(_formatPrefix.length)
        : hexStr;
    final bytes = _fromHex(rawHex);
    if (bytes.length < 80) {
      throw const FormatException('Encrypted field payload too short or corrupted.');
    }
    final keys = _deriveFieldKeys(secretKey);
    final aes = AesCtr(keys.encKey);
    try {
      final body = Uint8List.sublistView(bytes, 0, bytes.length - 32);
      final expectedMac = Uint8List.sublistView(bytes, bytes.length - 32, bytes.length);
      final computedMac = Hmac(sha256, keys.macKey).convert(body).bytes;
      if (!CryptoSecurity.constantTimeEquals(computedMac, expectedMac)) {
        throw const FormatException('Encrypted field authentication failed.');
      }
      final iv = Uint8List.sublistView(bytes, 0, 16);
      final ciphertext = Uint8List.fromList(bytes.sublist(48, bytes.length - 32));
      aes.cryptWithIv(iv, ciphertext);
      return utf8.decode(ciphertext);
    } finally {
      aes.wipe();
      CryptoSecurity.wipe(keys.encKey);
      CryptoSecurity.wipe(keys.blindKey);
      CryptoSecurity.wipe(keys.macKey);
    }
  }

  /// Matches ciphertext against a search prompt using the HMAC-SHA256 blind index
  /// after verifying the ciphertext MAC in constant time.
  static bool queryEncryptedField(
    Uint8List ciphertext,
    String searchPrompt,
    String secretKey,
  ) {
    if (ciphertext.length < 80) return false;
    final keys = _deriveFieldKeys(secretKey);
    try {
      final body = Uint8List.sublistView(ciphertext, 0, ciphertext.length - 32);
      final expectedMac =
          Uint8List.sublistView(ciphertext, ciphertext.length - 32, ciphertext.length);
      final computedMac = Hmac(sha256, keys.macKey).convert(body).bytes;
      if (!CryptoSecurity.constantTimeEquals(computedMac, expectedMac)) {
        return false;
      }
      final storedBlind = Uint8List.sublistView(ciphertext, 16, 48);
      final expectedBlind = _computeBlindIndex(keys.blindKey, searchPrompt);
      return CryptoSecurity.constantTimeEquals(storedBlind, expectedBlind);
    } finally {
      CryptoSecurity.wipe(keys.encKey);
      CryptoSecurity.wipe(keys.blindKey);
      CryptoSecurity.wipe(keys.macKey);
    }
  }

  /// Queries a versioned hex-encoded field against a search prompt.
  static bool queryField(
    String ciphertext,
    String searchPrompt,
    String secretKey,
  ) {
    final rawHex = ciphertext.startsWith(_formatPrefix)
        ? ciphertext.substring(_formatPrefix.length)
        : ciphertext;
    try {
      final bytes = _fromHex(rawHex);
      return queryEncryptedField(bytes, searchPrompt, secretKey);
    } on FormatException {
      return false;
    }
  }
}
