import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import '../cache/aes_crypt.dart';
import '../cache/crypto_security.dart';

/// Tamper-evident hash-chained audit logger.
/// Each line encodes `prevHash -> entryHash` (SHA-256 or HMAC-SHA256 when keyed),
/// allowing offline verification via [AuditLogger.verifyChain].
class AuditLogger {
  static const String genesisHash =
      '0000000000000000000000000000000000000000000000000000000000000000';

  final String dbPath;
  Uint8List? hmacKey;
  final int? maxLogBytes;
  final int maxRotatedFiles;
  final StringBuffer _buffer = StringBuffer();
  RandomAccessFile? _raf;
  bool _pendingWrite = false;
  bool redactSensitiveLiterals = true;
  String _lastHash = genesisHash;
  bool _hashLoaded = false;

  AuditLogger(
    this.dbPath, {
    this.hmacKey,
    this.maxLogBytes,
    this.maxRotatedFiles = 5,
  });
  bool enabled = true;

  static const int maxPbkdf2Iterations = 2000000;

  static String _redactQuery(String query) {
    return query.replaceAll(RegExp(r"'([^']*)'"), "'***'");
  }

  static String _computeEntryHash(
    String prevHash,
    String timestamp,
    String username,
    String query,
    Uint8List? key,
  ) {
    final sanitizedPayload = '$prevHash|$timestamp|$username|$query';
    final bytes = utf8.encode(sanitizedPayload);
    if (key != null && key.isNotEmpty) {
      return Hmac(sha256, key).convert(bytes).toString();
    }
    return sha256.convert(bytes).toString();
  }

  void _ensureLastHashLoaded() {
    if (_hashLoaded) return;
    _hashLoaded = true;
    if (dbPath == ':memory:' || identical(0, 0.0)) return;
    try {
      final file = File('$dbPath/audit.log');
      if (!file.existsSync()) return;
      final lines = file.readAsLinesSync();
      for (int i = lines.length - 1; i >= 0; i--) {
        final line = lines[i].trim();
        if (line.isEmpty) continue;
        final m = RegExp(r'HASH:([0-9a-f]{64})').firstMatch(line);
        if (m != null) {
          _lastHash = m.group(1)!;
        }
        break;
      }
    } catch (_) {}
  }

  void logQuery(String username, String query, {bool syncFlush = false}) {
    if (!enabled || dbPath == ':memory:' || identical(0, 0.0)) return;
    _ensureLastHashLoaded();
    final sanitizedQuery = (redactSensitiveLiterals ? _redactQuery(query) : query)
        .replaceAll('\r', ' ')
        .replaceAll('\n', ' ');
    final timestamp = DateTime.now().toUtc().toIso8601String();
    final prev = _lastHash;
    final hash = _computeEntryHash(prev, timestamp, username, sanitizedQuery, hmacKey);
    _lastHash = hash;
    _buffer.writeln(
      '[$timestamp] USER: $username | PREV:$prev | HASH:$hash | QUERY: $sanitizedQuery',
    );
    if (syncFlush) {
      flushSync();
      return;
    }
    if (!_pendingWrite) {
      _pendingWrite = true;
      Future.microtask(() {
        _pendingWrite = false;
        _writeBufferSync();
      });
    }
  }

  /// Logs a security-sensitive event (auth success/failure, GRANT/REVOKE, SET USER, etc.)
  /// with immediate synchronous flush to disk.
  void logSecurityEvent(String username, String event) {
    logQuery(username, '[SECURITY] $event', syncFlush: true);
  }

