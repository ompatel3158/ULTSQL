import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../cache/crypto_security.dart';
import '../executor/interpreter.dart';
import '../../version.dart';

/// Embedded REST & OpenAPI server daemon for UltSQL database instances.
class RestServer {
  final Database db;
  final String host;
  final int port;
  final String? authToken;
  final List<String> allowedOrigins;
  final SecurityContext? securityContext;
  final int maxBodyBytes;
  final bool allowInsecureNoAuth;
  final int maxConcurrentRequests;
  final Duration requestTimeout;
  final int maxRequestsPerWindow;
  final Duration rateLimitWindow;
  final bool enableMetricsEndpoint;
  HttpServer? _server;

  int _activeRequests = 0;
  int _requestsTotal = 0;
  int _errorsTotal = 0;
  int _authFailuresTotal = 0;
  int _rateLimitedTotal = 0;
  final Map<String, ({int count, DateTime windowStart})> _rateCounters = {};

  static final RegExp _safeIdentRegex = RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$');

  RestServer(
    this.db, {
    this.host = '127.0.0.1',
    this.port = 8080,
    this.authToken,
    this.allowedOrigins = const [],
    this.securityContext,
    this.maxBodyBytes = 10 * 1024 * 1024,
    this.allowInsecureNoAuth = false,
    this.maxConcurrentRequests = 128,
    this.requestTimeout = const Duration(seconds: 30),
    this.maxRequestsPerWindow = 1000,
    this.rateLimitWindow = const Duration(seconds: 10),
    this.enableMetricsEndpoint = true,
  });

  bool get isRunning => _server != null;
  int? get boundPort => _server?.port;

  Future<int> start({bool autoPort = true}) async {
    final hasAuth = authToken != null && authToken!.isNotEmpty;
    if (!hasAuth && !allowInsecureNoAuth) {
      throw ArgumentError(
        'RestServer requires authToken unless allowInsecureNoAuth: true is explicitly set.',
      );
    }
    if (!hasAuth && allowInsecureNoAuth) {
      stderr.writeln(
        'WARNING: RestServer running without authentication (allowInsecureNoAuth=true). Do not expose outside localhost.',
      );
      db.auditLogger.logSecurityEvent(
        'system',
        'REST_START_INSECURE_NO_AUTH host=$host port=$port',
      );
    }
    if (port == 0) {
      _server = securityContext != null
          ? await HttpServer.bindSecure(host, 0, securityContext!)
          : await HttpServer.bind(host, 0);
      _server!.listen(_handleRequest);
      return _server!.port;
    }
    int candidatePort = port;
    int attempts = 0;
    while (attempts < 50) {
      try {
        _server = securityContext != null
            ? await HttpServer.bindSecure(host, candidatePort, securityContext!)
            : await HttpServer.bind(host, candidatePort);
        _server!.listen(_handleRequest);
        return _server!.port;
      } catch (e) {
        if (!autoPort) rethrow;
        candidatePort++;
        attempts++;
      }
    }
    throw SocketException(
      "Failed to bind REST server on $host starting at port $port after 50 attempts.",
    );
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  Future<String> _readBodyBounded(HttpRequest request) async {
    final contentLength = request.contentLength;
    bool tooLarge = contentLength > maxBodyBytes;
    final builder = BytesBuilder(copy: false);
    int total = 0;
    final maxDrain = maxBodyBytes * 8;
    await for (final chunk in request) {
      total += chunk.length;
      if (total > maxBodyBytes) {
        tooLarge = true;
      }
      if (tooLarge) {
        if (total > maxDrain) break;
        continue;
      }
      builder.add(chunk);
    }
    if (tooLarge) {
      throw const _PayloadTooLargeException(
        'Request payload exceeds maximum allowed size.',
      );
    }
    return utf8.decode(builder.takeBytes());
  }

  bool _isAuthorized(HttpRequest request) {
    final token = authToken;
    if (token == null || token.isEmpty) return true;
    final authHeader = request.headers.value(HttpHeaders.authorizationHeader);
    if (authHeader == null || !authHeader.startsWith('Bearer ')) return false;
    final provided = authHeader.substring(7).trim();
    return CryptoSecurity.constantTimeEquals(
      utf8.encode(provided),
      utf8.encode(token),
    );
  }

  bool _checkRateLimit(HttpRequest request) {
    if (maxRequestsPerWindow <= 0) return true;
    final ip = request.connectionInfo?.remoteAddress.address ?? 'unknown';
    final now = DateTime.now();
    final cur = _rateCounters[ip];
    if (cur == null || now.difference(cur.windowStart) >= rateLimitWindow) {
      _rateCounters[ip] = (count: 1, windowStart: now);
      if (_rateCounters.length > 4096) {
        _rateCounters.removeWhere(
          (_, v) => now.difference(v.windowStart) >= rateLimitWindow,
        );
      }
      return true;
    }
    if (cur.count >= maxRequestsPerWindow) {
      return false;
    }
    _rateCounters[ip] = (count: cur.count + 1, windowStart: cur.windowStart);
    return true;
  }

  void _handleRequest(HttpRequest request) async {
    _requestsTotal++;
    final path = request.uri.path.trim();
    final method = request.method.toUpperCase();

    if (!_checkRateLimit(request)) {
      _rateLimitedTotal++;
      request.response.statusCode = HttpStatus.tooManyRequests;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': 'Rate limit exceeded.'}));
      await request.response.close();
      return;
    }

    if (_activeRequests >= maxConcurrentRequests) {
      _errorsTotal++;
      request.response.statusCode = HttpStatus.serviceUnavailable;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': 'Server busy.'}));
      await request.response.close();
      return;
    }
    _activeRequests++;
    try {
      // Restrict CORS strictly to configured origins (disabled by default).
      final origin = request.headers.value('origin');
      if (origin != null && allowedOrigins.contains(origin)) {
        request.response.headers.add('Access-Control-Allow-Origin', origin);
        request.response.headers.add('Vary', 'Origin');
        request.response.headers.add(
          'Access-Control-Allow-Methods',
          'GET, POST, DELETE, OPTIONS',
        );
        request.response.headers.add(
          'Access-Control-Allow-Headers',
          'Content-Type, Authorization',
        );
      }

      if (method == 'OPTIONS') {
        request.response.statusCode = allowedOrigins.isNotEmpty
            ? HttpStatus.ok
            : HttpStatus.forbidden;
        return;
      }

      if (!_isAuthorized(request)) {
        _authFailuresTotal++;
        db.auditLogger.logSecurityEvent(
          'anonymous',
          'REST_AUTH_FAILED method=$method path=$path',
        );
        request.response.statusCode = HttpStatus.unauthorized;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'error': 'Unauthorized'}));
        return;
      }

