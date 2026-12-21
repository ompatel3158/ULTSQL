import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../cache/page_cache.dart';
import '../executor/interpreter.dart';
import '../executor/value.dart';

/// Embedded PostgreSQL Wire Protocol (Port 5432) TCP server daemon for UltSQL.
class PgWireServer {
  final Database db;
  final int port;
  final String address;
  final SecurityContext? securityContext;
  final String? password;
  final int maxMessageBytes;
  ServerSocket? _server;

  PgWireServer(
    this.db, {
    this.port = 5432,
    this.address = '127.0.0.1',
    this.securityContext,
    this.password,
    this.maxMessageBytes = 16 * 1024 * 1024,
  });

  Future<int> start({bool autoPort = true}) async {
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
  }

  void _handleConnection(Socket socket) {
    final sessionCtx = db.cache.createSessionContext();
    runZonedGuarded(() {
      _PgConnectionHandler(
        socket,
        db,
        securityContext: securityContext,
        password: password,
        maxMessageBytes: maxMessageBytes,
        sessionCtx: sessionCtx,
      ).handle();
    }, (error, stack) {
      db.cache.removeSessionContext(sessionCtx);
      print('PgWire connection unhandled error: $error\n$stack');
      try {
        socket.destroy();
      } catch (_) {}
    }, zoneValues: {#sessionTxContext: sessionCtx});
  }
}

class _PgConnectionHandler {
  Socket socket;
  final Database db;
  final SecurityContext? securityContext;
  final String? password;
  final int maxMessageBytes;
  final SessionTxContext sessionCtx;
  late Interpreter interpreter;
  bool _startupComplete = false;
  bool _awaitingPassword = false;
  String _lastQuery = '';
  final List<int> _buffer = [];
  StreamSubscription<Uint8List>? _subscription;
  bool _closed = false;
  Future<void> _processingChain = Future.value();

  _PgConnectionHandler(
    this.socket,
    this.db, {
    this.securityContext,
    this.password,
    this.maxMessageBytes = 16 * 1024 * 1024,
    required this.sessionCtx,
  }) {
    interpreter = Interpreter(db);
  }

  void handle() {
    _attachListener();
  }

  void _cleanup() {
    _closed = true;
    _subscription?.cancel();
    _subscription = null;
    db.cache.removeSessionContext(sessionCtx);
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
    socket.done.catchError((_) {});
    _subscription = socket.listen(
      (data) {
        if (_closed) return;
        _buffer.addAll(data);
        if (_buffer.length > maxMessageBytes) {
          _processingChain = _processingChain.then(
            (_) => _sendErrorAndClose('Message exceeds maximum allowed size.'),
          );
          return;
        }
        _processingChain = _processingChain
            .then((_) => _closed ? Future<void>.value() : _processBuffer())
            .catchError((e) {
          _cleanup();
          try {
            socket.destroy();
          } catch (_) {}
        });
      },
      onError: (e) {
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
    _startupComplete = true;
    _awaitingPassword = false;
    _sendAuthenticationOk();
    _sendParameterStatus('server_version', '15.0');
    _sendParameterStatus('client_encoding', 'UTF8');
    _sendParameterStatus('server_encoding', 'UTF8');
    _sendParameterStatus('DateStyle', 'ISO, MDY');
    _sendParameterStatus('integer_datetimes', 'on');
    _sendParameterStatus('TimeZone', 'UTC');
    _sendBackendKeyData(12345, 67890);
    _sendReadyForQuery();
  }

  Future<void> _processBuffer() async {
    while (true) {
      if (!_startupComplete) {
        if (_awaitingPassword) {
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
            await _sendErrorAndClose('Password message required.');
            return;
          }
          final provided = utf8.decode(payload, allowMalformed: true).replaceAll('\x00', '');
          final ok = CryptoSecurity.constantTimeEquals(
            utf8.encode(provided),
            utf8.encode(password!),
          );
          if (!ok) {
            await _sendErrorAndClose('Authentication failed.');
            return;
          }
          _finishStartup();
          continue;
        }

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

        // Complete startup
        _buffer.removeRange(0, length);
        if (password != null && password!.isNotEmpty) {
          _awaitingPassword = true;
          final buf = BytesBuilder();
          buf.addByte(82); // 'R'
          buf.add(_encodeInt32(8));
          buf.add(_encodeInt32(3)); // AuthenticationCleartextPassword
          _safeAdd(buf.takeBytes());
          continue;
        }
        _finishStartup();
      } else {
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
          // Simple Query
          final query = utf8.decode(payload).replaceAll('\x00', '');
          await _handleQuery(query, sendReady: true);
        } else if (msgType == 'P') {
          // Parse
          int zeroIdx = payload.indexOf(0);
          String query;
          if (zeroIdx == -1) {
            query = utf8.decode(payload, allowMalformed: true);
          } else {
            int nextZeroIdx = payload.indexOf(0, zeroIdx + 1);
            query = nextZeroIdx == -1
                ? utf8.decode(payload.sublist(zeroIdx + 1), allowMalformed: true)
                : utf8.decode(payload.sublist(zeroIdx + 1, nextZeroIdx), allowMalformed: true);
          }
          if (query.isNotEmpty) {
            _lastQuery = query;
          }
          final buf = BytesBuilder();
          buf.addByte(49); // '1' ParseComplete
          buf.add(_encodeInt32(4));
          _safeAdd(buf.takeBytes());
        } else if (msgType == 'B') {
          // Bind
          final buf = BytesBuilder();
          buf.addByte(50); // '2' BindComplete
          buf.add(_encodeInt32(4));
          _safeAdd(buf.takeBytes());
        } else if (msgType == 'D') {
          // Describe
          final paramDesc = BytesBuilder();
          paramDesc.addByte(116); // 't'
          paramDesc.add(_encodeInt32(6));
          paramDesc.add(_encodeInt16(0));
          _safeAdd(paramDesc.takeBytes());

          final noData = BytesBuilder();
          noData.addByte(110); // 'n'
          noData.add(_encodeInt32(4));
          _safeAdd(noData.takeBytes());
        } else if (msgType == 'E') {
          // Execute
          await _handleQuery(_lastQuery, sendReady: false);
        } else if (msgType == 'S') {
          // Sync
          _sendReadyForQuery();
        } else if (msgType == 'X') {
          // Terminate
          _cleanup();
          await _safeClose();
          return;
        }
      }
    }
  }

  Future<void> _handleQuery(String query, {bool sendReady = true}) async {
    try {
      final result = await interpreter.executeScript(query);

      // RowDescription 'T'
      if (result.columns.isNotEmpty) {
        final buf = BytesBuilder();
        buf.addByte(84); // 'T'

        final msgBuf = BytesBuilder();
        msgBuf.add(_encodeInt16(result.columns.length));

        for (final col in result.columns) {
          msgBuf.add(utf8.encode(col));
          msgBuf.addByte(0);
          msgBuf.add(_encodeInt32(0)); // tableOid
          msgBuf.add(_encodeInt16(0)); // colOid
          msgBuf.add(_encodeInt32(25)); // typeOid (25 = text)
          msgBuf.add(_encodeInt16(-1)); // typeSize
          msgBuf.add(_encodeInt32(-1)); // typeModifier
          msgBuf.add(_encodeInt16(0)); // formatCode
        }

        buf.add(_encodeInt32(msgBuf.length + 4));
        buf.add(msgBuf.takeBytes());
        _safeAdd(buf.takeBytes());
      }

      // DataRow 'D'
      for (final row in result.rows) {
        final buf = BytesBuilder();
        buf.addByte(68); // 'D'

        final msgBuf = BytesBuilder();
        msgBuf.add(_encodeInt16(row.length));

        for (final val in row) {
          if (val is DbNull) {
            msgBuf.add(_encodeInt32(-1));
          } else {
            final str = val.toString();
            final bytes = utf8.encode(str);
            msgBuf.add(_encodeInt32(bytes.length));
            msgBuf.add(bytes);
          }
        }

        buf.add(_encodeInt32(msgBuf.length + 4));
        buf.add(msgBuf.takeBytes());
        _safeAdd(buf.takeBytes());
      }

      // CommandComplete 'C'
      _sendCommandComplete('SELECT ${result.rows.length}');
      if (sendReady) _sendReadyForQuery();
    } catch (e) {
      // ErrorResponse 'E'
      _sendErrorResponse(e.toString());

      if (sendReady) _sendReadyForQuery();
    }
  }

  void _sendErrorResponse(String message) {
    final buf = BytesBuilder();
    buf.addByte(69); // 'E'

    final msgBuf = BytesBuilder();
    msgBuf.addByte(83); // Severity
    msgBuf.add(utf8.encode('ERROR'));
    msgBuf.addByte(0);

    msgBuf.addByte(77); // Message
    msgBuf.add(utf8.encode(message));
    msgBuf.addByte(0);

    msgBuf.addByte(0); // null terminator

    buf.add(_encodeInt32(msgBuf.length + 4));
    buf.add(msgBuf.takeBytes());
    _safeAdd(buf.takeBytes());
  }

  void _sendAuthenticationOk() {
    final buf = BytesBuilder();
    buf.addByte(82); // 'R'
    buf.add(_encodeInt32(8)); // length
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
    buf.add(_encodeInt32(5)); // length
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