  /// Verifies an encrypted database's HMAC-chained `audit.log` directly from
  /// [passphrase] and `security.meta` without opening the database.
  ///
  /// Enforces iteration bounds (`[defaultIterations, 2000000]`) and verifies
  /// `security.meta`'s HMAC and decrypted verification marker before checking
  /// the audit chain. Throws [DatabaseIntegrityException] if `security.meta`
  /// is missing or has out-of-range PBKDF2 iterations; returns `false` if the
  /// passphrase or HMAC/marker verification fails.
  static bool verifyChainWithPassphrase(String dbPath, String passphrase) {
    if (dbPath == ':memory:' || identical(0, 0.0)) return true;
    final metaFile = File('$dbPath/security.meta');
    if (!metaFile.existsSync()) {
      throw DatabaseIntegrityException(
        'Missing security.meta; cannot derive audit HMAC key.',
        filePath: metaFile.path,
      );
    }
    final meta = jsonDecode(metaFile.readAsStringSync()) as Map<String, dynamic>;
    final version = (meta['version'] as num?)?.toInt() ?? 1;
    final saltB64 = meta['salt'] as String;
    final salt = base64Decode(saltB64);
    final iterations = (meta['iterations'] as num?)?.toInt() ??
        CryptoSecurity.defaultIterations;
    if (iterations < CryptoSecurity.defaultIterations ||
        iterations > maxPbkdf2Iterations) {
      throw DatabaseIntegrityException(
        'security.meta PBKDF2 iterations ($iterations) out of safe bounds '
        '[${CryptoSecurity.defaultIterations}, $maxPbkdf2Iterations].',
        filePath: metaFile.path,
      );
    }
    final modeStr = meta['envelopeMode'] as String? ?? 'inPage';
    final markerB64 = meta['verificationMarker'] as String;
    final markerCiphertext = base64Decode(markerB64);
    final expectedTag = base64Decode(meta['verificationTag'] as String);

    final derived = CryptoSecurity.pbkdf2DeriveKeys(
      passphrase,
      salt,
      iterations: iterations,
    );
    final metaAuthKey =
        CryptoSecurity.deriveSubkey(derived.authKey, 'security.meta.auth');
    final metaEncKey =
        CryptoSecurity.deriveSubkey(derived.encKey, 'security.meta.enc');
    final auditKey =
        CryptoSecurity.deriveSubkey(derived.authKey, 'audit.log.hmac');
    final aes = AesCtr(metaEncKey);
    try {
      const markerText = 'ULTSQL_VERIFY_OK_2026';
      if (version >= 2) {
        final markerIvB64 = meta['markerIv'] as String? ?? '';
        final markerIv = base64Decode(markerIvB64);
        final payload = utf8.encode(
          '$version|$saltB64|$iterations|$modeStr|$markerIvB64|$markerB64',
        );
        final calcTag = Hmac(sha256, metaAuthKey).convert(payload).bytes;
        if (!CryptoSecurity.constantTimeEquals(calcTag, expectedTag)) {
          return false;
        }
        final dec = Uint8List.fromList(markerCiphertext);
        aes.cryptWithIv(markerIv, dec);
        if (utf8.decode(dec, allowMalformed: true) != markerText) {
          return false;
        }
      } else {
        final calcTag =
            Hmac(sha256, derived.authKey).convert(markerCiphertext).bytes;
        if (!CryptoSecurity.constantTimeEquals(calcTag, expectedTag)) {
          return false;
        }
        final dec = Uint8List.fromList(markerCiphertext);
        final legacyAes = AesCtr(derived.encKey);
        try {
          legacyAes.cryptPage(0, dec);
        } finally {
          legacyAes.wipe();
        }
        if (utf8.decode(dec, allowMalformed: true) != markerText) {
          return false;
        }
      }
      return verifyChain(dbPath, hmacKey: auditKey);
    } finally {
      aes.wipe();
      CryptoSecurity.wipe(metaAuthKey);
      CryptoSecurity.wipe(metaEncKey);
      CryptoSecurity.wipe(auditKey);
      derived.wipe();
    }
  }

  /// Verifies the full SHA-256 / HMAC-SHA256 hash chain in `audit.log`.
  static bool verifyChain(String dbPath, {Uint8List? hmacKey}) {
    if (dbPath == ':memory:' || identical(0, 0.0)) return true;
    final file = File('$dbPath/audit.log');
    if (!file.existsSync()) return true;
    final lines = file.readAsLinesSync();
    String expectedPrev = genesisHash;
    final pattern = RegExp(
      r'^\[([^\]]+)\] USER: ([^|]+) \| PREV:([0-9a-f]{64}) \| HASH:([0-9a-f]{64}) \| QUERY: (.*)$',
    );
    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final match = pattern.firstMatch(line);
      if (match == null) return false;
      final ts = match.group(1)!;
      final user = match.group(2)!.trim();
      final prev = match.group(3)!;
      final hash = match.group(4)!;
      final query = match.group(5)!;
      if (prev != expectedPrev) return false;
      final computed = _computeEntryHash(prev, ts, user, query, hmacKey);
      if (computed != hash) return false;
      expectedPrev = hash;
    }
    return true;
  }

  /// Rotates `audit.log` -> `audit.log.1` ... `audit.log.<maxRotatedFiles>`
  /// when [maxLogBytes] is configured and exceeded. Preserves `_lastHash` so
  /// entries written to the new file remain cryptographically chained.
  void rotateIfNeededSync() {
    final limit = maxLogBytes;
    if (limit == null || limit <= 0 || dbPath == ':memory:' || identical(0, 0.0)) {
      return;
    }
    final file = File('$dbPath/audit.log');
    if (!file.existsSync() || file.lengthSync() < limit) return;
    try {
      _raf?.flushSync();
      _raf?.closeSync();
    } catch (_) {}
    _raf = null;
    for (int i = maxRotatedFiles; i >= 1; i--) {
      final src = i == 1 ? file : File('$dbPath/audit.log.${i - 1}');
      final dst = File('$dbPath/audit.log.$i');
      if (src.existsSync()) {
        if (i == maxRotatedFiles && dst.existsSync()) {
          dst.deleteSync();
        }
        src.renameSync(dst.path);
      }
    }
  }

  void _writeBufferSync() {
    if (_buffer.isEmpty) return;
    try {
      rotateIfNeededSync();
      if (_raf == null) {
        final auditFile = File('$dbPath/audit.log');
        if (!auditFile.parent.existsSync()) {
          auditFile.parent.createSync(recursive: true);
        }
        _raf = auditFile.openSync(mode: FileMode.writeOnlyAppend);
      }
      final str = _buffer.toString();
      _buffer.clear();
      _raf!.writeFromSync(utf8.encode(str));
    } catch (_) {}
  }

  void flushSync() {
    _writeBufferSync();
    try {
      _raf?.flushSync();
    } catch (_) {}
  }

  void closeSync() {
    flushSync();
    try {
      _raf?.closeSync();
    } catch (_) {}
    _raf = null;
  }
}
