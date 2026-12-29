import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:ultsql/src/engine/executor/interpreter.dart';
import 'package:ultsql/src/engine/network/pg_wire_server.dart';

class _PgMsg {
  final int type;
  final Uint8List payload;
  _PgMsg(this.type, this.payload);
  String get char => String.fromCharCode(type);
}

class _SimplePgClient {
  final Socket socket;
  final List<int> _buf = [];
  _SimplePgClient(this.socket) {
    socket.listen(_buf.addAll);
  }

  static List<int> _i32(int v) => (ByteData(4)..setInt32(0, v, Endian.big)).buffer.asUint8List();
  static List<int> _i16(int v) => (ByteData(2)..setInt16(0, v, Endian.big)).buffer.asUint8List();

  Future<void> startup(String user, String db) async {
    final body = BytesBuilder()
      ..add(_i32(196608))
      ..add(utf8.encode('user'))
      ..addByte(0)
      ..add(utf8.encode(user))
      ..addByte(0)
      ..add(utf8.encode('database'))
      ..addByte(0)
      ..add(utf8.encode(db))
      ..addByte(0)
      ..addByte(0);
    final b = body.takeBytes();
    socket.add([..._i32(b.length + 4), ...b]);
    await socket.flush();
  }

  Future<void> sendSimpleQuery(String sql) async {
    final q = [...utf8.encode(sql), 0];
    socket.add([81, ..._i32(q.length + 4), ...q]); // 'Q'
    await socket.flush();
  }

  Future<void> sendParseDescribeSync(String sql, {List<int> oids = const []}) async {
    final p = BytesBuilder()
      ..addByte(0) // unnamed stmt
      ..add(utf8.encode(sql))
      ..addByte(0)
      ..add(_i16(oids.length));
    for (final oid in oids) {
      p.add(_i32(oid));
    }
    final pb = p.takeBytes();
    socket.add([80, ..._i32(pb.length + 4), ...pb]); // 'P'
    final d = [83, 0]; // 'S', unnamed
    socket.add([68, ..._i32(d.length + 4), ...d]); // 'D'
    socket.add([83, ..._i32(4)]); // 'S' Sync
    await socket.flush();
  }

