import 'dart:io';
import 'package:ultsql/src/engine/executor/interpreter.dart';
import 'package:ultsql/src/engine/network/pg_wire_server.dart';
import 'package:ultsql/src/version.dart';

void main(List<String> args) async {
  int port = 5432;
  String host = '127.0.0.1';
  String dataDir = './ultsql_data';
  String defaultDbName = 'main.db';
  String? passphrase = Platform.environment['ULTSQL_PASSPHRASE'];
  String? pgPassword = Platform.environment['ULTSQL_PG_PASSWORD'];
  String pgUser = Platform.environment['ULTSQL_PG_USER'] ?? 'postgres';
  bool allowInsecureNoAuth = false;
  bool readPasswordStdin = false;

  for (int i = 0; i < args.length; i++) {
    final arg = args[i];
    if ((arg == '--port' || arg == '-p') && i + 1 < args.length) {
      port = int.tryParse(args[++i]) ?? 5432;
    } else if (arg.startsWith('--port=')) {
      port = int.tryParse(arg.substring(7)) ?? 5432;
    } else if ((arg == '--host' || arg == '-h') && i + 1 < args.length) {
      host = args[++i];
    } else if (arg.startsWith('--host=')) {
      host = arg.substring(7);
    } else if ((arg == '--data-dir' || arg == '-d') && i + 1 < args.length) {
      dataDir = args[++i];
    } else if (arg.startsWith('--data-dir=')) {
      dataDir = arg.substring(11);
    } else if (arg == '--password-stdin') {
      readPasswordStdin = true;
    } else if (arg == '--allow-insecure-no-auth') {
      allowInsecureNoAuth = true;
    } else if (arg == '--pg-user' && i + 1 < args.length) {
      pgUser = args[++i];
    } else if (arg.startsWith('--pg-user=')) {
      pgUser = arg.substring(10);
    } else if (arg == '--pg-password' && i + 1 < args.length) {
      stderr.writeln('WARNING: Passing --pg-password on argv exposes secrets in process lists; use ULTSQL_PG_PASSWORD env var.');
      pgPassword = args[++i];
    } else if (arg.startsWith('--pg-password=')) {
      stderr.writeln('WARNING: Passing --pg-password on argv exposes secrets in process lists; use ULTSQL_PG_PASSWORD env var.');
      pgPassword = arg.substring(14);
    } else if ((arg == '--password' ||
            arg == '--passphrase' ||
            arg == '--key') &&
        i + 1 < args.length) {
      stderr.writeln('WARNING: Passing $arg on argv exposes secrets in process lists; use ULTSQL_PASSPHRASE env var or --password-stdin.');
      passphrase = args[++i];
    } else if (arg.startsWith('--password=')) {
      stderr.writeln('WARNING: Passing --password on argv exposes secrets in process lists; use ULTSQL_PASSPHRASE env var or --password-stdin.');
      passphrase = arg.substring(11);
    } else if (arg.startsWith('--passphrase=')) {
      stderr.writeln('WARNING: Passing --passphrase on argv exposes secrets in process lists; use ULTSQL_PASSPHRASE env var or --password-stdin.');
      passphrase = arg.substring(13);
    } else if (arg.startsWith('--key=')) {
      stderr.writeln('WARNING: Passing --key on argv exposes secrets in process lists; use ULTSQL_PASSPHRASE env var or --password-stdin.');
      passphrase = arg.substring(6);
    } else if (arg == '--version' || arg == '-v') {
      print('UltSQL Server Daemon v$ultSqlVersion');
      exit(0);
    } else if (arg == '--help') {
      _printHelp();
      exit(0);
    }
  }

  if (readPasswordStdin) {
    final line = stdin.readLineSync()?.trim();
    if (line != null && line.isNotEmpty) passphrase = line;
  }

  final dir = Directory(dataDir);
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }

  print('===============================================================');
  print('🚀 UltSQL Server Daemon v$ultSqlVersion');
  print('   Converged Database Engine (SQL + NoSQL + Vector RAG + PL/SQL)');
  print('===============================================================');
  print('📁 Data Directory : ${dir.absolute.path}');
  print('🌐 Host Address   : $host');
  print('🔌 Protocol Port   : $port (PostgreSQL Wire Protocol v3 / SCRAM-SHA-256)');
  if (passphrase != null) {
    print('🔒 Encryption      : AES-256-CTR Enabled');
  }

  final dbPath = '$dataDir/$defaultDbName';
  final db = Database(dbPath, passphrase: passphrase);
  try {
    await db.init();
  } on DatabaseLockException catch (e) {
    stderr.writeln('❌ Error: ${e.message}');
    exit(1);
  }

  final pgServer = PgWireServer(
    db,
    port: port,
    address: host,
    username: pgUser,
    password: pgPassword,
    allowInsecureNoAuth: allowInsecureNoAuth,
  );

  try {
    await pgServer.start();
  } on ArgumentError catch (e) {
    stderr.writeln('❌ Auth configuration error: ${e.message}');
    stderr.writeln('   Set ULTSQL_PG_PASSWORD or pass --allow-insecure-no-auth for local dev.');
    await db.close();
    exit(1);
  }
  print('✅ UltSQL Server Daemon is RUNNING & ready for connections!');
  print('👉 Connect using psql, DBeaver, DataGrip, or UltSQL Client App.');
  print('   Example: psql -h $host -p $port -U $pgUser');
  print('Press Ctrl+C to stop server.\n');

  ProcessSignal.sigint.watch().listen((_) async {
    print('\n🛑 Shutting down UltSQL Server Daemon...');
    await pgServer.stop();
    await db.close();
    print('👋 Server stopped cleanly. Goodbye!');
    exit(0);
  });
}

void _printHelp() {
  print('''
UltSQL Server Daemon Command Line Options:
  -p, --port <number>        TCP Port to listen on (Default: 5432)
  -h, --host <address>       Host interface binding (Default: 127.0.0.1)
  -d, --data-dir <path>      Directory path to store database files (Default: ./ultsql_data)
      --pg-user <name>       PGWire SCRAM-SHA-256 username (or ULTSQL_PG_USER, default: postgres)
      --password-stdin       Read encryption passphrase from stdin
      --allow-insecure-no-auth  Allow running without PGWire password (local dev only)
      --help                 Show this help message

Environment Variables (recommended over argv):
  ULTSQL_PASSPHRASE          Passphrase for AES-256-CTR database encryption
  ULTSQL_PG_PASSWORD         Password for PGWire SCRAM-SHA-256 authentication
  ULTSQL_PG_USER             Username for PGWire authentication (default: postgres)
''');
}