      final hasAuth = authToken != null && authToken!.isNotEmpty;
      final sessionUser = hasAuth
          ? 'admin'
          : ((db.requireAuth || db.catalog.hasAnyUsers()) ? 'public' : 'admin');
      final interpreter = Interpreter(db, initialUser: sessionUser);

      if (enableMetricsEndpoint && path == '/metrics' && method == 'GET') {
        request.response.headers.contentType = ContentType.parse(
          'text/plain; version=0.0.4; charset=utf-8',
        );
        request.response.write(
          '# TYPE ultsql_rest_requests_total counter\n'
          'ultsql_rest_requests_total $_requestsTotal\n'
          '# TYPE ultsql_rest_errors_total counter\n'
          'ultsql_rest_errors_total $_errorsTotal\n'
          '# TYPE ultsql_rest_auth_failures_total counter\n'
          'ultsql_rest_auth_failures_total $_authFailuresTotal\n'
          '# TYPE ultsql_rest_rate_limited_total counter\n'
          'ultsql_rest_rate_limited_total $_rateLimitedTotal\n'
          '# TYPE ultsql_rest_active_requests gauge\n'
          'ultsql_rest_active_requests $_activeRequests\n',
        );
        return;
      }

      if (path == '/openapi.json' && method == 'GET') {
        final openApiSpec = _generateOpenApiSpec();
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(openApiSpec));
        return;
      }

      if ((path == '/query' || path == '/sql') && method == 'POST') {
        final content = await _readBodyBounded(request).timeout(requestTimeout);
        final contentType = request.headers.contentType?.mimeType.toLowerCase();
        if (contentType != 'application/json') {
          request.response.statusCode = HttpStatus.unsupportedMediaType;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({'error': 'Content-Type must be application/json.'}),
          );
          return;
        }
        String sql;
        final dynamic body = jsonDecode(content);
        if (body is Map && body.containsKey('sql') && body['sql'] is String) {
          sql = body['sql'] as String;
        } else if (body is Map && body.containsKey('query') && body['query'] is String) {
          sql = body['query'] as String;
        } else {
          throw const FormatException('Expected JSON object with string "sql" or "query" field.');
        }

        final res = await interpreter.executeScript(sql).timeout(requestTimeout);
        final jsonRows = res.rows
            .map((r) => r.map((v) => v.value).toList())
            .toList();
        final combinedMsg = res.dbmsOutputLog.isNotEmpty && res.message.isNotEmpty
            ? '${res.dbmsOutputLog.join("\n")}\n${res.message}'
            : (res.dbmsOutputLog.isNotEmpty
                ? res.dbmsOutputLog.join("\n")
                : res.message);
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'columns': res.columns,
            'count': jsonRows.length,
            'rows': jsonRows,
            'message': combinedMsg,
            'dbms_output': res.dbmsOutputLog,
          }),
        );
        await request.response.close();
        return;
      }

      final segments = path.split('/').where((s) => s.isNotEmpty).toList();
      if (segments.isEmpty) {
        final effectivePort = _server?.port ?? port;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'engine': 'UltSQL REST Daemon',
            'status': 'online',
            'openapi':
                'http://${request.headers.host ?? "localhost:$effectivePort"}/openapi.json',
            'tables': db.catalog.tables.keys.toList(),
          }),
        );
        await request.response.close();
        return;
      }

      String tableName;
      if (segments[0].toLowerCase() == 'tables' && segments.length >= 2) {
        tableName = segments[1].toLowerCase();
      } else if (segments[0].toLowerCase() == 'batch' && segments.length >= 2) {
        tableName = segments[1].toLowerCase();
      } else if (segments.length >= 2 && segments[1].toLowerCase() == 'batch') {
        tableName = segments[0].toLowerCase();
      } else {
        tableName = segments[0].toLowerCase();
      }

      if (!_safeIdentRegex.hasMatch(tableName)) {
        request.response.statusCode = HttpStatus.badRequest;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({'error': 'Invalid table identifier.'}),
        );
        await request.response.close();
        return;
      }

      if (method == 'POST') {
        final content = await _readBodyBounded(request);
        final dynamic body = jsonDecode(content);

        if (body is List) {
          final records = <Map<String, dynamic>>[];
          for (final item in body) {
            if (item is Map) {
              records.add(Map<String, dynamic>.from(item));
            }
          }
          final res = db.insertBatchRecordsSync(tableName, records);
          request.response.statusCode = HttpStatus.created;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'status': 'ok',
              'count': records.length,
              'message': res.message.isNotEmpty
                  ? res.message
                  : 'Inserted ${records.length} records into $tableName successfully',
            }),
          );
          await request.response.close();
          return;
        } else if (body is Map) {
          final record = Map<String, dynamic>.from(body);
          final res = db.insertBatchRecordsSync(tableName, [record]);
          request.response.statusCode = HttpStatus.created;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'status': 'ok',
              'count': 1,
              'message': res.message.isNotEmpty
                  ? res.message
                  : 'Record inserted successfully',
            }),
          );
          await request.response.close();
          return;
        } else {
          request.response.statusCode = HttpStatus.badRequest;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'error':
                  'Invalid JSON payload. Expected JSON object or array of objects.',
            }),
          );
          await request.response.close();
          return;
        }
      }

      if (!db.catalog.tables.containsKey(tableName)) {
        request.response.statusCode = HttpStatus.notFound;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({'error': "Table '$tableName' not found."}),
        );
        await request.response.close();
        return;
      }

      if (method == 'GET') {
        final res = await interpreter.executeScript(
          "SELECT * FROM $tableName",
        );
        final jsonRows = res.rows
            .map((r) => r.map((v) => v.value).toList())
            .toList();
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'table': tableName,
            'columns': res.columns,
            'count': jsonRows.length,
            'rows': jsonRows,
          }),
        );
      } else if (method == 'DELETE') {
        final res = await interpreter.executeScript(
          "TRUNCATE TABLE $tableName",
        );
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'message': res.message}));
      } else {
        request.response.statusCode = HttpStatus.methodNotAllowed;
      }
    } on TimeoutException {
      _errorsTotal++;
      request.response.statusCode = HttpStatus.requestTimeout;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': 'Request timed out.'}));
    } on _PayloadTooLargeException catch (e) {
      request.response.statusCode = HttpStatus.requestEntityTooLarge;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': e.message}));
    } on FormatException catch (e) {
      request.response.statusCode = HttpStatus.badRequest;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': 'Invalid JSON payload: ${e.message}'}));
    } catch (e) {
      _errorsTotal++;
      request.response.statusCode = HttpStatus.internalServerError;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': e.toString()}));
    } finally {
      _activeRequests--;
      await request.response.close();
    }
  }

  Map<String, dynamic> _generateOpenApiSpec() {
    final paths = <String, dynamic>{};
    for (final table in db.catalog.tables.values) {
      paths['/${table.name}'] = {
        'get': {
          'summary': 'Retrieve all records from ${table.name}',
          'responses': {
            '200': {'description': 'Successful query response'},
          },
        },
        'post': {
          'summary': 'Insert record into ${table.name}',
          'requestBody': {
            'content': {
              'application/json': {
                'schema': {
                  'type': 'object',
                  'properties': {
                    for (int i = 0; i < table.columnNames.length; i++)
                      table.columnNames[i]: {'type': 'string'},
                  },
                },
              },
            },
          },
          'responses': {
            '201': {'description': 'Record inserted successfully'},
          },
        },
        'delete': {
          'summary': 'Truncate ${table.name}',
          'responses': {
            '200': {'description': 'Table truncated'},
          },
        },
      };
    }

    return {
      'openapi': '3.0.0',
      'info': {
        'title': 'UltSQL REST Daemon API',
        'version': ultSqlVersion,
        'description':
            'Auto-generated OpenAPI documentation from UltSQL database catalog.',
      },
      'paths': paths,
    };
  }
}

class _PayloadTooLargeException implements Exception {
  final String message;
  const _PayloadTooLargeException(this.message);
}