  Future<List<_PgMsg>> readUntilReady() async {
    final out = <_PgMsg>[];
    final sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < 5000) {
      if (_buf.length >= 5) {
        final len = ByteData.sublistView(Uint8List.fromList(_buf.sublist(1, 5))).getInt32(0, Endian.big);
        final total = 1 + len;
        if (_buf.length >= total) {
          final type = _buf[0];
          final payload = Uint8List.fromList(_buf.sublist(5, total));
          _buf.removeRange(0, total);
          final msg = _PgMsg(type, payload);
          out.add(msg);
          if (msg.char == 'Z') return out;
          continue;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    throw TimeoutException('Timed out waiting for ReadyForQuery');
  }

  List<String> decodeDataRow(Uint8List payload) {
    final bd = ByteData.sublistView(payload);
    final cols = bd.getInt16(0, Endian.big);
    int pos = 2;
    final vals = <String>[];
    for (int i = 0; i < cols; i++) {
      final len = bd.getInt32(pos, Endian.big);
      pos += 4;
      if (len == -1) {
        vals.add('<NULL>');
      } else {
        vals.add(utf8.decode(payload.sublist(pos, pos + len)));
        pos += len;
      }
    }
    return vals;
  }

  Future<void> close() async => socket.close();
}

void main() {
  test('PgWireServer driver interop: standard_conforming_strings, bool t/f, param OID inference, catalog views, bare BEGIN/ROLLBACK, SQLSTATE 22P02', () async {
    final dir = Directory.systemTemp.createTempSync('ultsql_pginterop_');
    final db = Database(dir.path, useWal: true);
    await db.init();
    final server = PgWireServer(db, port: 0, allowInsecureNoAuth: true);
    final port = await server.start(autoPort: true);
    final sock = await Socket.connect('127.0.0.1', port);
    final client = _SimplePgClient(sock);

    try {
      await client.startup('postgres', 'main');
      final startMsgs = await client.readUntilReady();
      final params = <String, String>{};
      for (final m in startMsgs.where((m) => m.char == 'S')) {
        final parts = utf8.decode(m.payload).split('\x00');
        if (parts.length >= 2) params[parts[0]] = parts[1];
      }
      expect(params['standard_conforming_strings'], 'on');

      await client.sendSimpleQuery('CREATE TABLE drv (id INT PRIMARY KEY, name TEXT, score DOUBLE, flag BOOLEAN);');
      await client.readUntilReady();
      await client.sendSimpleQuery("INSERT INTO drv VALUES (1, 'Alice', 9.5, true);");
      await client.readUntilReady();
      await client.sendSimpleQuery("INSERT INTO drv VALUES (2, 'Bob', 4.0, false);");
      await client.readUntilReady();

      // bool text format must be 't'/'f' per PostgreSQL wire spec
      await client.sendSimpleQuery('SELECT id, flag FROM drv ORDER BY id;');
      final selMsgs = await client.readUntilReady();
      final rows = selMsgs.where((m) => m.char == 'D').map((m) => client.decodeDataRow(m.payload)).toList();
      expect(rows, [['1', 't'], ['2', 'f']]);

      // Parameter OID inference for INSERT (no client OIDs supplied)
      await client.sendParseDescribeSync(r'INSERT INTO drv VALUES ($1, $2, $3, $4);');
      final descMsgs = await client.readUntilReady();
      final paramDesc = descMsgs.firstWhere((m) => m.char == 't').payload;
      final bd = ByteData.sublistView(paramDesc);
      expect(bd.getInt16(0, Endian.big), 4);
      expect([for (int i = 0; i < 4; i++) bd.getInt32(2 + i * 4, Endian.big)], [20, 25, 701, 16]);

      // Unknown statement param OID must be 0, not 25
      await client.sendParseDescribeSync(r'SELECT $1;');
      final unkMsgs = await client.readUntilReady();
      final unkBd = ByteData.sublistView(unkMsgs.firstWhere((m) => m.char == 't').payload);
      expect(unkBd.getInt32(2, Endian.big), 0);

      // Bare BEGIN / ROLLBACK (no semicolon, like Go pgx v5)
      await client.sendSimpleQuery('BEGIN');
      await client.readUntilReady();
      await client.sendSimpleQuery("INSERT INTO drv VALUES (3, 'Rb', 1.0, true);");
      await client.readUntilReady();
      await client.sendSimpleQuery('ROLLBACK');
      await client.readUntilReady();
      await client.sendSimpleQuery('SELECT COUNT(*) FROM drv;');
      final cntMsgs = await client.readUntilReady();
      expect(client.decodeDataRow(cntMsgs.firstWhere((m) => m.char == 'D').payload), ['2']);

      // Type mismatch must emit SQLSTATE 22P02, not 42601
      await client.sendSimpleQuery("INSERT INTO drv VALUES ('not_an_int', 'x', 1.0, true);");
      final errMsgs = await client.readUntilReady();
      final errStr = utf8.decode(errMsgs.firstWhere((m) => m.char == 'E').payload);
      expect(errStr, contains('C22P02'));

      // psql/ORM catalog introspection
      await client.sendSimpleQuery('SELECT * FROM pg_catalog.pg_database;');
      expect((await client.readUntilReady()).where((m) => m.char == 'D').length, 1);
      await client.sendSimpleQuery('SELECT * FROM pg_catalog.pg_roles;');
      expect((await client.readUntilReady()).where((m) => m.char == 'D').length, 1);
      await client.sendSimpleQuery("SELECT * FROM pg_catalog.pg_class c WHERE c.relkind IN ('r','p');");
      final dtRows = (await client.readUntilReady()).where((m) => m.char == 'D').map((m) => client.decodeDataRow(m.payload)).toList();
      expect(dtRows.any((r) => r[1] == 'drv'), isTrue);
      await client.sendSimpleQuery("SELECT * FROM information_schema.columns WHERE table_name = 'drv';");
      expect((await client.readUntilReady()).where((m) => m.char == 'D').length, 4);
      // Arbitrary pg_class query must NOT be hijacked into 4 columns
      await client.sendSimpleQuery('SELECT c.relchecks FROM pg_catalog.pg_class c;');
      final badClass = await client.readUntilReady();
      expect(badClass.any((m) => m.char == 'E'), isTrue);
    } finally {
      await client.close();
      await server.stop();
      await db.close();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
  });
}
