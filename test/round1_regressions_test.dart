import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:ultsql/src/engine/cache/page_cache.dart';
import 'package:ultsql/src/engine/executor/interpreter.dart';
import 'package:ultsql/src/engine/executor/plan_nodes.dart';
import 'package:ultsql/src/engine/executor/value.dart';
import 'package:ultsql/src/engine/parser/ast.dart';
import 'package:ultsql/src/engine/storage/btree_index.dart';
import 'package:ultsql/src/engine/storage/catalog.dart';
import 'package:ultsql/src/engine/storage/fts_index.dart';
import 'package:ultsql/src/engine/storage/hnsw_index.dart';
import 'package:ultsql/src/engine/storage/table_file.dart';

class _ListPlanNode extends PlanNode {
  final List<Map<String, DbValue>> rows;
  int _idx = 0;
  _ListPlanNode(this.rows);

  @override
  void open() {
    _idx = 0;
  }

  @override
  Map<String, DbValue>? next() {
    if (_idx >= rows.length) return null;
    return rows[_idx++];
  }

  @override
  void close() {}

  @override
  String getPlanString([int indent = 0]) => '${'  ' * indent}ListPlanNode';
}

Future<void> _hardKill(Process process) async {
  if (Platform.isWindows) {
    try {
      await Process.run('taskkill', ['/F', '/T', '/PID', process.pid.toString()]);
    } catch (_) {
      process.kill(ProcessSignal.sigkill);
    }
  } else {
    Process.killPid(process.pid, ProcessSignal.sigkill);
  }
  await process.exitCode.timeout(const Duration(seconds: 4), onTimeout: () => -1);
}

