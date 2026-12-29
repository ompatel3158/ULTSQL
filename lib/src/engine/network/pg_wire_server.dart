import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import '../cache/page_cache.dart';
import '../executor/interpreter.dart';
import '../executor/value.dart';
import '../parser/ast.dart';

/// Embedded PostgreSQL Wire Protocol (Port 5432) TCP server daemon for UltSQL.
///
/// Security defaults:
/// - Binds to `127.0.0.1` by default.
/// - Fail-closed: refuses to start without [password] unless
///   [allowInsecureNoAuth] is explicitly set to `true`.
/// - Uses SCRAM-SHA-256 (RFC 5802 / RFC 7677) challenge-response authentication
///   instead of cleartext password transport.
class _ScramCredentials {
  final Uint8List salt;
  final String saltB64;
  final int iterations;
  final Uint8List storedKey;
  final Uint8List serverKey;

  _ScramCredentials({
    required this.salt,
    required this.saltB64,
    required this.iterations,
    required this.storedKey,
    required this.serverKey,
  });

  factory _ScramCredentials.derive(String password, {int iterations = 4096}) {
    final salt = CryptoSecurity.generateSalt(16);
    final salted = _PgConnectionHandler._pbkdf2Sha256(password, salt, iterations, 32);
    final clientKey = Uint8List.fromList(
      Hmac(sha256, salted).convert(utf8.encode('Client Key')).bytes,
    );
    final storedKey = Uint8List.fromList(sha256.convert(clientKey).bytes);
    final serverKey = Uint8List.fromList(
      Hmac(sha256, salted).convert(utf8.encode('Server Key')).bytes,
    );
    CryptoSecurity.wipe(clientKey);
    CryptoSecurity.wipe(salted);
    return _ScramCredentials(
      salt: salt,
      saltB64: base64Encode(salt),
      iterations: iterations,
      storedKey: storedKey,
      serverKey: serverKey,
    );
  }

  void wipe() {
    CryptoSecurity.wipe(storedKey);
    CryptoSecurity.wipe(serverKey);
  }
}

class PgWireServer {
  final Database db;
  final int port;
  final String address;
  final SecurityContext? securityContext;
  final String username;
  final String? password;
  final int maxMessageBytes;
  final bool allowInsecureNoAuth;
  final int maxConnections;
  final Duration idleTimeout;
  final int maxConnectionsPerWindow;
  final Duration rateLimitWindow;
  ServerSocket? _server;
  _ScramCredentials? _scramCreds;
  int _activeConnections = 0;
  final Map<String, ({int count, DateTime windowStart})> _connRate = {};

  PgWireServer(
    this.db, {
    this.port = 5432,
    this.address = '127.0.0.1',
    this.securityContext,
    this.username = 'postgres',
    this.password,
    this.maxMessageBytes = 16 * 1024 * 1024,
    this.allowInsecureNoAuth = false,
    this.maxConnections = 128,
    this.idleTimeout = const Duration(minutes: 5),
    this.maxConnectionsPerWindow = 200,
    this.rateLimitWindow = const Duration(seconds: 10),
  });

  Future<int> start({bool autoPort = true}) async {
    final hasPassword = password != null && password!.isNotEmpty;
    if (!hasPassword && !allowInsecureNoAuth) {
      throw ArgumentError(
        'PgWireServer requires password unless allowInsecureNoAuth: true is explicitly set.',
      );
    }
    if (hasPassword && _scramCreds == null) {
      // RFC 5802: precompute StoredKey & ServerKey once instead of running PBKDF2 per connection.
      _scramCreds = _ScramCredentials.derive(password!);
    }
    if (!hasPassword && allowInsecureNoAuth) {
      stderr.writeln(
        'WARNING: PgWireServer running without authentication (allowInsecureNoAuth=true). Do not expose outside localhost.',
      );
      db.auditLogger.logSecurityEvent(
        'system',
        'PGWIRE_START_INSECURE_NO_AUTH host=$address port=$port',
      );
    }

    int boundPort = port;
    int attempts = 0;
    while (attempts < 50) {
      try {
        final serverCompleter = Completer<ServerSocket>();
        runZonedGuarded(() {
          ServerSocket.bind(address, boundPort).then((srv) {
            srv.listen(
              _handleConnection,
              onError: (_) {},
              cancelOnError: false,
            );
            if (!serverCompleter.isCompleted) serverCompleter.complete(srv);
          }, onError: (Object e, StackTrace st) {
            if (!serverCompleter.isCompleted) {
              serverCompleter.completeError(e, st);
            }
          });
        }, (error, stack) {
          // Absorb asynchronous SocketException write errors from abruptly
          // disconnected peers so a single client cannot crash the server.
        });
        _server = await serverCompleter.future;
        final actualPort = _server!.port;
        print('PgWireServer listening on $address:$actualPort');
        return actualPort;
      } catch (e) {
        if (!autoPort) rethrow;
        boundPort++;
        attempts++;
      }
    }
    throw SocketException(
      "Failed to bind PgWire server on $address starting at port $port after 50 attempts.",
    );
  }

  Future<void> stop() async {
    await _server?.close();
    _server = null;
    _scramCreds?.wipe();
    _scramCreds = null;
  }

  bool _allowConnection(Socket socket) {
    if (_activeConnections >= maxConnections) return false;
    if (maxConnectionsPerWindow <= 0) return true;
    final ip = socket.remoteAddress.address;
    final now = DateTime.now();
    final cur = _connRate[ip];
    if (cur == null || now.difference(cur.windowStart) >= rateLimitWindow) {
      _connRate[ip] = (count: 1, windowStart: now);
      if (_connRate.length > 4096) {
        _connRate.removeWhere((_, v) => now.difference(v.windowStart) >= rateLimitWindow);
      }
      return true;
    }
    if (cur.count >= maxConnectionsPerWindow) return false;
    _connRate[ip] = (count: cur.count + 1, windowStart: cur.windowStart);
    return true;
  }

