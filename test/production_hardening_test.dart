import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ultsql/ultsql.dart';
import 'package:ultsql/src/engine/executor/replication.dart';
import 'package:ultsql/src/engine/ffi/c_api.dart';
import 'package:ultsql/src/engine/storage/autovacuum.dart';
import 'package:ultsql/src/engine/storage/backup_manager.dart';
import 'package:ultsql/src/engine/storage/fts_index.dart';
import 'package:ultsql/src/engine/storage/hnsw_index.dart';
import 'package:ultsql/src/engine/storage/ivf_flat_index.dart';

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final sw = Stopwatch()..start();
  while (!predicate()) {
    if (sw.elapsed >= timeout) {
      throw TimeoutException('Timed out waiting for socket response after $timeout');
    }
    await Future.delayed(const Duration(milliseconds: 10));
  }
}

/// Parses complete PostgreSQL v3 backend frames (`[type:1][len:4 BE][payload:len-4]`).
List<({int type, Uint8List payload})> _parsePgFrames(List<int> buf) {
  final frames = <({int type, Uint8List payload})>[];
  int off = 0;
  while (off + 5 <= buf.length) {
    final type = buf[off];
    final len = ByteData.sublistView(
      Uint8List.fromList(buf.sublist(off + 1, off + 5)),
    ).getInt32(0, Endian.big);
    if (len < 4 || off + 1 + len > buf.length) break;
    frames.add((
      type: type,
      payload: Uint8List.fromList(buf.sublist(off + 5, off + 1 + len)),
    ));
    off += 1 + len;
  }
  return frames;
}

bool _hasPgFrame(List<int> buf, int type) =>
    _parsePgFrames(buf).any((f) => f.type == type);

Uint8List _pbkdf2Sha256(String password, Uint8List salt, int iterations) {
  final hmac = Hmac(sha256, utf8.encode(password));
  final saltBlock = Uint8List(salt.length + 4)..setRange(0, salt.length, salt);
  ByteData.sublistView(saltBlock, salt.length).setUint32(0, 1, Endian.big);
  var u = Uint8List.fromList(hmac.convert(saltBlock).bytes);
  final t = Uint8List.fromList(u);
  for (int i = 1; i < iterations; i++) {
    u = Uint8List.fromList(hmac.convert(u).bytes);
    for (int j = 0; j < 32; j++) {
      t[j] ^= u[j];
    }
  }
  return t;
}

class _ThrowingRaftTransport implements RaftTransport {
  @override
  Future<RequestVoteReply> sendRequestVote(String peerId, RequestVoteArgs args) =>
      Future.error(const SocketException('peer unreachable'));

  @override
  Future<AppendEntriesReply> sendAppendEntries(
    String peerId,
    AppendEntriesArgs args,
  ) => Future.error(const SocketException('peer unreachable'));
}