void main() {
  Directory makeTemp(String prefix) => Directory.systemTemp.createTempSync(prefix);

  void cleanDir(Directory dir) {
    if (dir.existsSync()) {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  group('HashJoinNode regressions', () {
    final rightSchema = TableSchema(
      name: 'r',
      columnNames: ['id', 'label'],
      columnTypes: [DataType.integer, DataType.text],
    );

    List<Map<String, DbValue>> drain(HashJoinNode node) {
      node.open();
      final out = <Map<String, DbValue>>[];
      while (true) {
        final row = node.next();
        if (row == null) break;
        out.add(row);
      }
      node.close();
      return out;
    }

    test('RIGHT JOIN preserves NULL-key right rows', () {
      final left = _ListPlanNode([
        {'l.id': DbInt(1), 'l.name': DbText('a')},
        {'l.id': DbNull(), 'l.name': DbText('null_left')},
      ]);
      final right = _ListPlanNode([
        {'r.id': DbInt(1), 'r.label': DbText('one')},
        {'r.id': DbNull(), 'r.label': DbText('null_right')},
        {'r.id': DbInt(2), 'r.label': DbText('two')},
      ]);
      final node = HashJoinNode(
        left: left,
        right: right,
        leftJoinCol: 'l.id',
        rightJoinCol: 'r.id',
        isRightJoin: true,
        leftColumns: ['l.id', 'l.name'],
        rightSchema: rightSchema,
      );
      final rows = drain(node);
      expect(rows.length, 3);
      final labels = rows.map((r) => r['r.label']?.toString()).toSet();
      expect(labels, {'one', 'null_right', 'two'});
      final nullRight = rows.firstWhere((r) => r['r.label']?.toString() == 'null_right');
      expect(nullRight['l.id'], isA<DbNull>());
      expect(nullRight['l.name'], isA<DbNull>());
    });

    test('FULL OUTER JOIN preserves NULL-key right and left rows', () {
      final left = _ListPlanNode([
        {'l.id': DbInt(1), 'l.name': DbText('a')},
        {'l.id': DbNull(), 'l.name': DbText('null_left')},
        {'l.id': DbInt(3), 'l.name': DbText('unmatched_left')},
      ]);
      final right = _ListPlanNode([
        {'r.id': DbInt(1), 'r.label': DbText('one')},
        {'r.id': DbNull(), 'r.label': DbText('null_right')},
        {'r.id': DbInt(2), 'r.label': DbText('two')},
      ]);
      final node = HashJoinNode(
        left: left,
        right: right,
        leftJoinCol: 'l.id',
        rightJoinCol: 'r.id',
        isFullJoin: true,
        leftColumns: ['l.id', 'l.name'],
        rightSchema: rightSchema,
      );
      final rows = drain(node);
      expect(rows.length, 5);
      final pairs = rows
          .map((r) => '${r['l.name']}:${r['r.label']}')
          .toSet();
      expect(pairs, {
        'a:one',
        'null_left:NULL',
        'unmatched_left:NULL',
        'NULL:null_right',
        'NULL:two',
      });
    });

    test('DbDouble(1e20) does not collide with int64Max', () {
      const int int64Max = 9223372036854775807;
      final left = _ListPlanNode([
        {'l.k': DbDouble(1e20), 'l.tag': DbText('huge_double')},
        {'l.k': DbDouble(9223372036854775808.0), 'l.tag': DbText('two_pow_63')},
        {'l.k': DbDouble(42.0), 'l.tag': DbText('exact_42')},
      ]);
      final right = _ListPlanNode([
        {'r.k': DbInt(int64Max), 'r.label': DbText('max_int')},
        {'r.k': DbInt(42), 'r.label': DbText('int_42')},
      ]);
      final node = HashJoinNode(
        left: left,
        right: right,
        leftJoinCol: 'l.k',
        rightJoinCol: 'r.k',
        leftColumns: ['l.k', 'l.tag'],
        rightSchema: TableSchema(
          name: 'r',
          columnNames: ['k', 'label'],
          columnTypes: [DataType.integer, DataType.text],
        ),
      );
      final rows = drain(node);
      expect(rows.length, 1);
      expect(rows.first['l.tag']?.toString(), 'exact_42');
      expect(rows.first['r.label']?.toString(), 'int_42');
    });
  });

  group('Compact BTreeIndex regressions', () {
    test('compact->standard upgrade inside tx rollback and savepoint rollback + stale _isCompact', () {
      final dir = makeTemp('ultsql_bt_rb_');
      try {
        final cache = PageCache(maxCapacity: 64, pageSize: 4096, dbDirectory: dir.path, useWal: true);
        final catalog = Catalog(dir.path);
        final idxPath = '${dir.path}/idx.bt';
        final btree = BTreeIndex(cache: cache, indexPath: idxPath);
        btree.initSync();

        const n = 1200; // Spans 3 compact leaves + root
        final keys = Float64List.fromList([for (int i = 0; i < n; i++) i.toDouble()]);
        final pIds = Int32List.fromList([for (int i = 0; i < n; i++) i]);
        final sIds = Int32List.fromList([for (int i = 0; i < n; i++) i % 10]);
        btree.buildBottomUpSync(keys, pIds, sIds, n);
        cache.flushAllSync();
        expect(btree.isCompact, isTrue);

        // 1. Savepoint rollback after compact->standard upgrade
        cache.startTransaction(catalog);
        cache.createSavepoint('sp1', catalog);
        btree.insertSync([3000000000.0], 5, 1);
        expect(btree.isCompact, isFalse);
        expect(btree.searchSync([3000000000.0])?.pageId, 5);

        cache.rollbackToSavepoint('sp1', catalog);
        // Must detect rollbackGeneration immediately without manual initSync()
        expect(btree.isCompact, isTrue);
        expect(btree.searchSync([3000000000.0]), isNull);
        expect(btree.searchSync([600.0])?.pageId, 600);
        cache.commitTransaction();

        // 2. Full transaction rollback after compact->standard upgrade
        cache.startTransaction(catalog);
        btree.insertSync([3000000001.0], 6, 2);
        expect(btree.isCompact, isFalse);
        cache.rollbackTransactionSync(catalog);

        // Stale _isCompact check: must flip back to true automatically
        expect(btree.isCompact, isTrue);
        expect(btree.searchSync([3000000001.0]), isNull);
        for (int i = 0; i < n; i += 100) {
          final ptr = btree.searchSync([i.toDouble()]);
          expect(ptr, isNotNull);
          expect(ptr!.pageId, i);
          expect(ptr.slotId, i % 10);
        }

        // 3. Re-upgrade inside a committed tx should persist cleanly
        cache.startTransaction(catalog);
        btree.insertSync([3000000002.0], 7, 3);
        expect(btree.isCompact, isFalse);
        cache.commitTransaction();
        cache.flushAllSync();
        cache.closeAllSync();

        final cache2 = PageCache(maxCapacity: 64, pageSize: 4096, dbDirectory: dir.path, useWal: true);
        final btree2 = BTreeIndex(cache: cache2, indexPath: idxPath);
        btree2.initSync();
        expect(btree2.isCompact, isFalse);
        expect(btree2.searchSync([3000000002.0])?.pageId, 7);
        expect(btree2.searchSync([1199.0])?.pageId, 1199);
        cache2.closeAllSync();
      } finally {
        cleanDir(dir);
      }
    });

    test('compact BTreeIndex duplicate keys spanning 3+ leaves', () {
      final dir = makeTemp('ultsql_bt_dup_');
      try {
        final cache = PageCache(maxCapacity: 64, pageSize: 4096);
        final btree = BTreeIndex(cache: cache, indexPath: '${dir.path}/dup.bt');
        btree.initSync();

        const dupCount = 1600; // > 3 * 504 compactMaxKeys
        final keys = Float64List(dupCount + 20);
        final pIds = Int32List(dupCount + 20);
        final sIds = Int32List(dupCount + 20);
        int idx = 0;
        for (int i = 0; i < 10; i++) {
          keys[idx] = 1.0;
          pIds[idx] = 10 + i;
          sIds[idx] = 0;
          idx++;
        }
        for (int i = 0; i < dupCount; i++) {
          keys[idx] = 50.0;
          pIds[idx] = 100 + i;
          sIds[idx] = i % 16;
          idx++;
        }
        for (int i = 0; i < 10; i++) {
          keys[idx] = 99.0;
          pIds[idx] = 5000 + i;
          sIds[idx] = 0;
          idx++;
        }

        btree.buildBottomUpSync(keys, pIds, sIds, idx);
        expect(btree.isCompact, isTrue);

        final all50 = btree.searchRangeSync([50.0], [50.0]);
        expect(all50.length, dupCount);
        final range50 = btree.searchRangePackedSync([50.0], [50.0]);
        expect(range50.length, dupCount);
        expect(btree.countRangeSync([50.0], [50.0]), dupCount);
        expect(btree.searchRangeSync([1.0], [1.0]).length, 10);
        expect(btree.searchRangeSync([99.0], [99.0]).length, 10);
        expect(btree.searchRangeSync([49.0], [49.0]), isEmpty);
        expect(btree.searchRangeSync([51.0], [51.0]), isEmpty);
        cache.closeAllSync();
      } finally {
        cleanDir(dir);
      }
    });

    test('multi-leaf compact insertSortedBatchSync handles out-of-order key < lastKeyVal', () {
      final dir = makeTemp('ultsql_bt_ooo_');
      try {
        final cache = PageCache(maxCapacity: 64, pageSize: 4096);
        final btree = BTreeIndex(cache: cache, indexPath: '${dir.path}/ooo.bt');
        btree.initSync();

        const initN = 1200; // Multi-leaf compact tree
        final initKeys = Float64List.fromList([for (int i = 0; i < initN; i++) (i * 2 + 10).toDouble()]);
        final initP = Int32List.fromList([for (int i = 0; i < initN; i++) i]);
        final initS = Int32List.fromList([for (int i = 0; i < initN; i++) 1]);
        btree.buildBottomUpSync(initKeys, initP, initS, initN);
        expect(btree.isCompact, isTrue);

        // Batch has keys greater than last, then an out-of-order key < lastKeyVal, then ascending tail
        final batchKeys = Float64List.fromList([3000.0, 3002.0, 5.0, 101.0, 2500.0, 4000.0, 4001.0]);
        final batchP = Int32List.fromList([9000, 9001, 9002, 9003, 9004, 9005, 9006]);
        final batchS = Int32List.fromList([2, 2, 2, 2, 2, 2, 2]);
        btree.insertSortedBatchSync(batchKeys, batchP, batchS, 1);

        expect(btree.isCompact, isTrue);
        for (int i = 0; i < batchKeys.length; i++) {
          final ptr = btree.searchSync([batchKeys[i]]);
          expect(ptr, isNotNull, reason: 'Missing key ${batchKeys[i]}');
          expect(ptr!.pageId, batchP[i]);
          expect(ptr.slotId, batchS[i]);
        }
        // Verify sorted range count matches initN + batchKeys.length
        expect(btree.countRangeSync(null, null), initN + batchKeys.length);
        cache.closeAllSync();
      } finally {
        cleanDir(dir);
      }
    });

    test('simulated WAL crash recovery after mid-tx compact->standard upgrade', () {
      final dir = makeTemp('ultsql_bt_simcrash_');
      try {
        final cache = PageCache(maxCapacity: 64, pageSize: 4096, dbDirectory: dir.path, useWal: true);
        final catalog = Catalog(dir.path);
        final idxPath = '${dir.path}/idx_k.idx';
        final btree = BTreeIndex(cache: cache, indexPath: idxPath);
        btree.initSync();

        const n = 1200; // Spans 3 compact leaves + root
        final keys = Float64List.fromList([for (int i = 0; i < n; i++) (i ~/ 3).toDouble()]);
        final pIds = Int32List.fromList([for (int i = 0; i < n; i++) i]);
        final sIds = Int32List.fromList([for (int i = 0; i < n; i++) i % 8]);
        btree.buildBottomUpSync(keys, pIds, sIds, n);
        cache.flushAllSync();
        expect(btree.isCompact, isTrue);

        // Upgrade compact -> standard mid-tx, write UNDO WAL + flush dirty pages, then simulate death
        cache.startTransaction(catalog);
        btree.insertSync([3000000000.0], 5000, 1);
        expect(btree.isCompact, isFalse);
        cache.logAllDirtyPagesToWalSync();
        cache.flushAllSync();
        expect(File('${dir.path}/wal.log').lengthSync(), greaterThan(0));
        cache.closeAllSync();

        // Fresh handle runs WAL recovery
        final cache2 = PageCache(maxCapacity: 64, pageSize: 4096, dbDirectory: dir.path, useWal: true);
        final catalog2 = Catalog(dir.path);
        cache2.recoverSync(catalog2);
        final btree2 = BTreeIndex(cache: cache2, indexPath: idxPath);
        btree2.initSync();
        expect(btree2.isCompact, isTrue);
        expect(btree2.searchSync([3000000000.0]), isNull);
        expect(btree2.searchRangeSync([100.0], [100.0]).length, 3);
        expect(btree2.countRangeSync(null, null), n);
        // Subsequent upgrade + commit works cleanly
        cache2.startTransaction(catalog2);
        btree2.insertSync([3000000005.0], 5001, 2);
        expect(btree2.isCompact, isFalse);
        cache2.commitTransaction();
        cache2.flushAllSync();
        expect(btree2.searchSync([3000000005.0])?.pageId, 5001);
        cache2.closeAllSync();
      } finally {
        cleanDir(dir);
      }
    });

    test('out-of-process hard kill crash recovery after mid-tx compact->standard upgrade', () async {
      final dir = makeTemp('ultsql_bt_oopcrash_');
      try {
        final dbPath = '${dir.path}/db';
        final readyPath = '${dir.path}/ready.txt';
        final readyFile = File(readyPath);
        final scriptPath = File('test/fixtures/compact_upgrade_crash_writer.dart').absolute.path;
        final dartExec = Platform.isWindows ? 'dart.bat' : 'dart';

        final seedExit = await Process.run(
          dartExec,
          [scriptPath, dbPath, readyPath, 'seed'],
          runInShell: true,
        );
        expect(seedExit.exitCode, 0, reason: '${seedExit.stderr}');
        readyFile.deleteSync();

        final proc = await Process.start(
          dartExec,
          [scriptPath, dbPath, readyPath, 'upgrade'],
          runInShell: true,
        );
        proc.stderr.listen((bytes) => stderr.add(bytes));

        final sw = Stopwatch()..start();
        while (sw.elapsedMilliseconds < 20000) {
          if (readyFile.existsSync() && readyFile.readAsStringSync().contains('upgraded_uncommitted')) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(readyFile.existsSync(), isTrue);
        await _hardKill(proc);
        await Future<void>.delayed(const Duration(milliseconds: 150));

        final recovered = Database(dbPath, useWal: true);
        await recovered.init();
        final interp = Interpreter(recovered);
        expect(recovered.getOrInitIndexSync('idx_k').isCompact, isTrue);
        expect((await interp.executeScript('SELECT COUNT(*) FROM items;')).rows.first.first.value, 1200);
        expect((await interp.executeScript('SELECT id FROM items WHERE k = 3000000000;')).rows, isEmpty);
        expect((await interp.executeScript('SELECT COUNT(*) FROM items WHERE k = 42;')).rows.first.first.value, 3);
        await interp.executeScript("INSERT INTO items VALUES (9999, 3000000099, 'after_kill');");
        expect((await interp.executeScript('SELECT id FROM items WHERE k = 3000000099;')).rows.first.first.value, 9999);
        await recovered.close();
      } finally {
        cleanDir(dir);
      }
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('RecordSerializer & FtsIndex & HnswIndex regressions', () {
    test('patchMvccRowDirect handles ByteData.sublistView with offsetInBytes > 0', () {
      final raw = Uint8List(512);
      final rowLen = RecordSerializer.serializeMvccRowDirect(
        raw,
        [DbInt(7), DbInt(0), DbText('hi'), DbDouble(3.5)],
        10,
        0,
        0,
      );
      expect(rowLen, greaterThan(0));
      expect(raw[12], RecordSerializer.compactMagic);

      // Copy into a buffer at offset 37 surrounded by sentinel bytes
      final container = Uint8List(512)..fillRange(0, 512, 0xAA);
      const viewOffset = 37;
      container.setRange(viewOffset, viewOffset + rowLen, raw, 0);
      final subView = ByteData.sublistView(container, viewOffset, viewOffset + rowLen);
      expect(subView.offsetInBytes, viewOffset);

      // 1. Variable-length int patch (0 -> 100000)
      final newInt = Uint8List(5);
      newInt[0] = 1;
      ByteData.sublistView(newInt).setInt32(1, 100000);
      final dest1 = Uint8List(256);
      final len1 = RecordSerializer.patchMvccRowDirect(
        dest: dest1,
        srcData: subView,
        srcOffset: 0,
        srcLen: rowLen,
        colIndex: 1,
        newColBytes: newInt,
      );
      expect(len1, greaterThan(0));
      final vals1 = RecordSerializer.deserializeRowFromView(ByteData.sublistView(dest1), 12, len1 - 12);
      expect(vals1.map((v) => v.value).toList(), [7, 100000, 'hi', 3.5]);

      // 2. Same-length text patch ('hi' -> 'ok')
      final newTextSame = Uint8List.fromList([3, 0x6f, 0x6b]);
      final dest2 = Uint8List(256);
      final len2 = RecordSerializer.patchMvccRowDirect(
        dest: dest2,
        srcData: subView,
        srcOffset: 0,
        srcLen: rowLen,
        colIndex: 2,
        newColBytes: newTextSame,
      );
      expect(len2, rowLen);
      final vals2 = RecordSerializer.deserializeRowFromView(ByteData.sublistView(dest2), 12, len2 - 12);
      expect(vals2.map((v) => v.value).toList(), [7, 0, 'ok', 3.5]);
    });

    test('FtsIndex _findSortedPosting tail insertion (-n - 1)', () {
      final fts = FtsIndex(indexPath: ':memory:');
      // common is longer and ends at (0,3)
      fts.addDocumentSync('common', 0, 0);
      fts.addDocumentSync('rare common', 0, 1);
      fts.addDocumentSync('rare common', 0, 2);
      fts.addDocumentSync('common', 0, 3);
      // rare jumps past common's tail (0,3) -> triggers binary search returning -n - 1
      fts.addDocumentSync('rare', 5, 0);
      fts.addDocumentSync('rare', 5, 1);

      final hits = fts.searchSync('rare common');
      expect(hits.map((p) => '${p.pageId}:${p.slotId}').toList(), ['0:1', '0:2']);

      // Exact match on tail followed by a key strictly past end (hits lo >= n -> -n - 1)
      final fts2 = FtsIndex(indexPath: ':memory:');
      fts2.addDocumentSync('beta', 0, 0);
      fts2.addDocumentSync('beta', 0, 1);
      fts2.addDocumentSync('alpha beta', 0, 2);
      fts2.addDocumentSync('alpha', 9, 0);
      expect(fts2.searchSync('alpha beta').map((p) => '${p.pageId}:${p.slotId}').toList(), ['0:2']);

      // Completely past end
      final fts3 = FtsIndex(indexPath: ':memory:');
      fts3.addDocumentSync('beta', 0, 0);
      fts3.addDocumentSync('beta', 0, 1);
      fts3.addDocumentSync('alpha', 9, 0);
      expect(fts3.searchSync('alpha beta'), isEmpty);
    });

    test('HnswIndex 32-bit Hamming arena, neighborsAt, and syncArenaToNodes', () {
      final dir = makeTemp('ultsql_hnsw_arena_');
      try {
        final idxPath = '${dir.path}/vec.hnsw';
        final hnsw = HnswIndex(indexPath: idxPath, M: 8, M0: 16, efConstruction: 32, efSearch: 32);
        for (int i = 0; i < 80; i++) {
          final v = List<double>.generate(67, (d) => ((i * 31 + d * 17) % 100 - 50) / 50.0);
          hnsw.insertSync(DbVector(v), i, 0);
        }
        expect(hnsw.nodes[0].neighbors[0], isEmpty);
        final arenaNb0 = hnsw.neighborsAt(0, 0);
        expect(arenaNb0, isNotEmpty);

        hnsw.saveSync();
        final loaded = HnswIndex(indexPath: idxPath, M: 8, M0: 16, efConstruction: 32, efSearch: 32);
        loaded.initSync();
        expect(loaded.nodes[0].neighbors[0], isEmpty);
        expect(loaded.neighborsAt(0, 0), arenaNb0);

        loaded.syncArenaToNodes();
        expect(loaded.nodes[0].neighbors[0], arenaNb0);
      } finally {
        cleanDir(dir);
      }
    });

    test('compact DbDouble serial codes round-trip bit-exact incl. -0.0, NaN, Inf, and patchMvccRowDirect', () {
      final raw = Uint8List(512);
      final inputs = <DbValue>[
        DbDouble(0.0),
        DbDouble(-0.0),
        DbDouble(1.5),
        DbDouble(10.1),
        DbDouble(-99.99),
        DbDouble(32767.0),
        DbDouble(-32768.0),
        DbDouble(1.2345),
        DbDouble(double.infinity),
        DbDouble(double.nan),
      ];
      final rowLen = RecordSerializer.serializeMvccRowDirect(raw, inputs, 1, 0, 0);
      expect(rowLen, greaterThan(0));
      expect(raw[12], RecordSerializer.compactMagic);
      // 0.0 -> 128 (0B), -0.0 -> 8 (8B), 1.5/10.1 -> 130 (2B), -99.99 -> 131 (2B), ±32767/32768 -> 129 (2B)
      expect(raw[14], 128);
      expect(raw[15], 8);
      expect(raw[16], 130);
      expect(raw[17], 130);
      expect(raw[18], 131);
      expect(raw[19], 129);
      expect(raw[20], 129);
      expect(raw[21], 8);
      expect(raw[22], 8);
      expect(raw[23], 8);

      final decoded = RecordSerializer.deserializeRowFromView(ByteData.sublistView(raw), 12, rowLen - 12);
      expect(decoded[0].value, 0.0);
      expect((decoded[0].value as double).isNegative, isFalse);
      expect(decoded[1].value, 0.0);
      expect((decoded[1].value as double).isNegative, isTrue);
      expect(decoded[2].value, 1.5);
      expect(decoded[3].value, 10.1);
      expect(decoded[4].value, -99.99);
      expect(decoded[5].value, 32767.0);
      expect(decoded[6].value, -32768.0);
      expect(decoded[7].value, 1.2345);
      expect(decoded[8].value, double.infinity);
      expect((decoded[9].value as double).isNaN, isTrue);

      // Patch compact decimal code 130 (2B) -> full float64 (8B)
      final newDbl = Uint8List(9);
      newDbl[0] = 2;
      ByteData.sublistView(newDbl).setFloat64(1, 123.456789);
      final dest = Uint8List(512);
      final patchedLen = RecordSerializer.patchMvccRowDirect(
        dest: dest,
        srcData: ByteData.sublistView(raw, 0, rowLen),
        srcOffset: 0,
        srcLen: rowLen,
        colIndex: 3,
        newColBytes: newDbl,
      );
      expect(patchedLen, rowLen + 6);
      final patched = RecordSerializer.deserializeRowFromView(ByteData.sublistView(dest), 12, patchedLen - 12);
      expect(patched[3].value, 123.456789);
      expect(patched[4].value, -99.99);
    });

    test('CREATE INDEX works on compact DbDouble serial codes 128..131', () async {
      final dir = makeTemp('ultsql_idx_cdbl_');
      try {
        final db = Database(dir.path, useWal: true);
        await db.init();
        final interp = Interpreter(db);
        await interp.executeScript('CREATE TABLE vals (id INT PRIMARY KEY, d DOUBLE);');
        await interp.executeScript(
          'INSERT INTO vals VALUES (1, 0.0), (2, 10.0), (3, 10.1), (4, -99.99), (5, 32767.0), (6, 1.2345);',
        );
        await interp.executeScript('CREATE INDEX idx_d ON vals(d);');
        expect(db.catalog.getTableStats('vals')?.rowCount, 6);
        final res = await interp.executeScript('SELECT id FROM vals WHERE d = 10.1;');
        expect(res.rows.map((r) => r.first.value).toList(), [3]);
        final range = await interp.executeScript('SELECT COUNT(*) FROM vals WHERE d BETWEEN 0.0 AND 10.5;');
        expect(range.rows.first.first.value, 4);
        await db.close();
      } finally {
        cleanDir(dir);
      }
    });

    test('fast MVCC COUNT(*) parity across insert, delete, rollback, encrypted DB, and reopen', () async {
      for (final pass in [null, 'CountFastPass#2026']) {
        final dir = makeTemp('ultsql_fast_cnt_');
        try {
          final db = Database(dir.path, useWal: true, passphrase: pass);
          await db.init();
          final interp = Interpreter(db);
          await interp.executeScript('CREATE TABLE t (id INT PRIMARY KEY, s DOUBLE);');
          final ins = db.prepare('INSERT INTO t VALUES (?, ?);');
          ins.executeBatchSync([
            for (int i = 1; i <= 500; i++) [DbInt(i), DbDouble((i % 100) / 10.0)],
          ]);
          expect((await interp.executeScript('SELECT COUNT(*) FROM t;')).rows.first.first.value, 500);
          await interp.executeScript('BEGIN;');
          await interp.executeScript('INSERT INTO t VALUES (501, 2.5);');
          expect((await interp.executeScript('SELECT COUNT(*) FROM t;')).rows.first.first.value, 501);
          await interp.executeScript('DELETE FROM t WHERE id = 10;');
          expect((await interp.executeScript('SELECT COUNT(*) FROM t;')).rows.first.first.value, 500);
          await interp.executeScript('ROLLBACK;');
          expect((await interp.executeScript('SELECT COUNT(*) FROM t;')).rows.first.first.value, 500);
          await interp.executeScript('DELETE FROM t WHERE id <= 25;');
          expect((await interp.executeScript('SELECT COUNT(*) FROM t;')).rows.first.first.value, 475);
          await db.close();

          final db2 = Database(dir.path, useWal: true, passphrase: pass);
          await db2.init();
          final interp2 = Interpreter(db2);
          expect((await interp2.executeScript('SELECT COUNT(*) FROM t;')).rows.first.first.value, 475);
          await db2.close();
        } finally {
          cleanDir(dir);
        }
      }
    });

    test('fast COUNT(*) enforces RLS CREATE POLICY and CTE shadowing and literal args', () async {
      final dir = makeTemp('ultsql_cnt_rls_');
      try {
        final db = Database(dir.path, useWal: true);
        await db.init();
        final interp = Interpreter(db);
        await interp.executeScript('CREATE TABLE sec (id INT PRIMARY KEY, owner TEXT);');
        await interp.executeScript("INSERT INTO sec VALUES (1, 'alice'), (2, 'bob'), (3, 'alice');");
        await interp.executeScript("CREATE POLICY only_alice ON sec USING (owner = 'alice');");

        expect((await interp.executeScript('SELECT COUNT(*) FROM sec;')).rows.first.first.value, 2);
        expect((await interp.executeScript('SELECT COUNT(*) FROM sec WHERE id = 2;')).rows.first.first.value, 0);
        expect((await interp.executeScript('SELECT id FROM sec WHERE id = 2;')).rows, isEmpty);

        // CTE shadowing a real table name must count the CTE, not the base table
        await interp.executeScript('CREATE TABLE real_t (id INT PRIMARY KEY);');
        await interp.executeScript('INSERT INTO real_t VALUES (1), (2), (3), (4), (5);');
        final cteRes = await interp.executeScript(
          'WITH real_t AS (SELECT 10 AS x) SELECT COUNT(*) FROM real_t;',
        );
        expect(cteRes.rows.first.first.value, 1);

        // Literal containing '*' must still evaluate accurately
        expect((await interp.executeScript("SELECT COUNT('a*b') FROM real_t;")).rows.first.first.value, 5);
        await db.close();
      } finally {
        cleanDir(dir);
      }
    });

    test('UPDATE JSON column with literal string through indexed WHERE coerces to DbJson', () async {
      final dir = makeTemp('ultsql_upd_json_');
      try {
        final db = Database(dir.path, useWal: true);
        await db.init();
        final interp = Interpreter(db);
        await interp.executeScript('CREATE TABLE docs (id INT PRIMARY KEY, payload JSON);');
        await interp.executeScript('INSERT INTO docs VALUES (1, \'{"a":1}\');');
        await interp.executeScript('UPDATE docs SET payload = \'{"a":2,"b":3}\' WHERE id = 1;');
        final res = await interp.executeScript('SELECT payload FROM docs WHERE id = 1;');
        expect(res.rows.first.first, isA<DbJson>());
        expect((res.rows.first.first as DbJson).value, {'a': 2, 'b': 3});
        await db.close();
      } finally {
        cleanDir(dir);
      }
    });

    test('BTreeIndex compact->standard upgrade does not leak pinCount and handles LRU-eviction crash recovery', () {
      final dir = makeTemp('ultsql_bt_pin_');
      try {
        final cache = PageCache(maxCapacity: 8, pageSize: 4096, dbDirectory: dir.path, useWal: true);
        final catalog = Catalog(dir.path);
        final idxPath = '${dir.path}/pin.bt';
        final btree = BTreeIndex(cache: cache, indexPath: idxPath);
        btree.initSync();

        const n = 2200; // Spans 5 compact leaves + root
        final keys = Float64List.fromList([for (int i = 0; i < n; i++) i.toDouble()]);
        final pIds = Int32List.fromList([for (int i = 0; i < n; i++) i]);
        final sIds = Int32List.fromList([for (int i = 0; i < n; i++) i % 8]);
        btree.buildBottomUpSync(keys, pIds, sIds, n);
        cache.flushAllSync();
        expect(btree.isCompact, isTrue);

        // Populate _cachedRootPage and trigger search before upgrading
        expect(btree.searchSync([10.0])?.pageId, 10);
        // Clear & re-open with tiny cache so upgrade traverses uncached pages
        cache.closeAllSync();

        final cache2 = PageCache(maxCapacity: 8, pageSize: 4096, dbDirectory: dir.path, useWal: true);
        final catalog2 = Catalog(dir.path);
        final btree2 = BTreeIndex(cache: cache2, indexPath: idxPath);
        btree2.initSync();
        expect(btree2.searchSync([10.0])?.pageId, 10);

        // Mid-tx upgrade with tiny cache forces LRU eviction UNDO logging (no manual logAllDirtyPagesToWalSync!)
        cache2.startTransaction(catalog2);
        btree2.insertSync([3000000000.0], 7777, 1);
        expect(btree2.isCompact, isFalse);

        final pager2 = cache2.getOrCreatePager(idxPath);
        for (final p in pager2.cachedPages.values) {
          expect(p.pinCount, 0, reason: 'Leaked pinCount on page ${p.pageId}');
        }

        // Simulate abrupt close without commit or manual flush
        cache2.closeAllSync();

        // Recover: if any dirty page was evicted to disk mid-tx, WAL undo restores compact tree
        final cache3 = PageCache(maxCapacity: 64, pageSize: 4096, dbDirectory: dir.path, useWal: true);
        final catalog3 = Catalog(dir.path);
        cache3.recoverSync(catalog3);
        final btree3 = BTreeIndex(cache: cache3, indexPath: idxPath);
        btree3.initSync();
        expect(btree3.isCompact, isTrue);
        expect(btree3.searchSync([3000000000.0]), isNull);
        expect(btree3.countRangeSync(null, null), n);
        cache3.closeAllSync();
      } finally {
        cleanDir(dir);
      }
    });

    test('ROLLBACK TO SAVEPOINT drops un-flushed cached pages grown after savepoint', () {
      final dir = makeTemp('ultsql_sp_cached_');
      try {
        final cache = PageCache(maxCapacity: 64, pageSize: 4096, dbDirectory: dir.path, useWal: true);
        final catalog = Catalog(dir.path);
        final idxPath = '${dir.path}/sp.bt';
        final btree = BTreeIndex(cache: cache, indexPath: idxPath);
        btree.initSync();

        const n = 1200; // 3 compact leaves + root
        final keys = Float64List.fromList([for (int i = 0; i < n; i++) i.toDouble()]);
        final pIds = Int32List.fromList([for (int i = 0; i < n; i++) i]);
        final sIds = Int32List.fromList([for (int i = 0; i < n; i++) i % 8]);
        btree.buildBottomUpSync(keys, pIds, sIds, n);
        cache.flushAllSync();

        cache.startTransaction(catalog);
        // Add compact pages in cache without flushing before savepoint
        btree.insertSync([2000.0], 100, 1);
        cache.createSavepoint('sp_unflushed', catalog);
        final countAtSp = cache.getActualPageCountSync(idxPath);

        // Upgrade compact -> standard (grows cached page count without flushing)
        btree.insertSync([3000000000.0], 101, 2);
        expect(btree.isCompact, isFalse);
        expect(cache.getActualPageCountSync(idxPath), greaterThan(countAtSp));

        cache.rollbackToSavepoint('sp_unflushed', catalog);
        expect(cache.getActualPageCountSync(idxPath), countAtSp);
        expect(btree.isCompact, isTrue);
        expect(btree.searchSync([3000000000.0]), isNull);
        expect(btree.searchSync([2000.0])?.pageId, 100);
        cache.rollbackTransactionSync(catalog);
        cache.closeAllSync();
      } finally {
        cleanDir(dir);
      }
    });

    test('HashJoinNode reverse DbDouble(1e20) on right side does not collide with int64Max', () {
      const int int64Max = 9223372036854775807;
      final left = _ListPlanNode([
        {'l.k': DbInt(int64Max), 'l.tag': DbText('max_int')},
        {'l.k': DbInt(42), 'l.tag': DbText('int_42')},
      ]);
      final right = _ListPlanNode([
        {'r.k': DbDouble(1e20), 'r.label': DbText('huge_double')},
        {'r.k': DbInt(42), 'r.label': DbText('int_42')},
      ]);
      final node = HashJoinNode(
        left: left,
        right: right,
        leftJoinCol: 'l.k',
        rightJoinCol: 'r.k',
        leftColumns: ['l.k', 'l.tag'],
        rightSchema: TableSchema(
          name: 'r',
          columnNames: ['k', 'label'],
          columnTypes: [DataType.double, DataType.text],
        ),
      );
      node.open();
      final out = <Map<String, DbValue>>[];
      while (true) {
        final r = node.next();
        if (r == null) break;
        out.add(r);
      }
      node.close();
      expect(out.length, 1);
      expect(out.first['l.tag']?.toString(), 'int_42');
    });

    test('patchMvccRowDirect transitions compact DbDouble codes 128->129->130->131->8 and rejects >116B UTF-8', () {
      Uint8List dblCell(double d) {
        final b = Uint8List(9)..[0] = 2;
        ByteData.sublistView(b).setFloat64(1, d);
        return b;
      }

      var buf = Uint8List(512);
      var len = RecordSerializer.serializeMvccRowDirect(buf, [DbDouble(0.0), DbText('a')], 1, 0, 0);
      expect(buf[14], 128);
      for (final next in [32767.0, 10.1, -99.99, 1.234567, -0.0]) {
        final dest = Uint8List(512);
        final nextLen = RecordSerializer.patchMvccRowDirect(
          dest: dest,
          srcData: ByteData.sublistView(buf, 0, len),
          srcOffset: 0,
          srcLen: len,
          colIndex: 0,
          newColBytes: dblCell(next),
        );
        expect(nextLen, greaterThan(0));
        final vals = RecordSerializer.deserializeRowFromView(ByteData.sublistView(dest), 12, nextLen - 12);
        expect(vals[0].value, next);
        if (next == 0.0) expect((vals[0].value as double).isNegative, next.isNegative);
        expect(vals[1].value, 'a');
        buf = dest;
        len = nextLen;
      }

      // Non-ASCII UTF-8 > 116 bytes must return -1 to trigger legacy fallback
      final longUtf8 = RecordSerializer.serializeCell(DbText('é' * 60)); // 120 UTF-8 bytes
      expect(longUtf8.length, 121);
      expect(
        RecordSerializer.patchMvccRowDirect(
          dest: Uint8List(512),
          srcData: ByteData.sublistView(buf, 0, len),
          srcOffset: 0,
          srcLen: len,
          colIndex: 1,
          newColBytes: longUtf8,
        ),
        -1,
      );
    });

    test('CREATE INDEX on mixed compact DbDouble boundary values, NULL, -0.0, NaN, Inf', () async {
      final dir = makeTemp('ultsql_idx_cdbl_edge_');
      try {
        final db = Database(dir.path, useWal: true);
        await db.init();
        final interp = Interpreter(db);
        await interp.executeScript('CREATE TABLE edge (id INT PRIMARY KEY, d DOUBLE);');
        final ins = db.prepare('INSERT INTO edge VALUES (?, ?);');
        ins.executeBatchSync([
          [DbInt(1), const DbNull()],
          [DbInt(2), DbDouble(0.0)],
          [DbInt(3), DbDouble(-0.0)],
          [DbInt(4), DbDouble(-32768.0)],
          [DbInt(5), DbDouble(32767.0)],
          [DbInt(6), DbDouble(3276.7)],
          [DbInt(7), DbDouble(-327.68)],
          [DbInt(8), DbDouble(1.2345)],
          [DbInt(9), DbDouble(double.infinity)],
          [DbInt(10), DbDouble(double.negativeInfinity)],
          [DbInt(11), DbDouble(double.nan)],
        ]);
        await interp.executeScript('CREATE INDEX idx_edge_d ON edge(d);');
        expect((await interp.executeScript('SELECT id FROM edge WHERE d = 3276.7;')).rows.first.first.value, 6);
        expect((await interp.executeScript('SELECT id FROM edge WHERE d = -327.68;')).rows.first.first.value, 7);
        expect((await interp.executeScript('SELECT id FROM edge WHERE d = 32767.0;')).rows.first.first.value, 5);
        expect((await interp.executeScript('SELECT id FROM edge WHERE d = -32768.0;')).rows.first.first.value, 4);
        final zeros = await interp.executeScript('SELECT id FROM edge WHERE d = 0.0;');
        expect(zeros.rows.map((r) => r.first.value).toSet(), {2, 3});
        expect((await interp.executeScript('SELECT COUNT(*) FROM edge WHERE d = 0.0;')).rows.first.first.value, 2);
        final gtZero = await interp.executeScript('SELECT id FROM edge WHERE d > 0.0;');
        expect(gtZero.rows.map((r) => r.first.value).toSet(), {5, 6, 8, 9});
        await db.close();
      } finally {
        cleanDir(dir);
      }
    });
  });
}