  void _handleConnection(Socket socket) {
    if (!_allowConnection(socket)) {
      try {
        socket.destroy();
      } catch (_) {}
      return;
    }
    _activeConnections++;
    final sessionCtx = db.cache.createSessionContext();
    runZonedGuarded(() {
      _PgConnectionHandler(
        socket,
        db,
        securityContext: securityContext,
        expectedUsername: username,
        password: password,
        scramCreds: _scramCreds,
        maxMessageBytes: maxMessageBytes,
        idleTimeout: idleTimeout,
        sessionCtx: sessionCtx,
        onClosed: () {
          if (_activeConnections > 0) _activeConnections--;
        },
      ).handle();
    }, (error, stack) {
      if (_activeConnections > 0) _activeConnections--;
      db.cache.removeSessionContext(sessionCtx);
      print('PgWire connection unhandled error: $error\n$stack');
      try {
        socket.destroy();
      } catch (_) {}
    }, zoneValues: {#sessionTxContext: sessionCtx});
  }
}

enum _PgAuthState { startup, scramFirst, scramFinal, complete }

class _PgPreparedStatement {
  final String name;
  final String rawQuery;
  final String rewrittenSql;
  final List<int> paramOrder; // 0-based original $N index for each '?'
  final List<int> paramOids;
  final int paramCount;

  _PgPreparedStatement({
    required this.name,
    required this.rawQuery,
    required this.rewrittenSql,
    required this.paramOrder,
    required this.paramOids,
    required this.paramCount,
  });
}

class _PgPortal {
  final String name;
  final _PgPreparedStatement stmt;
  final List<DbValue> params;
  final List<int> resultFormatCodes;
  QueryResult? cachedResult;
  int rowOffset = 0;
  bool describedRowDesc = false;

  _PgPortal({
    required this.name,
    required this.stmt,
    required this.params,
    required this.resultFormatCodes,
  });
}

class _PgConnectionHandler {
  static const int _scramIterations = 4096;

  Socket socket;
  final Database db;
  final SecurityContext? securityContext;
  final String expectedUsername;
  final String? password;
  final _ScramCredentials? scramCreds;
  final int maxMessageBytes;
  final Duration idleTimeout;
  final SessionTxContext sessionCtx;
  final void Function()? onClosed;
  late Interpreter interpreter;

  _PgAuthState _authState = _PgAuthState.startup;
  String _clientUser = 'postgres';
  String _scramClientFirstBare = '';
  String _scramServerFirst = '';
  String _scramCombinedNonce = '';
  Uint8List? _scramSaltedPassword;
  Timer? _idleTimer;

  final Map<String, _PgPreparedStatement> _preparedStatements = {};
  final Map<String, _PgPortal> _portals = {};
  final List<int> _buffer = [];
  StreamSubscription<Uint8List>? _subscription;
  bool _closed = false;
  Future<void> _processingChain = Future.value();

  _PgConnectionHandler(
    this.socket,
    this.db, {
    this.securityContext,
    required this.expectedUsername,
    this.password,
    this.scramCreds,
    this.maxMessageBytes = 16 * 1024 * 1024,
    this.idleTimeout = const Duration(minutes: 5),
    required this.sessionCtx,
    this.onClosed,
  }) {
    final hasPassword = password != null && password!.isNotEmpty;
    final initialUser = hasPassword
        ? 'admin'
        : ((db.requireAuth || db.catalog.hasAnyUsers()) ? 'public' : 'admin');
    interpreter = Interpreter(db, initialUser: initialUser);
  }

  void handle() {
    _attachListener();
  }

  void _wipeScramState() {
    if (_scramSaltedPassword != null) {
      CryptoSecurity.wipe(_scramSaltedPassword!);
      _scramSaltedPassword = null;
    }
    _scramClientFirstBare = '';
    _scramServerFirst = '';
    _scramCombinedNonce = '';
  }

  void _resetIdleTimer() {
    _idleTimer?.cancel();
    if (idleTimeout <= Duration.zero || _closed) return;
    _idleTimer = Timer(idleTimeout, () {
      if (!_closed) {
        _sendErrorAndClose('Idle connection timeout.');
      }
    });
  }

  void _cleanup() {
    if (_closed) return;
    _closed = true;
    _idleTimer?.cancel();
    _idleTimer = null;
    _wipeScramState();
    _subscription?.cancel();
    _subscription = null;
    db.cache.removeSessionContext(sessionCtx);
    onClosed?.call();
  }

  Future<void> _safeClose() async {
    try {
      await socket.flush();
    } catch (_) {}
    try {
      await socket.close();
    } catch (_) {
      try {
        socket.destroy();
      } catch (_) {}
    }
  }

  Future<void> _sendErrorAndClose(String message) async {
    _sendErrorResponse(message);
    try {
      await socket.flush();
    } catch (_) {}
    _cleanup();
    try {
      await socket.close();
    } catch (_) {
      try {
        socket.destroy();
      } catch (_) {}
    }
  }

  void _attachListener() {
    _resetIdleTimer();
    socket.done.catchError((_) {});
    _subscription = socket.listen(
      (data) {
        if (_closed) return;
        _resetIdleTimer();
        _buffer.addAll(data);
        if (_buffer.length > maxMessageBytes) {
          _processingChain = _processingChain.then(
            (_) => _sendErrorAndClose('Message exceeds maximum allowed size.'),
          );
          return;
        }
        _processingChain = _processingChain
            .then((_) => _closed ? Future<void>.value() : _processBuffer())
            .catchError((_) {
          _cleanup();
          try {
            socket.destroy();
          } catch (_) {}
        });
      },
      onError: (_) {
        _cleanup();
        try {
          socket.destroy();
        } catch (_) {}
      },
      onDone: () {
        _cleanup();
        try {
          socket.close();
        } catch (_) {}
      },
    );
  }

  void _finishStartup() {
    _authState = _PgAuthState.complete;
    _wipeScramState();
    _sendAuthenticationOk();
    _sendParameterStatus('server_version', '15.0');
    _sendParameterStatus('client_encoding', 'UTF8');
    _sendParameterStatus('server_encoding', 'UTF8');
    _sendParameterStatus('DateStyle', 'ISO, MDY');
    _sendParameterStatus('integer_datetimes', 'on');
    _sendParameterStatus('TimeZone', 'UTC');
    _sendParameterStatus('standard_conforming_strings', 'on');
    _sendBackendKeyData(12345, 67890);
    _sendReadyForQuery();
  }

  static Uint8List _pbkdf2Sha256(
    String password,
    Uint8List salt,
    int iterations,
    int dkLen,
  ) {
    final hmac = Hmac(sha256, utf8.encode(password));
    final blockCount = (dkLen + 31) ~/ 32;
    final out = Uint8List(blockCount * 32);
    for (int block = 1; block <= blockCount; block++) {
      final saltBlock = Uint8List(salt.length + 4);
      saltBlock.setRange(0, salt.length, salt);
      final bd = ByteData.sublistView(saltBlock, salt.length);
      bd.setUint32(0, block, Endian.big);

      var u = Uint8List.fromList(hmac.convert(saltBlock).bytes);
      final t = Uint8List.fromList(u);
      for (int i = 1; i < iterations; i++) {
        u = Uint8List.fromList(hmac.convert(u).bytes);
        for (int j = 0; j < 32; j++) {
          t[j] ^= u[j];
        }
      }
      out.setRange((block - 1) * 32, block * 32, t);
    }
    return Uint8List.sublistView(out, 0, dkLen);
  }

  static Map<String, String> _parseScramAttrs(String msg) {
    final attrs = <String, String>{};
    for (final part in msg.split(',')) {
      final eq = part.indexOf('=');
      if (eq > 0) {
        attrs[part.substring(0, eq)] = part.substring(eq + 1);
      }
    }
    return attrs;
  }

  static String _unescapeScramName(String name) =>
      name.replaceAll('=2C', ',').replaceAll('=3D', '=');

  static Map<String, String> _parseStartupParams(List<int> body) {
    final params = <String, String>{};
    int i = 0;
    while (i < body.length) {
      final kEnd = body.indexOf(0, i);
      if (kEnd == -1 || kEnd == i) break;
      final key = utf8.decode(body.sublist(i, kEnd), allowMalformed: true);
      i = kEnd + 1;
      final vEnd = body.indexOf(0, i);
      if (vEnd == -1) break;
      final val = utf8.decode(body.sublist(i, vEnd), allowMalformed: true);
      params[key] = val;
      i = vEnd + 1;
    }
    return params;
  }

  Future<void> _handleScramFirst(List<int> payload) async {
    final mechEnd = payload.indexOf(0);
    if (mechEnd == -1) {
      await _sendErrorAndClose('Malformed SASLInitialResponse.');
      return;
    }
    final mechanism = utf8.decode(payload.sublist(0, mechEnd), allowMalformed: true);
    if (mechanism != 'SCRAM-SHA-256') {
      db.auditLogger.logSecurityEvent(
        _clientUser,
        'PGWIRE_AUTH_FAILED unsupported_mechanism=$mechanism',
      );
      await _sendErrorAndClose('Only SCRAM-SHA-256 authentication is supported.');
      return;
    }
    final offset = mechEnd + 1;
    if (offset + 4 > payload.length) {
      await _sendErrorAndClose('Malformed SCRAM client-first message.');
      return;
    }
    final lenBd = ByteData.sublistView(Uint8List.fromList(payload), offset, offset + 4);
    final clientFirstLen = lenBd.getInt32(0, Endian.big);
    if (clientFirstLen <= 0 || offset + 4 + clientFirstLen > payload.length) {
      await _sendErrorAndClose('Invalid SCRAM client-first length.');
      return;
    }
    final clientFirstMsg = utf8.decode(
      payload.sublist(offset + 4, offset + 4 + clientFirstLen),
      allowMalformed: false,
    );
    // Strip GS2 header: "n,,", "y,,", or "p=...,"
    final firstComma = clientFirstMsg.indexOf(',');
    final secondComma =
        firstComma == -1 ? -1 : clientFirstMsg.indexOf(',', firstComma + 1);
    if (secondComma == -1) {
      await _sendErrorAndClose('Invalid SCRAM GS2 header.');
      return;
    }
    _scramClientFirstBare = clientFirstMsg.substring(secondComma + 1);
    final attrs = _parseScramAttrs(_scramClientFirstBare);
    final clientNonce = attrs['r'];
    if (clientNonce == null || clientNonce.isEmpty) {
      await _sendErrorAndClose('Missing SCRAM client nonce.');
      return;
    }
    final scramUser = attrs['n'];
    // Per PostgreSQL SCRAM-SHA-256, clients commonly send `n=*` (use StartupMessage user).
    if (scramUser != null && scramUser.isNotEmpty && scramUser != '*') {
      _clientUser = _unescapeScramName(scramUser);
    }

    final serverNonce = base64Encode(CryptoSecurity.generateIv(18));
    _scramCombinedNonce = '$clientNonce$serverNonce';
    if (scramCreds != null) {
      _scramServerFirst =
          'r=$_scramCombinedNonce,s=${scramCreds!.saltB64},i=${scramCreds!.iterations}';
      _scramSaltedPassword = null;
    } else {
      final salt = CryptoSecurity.generateSalt(16);
      _scramServerFirst =
          'r=$_scramCombinedNonce,s=${base64Encode(salt)},i=$_scramIterations';
      _scramSaltedPassword = _pbkdf2Sha256(password!, salt, _scramIterations, 32);
    }

    final msgBytes = utf8.encode(_scramServerFirst);
    final buf = BytesBuilder();
    buf.addByte(82); // 'R'
    buf.add(_encodeInt32(8 + msgBytes.length));
    buf.add(_encodeInt32(11)); // AuthenticationSASLContinue
    buf.add(msgBytes);
    _safeAdd(buf.takeBytes());
    _authState = _PgAuthState.scramFinal;
  }

  Future<void> _handleScramFinal(List<int> payload) async {
    final clientFinal = utf8.decode(payload, allowMalformed: false);
    final proofIdx = clientFinal.indexOf(',p=');
    if (proofIdx == -1) {
      db.auditLogger.logSecurityEvent(_clientUser, 'PGWIRE_AUTH_FAILED missing_proof');
      await _sendErrorAndClose('Authentication failed.');
      return;
    }
    final clientFinalWithoutProof = clientFinal.substring(0, proofIdx);
    final attrs = _parseScramAttrs(clientFinal);
    if (attrs['r'] != _scramCombinedNonce) {
      db.auditLogger.logSecurityEvent(_clientUser, 'PGWIRE_AUTH_FAILED nonce_mismatch');
      await _sendErrorAndClose('Authentication failed.');
      return;
    }
    final proofB64 = attrs['p'];
    if (proofB64 == null ||
        proofB64.isEmpty ||
        (_scramSaltedPassword == null && scramCreds == null)) {
      await _sendErrorAndClose('Authentication failed.');
      return;
    }
    if (expectedUsername.isNotEmpty && _clientUser != expectedUsername) {
      db.auditLogger.logSecurityEvent(_clientUser, 'PGWIRE_AUTH_FAILED user_mismatch');
      await _sendErrorAndClose('Authentication failed.');
      return;
    }
    late final Uint8List clientProof;
    try {
      clientProof = Uint8List.fromList(base64Decode(proofB64));
    } catch (_) {
      await _sendErrorAndClose('Authentication failed.');
      return;
    }
    if (clientProof.length != 32) {
      await _sendErrorAndClose('Authentication failed.');
      return;
    }

    late final Uint8List storedKey;
    late final Uint8List serverKey;
    if (scramCreds != null) {
      storedKey = scramCreds!.storedKey;
      serverKey = scramCreds!.serverKey;
    } else {
      final salted = _scramSaltedPassword!;
      final clientKey = Uint8List.fromList(
        Hmac(sha256, salted).convert(utf8.encode('Client Key')).bytes,
      );
      storedKey = Uint8List.fromList(sha256.convert(clientKey).bytes);
      serverKey = Uint8List.fromList(
        Hmac(sha256, salted).convert(utf8.encode('Server Key')).bytes,
      );
      CryptoSecurity.wipe(clientKey);
    }
    final authMessage = '$_scramClientFirstBare,$_scramServerFirst,$clientFinalWithoutProof';
    final authMsgBytes = utf8.encode(authMessage);
    final clientSig = Uint8List.fromList(
      Hmac(sha256, storedKey).convert(authMsgBytes).bytes,
    );
    final recoveredClientKey = Uint8List(32);
    for (int i = 0; i < 32; i++) {
      recoveredClientKey[i] = clientProof[i] ^ clientSig[i];
    }
    final computedStoredKey = Uint8List.fromList(
      sha256.convert(recoveredClientKey).bytes,
    );
    final ok = CryptoSecurity.constantTimeEquals(computedStoredKey, storedKey);
    CryptoSecurity.wipe(recoveredClientKey);
    if (!ok) {
      db.auditLogger.logSecurityEvent(_clientUser, 'PGWIRE_AUTH_FAILED invalid_proof');
      await _sendErrorAndClose('Authentication failed.');
      return;
    }

    final serverSig = Hmac(sha256, serverKey).convert(authMsgBytes).bytes;
    if (scramCreds == null) {
      CryptoSecurity.wipe(serverKey);
    }

    final finalPayload = utf8.encode('v=${base64Encode(serverSig)}');
    final buf = BytesBuilder();
    buf.addByte(82); // 'R'
    buf.add(_encodeInt32(8 + finalPayload.length));
    buf.add(_encodeInt32(12)); // AuthenticationSASLFinal
    buf.add(finalPayload);
    _safeAdd(buf.takeBytes());

    db.auditLogger.logSecurityEvent(_clientUser, 'PGWIRE_AUTH_OK scram_sha256');
    _finishStartup();
  }

  Future<void> _processBuffer() async {
    while (true) {
      if (_authState == _PgAuthState.scramFirst ||
          _authState == _PgAuthState.scramFinal) {
        if (_buffer.length < 5) return;
        final msgType = String.fromCharCode(_buffer[0]);
        final length = _readInt32(1);
        if (length < 4 || length > maxMessageBytes) {
          await _sendErrorAndClose('Invalid authentication message length.');
          return;
        }
        if (_buffer.length < length + 1) return;
        final payload = _buffer.sublist(5, length + 1);
        _buffer.removeRange(0, length + 1);
        if (msgType != 'p') {
          await _sendErrorAndClose('SASL password message required.');
          return;
        }
        if (_authState == _PgAuthState.scramFirst) {
          await _handleScramFirst(payload);
        } else {
          await _handleScramFinal(payload);
        }
        if (_closed) return;
        continue;
      }

      if (_authState == _PgAuthState.startup) {
        if (_buffer.length < 8) return;
        final length = _readInt32(0);
        if (length < 8 || length > maxMessageBytes) {
          await _sendErrorAndClose('Invalid startup message length.');
          return;
        }
        if (_buffer.length < length) return;

        final protocol = _readInt32(4);
        if (protocol == 80877103) {
          // SSLRequest: only advertise 'S' when a SecurityContext is actually configured.
          _buffer.removeRange(0, length);
          if (db.config.enableTlsEncryption && securityContext != null) {
            _safeAdd([83]); // 'S'
            await socket.flush();
            await _subscription?.cancel();
            _subscription = null;
            final remaining =
                _buffer.isNotEmpty ? Uint8List.fromList(_buffer) : null;
            _buffer.clear();
            try {
              final secureSocket = await SecureSocket.secureServer(
                socket,
                securityContext!,
                bufferedData: remaining,
              );
              socket = secureSocket;
              _attachListener();
            } catch (e) {
              print('TLS handshake error: $e');
              _cleanup();
              socket.destroy();
            }
            return;
          } else {
            _safeAdd([78]); // 'N'
            continue;
          }
        }

        final startupBody = _buffer.sublist(8, length);
        _buffer.removeRange(0, length);
        final params = _parseStartupParams(startupBody);
        if (params['user'] != null && params['user']!.isNotEmpty) {
          _clientUser = params['user']!;
        }

        if (password != null && password!.isNotEmpty) {
          final mechBytes = utf8.encode('SCRAM-SHA-256\x00\x00');
          final buf = BytesBuilder();
          buf.addByte(82); // 'R'
          buf.add(_encodeInt32(8 + mechBytes.length));
          buf.add(_encodeInt32(10)); // AuthenticationSASL
          buf.add(mechBytes);
          _safeAdd(buf.takeBytes());
          _authState = _PgAuthState.scramFirst;
          continue;
        }
        _finishStartup();
        continue;
      }

      // Authenticated message loop
      if (_buffer.length < 5) return;
      final msgType = String.fromCharCode(_buffer[0]);
      final length = _readInt32(1);
      if (length < 4 || length > maxMessageBytes) {
        await _sendErrorAndClose('Invalid message length.');
        return;
      }
      if (length + 1 > _buffer.length) return;

      final payload = _buffer.sublist(5, length + 1);
      _buffer.removeRange(0, length + 1);

      if (msgType == 'Q') {
        final query = utf8.decode(payload).replaceAll('\x00', '');
        await _handleQuery(query, sendReady: true);
      } else if (msgType == 'P') {
        _handleParse(payload);
      } else if (msgType == 'B') {
        _handleBind(payload);
      } else if (msgType == 'D') {
        _handleDescribe(payload);
      } else if (msgType == 'E') {
        await _handleExecute(payload);
      } else if (msgType == 'C') {
        _handleClose(payload);
      } else if (msgType == 'S') {
        _sendReadyForQuery();
      } else if (msgType == 'X') {
        _cleanup();
        await _safeClose();
        return;
      }
    }
  }

  /// Translates PostgreSQL `$1`, `$2`, ... placeholders outside string literals
  /// into positional `?` markers and records the 0-based parameter order.
  static ({String sql, List<int> paramOrder, int paramCount}) _rewritePlaceholders(
    String query,
  ) {
    final sb = StringBuffer();
    final paramOrder = <int>[];
    int maxIdx = 0;
    int qCount = 0;
    bool inSingle = false;
    bool inDouble = false;
    for (int i = 0; i < query.length; i++) {
      final ch = query[i];
      if (ch == "'" && !inDouble) {
        sb.write(ch);
        if (inSingle && i + 1 < query.length && query[i + 1] == "'") {
          sb.write("'");
          i++;
        } else {
          inSingle = !inSingle;
        }
      } else if (ch == '"' && !inSingle) {
        sb.write(ch);
        inDouble = !inDouble;
      } else if (!inSingle && !inDouble && ch == r'$') {
        int j = i + 1;
        while (j < query.length &&
            query.codeUnitAt(j) >= 48 &&
            query.codeUnitAt(j) <= 57) {
          j++;
        }
        if (j > i + 1) {
          final n = int.parse(query.substring(i + 1, j));
          if (n > maxIdx) maxIdx = n;
          paramOrder.add(n - 1);
          sb.write('?');
          i = j - 1;
        } else {
          sb.write(ch);
        }
      } else if (!inSingle && !inDouble && ch == '?') {
        paramOrder.add(qCount);
        qCount++;
        if (qCount > maxIdx) maxIdx = qCount;
        sb.write('?');
      } else {
        sb.write(ch);
      }
    }
    return (sql: sb.toString(), paramOrder: paramOrder, paramCount: maxIdx);
  }

  void _handleParse(List<int> payload) {
    int zeroIdx = payload.indexOf(0);
    String stmtName = '';
    String query = '';
    final paramOids = <int>[];

    if (zeroIdx == -1) {
      query = utf8.decode(payload, allowMalformed: true);
    } else {
      stmtName = utf8.decode(payload.sublist(0, zeroIdx), allowMalformed: true);
      int qStart = zeroIdx + 1;
      int qEnd = payload.indexOf(0, qStart);
      if (qEnd == -1) {
        query = utf8.decode(payload.sublist(qStart), allowMalformed: true);
      } else {
        query = utf8.decode(payload.sublist(qStart, qEnd), allowMalformed: true);
        int pos = qEnd + 1;
        if (pos + 2 <= payload.length) {
          final bd = ByteData.sublistView(Uint8List.fromList(payload));
          final numTypes = bd.getInt16(pos, Endian.big);
          pos += 2;
          for (int i = 0; i < numTypes && pos + 4 <= payload.length; i++) {
            paramOids.add(bd.getInt32(pos, Endian.big));
            pos += 4;
          }
        }
      }
    }

    final rw = _rewritePlaceholders(query);
    final inferred = _inferParamOids(rw.sql, rw.paramCount);
    while (paramOids.length < rw.paramCount) {
      paramOids.add(0);
    }
    for (int i = 0; i < rw.paramCount; i++) {
      if ((paramOids[i] == 0 || paramOids[i] == 705) &&
          i < inferred.length &&
          inferred[i] != 0) {
        paramOids[i] = inferred[i];
      }
    }
    _preparedStatements[stmtName] = _PgPreparedStatement(
      name: stmtName,
      rawQuery: query,
      rewrittenSql: rw.sql,
      paramOrder: rw.paramOrder,
      paramOids: paramOids,
      paramCount: rw.paramCount,
    );

    final buf = BytesBuilder();
    buf.addByte(49); // '1' ParseComplete
    buf.add(_encodeInt32(4));
    _safeAdd(buf.takeBytes());
  }

  static int _oidForDataType(DataType type) {
    switch (type) {
      case DataType.integer:
        return 20; // int8
      case DataType.double:
        return 701; // float8
      case DataType.decimal:
        return 1700; // numeric
      case DataType.boolean:
        return 16; // bool
      case DataType.blob:
        return 17; // bytea
      case DataType.json:
        return 114; // json
      case DataType.uuid:
        return 2950; // uuid
      case DataType.datetime:
        return 1184; // timestamptz
      case DataType.text:
      case DataType.vector:
        return 25; // text
    }
  }

  List<int> _inferParamOids(String rewrittenSql, int paramCount) {
    final oids = List<int>.filled(paramCount, 0);
    if (paramCount == 0) return oids;
    final clean = rewrittenSql.trim().replaceAll(RegExp(r';\s*$'), '');
    // INSERT INTO tbl [(c1, c2, ...)] VALUES (?, ?, ...)
    final insMatch = RegExp(
      r'^\s*insert\s+into\s+([a-zA-Z_][a-zA-Z0-9_]*)\s*(?:\(([^)]*)\))?\s*values\s*\(([^)]*)\)',
      caseSensitive: false,
    ).firstMatch(clean);
    if (insMatch != null) {
      final tbl = insMatch.group(1)!.toLowerCase();
      final schema = db.catalog.getTableSchema(tbl);
      if (schema != null) {
        final colListRaw = insMatch.group(2);
        final valListRaw = insMatch.group(3)!;
        final colNames = colListRaw != null
            ? colListRaw.split(',').map((s) => s.trim().toLowerCase()).toList()
            : schema.columnNamesLower;
        final vals = valListRaw.split(',');
        int pIdx = 0;
        for (int i = 0; i < vals.length && pIdx < paramCount; i++) {
          if (vals[i].trim() == '?') {
            if (i < colNames.length) {
              final ci = schema.columnNamesLower.indexOf(colNames[i]);
              if (ci != -1 && ci < schema.columnTypes.length) {
                oids[pIdx] = _oidForDataType(schema.columnTypes[ci]);
              }
            }
            pIdx++;
          }
        }
        return oids;
      }
    }
    // UPDATE tbl SET col1 = ?, ... [WHERE col2 = ?]
    final updMatch = RegExp(
      r'^\s*update\s+([a-zA-Z_][a-zA-Z0-9_]*)\s+set\s+(.+)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(clean);
    if (updMatch != null) {
      final tbl = updMatch.group(1)!.toLowerCase();
      final schema = db.catalog.getTableSchema(tbl);
      if (schema != null) {
        final assignMatches = RegExp(
          r'([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*\?',
        ).allMatches(updMatch.group(2)!);
        int pIdx = 0;
        for (final m in assignMatches) {
          if (pIdx >= paramCount) break;
          final ci = schema.columnNamesLower.indexOf(m.group(1)!.toLowerCase());
          if (ci != -1 && ci < schema.columnTypes.length) {
            oids[pIdx] = _oidForDataType(schema.columnTypes[ci]);
          }
          pIdx++;
        }
        return oids;
      }
    }
    // SELECT ... FROM tbl ... WHERE col = ? [AND col2 = ?]
    final selTblMatch = RegExp(
      r'\bfrom\s+([a-zA-Z_][a-zA-Z0-9_]*)\b',
      caseSensitive: false,
    ).firstMatch(clean);
    final whereMatch = RegExp(
      r'\bwhere\s+(.+)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(clean);
    if (selTblMatch != null && whereMatch != null) {
      final tbl = selTblMatch.group(1)!.toLowerCase();
      final schema = db.catalog.getTableSchema(tbl);
      if (schema != null) {
        final cmpMatches = RegExp(
          r'([a-zA-Z_][a-zA-Z0-9_]*)\s*(?:=|!=|<>|<=|>=|<|>)\s*\?',
        ).allMatches(whereMatch.group(1)!);
        int pIdx = 0;
        for (final m in cmpMatches) {
          if (pIdx >= paramCount) break;
          final ci = schema.columnNamesLower.indexOf(m.group(1)!.toLowerCase());
          if (ci != -1 && ci < schema.columnTypes.length) {
            oids[pIdx] = _oidForDataType(schema.columnTypes[ci]);
          }
          pIdx++;
        }
      }
    }
    return oids;
  }

  static DbValue _decodeBindParam(List<int> raw, int formatCode, int oid) {
    if (formatCode == 1) {
      final bytes = Uint8List.fromList(raw);
      final bd = ByteData.sublistView(bytes);
      switch (oid) {
        case 21: // int2
          if (bytes.length >= 2) return DbInt(bd.getInt16(0, Endian.big));
          break;
        case 23: // int4
          if (bytes.length >= 4) return DbInt(bd.getInt32(0, Endian.big));
          break;
        case 20: // int8
          if (bytes.length >= 8) return DbInt(bd.getInt64(0, Endian.big));
          break;
        case 700: // float4
          if (bytes.length >= 4) return DbDouble(bd.getFloat32(0, Endian.big));
          break;
        case 701: // float8
          if (bytes.length >= 8) return DbDouble(bd.getFloat64(0, Endian.big));
          break;
        case 16: // bool
          if (bytes.isNotEmpty) return DbBool(bytes[0] != 0);
          break;
        case 17: // bytea
          return DbBlob(bytes);
      }
      return DbBlob(bytes);
    }

    final str = utf8.decode(raw, allowMalformed: true);
    switch (oid) {
      case 20:
      case 21:
      case 23:
        final v = int.tryParse(str);
        if (v != null) return DbInt(v);
        break;
      case 700:
      case 701:
      case 1700:
        final v = double.tryParse(str);
        if (v != null) return DbDouble(v);
        break;
      case 16:
        final b = str.trim().toLowerCase();
        return DbBool(b == 't' || b == 'true' || b == '1' || b == 'y' || b == 'yes' || b == 'on');
      case 114:
      case 3802:
        try {
          return DbJson(jsonDecode(str));
        } catch (_) {}
        break;
      case 2950:
        return DbUuid(str);
    }
    return DbText(str);
  }

  void _handleBind(List<int> payload) {
    final pEnd = payload.indexOf(0);
    if (pEnd == -1) {
      _sendErrorResponse('Malformed Bind message.');
      return;
    }
    final portalName = utf8.decode(payload.sublist(0, pEnd), allowMalformed: true);
    final sStart = pEnd + 1;
    final sEnd = payload.indexOf(0, sStart);
    if (sEnd == -1) {
      _sendErrorResponse('Malformed Bind statement name.');
      return;
    }
    final stmtName = utf8.decode(payload.sublist(sStart, sEnd), allowMalformed: true);
    final stmt = _preparedStatements[stmtName];
    if (stmt == null) {
      _sendErrorResponse("Prepared statement '$stmtName' does not exist.");
      return;
    }

    final bd = ByteData.sublistView(Uint8List.fromList(payload));
    int pos = sEnd + 1;
    final paramFormats = <int>[];
    if (pos + 2 <= payload.length) {
      final numFormats = bd.getInt16(pos, Endian.big);
      pos += 2;
      for (int i = 0; i < numFormats && pos + 2 <= payload.length; i++) {
        paramFormats.add(bd.getInt16(pos, Endian.big));
        pos += 2;
      }
    }

    final params = <DbValue>[];
    if (pos + 2 <= payload.length) {
      final numParams = bd.getInt16(pos, Endian.big);
      pos += 2;
      for (int i = 0; i < numParams && pos + 4 <= payload.length; i++) {
        final len = bd.getInt32(pos, Endian.big);
        pos += 4;
        if (len < 0) {
          params.add(const DbNull());
        } else {
          if (pos + len > payload.length) {
            _sendErrorResponse('Truncated Bind parameter payload.');
            return;
          }
          final fmt = paramFormats.isEmpty
              ? 0
              : (paramFormats.length == 1
                  ? paramFormats[0]
                  : (i < paramFormats.length ? paramFormats[i] : 0));
          final oid = i < stmt.paramOids.length ? stmt.paramOids[i] : 0;
          params.add(_decodeBindParam(payload.sublist(pos, pos + len), fmt, oid));
          pos += len;
        }
      }
    }

    final resultFormats = <int>[];
    if (pos + 2 <= payload.length) {
      final numResFormats = bd.getInt16(pos, Endian.big);
      pos += 2;
      for (int i = 0; i < numResFormats && pos + 2 <= payload.length; i++) {
        resultFormats.add(bd.getInt16(pos, Endian.big));
        pos += 2;
      }
    }

    _portals[portalName] = _PgPortal(
      name: portalName,
      stmt: stmt,
      params: params,
      resultFormatCodes: resultFormats,
    );

    final buf = BytesBuilder();
    buf.addByte(50); // '2' BindComplete
    buf.add(_encodeInt32(4));
    _safeAdd(buf.takeBytes());
  }

  static int _oidForDbValue(DbValue val) {
    if (val is DbInt) return 20; // int8
    if (val is DbDouble) return 701; // float8
    if (val is DbDecimal) return 1700; // numeric
    if (val is DbBool) return 16; // bool
    if (val is DbBlob) return 17; // bytea
    if (val is DbJson) return 114; // json
    if (val is DbUuid) return 2950; // uuid
    if (val is DbDateTime) return 1184; // timestamptz
    return 25; // text
  }

  List<int> _inferColumnOids(QueryResult result) {
    final oids = List<int>.filled(result.columns.length, 25);
    for (int c = 0; c < result.columns.length; c++) {
      for (final row in result.rows) {
        if (c < row.length && row[c] is! DbNull) {
          oids[c] = _oidForDbValue(row[c]);
          break;
        }
      }
    }
    return oids;
  }

  void _sendRowDescription(
    List<String> columns,
    List<int> oids, {
    List<int> resultFormatCodes = const [],
  }) {
    final buf = BytesBuilder();
    buf.addByte(84); // 'T'
    final msgBuf = BytesBuilder();
    msgBuf.add(_encodeInt16(columns.length));
    for (int i = 0; i < columns.length; i++) {
      final fmt = resultFormatCodes.isEmpty
          ? 0
          : (resultFormatCodes.length == 1
              ? resultFormatCodes[0]
              : (i < resultFormatCodes.length ? resultFormatCodes[i] : 0));
      msgBuf.add(utf8.encode(columns[i]));
      msgBuf.addByte(0);
      msgBuf.add(_encodeInt32(0)); // tableOid
      msgBuf.add(_encodeInt16(0)); // colOid
      msgBuf.add(_encodeInt32(i < oids.length ? oids[i] : 25)); // typeOid
      msgBuf.add(_encodeInt16(-1)); // typeSize
      msgBuf.add(_encodeInt32(-1)); // typeModifier
      msgBuf.add(_encodeInt16(fmt));
    }
    buf.add(_encodeInt32(msgBuf.length + 4));
    buf.add(msgBuf.takeBytes());
    _safeAdd(buf.takeBytes());
  }

  static String _commandCompleteTag(String sql, QueryResult result) {
    final lower = sql.trim().toLowerCase();
    if (lower.startsWith('insert')) {
      final m = RegExp(r'(\d+)\s+row').firstMatch(result.message);
      final n = m != null ? m.group(1)! : '${result.rows.length}';
      return 'INSERT 0 $n';
    }
    if (lower.startsWith('update')) {
      final m = RegExp(r'(\d+)\s+row').firstMatch(result.message);
      return 'UPDATE ${m != null ? m.group(1)! : '${result.rows.length}'}';
    }
    if (lower.startsWith('delete')) {
      final m = RegExp(r'(\d+)\s+row').firstMatch(result.message);
      return 'DELETE ${m != null ? m.group(1)! : '${result.rows.length}'}';
    }
    if (lower.startsWith('create table')) return 'CREATE TABLE';
    if (lower.startsWith('drop table')) return 'DROP TABLE';
    if (lower.startsWith('alter table')) return 'ALTER TABLE';
    if (lower.startsWith('begin')) return 'BEGIN';
    if (lower.startsWith('commit')) return 'COMMIT';
    if (lower.startsWith('rollback')) return 'ROLLBACK';
    if (lower.startsWith('set ')) return 'SET';
    return 'SELECT ${result.rows.length}';
  }

  QueryResult? _tryHandleDriverCompatQuery(String query) {
    final trimmed = query.trim();
    final clean = trimmed.endsWith(';')
        ? trimmed.substring(0, trimmed.length - 1).trim()
        : trimmed;
    final lower = clean.toLowerCase();

    // Standard PostgreSQL client SET session options (never intercept SET USER / ENGINE_OPTION)
    if (lower.startsWith('set ') &&
        !lower.startsWith('set user') &&
        !lower.startsWith('set current_user') &&
        !lower.startsWith('set engine_option')) {
      if (lower.startsWith('set client_encoding') ||
          lower.startsWith('set application_name') ||
          lower.startsWith('set extra_float_digits') ||
          lower.startsWith('set timezone') ||
          lower.startsWith('set search_path') ||
          lower.startsWith('set standard_conforming_strings') ||
          lower.startsWith('set datestyle')) {
        return QueryResult(columns: [], rows: [], message: 'SET');
      }
    }

    if (lower.startsWith('show ')) {
      final param = lower.substring(5).trim();
      switch (param) {
        case 'server_version':
          return QueryResult(columns: ['server_version'], rows: [[DbText('15.0')]], message: '1 row');
        case 'server_encoding':
          return QueryResult(columns: ['server_encoding'], rows: [[DbText('UTF8')]], message: '1 row');
        case 'client_encoding':
          return QueryResult(columns: ['client_encoding'], rows: [[DbText('UTF8')]], message: '1 row');
        case 'standard_conforming_strings':
          return QueryResult(columns: ['standard_conforming_strings'], rows: [[DbText('on')]], message: '1 row');
        case 'timezone':
          return QueryResult(columns: ['TimeZone'], rows: [[DbText('UTC')]], message: '1 row');
        case 'integer_datetimes':
          return QueryResult(columns: ['integer_datetimes'], rows: [[DbText('on')]], message: '1 row');
      }
    }

    if (lower.contains('information_schema.tables')) {
      final rows = db.catalog.tables.keys
          .map((t) => <DbValue>[DbText('public'), DbText(t), DbText('BASE TABLE')])
          .toList();
      return QueryResult(
        columns: ['table_schema', 'table_name', 'table_type'],
        rows: rows,
        message: '${rows.length} rows',
      );
    }

    if (lower.contains('pg_catalog.pg_tables')) {
      final rows = db.catalog.tables.keys
          .map((t) => <DbValue>[DbText('public'), DbText(t), DbText('postgres')])
          .toList();
      return QueryResult(
        columns: ['schemaname', 'tablename', 'tableowner'],
        rows: rows,
        message: '${rows.length} rows',
      );
    }

    if (lower.contains('pg_catalog.pg_database')) {
      return QueryResult(
        columns: [
          'Name',
          'Owner',
          'Encoding',
          'Locale Provider',
          'Collate',
          'Ctype',
          'Locale',
          'ICU Rules',
          'Access privileges',
        ],
        rows: [
          [
            DbText('main'),
            DbText(expectedUsername),
            DbText('UTF8'),
            DbText('libc'),
            DbText('C'),
            DbText('C'),
            const DbNull(),
            const DbNull(),
            DbText('(none)'),
          ],
        ],
        message: '1 row',
      );
    }

    if (lower.contains('pg_catalog.pg_roles')) {
      return QueryResult(
        columns: [
          'rolname',
          'rolsuper',
          'rolinherit',
          'rolcreaterole',
          'rolcreatedb',
          'rolcanlogin',
          'rolconnlimit',
          'rolvaliduntil',
          'rolreplication',
          'rolbypassrls',
        ],
        rows: [
          [
            DbText(expectedUsername),
            DbBool(true),
            DbBool(true),
            DbBool(true),
            DbBool(true),
            DbBool(true),
            DbInt(-1),
            const DbNull(),
            DbBool(true),
            DbBool(false),
          ],
        ],
        message: '1 row',
      );
    }

    if (lower.contains('pg_catalog.pg_class')) {
      if (lower.contains('operator(pg_catalog.~)')) {
        final patMatch = RegExp(r"'\^\(([^)]+)\)\$'").firstMatch(clean);
        final target = patMatch?.group(1)?.toLowerCase();
        final rows = <List<DbValue>>[];
        int oid = 16384;
        for (final t in db.catalog.tables.keys) {
          if (target == null || t.toLowerCase() == target) {
            rows.add([DbInt(oid), DbText('public'), DbText(t)]);
          }
          oid++;
        }
        return QueryResult(
          columns: ['oid', 'nspname', 'relname'],
          rows: rows,
          message: '${rows.length} rows',
        );
      }
      if (lower.contains('c.relkind in')) {
        final rows = db.catalog.tables.keys
            .map((t) => <DbValue>[
                  DbText('public'),
                  DbText(t),
                  DbText('table'),
                  DbText(expectedUsername),
                ])
            .toList();
        return QueryResult(
          columns: ['Schema', 'Name', 'Type', 'Owner'],
          rows: rows,
          message: '${rows.length} rows',
        );
      }
      return null;
    }

    if (lower.contains('information_schema.columns')) {
      final rows = <List<DbValue>>[];
      for (final entry in db.catalog.tables.entries) {
        final schema = entry.value;
        for (int i = 0; i < schema.columnNames.length; i++) {
          final isNotNull =
              i < schema.columnNotNull.length && schema.columnNotNull[i];
          rows.add([
            DbText('public'),
            DbText(entry.key),
            DbText(schema.columnNames[i]),
            DbInt(i + 1),
            DbText(schema.columnTypes[i].name),
            DbText(isNotNull ? 'NO' : 'YES'),
          ]);
        }
      }
      return QueryResult(
        columns: [
          'table_schema',
          'table_name',
          'column_name',
          'ordinal_position',
          'data_type',
          'is_nullable',
        ],
        rows: rows,
        message: '${rows.length} rows',
      );
    }

    return null;
  }

  void _handleDescribe(List<int> payload) {
    if (payload.isEmpty) {
      _sendErrorResponse('Malformed Describe message.');
      return;
    }
    final kind = String.fromCharCode(payload[0]);
    final nameEnd = payload.indexOf(0, 1);
    final name = nameEnd == -1
        ? utf8.decode(payload.sublist(1), allowMalformed: true)
        : utf8.decode(payload.sublist(1, nameEnd), allowMalformed: true);

    if (kind == 'S') {
      final stmt = _preparedStatements[name];
      if (stmt == null) {
        _sendErrorResponse("Prepared statement '$name' does not exist.");
        return;
      }
      final paramDesc = BytesBuilder();
      paramDesc.addByte(116); // 't' ParameterDescription
      paramDesc.add(_encodeInt32(6 + stmt.paramCount * 4));
      paramDesc.add(_encodeInt16(stmt.paramCount));
      for (int i = 0; i < stmt.paramCount; i++) {
        final oid = i < stmt.paramOids.length ? stmt.paramOids[i] : 0;
        paramDesc.add(_encodeInt32(oid));
      }
      _safeAdd(paramDesc.takeBytes());

      final desc = _inferResultDescription(stmt.rewrittenSql);
      if (desc != null && desc.columns.isNotEmpty) {
        _sendRowDescription(desc.columns, desc.oids);
      } else {
        final noData = BytesBuilder();
        noData.addByte(110); // 'n' NoData
        noData.add(_encodeInt32(4));
        _safeAdd(noData.takeBytes());
      }
      return;
    }

    if (kind == 'P') {
      final portal = _portals[name];
      if (portal == null) {
        _sendErrorResponse("Portal '$name' does not exist.");
        return;
      }
      final cached = portal.cachedResult;
      if (cached != null && cached.columns.isNotEmpty) {
        _sendRowDescription(
          cached.columns,
          _inferColumnOids(cached),
          resultFormatCodes: portal.resultFormatCodes,
        );
        portal.describedRowDesc = true;
      } else {
        final desc = _inferResultDescription(portal.stmt.rewrittenSql);
        if (desc != null && desc.columns.isNotEmpty) {
          _sendRowDescription(
            desc.columns,
            desc.oids,
            resultFormatCodes: portal.resultFormatCodes,
          );
          portal.describedRowDesc = true;
        } else {
          final noData = BytesBuilder();
          noData.addByte(110); // 'n' NoData
          noData.add(_encodeInt32(4));
          _safeAdd(noData.takeBytes());
        }
      }
    }
  }

  ({List<String> columns, List<int> oids})? _inferResultDescription(String sql) {
    final trimmed = sql.trim();
    final clean = trimmed.endsWith(';')
        ? trimmed.substring(0, trimmed.length - 1).trim()
        : trimmed;
    final lower = clean.toLowerCase();
    if (!lower.startsWith('select ') && !lower.startsWith('show ')) {
      return null;
    }
    final compat = _tryHandleDriverCompatQuery(sql);
    if (compat != null && compat.columns.isNotEmpty) {
      return (columns: compat.columns, oids: _inferColumnOids(compat));
    }
    final selMatch = RegExp(
      r'^\s*select\s+(.+?)\s+from\s+([a-zA-Z_][a-zA-Z0-9_]*)\b',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(clean);
    if (selMatch == null) return null;
    final tbl = selMatch.group(2)!.toLowerCase();
    final schema = db.catalog.getTableSchema(tbl);
    if (schema == null) return null;
    final projRaw = selMatch.group(1)!.trim();
    if (projRaw == '*') {
      return (
        columns: List<String>.from(schema.columnNames),
        oids: schema.columnTypes.map(_oidForDataType).toList(),
      );
    }
    final cols = <String>[];
    final oids = <int>[];
    for (final part in projRaw.split(',')) {
      var item = part.trim();
      String? alias;
      final asMatch = RegExp(
        r'^(.+?)\s+as\s+([a-zA-Z_][a-zA-Z0-9_]*)$',
        caseSensitive: false,
      ).firstMatch(item);
      if (asMatch != null) {
        item = asMatch.group(1)!.trim();
        alias = asMatch.group(2)!.trim();
      }
      final itemLower = item.toLowerCase();
      if (itemLower.startsWith('count(')) {
        cols.add(alias ?? item);
        oids.add(20);
        continue;
      }
      final colName = itemLower.contains('.') ? itemLower.split('.').last : itemLower;
      final ci = schema.columnNamesLower.indexOf(colName);
      if (ci != -1 && ci < schema.columnTypes.length) {
        cols.add(alias ?? schema.columnNames[ci]);
        oids.add(_oidForDataType(schema.columnTypes[ci]));
      } else {
        cols.add(alias ?? item);
        oids.add(25);
      }
    }
    return cols.isEmpty ? null : (columns: cols, oids: oids);
  }

  static String _normalizeTxSql(String sql) {
    final trimmed = sql.trim();
    final noSemi = trimmed.endsWith(';')
        ? trimmed.substring(0, trimmed.length - 1).trim()
        : trimmed;
    final lower = noSemi.toLowerCase();
    if (lower == 'begin' || lower == 'begin transaction' || lower == 'begin work') {
      return 'BEGIN;';
    }
    if (lower == 'commit' || lower == 'commit transaction' || lower == 'commit work') {
      return 'COMMIT;';
    }
    if (lower == 'rollback' || lower == 'rollback transaction' || lower == 'rollback work') {
      return 'ROLLBACK;';
    }
    return sql;
  }

  Future<void> _handleExecute(List<int> payload) async {
    final nameEnd = payload.indexOf(0);
    if (nameEnd == -1) {
      _sendErrorResponse('Malformed Execute message.');
      return;
    }
    final portalName = utf8.decode(payload.sublist(0, nameEnd), allowMalformed: true);
    int maxRows = 0;
    if (nameEnd + 5 <= payload.length) {
      final bd = ByteData.sublistView(
        Uint8List.fromList(payload),
        nameEnd + 1,
        nameEnd + 5,
      );
      maxRows = bd.getInt32(0, Endian.big);
    }
    final portal = _portals[portalName];
    if (portal == null) {
      _sendErrorResponse("Portal '$portalName' does not exist.");
      return;
    }

    try {
      QueryResult result;
      if (portal.cachedResult != null) {
        result = portal.cachedResult!;
      } else {
        final compat = _tryHandleDriverCompatQuery(portal.stmt.rewrittenSql);
        if (compat != null) {
          result = compat;
        } else if (portal.params.isNotEmpty || portal.stmt.paramCount > 0) {
          final mappedParams = <DbValue>[];
          for (final origIdx in portal.stmt.paramOrder) {
            if (origIdx >= 0 && origIdx < portal.params.length) {
              mappedParams.add(portal.params[origIdx]);
            } else {
              mappedParams.add(const DbNull());
            }
          }
          final prepared = db.prepare(portal.stmt.rewrittenSql);
          result = prepared.executeSync(mappedParams);
        } else {
          result = await interpreter.executeScript(
            _normalizeTxSql(portal.stmt.rewrittenSql),
          );
        }
        portal.cachedResult = result;
        portal.rowOffset = 0;
      }

      if (!portal.describedRowDesc &&
          portal.rowOffset == 0 &&
          result.columns.isNotEmpty) {
        _sendRowDescription(
          result.columns,
          _inferColumnOids(result),
          resultFormatCodes: portal.resultFormatCodes,
        );
        portal.describedRowDesc = true;
      }

      final start = portal.rowOffset;
      final remaining = result.rows.length - start;
      final sendCount =
          (maxRows > 0 && remaining > maxRows) ? maxRows : remaining;
      for (int i = 0; i < sendCount; i++) {
        _sendDataRow(
          result.rows[start + i],
          resultFormatCodes: portal.resultFormatCodes,
        );
      }
      portal.rowOffset = start + sendCount;

      if (maxRows > 0 && portal.rowOffset < result.rows.length) {
        final susp = BytesBuilder();
        susp.addByte(115); // 's' PortalSuspended
        susp.add(_encodeInt32(4));
        _safeAdd(susp.takeBytes());
      } else {
        _sendCommandComplete(
          _commandCompleteTag(portal.stmt.rewrittenSql, result),
        );
      }
    } catch (e) {
      _sendErrorResponse(e.toString());
    }
  }

  void _handleClose(List<int> payload) {
    if (payload.isNotEmpty) {
      final kind = String.fromCharCode(payload[0]);
      final nameEnd = payload.indexOf(0, 1);
      final name = nameEnd == -1
          ? utf8.decode(payload.sublist(1), allowMalformed: true)
          : utf8.decode(payload.sublist(1, nameEnd), allowMalformed: true);
      if (kind == 'S') {
        _preparedStatements.remove(name);
      } else if (kind == 'P') {
        _portals.remove(name);
      }
    }
    final buf = BytesBuilder();
    buf.addByte(51); // '3' CloseComplete
    buf.add(_encodeInt32(4));
    _safeAdd(buf.takeBytes());
  }

  static List<int> _encodeBinaryValue(DbValue val) {
    if (val is DbInt) {
      final bd = ByteData(8)..setInt64(0, val.value, Endian.big);
      return bd.buffer.asUint8List();
    }
    if (val is DbDouble) {
      final bd = ByteData(8)..setFloat64(0, val.value, Endian.big);
      return bd.buffer.asUint8List();
    }
    if (val is DbBool) {
      return [val.value ? 1 : 0];
    }
    if (val is DbBlob) {
      return val.value;
    }
    return utf8.encode(val.toString());
  }

  void _sendDataRow(
    List<DbValue> row, {
    List<int> resultFormatCodes = const [],
  }) {
    final buf = BytesBuilder();
    buf.addByte(68); // 'D'
    final msgBuf = BytesBuilder();
    msgBuf.add(_encodeInt16(row.length));
    for (int i = 0; i < row.length; i++) {
      final val = row[i];
      if (val is DbNull) {
        msgBuf.add(_encodeInt32(-1));
      } else {
        final fmt = resultFormatCodes.isEmpty
            ? 0
            : (resultFormatCodes.length == 1
                ? resultFormatCodes[0]
                : (i < resultFormatCodes.length ? resultFormatCodes[i] : 0));
        final bytes = fmt == 1
            ? _encodeBinaryValue(val)
            : utf8.encode(val is DbBool ? (val.value ? 't' : 'f') : val.toString());
        msgBuf.add(_encodeInt32(bytes.length));
        msgBuf.add(bytes);
      }
    }
    buf.add(_encodeInt32(msgBuf.length + 4));
    buf.add(msgBuf.takeBytes());
    _safeAdd(buf.takeBytes());
  }

  Future<void> _handleQuery(String query, {bool sendReady = true}) async {
    try {
      final result = _tryHandleDriverCompatQuery(query) ??
          await interpreter.executeScript(_normalizeTxSql(query));
      if (result.columns.isNotEmpty) {
        _sendRowDescription(result.columns, _inferColumnOids(result));
      }
      for (final row in result.rows) {
        _sendDataRow(row);
      }
      _sendCommandComplete(_commandCompleteTag(query, result));
      if (sendReady) _sendReadyForQuery();
    } catch (e) {
      _sendErrorResponse(e.toString());
      if (sendReady) _sendReadyForQuery();
    }
  }

  static String _inferSqlState(String message) {
    final lower = message.toLowerCase();
    if (lower.contains('authentication failed') ||
        lower.contains('sasl') ||
        lower.contains('scram')) {
      return '28P01'; // invalid_password
    }
    if (lower.contains('permission denied')) {
      return '42501'; // insufficient_privilege
    }
    if (lower.contains('does not exist') && lower.contains('table')) {
      return '42P01'; // undefined_table
    }
    if (lower.contains('does not exist') && lower.contains('column') ||
        lower.contains('unknown column')) {
      return '42703'; // undefined_column
    }
    if (lower.contains('unique') ||
        lower.contains('duplicate') ||
        lower.contains('primary key')) {
      return '23505'; // unique_violation
    }
    if (lower.contains('not null')) {
      return '23502'; // not_null_violation
    }
    if (lower.contains('check constraint')) {
      return '23514'; // check_violation
    }
    if (lower.contains('foreign key')) {
      return '23503'; // foreign_key_violation
    }
    if (lower.contains('invalid input') ||
        lower.contains('invalid integer') ||
        lower.contains('invalid number') ||
        lower.contains('format exception') ||
        lower.contains('type mismatch') ||
        lower.contains('cannot cast')) {
      return '22P02'; // invalid_text_representation
    }
    if (lower.contains('syntax error') ||
        lower.contains('expected ') ||
        lower.contains('unexpected token') ||
        lower.contains('lexer error') ||
        lower.contains('unsupported statement')) {
      return '42601'; // syntax_error
    }
    if (lower.contains('malformed') ||
        lower.contains('invalid message length') ||
        lower.contains('invalid startup')) {
      return '08P01'; // protocol_violation
    }
    return 'XX000'; // internal_error
  }

  void _sendErrorResponse(String message, {String? sqlState}) {
    final code = sqlState ?? _inferSqlState(message);
    final buf = BytesBuilder();
    buf.addByte(69); // 'E'
    final msgBuf = BytesBuilder();
    msgBuf.addByte(83); // Severity
    msgBuf.add(utf8.encode('ERROR'));
    msgBuf.addByte(0);
    msgBuf.addByte(67); // SQLSTATE Code ('C')
    msgBuf.add(utf8.encode(code));
    msgBuf.addByte(0);
    msgBuf.addByte(77); // Message
    msgBuf.add(utf8.encode(message));
    msgBuf.addByte(0);
    msgBuf.addByte(0);
    buf.add(_encodeInt32(msgBuf.length + 4));
    buf.add(msgBuf.takeBytes());
    _safeAdd(buf.takeBytes());
  }

  void _sendAuthenticationOk() {
    final buf = BytesBuilder();
    buf.addByte(82); // 'R'
    buf.add(_encodeInt32(8));
    buf.add(_encodeInt32(0)); // AuthOk
    _safeAdd(buf.takeBytes());
  }

  void _sendParameterStatus(String name, String value) {
    final buf = BytesBuilder();
    buf.addByte(83); // 'S'
    final nameBytes = utf8.encode(name);
    final valBytes = utf8.encode(value);
    buf.add(_encodeInt32(4 + nameBytes.length + 1 + valBytes.length + 1));
    buf.add(nameBytes);
    buf.addByte(0);
    buf.add(valBytes);
    buf.addByte(0);
    _safeAdd(buf.takeBytes());
  }

  void _sendBackendKeyData(int processId, int secretKey) {
    final buf = BytesBuilder();
    buf.addByte(75); // 'K'
    buf.add(_encodeInt32(12));
    buf.add(_encodeInt32(processId));
    buf.add(_encodeInt32(secretKey));
    _safeAdd(buf.takeBytes());
  }

  void _sendReadyForQuery() {
    final buf = BytesBuilder();
    buf.addByte(90); // 'Z'
    buf.add(_encodeInt32(5));
    buf.addByte(db.cache.isTransactionActive ? 84 : 73); // 'T' in tx, 'I' idle
    _safeAdd(buf.takeBytes());
  }

  void _sendCommandComplete(String tag) {
    final buf = BytesBuilder();
    buf.addByte(67); // 'C'
    final msgBuf = BytesBuilder();
    msgBuf.add(utf8.encode(tag));
    msgBuf.addByte(0);
    buf.add(_encodeInt32(msgBuf.length + 4));
    buf.add(msgBuf.takeBytes());
    _safeAdd(buf.takeBytes());
  }

  void _safeAdd(List<int> bytes) {
    try {
      socket.add(bytes);
    } catch (_) {}
  }

  int _readInt32(int offset) {
    final bd = ByteData.view(
      Uint8List.fromList(_buffer.sublist(offset, offset + 4)).buffer,
    );
    return bd.getInt32(0, Endian.big);
  }

  List<int> _encodeInt32(int value) {
    final bd = ByteData(4);
    bd.setInt32(0, value, Endian.big);
    return bd.buffer.asUint8List();
  }

  List<int> _encodeInt16(int value) {
    final bd = ByteData(2);
    bd.setInt16(0, value, Endian.big);
    return bd.buffer.asUint8List();
  }
}
