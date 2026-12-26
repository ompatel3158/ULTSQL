import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import '../cache/crypto_security.dart';

/// Tamper-evident hash-chained audit logger.
/// Each line encodes `prevHash -> entryHash` (SHA-256 or HMAC-SHA256 when keyed),
/// allowing offline verification via [AuditLogger.verifyChain].
class AuditLogger {
  static const String genesisHash =
      '0000000000000000000000000000000000000000000000000000000000000000';

  final String dbPath;
  Uint8List? hmacKey;
  final StringBuffer _buffer = StringBuffer();
  RandomAccessFile? _raf;
  bool _pendingWrite = false;
  bool redactSensitiveLiterals = true;
  String _lastHash = genesisHash;
  bool _hashLoaded = false;

  AuditLogger(this.dbPath, {this.hmacKey});
  bool enabled = true;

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
  static bool verifyChainWithPassphrase(String dbPath, String passphrase) {
    if (dbPath == ':memory:' || identical(0, 0.0)) return true;
    final metaFile = File('$dbPath/security.meta');
    if (!metaFile.existsSync()) {
      throw DatabaseIntegrityException(
        'Missing security.meta; cannot derive audit HMAC key.',
        filePath: metaFile.path,
      );
    }
    final json = jsonDecode(metaFile.readAsStringSync()) as Map<String, dynamic>;
    final salt = base64Decode(json['salt'] as String);
    final iterations =
        (json['iterations'] as num?)?.toInt() ?? CryptoSecurity.defaultIterations;
    final derived = CryptoSecurity.pbkdf2DeriveKeys(
      passphrase,
      salt,
      iterations: iterations,
    );
    final auditKey = CryptoSecurity.deriveSubkey(derived.authKey, 'audit.log.hmac');
    try {
      return verifyChain(dbPath, hmacKey: auditKey);
    } finally {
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

  void _writeBufferSync() {
    if (_buffer.isEmpty) return;
    try {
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