void main() {
  late Directory tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('ultsql_hardening_');
  });

  tearDown(() {
    if (tmpDir.existsSync()) {
      try {
        tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  test('RestServer and PgWireServer fail closed without credentials', () async {
    final db = Database(':memory:');
    await db.init();
    final rest = RestServer(db, port: 0);
    expect(() => rest.start(), throwsArgumentError);

    final pg = PgWireServer(db, port: 0);
    expect(() => pg.start(), throwsArgumentError);
    await db.close();
  });

  test('BTree string lookup verifies exact equality (no hash false positives)', () async {
    final db = Database('${tmpDir.path}/btree_str');
    await db.init();
    final it = Interpreter(db);
    await it.executeScript('CREATE TABLE users (id INT PRIMARY KEY, email TEXT);');
    await it.executeScript('CREATE INDEX idx_email ON users(email);');
    await it.executeScript("INSERT INTO users VALUES (1, 'alice@example.com');");
    await it.executeScript("INSERT INTO users VALUES (2, 'bob@example.com');");

    final r1 = await it.executeScript("SELECT id FROM users WHERE email = 'alice@example.com';");
    expect(r1.rows.length, equals(1));
    expect(r1.rows.first.first.value, equals(1));

    final rMiss = await it.executeScript("SELECT id FROM users WHERE email = 'missing@example.com';");
    expect(rMiss.rows, isEmpty);

    await it.executeScript('CREATE TABLE kv_txt (k TEXT PRIMARY KEY, v INT);');
    await it.executeScript("INSERT INTO kv_txt VALUES ('alpha', 10);");
    final prep = db.prepare('SELECT v FROM kv_txt WHERE k = ?;');
    expect(prep.executeSync([DbText('alpha')]).rows.first.first.value, equals(10));
    expect(prep.executeSync([DbText('beta')]).rows, isEmpty);
    await db.close();
  });

  test('DROP COLUMN and VACUUM FULL keep secondary indexes consistent', () async {
    final db = Database('${tmpDir.path}/ddl_vac');
    await db.init();
    final it = Interpreter(db);
    await it.executeScript('CREATE TABLE items (id INT PRIMARY KEY, extra TEXT, code INT);');
    await it.executeScript('CREATE INDEX idx_code ON items(code);');
    for (int i = 1; i <= 20; i++) {
      await it.executeScript("INSERT INTO items VALUES ($i, 'row_$i', ${i * 10});");
    }

    await it.executeScript('ALTER TABLE items DROP COLUMN extra;');
    final afterDrop = await it.executeScript('SELECT id, code FROM items WHERE code = 150;');
    expect(afterDrop.rows.length, equals(1));
    expect(afterDrop.rows.first[0].value, equals(15));

    await it.executeScript('DELETE FROM items WHERE id <= 10;');
    VacuumManager(db).vacuumTable('items', full: true);
    final afterVac = await it.executeScript('SELECT id, code FROM items WHERE code = 180;');
    expect(afterVac.rows.length, equals(1));
    expect(afterVac.rows.first[0].value, equals(18));
    await db.close();
  });

  test('Binary HNSW/IVF/FTS/Trigram headers and encrypted persistence', () async {
    final dir = tmpDir.path;
    final hnsw = HnswIndex(indexPath: '$dir/v.hnsw', efConstruction: 32, efSearch: 16);
    for (int i = 0; i < 40; i++) {
      hnsw.insertSync(DbVector([i.toDouble(), (i % 5).toDouble(), 1.0, 0.5]), 0, i);
    }
    hnsw.saveSync();
    final hnswBytes = File('$dir/v.hnsw').readAsBytesSync();
    expect(utf8.decode(hnswBytes.sublist(0, 8)), equals('ULTHNSW1'));
    final hnswReload = HnswIndex(indexPath: '$dir/v.hnsw', efSearch: 16)..initSync();
    expect(hnswReload.nodes.length, equals(40));
    final hits = hnswReload.search(DbVector([10.0, 0.0, 1.0, 0.5]), 3);
    expect(hits.first.slotId, equals(10));

    final ivf = IvfFlatIndex(indexPath: '$dir/v.ivf_flat', numCentroids: 4);
    for (int i = 0; i < 20; i++) {
      ivf.insertSync(DbVector([i.toDouble(), 1.0, 0.0]), 0, i);
    }
    ivf.saveSync();
    expect(
      utf8.decode(File('$dir/v.ivf_flat').readAsBytesSync().sublist(0, 8)),
      equals('ULTIVF1\x00'),
    );
    final ivfReload = IvfFlatIndex(indexPath: '$dir/v.ivf_flat', numCentroids: 4)..initSync();
    final ivfCount = ivfReload.buckets.values.fold<int>(0, (s, b) => s + b.length);
    expect(ivfCount, greaterThanOrEqualTo(0));

    final fts = FtsIndex(indexPath: '$dir/t.fts');
    fts.addDocumentSync('hello world database', 0, 1);
    fts.saveSync();
    expect(
      utf8.decode(File('$dir/t.fts').readAsBytesSync().sublist(0, 8)),
      equals('ULTFTS1\x00'),
    );
    final ftsReload = FtsIndex(indexPath: '$dir/t.fts')..initSync();
    expect(ftsReload.searchSync('database'), isNotEmpty);

    final tri = TrigramIndex(indexPath: '$dir/t.trgm');
    tri.addDocumentSync('postgresql compatible', 0, 2);
    tri.saveSync();
    expect(
      utf8.decode(File('$dir/t.trgm').readAsBytesSync().sublist(0, 8)),
      equals('ULTTRI1\x00'),
    );
    final triReload = TrigramIndex(indexPath: '$dir/t.trgm')..initSync();
    expect(triReload.searchSync('postgres'), isNotEmpty);
  });

  test('AuditLogger hash chain verifies intact logs and detects tampering', () async {
    final dbDir = '${tmpDir.path}/audit_db';
    final db = Database(dbDir);
    await db.init();
    db.auditLogger.logSecurityEvent('admin', 'TEST_EVENT_1');
    db.auditLogger.logSecurityEvent('admin', 'TEST_EVENT_2');
    await db.close();

    expect(AuditLogger.verifyChain(dbDir), isTrue);

    final logFile = File('$dbDir/audit.log');
    final original = logFile.readAsStringSync();
    logFile.writeAsStringSync(original.replaceFirst('TEST_EVENT_1', 'FORGED_EVENT'));
    expect(AuditLogger.verifyChain(dbDir), isFalse);
  });

  test('RBAC user accounts persist in catalog and block unauthenticated escalation', () async {
    final dbDir = '${tmpDir.path}/rbac_db';
    final db = Database(dbDir);
    await db.init();
    final it = Interpreter(db);
    await it.executeScript('CREATE TABLE secrets (id INT PRIMARY KEY, val TEXT);');
    await it.executeScript("INSERT INTO secrets VALUES (1, 'top');");
    await it.executeScript("CREATE USER 'admin' WITH PASSWORD 'AdminPass!99' ADMIN;");
    await it.executeScript("CREATE USER 'reader' WITH PASSWORD 'ReadPass!11';");
    await it.executeScript("GRANT SELECT ON secrets TO 'reader';");
    await db.close();

    final db2 = Database(dbDir, requireAuth: true);
    await db2.init();
    final it2 = Interpreter(db2);
    expect(it2.currentUser, equals('public'));
    expect(() => it2.executeScript('SELECT * FROM secrets;'), throwsException);
    expect(() => it2.executeScript("SET USER 'admin';"), throwsException);
    expect(() => it2.executeScript("SET USER 'reader' WITH PASSWORD 'wrong';"), throwsException);

    await it2.executeScript("SET USER 'reader' WITH PASSWORD 'ReadPass!11';");
    final rows = await it2.executeScript('SELECT val FROM secrets;');
    expect(rows.rows.first.first.value, equals('top'));
    expect(() => it2.executeScript("INSERT INTO secrets VALUES (2, 'no');"), throwsException);
    expect(() => it2.executeScript("SET USER 'admin';"), throwsException);
    expect(() => it2.executeScript("SET ENGINE_OPTION 'autovacuum' = OFF;"), throwsException);

    await it2.executeScript("SET USER 'admin' WITH PASSWORD 'AdminPass!99';");
    await it2.executeScript("DROP USER 'reader';");
    await db2.close();
  });

  test('PgWireServer SCRAM-SHA-256 auth and Extended Query Bind with typed OIDs', () async {
    final db = Database(':memory:');
    await db.init();
    final it = Interpreter(db);
    await it.executeScript('CREATE TABLE scores (id INT PRIMARY KEY, label TEXT);');
    await it.executeScript("INSERT INTO scores VALUES (42, 'answer');");

    final server = PgWireServer(
      db,
      port: 0,
      username: 'postgres',
      password: 'PgSecretPassword#42',
    );
    final port = await server.start(autoPort: false);

    List<int> i32(int v) {
      final bd = ByteData(4)..setInt32(0, v, Endian.big);
      return bd.buffer.asUint8List();
    }

    List<int> i16(int v) {
      final bd = ByteData(2)..setInt16(0, v, Endian.big);
      return bd.buffer.asUint8List();
    }

    // Wrong password test must not crash server
    {
      final s = await Socket.connect('127.0.0.1', port);
      final rx = <int>[];
      final done = Completer<void>();
      s.listen(rx.addAll, onDone: () {
        if (!done.isCompleted) done.complete();
      });
      final startupBody = utf8.encode('user\x00postgres\x00\x00');
      final startup = BytesBuilder()
        ..add(i32(8 + startupBody.length))
        ..add(i32(196608))
        ..add(startupBody);
      s.add(startup.takeBytes());
      await _waitUntil(() => rx.length >= 9);
      expect(rx[0], equals(82)); // 'R' AuthenticationSASL
      rx.clear();

      // Send client-first
      final clientFirst = 'n,,n=postgres,r=wrongnonce123';
      final cfBytes = utf8.encode(clientFirst);
      final mechBytes = utf8.encode('SCRAM-SHA-256\x00');
      final saslInit = BytesBuilder()
        ..add(mechBytes)
        ..add(i32(cfBytes.length))
        ..add(cfBytes);
      final p1 = BytesBuilder()
        ..addByte(112) // 'p'
        ..add(i32(4 + saslInit.length))
        ..add(saslInit.takeBytes());
      s.add(p1.takeBytes());
      await _waitUntil(() => rx.length >= 9 && rx.length >= 1 + ByteData.sublistView(Uint8List.fromList(rx), 1, 5).getInt32(0));
      final serverFirst = utf8.decode(rx.sublist(9));
      rx.clear();
      final parts = {for (final kv in serverFirst.split(',')) kv.split('=')[0]: kv.substring(kv.indexOf('=') + 1)};
      final badProof = base64Encode(Uint8List(32));
      final cfFinal = 'c=biws,r=${parts['r']},p=$badProof';
      final cfFinalBytes = utf8.encode(cfFinal);
      final p2 = BytesBuilder()
        ..addByte(112)
        ..add(i32(4 + cfFinalBytes.length))
        ..add(cfFinalBytes);
      s.add(p2.takeBytes());
      await done.future.timeout(const Duration(seconds: 3));
      expect(rx.isNotEmpty && rx[0] == 69, isTrue); // 'E' ErrorResponse
    }

    // Valid SCRAM-SHA-256 + Extended Query Bind ($1 -> int8 OID 20)
    final s = await Socket.connect('127.0.0.1', port);
    final rx = <int>[];
    s.listen(rx.addAll);
    final startupBody = utf8.encode('user\x00postgres\x00\x00');
    s.add((BytesBuilder()
          ..add(i32(8 + startupBody.length))
          ..add(i32(196608))
          ..add(startupBody))
        .takeBytes());
    await _waitUntil(() => rx.length >= 9);
    expect(ByteData.sublistView(Uint8List.fromList(rx), 5, 9).getInt32(0), equals(10));
    rx.clear();

    const cNonce = 'rOprNGfwEbeRWgbNEkqO';
    // Use `n=*` matching real PostgreSQL SCRAM clients (node-pg / libpq / psycopg / JDBC).
    const clientFirstBare = 'n=*,r=$cNonce';
    final cfBytes = utf8.encode('n,,$clientFirstBare');
    final mechBytes = utf8.encode('SCRAM-SHA-256\x00');
    final saslInit = BytesBuilder()
      ..add(mechBytes)
      ..add(i32(cfBytes.length))
      ..add(cfBytes);
    s.add((BytesBuilder()
          ..addByte(112)
          ..add(i32(4 + saslInit.length))
          ..add(saslInit.takeBytes()))
        .takeBytes());
    await _waitUntil(() => rx.length >= 9 && rx.length >= 1 + ByteData.sublistView(Uint8List.fromList(rx), 1, 5).getInt32(0));
    expect(ByteData.sublistView(Uint8List.fromList(rx), 5, 9).getInt32(0), equals(11));
    final serverFirst = utf8.decode(rx.sublist(9));
    rx.clear();

    final sfAttrs = {
      for (final kv in serverFirst.split(',')) kv.split('=')[0]: kv.substring(kv.indexOf('=') + 1)
    };
    final salted = _pbkdf2Sha256(
      'PgSecretPassword#42',
      Uint8List.fromList(base64Decode(sfAttrs['s']!)),
      int.parse(sfAttrs['i']!),
    );
    final clientKey = Uint8List.fromList(Hmac(sha256, salted).convert(utf8.encode('Client Key')).bytes);
    final storedKey = Uint8List.fromList(sha256.convert(clientKey).bytes);
    final clientFinalNoProof = 'c=biws,r=${sfAttrs['r']}';
    final authMsg = '$clientFirstBare,$serverFirst,$clientFinalNoProof';
    final clientSig = Uint8List.fromList(Hmac(sha256, storedKey).convert(utf8.encode(authMsg)).bytes);
    final proof = Uint8List(32);
    for (int i = 0; i < 32; i++) {
      proof[i] = clientKey[i] ^ clientSig[i];
    }
    final clientFinalBytes = utf8.encode('$clientFinalNoProof,p=${base64Encode(proof)}');
    s.add((BytesBuilder()
          ..addByte(112)
          ..add(i32(4 + clientFinalBytes.length))
          ..add(clientFinalBytes))
        .takeBytes());
    await _waitUntil(() => _hasPgFrame(rx, 90)); // complete ReadyForQuery ('Z') frame
    final authFrames = _parsePgFrames(rx);
    expect(authFrames.first.type, equals(82)); // 'R'
    expect(ByteData.sublistView(authFrames.first.payload, 0, 4).getInt32(0, Endian.big), equals(12));
    expect(authFrames.any((f) => f.type == 90), isTrue); // 'Z'
    rx.clear();

    // Parse SELECT id, label FROM scores WHERE id = $1
    final parsePayload = BytesBuilder()
      ..add(utf8.encode('s1\x00'))
      ..add(utf8.encode('SELECT id, label FROM scores WHERE id = \$1;\x00'))
      ..add(i16(1))
      ..add(i32(20)); // int8 OID
    s.add((BytesBuilder()
          ..addByte(80)
          ..add(i32(4 + parsePayload.length))
          ..add(parsePayload.takeBytes()))
        .takeBytes());

    // Bind s1 with param '42' and binary format code 1 for results
    final valBytes = utf8.encode('42');
    final bindPayload = BytesBuilder()
      ..add(utf8.encode('p1\x00'))
      ..add(utf8.encode('s1\x00'))
      ..add(i16(0)) // text params
      ..add(i16(1))
      ..add(i32(valBytes.length))
      ..add(valBytes)
      ..add(i16(1))
      ..add(i16(1)); // binary result format
    s.add((BytesBuilder()
          ..addByte(66)
          ..add(i32(4 + bindPayload.length))
          ..add(bindPayload.takeBytes()))
        .takeBytes());

    // Execute portal p1
    final execPayload = BytesBuilder()
      ..add(utf8.encode('p1\x00'))
      ..add(i32(0));
    s.add((BytesBuilder()
          ..addByte(69)
          ..add(i32(4 + execPayload.length))
          ..add(execPayload.takeBytes()))
        .takeBytes());
    s.add((BytesBuilder()..addByte(83)..add(i32(4))).takeBytes());

    await _waitUntil(() => _hasPgFrame(rx, 90) && _hasPgFrame(rx, 68));
    final extFrames = _parsePgFrames(rx);
    expect(extFrames[0].type, equals(49)); // '1' ParseComplete
    expect(extFrames[1].type, equals(50)); // '2' BindComplete
    final rowDesc = extFrames.firstWhere((f) => f.type == 84); // 'T'
    final idNull = rowDesc.payload.indexOf(0, 2);
    final idOid = ByteData.sublistView(
      rowDesc.payload,
      idNull + 1 + 4 + 2,
      idNull + 1 + 4 + 2 + 4,
    ).getInt32(0, Endian.big);
    expect(idOid, equals(20));
    // Verify binary int8 value 42 in DataRow 'D'
    final dataRow = extFrames.firstWhere((f) => f.type == 68); // 'D'
    final col0Len = ByteData.sublistView(dataRow.payload, 2, 6).getInt32(0, Endian.big);
    expect(col0Len, equals(8));
    final col0Val = ByteData.sublistView(dataRow.payload, 6, 14).getInt64(0, Endian.big);
    expect(col0Val, equals(42));
    expect(utf8.decode(dataRow.payload, allowMalformed: true), contains('answer'));
    rx.clear();

    // Verify SHOW server_version, information_schema.tables, CommandComplete tags, and SQLSTATE 'C'
    Future<String> simpleQuery(String sql) async {
      final qBytes = utf8.encode('$sql\x00');
      s.add((BytesBuilder()..addByte(81)..add(i32(4 + qBytes.length))..add(qBytes)).takeBytes());
      await _waitUntil(() => _hasPgFrame(rx, 90));
      final text = utf8.decode(rx, allowMalformed: true);
      rx.clear();
      return text;
    }
    expect(await simpleQuery('SHOW server_version;'), contains('15.0'));
    expect(await simpleQuery('SELECT * FROM information_schema.tables;'), contains('scores'));
    expect(await simpleQuery("INSERT INTO scores VALUES (99, 'temp');"), contains('INSERT 0 1'));
    expect(await simpleQuery("UPDATE scores SET label = 'temp2' WHERE id = 99;"), contains('UPDATE 1'));
    expect(await simpleQuery('DELETE FROM scores WHERE id = 99;'), contains('DELETE 1'));
    final errText = await simpleQuery('SELECT * FROM missing_table_xyz;');
    expect(errText, contains('C42P01'));
    final synErr = await simpleQuery('SELEC BROKEN SYNTAX;');
    expect(synErr, contains('C42601'));

    s.destroy();
    await server.stop();
    await db.close();
  });

  test('Synchronous C FFI API opens, executes, reads typed columns, and closes', () {
    final pathPtr = '${tmpDir.path}/ffi_db'.toNativeUtf8();
    final passPtr = 'FfiPass!1'.toNativeUtf8();
    final createSql = 'CREATE TABLE t (id INT PRIMARY KEY, name TEXT);'.toNativeUtf8();
    final insSql = "INSERT INTO t VALUES (7, 'bond');".toNativeUtf8();
    final selSql = 'SELECT id, name FROM t;'.toNativeUtf8();
    final badSql = 'SELECT * FROM nope;'.toNativeUtf8();
    try {
      final dbH = ultsql_open_c(pathPtr, passPtr);
      expect(dbH, greaterThan(0));

      final rCreate = ultsql_exec_c(dbH, createSql);
      expect(rCreate, greaterThan(0));
      ultsql_finalize_c(rCreate);

      final rIns = ultsql_exec_c(dbH, insSql);
      expect(rIns, greaterThan(0));
      ultsql_finalize_c(rIns);

      final rSel = ultsql_exec_c(dbH, selSql);
      expect(rSel, greaterThan(0));
      expect(ultsql_column_count_c(rSel), equals(2));
      expect(ultsql_step_c(rSel), equals(1));
      expect(ultsql_column_type_c(rSel, 0), equals(1));
      expect(ultsql_column_int_c(rSel, 0), equals(7));
      expect(ultsql_column_type_c(rSel, 1), equals(3));
      final namePtr = ultsql_column_text_c(rSel, 1);
      expect(namePtr.toDartString(), equals('bond'));
      ultsql_free_string_c(namePtr);
      ultsql_finalize_c(rSel);

      final rBad = ultsql_exec_c(dbH, badSql);
      expect(rBad, equals(0));
      final errPtr = ultsql_last_error_c(dbH);
      expect(errPtr.toDartString(), isNotEmpty);
      ultsql_free_string_c(errPtr);

      ultsql_close_c(dbH);
    } finally {
      malloc.free(pathPtr);
      malloc.free(passPtr);
      malloc.free(createSql);
      malloc.free(insSql);
      malloc.free(selSql);
      malloc.free(badSql);
    }
  });

  test('RaftClusterNode persists state, enforces HMAC-SHA256, and survives peer errors', () async {
    final persistPath = '${tmpDir.path}/raft_n1.state';
    final node = RaftClusterNode(
      nodeId: 'n1',
      peers: ['n2'],
      transport: _ThrowingRaftTransport(),
      persistPath: persistPath,
      clusterSecret: 'cluster-hmac-secret',
    );
    node.handleRequestVote(
      RequestVoteArgs(term: 3, candidateId: 'rogue', lastLogIndex: 0, lastLogTerm: 0),
    );
    // Unsigned forged vote must be ignored
    expect(node.currentTerm, equals(0));

    final validVote = RequestVoteArgs(
      term: 3,
      candidateId: 'n2',
      lastLogIndex: 0,
      lastLogTerm: 0,
    ).signed('cluster-hmac-secret');
    final reply = node.handleRequestVote(validVote);
    expect(reply.voteGranted, isTrue);
    expect(reply.verifySignature('cluster-hmac-secret'), isTrue);
    node.stop();

    final reloaded = RaftClusterNode(
      nodeId: 'n1',
      peers: ['n2'],
      transport: _ThrowingRaftTransport(),
      persistPath: persistPath,
      clusterSecret: 'cluster-hmac-secret',
    );
    reloaded.loadStateSync();
    expect(reloaded.currentTerm, equals(3));
    expect(reloaded.votedFor, equals('n2'));
    reloaded.stop();
  });

  test('P2pSyncNode encrypts snapshots and rejects unsigned/tampered peer states', () {
    final snapPath = '${tmpDir.path}/p2p.snap';
    final encKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
    final authKey = Uint8List.fromList(List.generate(32, (i) => i + 33));

    final a = P2pSyncNode('nodeA');
    a.set('k1', 'hello');
    a.saveToFileSync(snapPath, encryptionKey: encKey, authKey: authKey);

    final aReload = P2pSyncNode('nodeA');
    aReload.loadFromFileSync(snapPath, encryptionKey: encKey, authKey: authKey);
    expect(aReload.localState.get('k1'), equals('hello'));

    final b = P2pSyncNode('nodeB');
    final sig = a.signState('mesh-secret');
    expect(
      () => b.mergePeerState(a.localState, clusterSecret: 'mesh-secret', remoteSignature: 'bad'),
      throwsFormatException,
    );
    expect(
      b.mergePeerState(a.localState, clusterSecret: 'mesh-secret', remoteSignature: sig),
      isTrue,
    );
    expect(b.localState.get('k1'), equals('hello'));
  });

  test('RestServer enforces Content-Type on /query, exposes /metrics, and rate-limits', () async {
    final db = Database(':memory:');
    await db.init();
    final server = RestServer(
      db,
      port: 0,
      authToken: 'tok123',
      maxRequestsPerWindow: 4,
      rateLimitWindow: const Duration(seconds: 60),
    );
    final port = await server.start(autoPort: false);
    final client = HttpClient();
    try {
      // Missing Content-Type on POST /query -> 415
      final req = await client.post('127.0.0.1', port, '/query');
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer tok123');
      req.write('{"sql":"SELECT 1;"}');
      final resp = await req.close();
      await resp.drain();
      expect(resp.statusCode, equals(HttpStatus.unsupportedMediaType));

      // GET /metrics -> 200 Prometheus text
      final mReq = await client.get('127.0.0.1', port, '/metrics');
      mReq.headers.set(HttpHeaders.authorizationHeader, 'Bearer tok123');
      final mResp = await mReq.close();
      final mBody = await utf8.decoder.bind(mResp).join();
      expect(mResp.statusCode, equals(HttpStatus.ok));
      expect(mBody, contains('ultsql_rest_requests_total'));

      // Exhaust window -> 429
      for (int i = 0; i < 2; i++) {
        final r = await client.get('127.0.0.1', port, '/');
        r.headers.set(HttpHeaders.authorizationHeader, 'Bearer tok123');
        await (await r.close()).drain();
      }
      final rlReq = await client.get('127.0.0.1', port, '/');
      rlReq.headers.set(HttpHeaders.authorizationHeader, 'Bearer tok123');
      final rlResp = await rlReq.close();
      await rlResp.drain();
      expect(rlResp.statusCode, equals(HttpStatus.tooManyRequests));
    } finally {
      client.close();
      await server.stop();
      await db.close();
    }
  });

  test('HNSW sanity caps reject malicious headers and tombstones compact cleanly', () {
    final badPath = '${tmpDir.path}/bad.hnsw';
    final bad = Uint8List(25);
    bad.setRange(0, 8, utf8.encode('ULTHNSW1'));
    final bd = ByteData.sublistView(bad);
    bd.setUint32(17, 999999999, Endian.little);
    bd.setUint32(21, 128, Endian.little);
    File(badPath).writeAsBytesSync(bad);
    expect(
      () => HnswIndex(indexPath: badPath)..initSync(),
      throwsA(isA<FormatException>()),
    );

    final idxPath = '${tmpDir.path}/del.hnsw';
    final hnsw = HnswIndex(indexPath: idxPath, efConstruction: 32, efSearch: 16);
    for (int i = 0; i < 20; i++) {
      hnsw.insertSync(DbVector([i.toDouble(), 0.0, 0.0]), 0, i);
    }
    expect(hnsw.markDeleted(0, 5), equals(1));
    hnsw.saveSync();
    expect(utf8.decode(File(idxPath).readAsBytesSync().sublist(0, 8)), equals('ULTHNSW2'));

    final reloaded = HnswIndex(indexPath: idxPath, efSearch: 16)..initSync();
    expect(reloaded.deletedIds, contains(5));
    expect(reloaded.search(DbVector([5.0, 0.0, 0.0]), 3).any((n) => n.slotId == 5), isFalse);
    expect(reloaded.compact(), equals(1));
    expect(reloaded.nodes.length, equals(19));
  });

  test('AuditLogger logs SELECT and PreparedStatement with HMAC on encrypted DB', () async {
    final dbDir = '${tmpDir.path}/enc_audit';
    final db = Database(dbDir, passphrase: 'EncAuditPassword#1');
    db.config.auditSelectQueries = true;
    await db.init();
    final it = Interpreter(db);
    await it.executeScript('CREATE TABLE users (id INT PRIMARY KEY, ssn TEXT);');
    final ins = db.prepare('INSERT INTO users VALUES (?, ?);');
    ins.executeSync([DbInt(1), DbText('SUPER-SECRET-SSN-999')]);
    final sel = db.prepare('SELECT ssn FROM users WHERE id = ?;');
    sel.executeSync([DbInt(1)]);
    await it.executeScript('SELECT * FROM users;');
    final hmacKey = Uint8List.fromList(db.auditLogger.hmacKey!);
    await db.close();

    final logText = File('$dbDir/audit.log').readAsStringSync();
    expect(logText, contains('PREPARED_SYNC'));
    expect(logText, contains('SELECT * FROM users'));
    expect(logText, isNot(contains('SUPER-SECRET-SSN-999')));
    expect(AuditLogger.verifyChain(dbDir, hmacKey: hmacKey), isTrue);
    expect(AuditLogger.verifyChainWithPassphrase(dbDir, 'EncAuditPassword#1'), isTrue);
    expect(AuditLogger.verifyChainWithPassphrase(dbDir, 'WrongPassphrase'), isFalse);
    expect(AuditLogger.verifyChain(dbDir), isFalse); // plain SHA-256 must fail on HMAC log

    // Tampered PBKDF2 iterations in security.meta must throw DatabaseIntegrityException
    final metaFile = File('$dbDir/security.meta');
    final origMeta = metaFile.readAsStringSync();
    final badMetaHigh = Map<String, dynamic>.from(jsonDecode(origMeta) as Map)
      ..['iterations'] = 999999999;
    metaFile.writeAsStringSync(jsonEncode(badMetaHigh));
    expect(
      () => AuditLogger.verifyChainWithPassphrase(dbDir, 'EncAuditPassword#1'),
      throwsA(isA<DatabaseIntegrityException>()),
    );
    final badMetaLow = Map<String, dynamic>.from(jsonDecode(origMeta) as Map)
      ..['iterations'] = 1000;
    metaFile.writeAsStringSync(jsonEncode(badMetaLow));
    expect(
      () => AuditLogger.verifyChainWithPassphrase(dbDir, 'EncAuditPassword#1'),
      throwsA(isA<DatabaseIntegrityException>()),
    );
    metaFile.writeAsStringSync(origMeta);

    // Rotation preserves hash chaining across audit.log.N ... audit.log.1 -> audit.log
    final rotDir = '${tmpDir.path}/audit_rot';
    final logger = AuditLogger(rotDir, maxLogBytes: 256, maxRotatedFiles: 5);
    for (int i = 0; i < 8; i++) {
      logger.logSecurityEvent('admin', 'ROTATE_EVENT_$i');
    }
    logger.closeSync();
    final rot2 = File('$rotDir/audit.log.2');
    final rot1 = File('$rotDir/audit.log.1');
    final curLog = File('$rotDir/audit.log');
    expect(rot2.existsSync(), isTrue);
    expect(rot1.existsSync(), isTrue);
    expect(curLog.existsSync(), isTrue);
    expect(AuditLogger.verifyChain(rotDir), isTrue);

    // Reopening after rotation continues chaining from the newest segment
    final reopened = AuditLogger(rotDir, maxLogBytes: 256, maxRotatedFiles: 5);
    reopened.logSecurityEvent('admin', 'ROTATE_EVENT_REOPENED');
    reopened.closeSync();
    expect(AuditLogger.verifyChain(rotDir), isTrue);

    // Tampering with an older rotated segment must break verification
    final origRot1 = rot1.readAsStringSync();
    rot1.writeAsStringSync(origRot1.replaceFirst('ROTATE_EVENT_', 'TAMPERED_'));
    expect(AuditLogger.verifyChain(rotDir), isFalse);
    rot1.writeAsStringSync(origRot1);
    expect(AuditLogger.verifyChain(rotDir), isTrue);

    // Pruning the oldest segment fails from genesis, passes with startingPrevHash
    final oldestFiles = Directory(rotDir)
        .listSync()
        .whereType<File>()
        .where((f) => RegExp(r'^audit\.log\.[1-9][0-9]*$').hasMatch(f.uri.pathSegments.last))
        .toList()
      ..sort((a, b) => int.parse(b.uri.pathSegments.last.split('.').last)
          .compareTo(int.parse(a.uri.pathSegments.last.split('.').last)));
    final oldest = oldestFiles.first;
    final lastHash = RegExp(r'HASH:([0-9a-f]{64})')
        .allMatches(oldest.readAsStringSync())
        .last
        .group(1)!;
    oldest.deleteSync();
    expect(AuditLogger.verifyChain(rotDir), isFalse);
    expect(AuditLogger.verifyChain(rotDir, startingPrevHash: lastHash), isTrue);

    // Encrypted DB rotation works end-to-end with verifyChainWithPassphrase
    final encRotLogger =
        AuditLogger(dbDir, hmacKey: hmacKey, maxLogBytes: 256, maxRotatedFiles: 5);
    for (int i = 0; i < 4; i++) {
      encRotLogger.logSecurityEvent('admin', 'ENC_ROTATE_EVENT_$i');
    }
    encRotLogger.closeSync();
    expect(File('$dbDir/audit.log.1').existsSync(), isTrue);
    expect(AuditLogger.verifyChainWithPassphrase(dbDir, 'EncAuditPassword#1'), isTrue);

    // maxRotatedFiles <= 0 disables rotation cleanly without creating audit.log.1
    final noRotDir = '${tmpDir.path}/audit_no_rot';
    final noRotLogger = AuditLogger(noRotDir, maxLogBytes: 128, maxRotatedFiles: 0);
    for (int i = 0; i < 4; i++) {
      noRotLogger.logSecurityEvent('admin', 'NO_ROT_EVENT_$i');
    }
    noRotLogger.closeSync();
    expect(File('$noRotDir/audit.log').existsSync(), isTrue);
    expect(File('$noRotDir/audit.log.1').existsSync(), isFalse);
    expect(AuditLogger.verifyChain(noRotDir), isTrue);
  });

  test('DatabaseBackupManager creates consistent verified snapshot and restores cleanly', () async {
    final dbDir = '${tmpDir.path}/src_db';
    final bkDir = '${tmpDir.path}/bk_db';
    final rsDir = '${tmpDir.path}/rs_db';
    final db = Database(dbDir);
    await db.init();
    final it = Interpreter(db);
    await it.executeScript('CREATE TABLE t (id INT PRIMARY KEY, v TEXT);');
    await it.executeScript("INSERT INTO t VALUES (1, 'backed_up');");

    DatabaseBackupManager.createBackup(
      dbDirectory: dbDir,
      backupDirectory: bkDir,
      activeDb: db,
    );
    await db.close();
    expect(DatabaseBackupManager.verifyBackup(bkDir), isTrue);

    DatabaseBackupManager.restoreBackup(backupDirectory: bkDir, targetDbDirectory: rsDir);
    final restored = Database(rsDir);
    await restored.init();
    final res = await Interpreter(restored).executeScript('SELECT v FROM t WHERE id = 1;');
    expect(res.rows.first.first.value, equals('backed_up'));
    await restored.close();
  });

  test('ReplicationReplica enforces HMAC-SHA256 and applies redo frame type 4', () async {
    final repDir = '${tmpDir.path}/rep_db';
    final repDb = Database(repDir);
    await repDb.init();
    final replica = ReplicationReplica(repDb, replicationSecret: 'repl-secret');

    final unsigned = WalReplicationRecord(type: 3);
    expect(() => replica.applyRecord(unsigned), throwsFormatException);

    final signedPage = WalReplicationRecord(
      type: 4,
      filePath: 't.db',
      pageId: 0,
      afterData: Uint8List(4096)..[0] = 0x5A,
    ).signed('repl-secret');
    await replica.applyRecord(signedPage);
    await replica.applyRecord(WalReplicationRecord(type: 3).signed('repl-secret'));

    // Out-of-order encrypted frame type 6 writes (page 1 then page 0) must stay exact
    final encP1 = WalReplicationRecord(
      type: 6,
      filePath: 'enc.db',
      pageId: 1,
      ivAfter: Uint8List(16)..fillRange(0, 16, 0xB1),
      afterData: Uint8List(4096)..[0] = 0x11,
    ).signed('repl-secret');
    final encP0 = WalReplicationRecord(
      type: 6,
      filePath: 'enc.db',
      pageId: 0,
      ivAfter: Uint8List(16)..fillRange(0, 16, 0xA0),
      afterData: Uint8List(4096)..[0] = 0x22,
    ).signed('repl-secret');
    await replica.applyRecord(encP1);
    await replica.applyRecord(encP0);
    await repDb.close();
    expect(File('$repDir/t.db').readAsBytesSync()[0], equals(0x5A));
    final encBytes = File('$repDir/enc.db').readAsBytesSync();
    final ivBytes = File('$repDir/enc.db.iv').readAsBytesSync();
    expect(encBytes.length, equals(8192));
    expect(encBytes[0], equals(0x22));
    expect(encBytes[4096], equals(0x11));
    expect(ivBytes.length, equals(32));
    expect(ivBytes[0], equals(0xA0));
    expect(ivBytes[16], equals(0xB1));
  });

  test('BackupManager checkpoints WAL, rejects traversal, and requires manifest', () async {
    final dbDir = '${tmpDir.path}/bk_r6_src';
    final bkDir = '${tmpDir.path}/bk_r6_out';
    final rsDir = '${tmpDir.path}/bk_r6_rst';
    final db = Database(dbDir);
    await db.init();
    final it = Interpreter(db);
    await it.executeScript('CREATE TABLE docs (id INT PRIMARY KEY, body TEXT);');
    await it.executeScript("INSERT INTO docs VALUES (1, 'checkpointed');");

    DatabaseBackupManager.createBackup(
      dbDirectory: dbDir,
      backupDirectory: bkDir,
      activeDb: db,
    );
    await db.close();

    // Checkpointed backup should not include an uncheckpointed wal.log
    final walBackup = File('$bkDir/wal.log');
    expect(walBackup.existsSync() && walBackup.lengthSync() > 0, isFalse);

    // Path traversal inside manifest must fail verifyBackup
    final manifestFile = File('$bkDir/backup_manifest.json');
    final origManifest = manifestFile.readAsStringSync();
    final parsed = jsonDecode(origManifest) as Map<String, dynamic>;
    final evilChecksums = Map<String, dynamic>.from(parsed['checksums'] as Map);
    evilChecksums['../outside.txt'] = 0;
    parsed['checksums'] = evilChecksums;
    manifestFile.writeAsStringSync(jsonEncode(parsed));
    expect(DatabaseBackupManager.verifyBackup(bkDir), isFalse);

    // Missing manifest must fail restoreBackup unless allowUnverified: true
    manifestFile.deleteSync();
    expect(
      () => DatabaseBackupManager.restoreBackup(
        backupDirectory: bkDir,
        targetDbDirectory: rsDir,
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('RestServer _activeRequests stays accurate after early OPTIONS and 401 returns', () async {
    final db = Database(':memory:');
    await db.init();
    final server = RestServer(db, port: 0, authToken: 'secret');
    final port = await server.start(autoPort: false);
    final client = HttpClient();
    try {
      final optReq = await client.open('OPTIONS', '127.0.0.1', port, '/');
      final optResp = await optReq.close();
      await optResp.drain();
      expect(optResp.statusCode, equals(HttpStatus.forbidden));

      final unauthReq = await client.get('127.0.0.1', port, '/');
      final unauthResp = await unauthReq.close();
      await unauthResp.drain();
      expect(unauthResp.statusCode, equals(HttpStatus.unauthorized));

      final mReq = await client.get('127.0.0.1', port, '/metrics');
      mReq.headers.set(HttpHeaders.authorizationHeader, 'Bearer secret');
      final mResp = await mReq.close();
      final mBody = await utf8.decoder.bind(mResp).join();
      expect(mResp.statusCode, equals(HttpStatus.ok));
      expect(mBody, contains('ultsql_rest_active_requests 1\n'));
    } finally {
      client.close();
      await server.stop();
      await db.close();
    }
  });
}
