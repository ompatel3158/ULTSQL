import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import '../parser/token.dart';
import '../parser/lexer.dart';
import '../parser/ast.dart';
import '../parser/parser.dart';
import '../cache/page_cache.dart';
import '../cache/page.dart';
import '../cache/aes_crypt.dart';
import '../storage/catalog.dart';
import '../storage/table_file.dart';
import '../storage/btree_index.dart';
import '../storage/audit_logger.dart';
import '../storage/hnsw_index.dart';
import '../storage/fts_index.dart';
import '../storage/trigram_index.dart';
import '../storage/ivf_flat_index.dart';
import 'value.dart';
import 'plan_nodes.dart';
import 'planner.dart';
import 'jit_compiler.dart';
import 'telemetry.dart';
import 'parallel_scan_nodes.dart';
import '../cache/engine_config.dart';
import '../nosql/collection.dart';
import '../nosql/kv_store.dart';
import '../storage/autovacuum.dart';
import '../storage/streaming_importer.dart';

/// Represents the formatted result set returned by UltSQL query execution.
class QueryResult {
  final List<String> columns;
  final List<List<DbValue>> rows;
  final String message;
  final Duration executionTime;
  final List<String> dbmsOutputLog;

  QueryResult({
    required this.columns,
    required this.rows,
    this.message = '',
    this.executionTime = Duration.zero,
    this.dbmsOutputLog = const [],
  });

  @override
  String toString() {
    if (rows.isEmpty) return message;
    final buffer = StringBuffer();
    buffer.writeln(columns.join(' | '));
    buffer.writeln('-' * (columns.length * 12));
    for (final row in rows) {
      buffer.writeln(row.map((v) => v.toString()).join(' | '));
    }
    return buffer.toString();
  }
}

/// Thrown when attempting to open a database that is locked by another process.
class DatabaseLockException implements Exception {
  final String message;
  DatabaseLockException(this.message);
  @override
  String toString() => 'DatabaseLockException: $message';
}

/// Thrown when attempting to mutate a database opened with `readOnly: true`.
class DatabaseReadOnlyException implements Exception {
  final String message;
  DatabaseReadOnlyException([this.message = 'Database is opened in read-only mode.']);
  @override
  String toString() => 'DatabaseReadOnlyException: $message';
}

/// Represents a physical or in-memory UltSQL database instance.
class Database {
  final String directory;
  late final Catalog catalog;
  late final PageCache cache;
  late final QueryPlanner planner;
  late final AuditLogger auditLogger;
  late EngineConfig config;
  final Map<String, BTreeIndex> _indexCache = {};
  RandomAccessFile? _lockFile;

  final Map<String, Set<StreamController<String>>> _tableMutationControllers =
      {};
  final List<void Function(String)> _tableMutationCallbacks = [];

  void onTableMutated(void Function(String) callback) {
    _tableMutationCallbacks.add(callback);
  }

  void notifyTableMutated(String tableName) {
    if (_tableMutationCallbacks.isEmpty && _tableMutationControllers.isEmpty) return;
    final tName = tableName.toLowerCase();
    for (int i = 0; i < _tableMutationCallbacks.length; i++) {
      _tableMutationCallbacks[i](tName);
    }
    final set = _tableMutationControllers[tName];
    if (set != null) {
      for (final ctrl in List<StreamController<String>>.from(set)) {
        if (!ctrl.isClosed) ctrl.add(tName);
      }
    }
    final globalSet = _tableMutationControllers['*'];
    if (globalSet != null) {
      for (final ctrl in List<StreamController<String>>.from(globalSet)) {
        if (!ctrl.isClosed) ctrl.add(tName);
      }
    }
  }

  void _registerTableListener(String tableName, StreamController<String> ctrl) {
    final tName = tableName.toLowerCase();
    _tableMutationControllers.putIfAbsent(tName, () => {}).add(ctrl);
  }

  void _unregisterTableListener(StreamController<String> ctrl) {
    for (final set in _tableMutationControllers.values) {
      set.remove(ctrl);
    }
  }

  Stream<QueryResult> watch(Interpreter interpreter, String sql) {
    late StreamController<QueryResult> outController;
    final inController = StreamController<String>();
    final lowerSql = sql.toLowerCase();
    final referencedTables = catalog.tables.keys
        .where((t) => lowerSql.contains(t.toLowerCase()))
        .toList();

    outController = StreamController<QueryResult>(
      onListen: () async {
        final initialRes = await interpreter.executeScript(sql);
        if (!outController.isClosed) outController.add(initialRes);

        if (referencedTables.isEmpty) {
          _registerTableListener('*', inController);
        } else {
          for (final t in referencedTables) {
            _registerTableListener(t, inController);
          }
        }

        inController.stream.listen((_) async {
          final updatedRes = await interpreter.executeScript(sql);
          if (!outController.isClosed) outController.add(updatedRes);
        });
      },
      onCancel: () {
        inController.close();
        _unregisterTableListener(inController);
      },
    );

    return outController.stream;
  }

  /// Rebuilds all indexes (B+Tree, FTS, Trigram, HNSW, IVF-Flat) on [tableName]
  /// from the table's current live rows. Called after VACUUM or ALTER DROP COLUMN
  /// relocates physical `(pageId, slotId)` tuples.
  void rebuildIndexesForTableSync(String tableName) {
    final tName = tableName.toLowerCase();
    final schema = catalog.getTableSchema(tName);
    if (schema == null) return;
    final indexes = catalog.getIndexesForTable(tName);
    if (indexes.isEmpty) return;

    // Remove stale index files/cache entries so rebuilt indexes contain only live tuples.
    for (final idx in indexes) {
      final idxName = idx.name.toLowerCase();
      _indexCache.remove(idxName);
      final method = (idx.usingMethod ?? 'btree').toLowerCase();
      String ext = '.idx';
      if (method == 'fts') {
        ext = '.fts';
      } else if (method == 'trigram') {
        ext = '.trgm';
      } else if (method == 'hnsw') {
        ext = '.hnsw';
      } else if (method == 'ivf' || method == 'ivfflat' || method == 'ivf_flat') {
        ext = '.ivf_flat';
      }
      final idxPath = '$directory/$idxName$ext';
      if (ext == '.idx') {
        cache.evictTableSync(idxPath);
      }
      if (directory != ':memory:' && !identical(0, 0.0)) {
        for (final side in const ['', '.iv', '.auth', '.pgj']) {
          final f = File('$idxPath$side');
          if (f.existsSync()) {
            try {
              f.deleteSync();
            } catch (_) {}
          }
        }
      }
    }

    final currentTx = cache.currentMvccTx;
    final txManager = cache.mvccTxManager;
    final currentTxId = currentTx?.txId ?? 0;
    final activeTxIds = currentTx?.activeTxIds ?? const <int>{};

    if (schema.isColumnar) {
      final colTable = ColumnTableFile(
        cache: cache,
        tableName: schema.name,
        dbDirectory: directory,
        schema: schema,
      );
      for (final idx in indexes) {
        final method = (idx.usingMethod ?? 'btree').toLowerCase();
        final cIdx = schema.columnNamesLower.indexOf(idx.columnName.trim().toLowerCase());
        if (cIdx == -1) continue;
        final colPath = colTable.getColumnFilePath(cIdx);
        final pageCount = cache.getActualPageCountSync(colPath);
        if (method == 'hnsw') {
          final hnsw = HnswIndex(
            indexPath: '$directory/${idx.name.toLowerCase()}.hnsw',
            autoSave: false,
            encryptionKey: cache.encryptionKey,
            authKey: cache.authKey,
          );
          int logicalRow = 0;
          for (int p = 0; p < pageCount; p++) {
            final page = cache.pinPageSync(colPath, p);
            final rowCount = SlottedPageHelper.getRowCount(page);
            for (int s = 0; s < rowCount; s++) {
              final rec = SlottedPageHelper.getRecord(page, s);
              if (rec != null) {
                final val = DbValue.fromBytes(ByteData.sublistView(rec), 0, rec.length);
                if (val is DbVector) {
                  hnsw.insertSync(val, logicalRow >> 16, logicalRow & 0xFFFF);
                }
              }
              logicalRow++;
            }
            cache.unpinPageSync(colPath, p, isDirty: false);
          }
          hnsw.saveSync();
        } else if (method == 'ivf' || method == 'ivfflat' || method == 'ivf_flat') {
          final ivf = IvfFlatIndex(
            indexPath: '$directory/${idx.name.toLowerCase()}.ivf_flat',
            autoSave: false,
            encryptionKey: cache.encryptionKey,
            authKey: cache.authKey,
          );
          int logicalRow = 0;
          for (int p = 0; p < pageCount; p++) {
            final page = cache.pinPageSync(colPath, p);
            final rowCount = SlottedPageHelper.getRowCount(page);
            for (int s = 0; s < rowCount; s++) {
              final rec = SlottedPageHelper.getRecord(page, s);
              if (rec != null) {
                final val = DbValue.fromBytes(ByteData.sublistView(rec), 0, rec.length);
                if (val is DbVector) {
                  ivf.insertSync(val, logicalRow >> 16, logicalRow & 0xFFFF);
                }
              }
              logicalRow++;
            }
            cache.unpinPageSync(colPath, p, isDirty: false);
          }
          ivf.saveSync();
        }
      }
      notifyTableMutated(tName);
      return;
    }

    final rowTable = RowTableFile(
      cache: cache,
      tableName: schema.name,
      dbDirectory: directory,
    );
    rowTable.flushActivePageSync();
    final pageCount = cache.getActualPageCountSync(rowTable.filePath);

    final btrees = <(IndexSchema, BTreeIndex, List<int>)>[];
    final ftsList = <(IndexSchema, FtsIndex, int)>[];
    final trgmList = <(IndexSchema, TrigramIndex, int)>[];
    final hnswList = <(IndexSchema, HnswIndex, int)>[];
    final ivfList = <(IndexSchema, IvfFlatIndex, int)>[];

    for (final idx in indexes) {
      final method = (idx.usingMethod ?? 'btree').toLowerCase();
      final idxName = idx.name.toLowerCase();
      if (method == 'fts') {
        final ci = schema.columnNamesLower.indexOf(idx.columnName.trim().toLowerCase());
        if (ci != -1) {
          ftsList.add((
            idx,
            FtsIndex(
              indexPath: '$directory/$idxName.fts',
              encryptionKey: cache.encryptionKey,
              authKey: cache.authKey,
            ),
            ci,
          ));
        }
      } else if (method == 'trigram') {
        final ci = schema.columnNamesLower.indexOf(idx.columnName.trim().toLowerCase());
        if (ci != -1) {
          trgmList.add((
            idx,
            TrigramIndex(
              indexPath: '$directory/$idxName.trgm',
              autoSave: false,
              encryptionKey: cache.encryptionKey,
              authKey: cache.authKey,
            ),
            ci,
          ));
        }
      } else if (method == 'hnsw') {
        final ci = schema.columnNamesLower.indexOf(idx.columnName.trim().toLowerCase());
        if (ci != -1) {
          hnswList.add((
            idx,
            HnswIndex(
              indexPath: '$directory/$idxName.hnsw',
              autoSave: false,
              encryptionKey: cache.encryptionKey,
              authKey: cache.authKey,
            ),
            ci,
          ));
        }
      } else if (method == 'ivf' || method == 'ivfflat' || method == 'ivf_flat') {
        final ci = schema.columnNamesLower.indexOf(idx.columnName.trim().toLowerCase());
        if (ci != -1) {
          ivfList.add((
            idx,
            IvfFlatIndex(
              indexPath: '$directory/$idxName.ivf_flat',
              autoSave: false,
              encryptionKey: cache.encryptionKey,
              authKey: cache.authKey,
            ),
            ci,
          ));
        }
      } else {
        final cols = idx.columnName
            .split(',')
            .map((c) => schema.columnNamesLower.indexOf(c.trim().toLowerCase()))
            .toList();
        if (cols.every((c) => c != -1)) {
          final btree = BTreeIndex(
            cache: cache,
            indexPath: '$directory/$idxName.idx',
            keyColumns: cols.length,
          );
          btree.initSync();
          _indexCache[idxName] = btree;
          btrees.add((idx, btree, cols));
        }
      }
    }

    for (int p = 0; p < pageCount; p++) {
      final page = cache.pinPageSync(rowTable.filePath, p);
      final rowCount = SlottedPageHelper.getRowCount(page);
      for (int s = 0; s < rowCount; s++) {
        final recBytes = SlottedPageHelper.getRecord(page, s);
        if (recBytes == null) continue;
        List<DbValue> rowValues;
        try {
          final mvcc = MvccRecord.fromBytes(recBytes);
          if (!txManager.isVisible(mvcc.xmin, mvcc.xmax, currentTxId, activeTxIds)) {
            continue;
          }
          rowValues = RecordSerializer.deserializeRow(
            mvcc.rowData,
            schema.columnNames.length,
            rowTable.toastManager,
          );
        } catch (_) {
          rowValues = RecordSerializer.deserializeRow(
            recBytes,
            schema.columnNames.length,
            rowTable.toastManager,
          );
        }
        for (final (_, btree, cols) in btrees) {
          final key = <double>[];
          bool ok = true;
          for (final ci in cols) {
            if (ci >= rowValues.length) {
              ok = false;
              break;
            }
            final v = rowValues[ci];
            if (v is DbInt) {
              key.add(v.value.toDouble());
            } else if (v is DbDouble) {
              key.add(v.value);
            } else if (v is DbText) {
              key.add(BTreeIndex.stringToKey(v.value));
            } else if (v is DbNull) {
              ok = false;
              break;
            } else {
              key.add(BTreeIndex.stringToKey(v.toString()));
            }
          }
          if (ok && key.length == cols.length) {
            btree.insertSync(key, p, s);
          }
        }
        for (final (_, fts, ci) in ftsList) {
          if (ci < rowValues.length && rowValues[ci] is DbText) {
            fts.addDocumentSync((rowValues[ci] as DbText).value, p, s);
          }
        }
        for (final (_, trgm, ci) in trgmList) {
          if (ci < rowValues.length && rowValues[ci] is DbText) {
            trgm.addDocumentSync((rowValues[ci] as DbText).value, p, s);
          }
        }
        for (final (_, hnsw, ci) in hnswList) {
          if (ci < rowValues.length && rowValues[ci] is DbVector) {
            hnsw.insertSync(rowValues[ci] as DbVector, p, s);
          }
        }
        for (final (_, ivf, ci) in ivfList) {
          if (ci < rowValues.length && rowValues[ci] is DbVector) {
            ivf.insertSync(rowValues[ci] as DbVector, p, s);
          }
        }
      }
      cache.unpinPageSync(rowTable.filePath, p, isDirty: false);
    }

    for (final (_, fts, _) in ftsList) {
      fts.saveSync();
    }
    for (final (_, trgm, _) in trgmList) {
      trgm.saveSync();
    }
    for (final (_, hnsw, _) in hnswList) {
      hnsw.saveSync();
    }
    for (final (_, ivf, _) in ivfList) {
      ivf.saveSync();
    }
    notifyTableMutated(tName);
  }

  void _assertWritable(String operation) {
    if (readOnly) {
      throw DatabaseReadOnlyException(
        'Cannot execute $operation: database is opened in read-only mode.',
      );
    }
  }

  /// High-throughput public batch insert API.
  Future<QueryResult> insertBatch(
    String tableName,
    List<List<dynamic>> rows, {
    List<String>? columnNames,
  }) async {
    _assertWritable('insertBatch');
    final interpreter = Interpreter(this);
    return interpreter.insertBatch(tableName, rows, columnNames: columnNames);
  }

  /// Synchronous high-throughput public batch insert API.
  QueryResult insertBatchSync(
    String tableName,
    List<List<dynamic>> rows, {
    List<String>? columnNames,
  }) {
    _assertWritable('insertBatchSync');
    final interpreter = Interpreter(this);
    return interpreter.insertBatchSync(tableName, rows, columnNames: columnNames);
  }

  /// Turbo Bulk Ingest Mode: Maximum throughput zero-allocation batch ingestion.
  Future<QueryResult> turboInsertBatch(
    String tableName,
    List<List<dynamic>> rows, {
    List<String>? columnNames,
  }) async {
    _assertWritable('turboInsertBatch');
    final interpreter = Interpreter(this);
    return interpreter.insertBatch(tableName, rows, columnNames: columnNames);
  }

  /// Synchronous Turbo Bulk Ingest Mode: Maximum throughput zero-allocation batch ingestion.
  QueryResult turboInsertBatchSync(
    String tableName,
    List<List<dynamic>> rows, {
    List<String>? columnNames,
  }) {
    _assertWritable('turboInsertBatchSync');
    final interpreter = Interpreter(this);
    return interpreter.insertBatchSync(tableName, rows, columnNames: columnNames);
  }

  /// High-throughput public batch insert API accepting record maps.
  Future<QueryResult> insertBatchRecords(
    String tableName,
    List<Map<String, dynamic>> records,
  ) async {
    _assertWritable('insertBatchRecords');
    final interpreter = Interpreter(this);
    return interpreter.insertBatchRecords(tableName, records);
  }

  /// Synchronous high-throughput public batch insert API accepting record maps.
  QueryResult insertBatchRecordsSync(
    String tableName,
    List<Map<String, dynamic>> records,
  ) {
    _assertWritable('insertBatchRecordsSync');
    final interpreter = Interpreter(this);
    return interpreter.insertBatchRecordsSync(tableName, records);
  }

  /// Streaming high-throughput CSV importer directly into 4KB slotted pages.
  Future<int> importCsv(
    String filePath,
    String tableName, {
    bool hasHeader = true,
    String delimiter = ',',
    int batchSize = 10000,
  }) async {
    return StreamingCsvImporter.importFile(
      this,
      filePath,
      tableName,
      hasHeader: hasHeader,
      delimiter: delimiter,
      batchSize: batchSize,
    );
  }

  /// High-throughput Parquet file importer directly into 4KB slotted pages.
  Future<int> importParquet(
    String filePath,
    String tableName, {
    int batchSize = 10000,
  }) async {
    return StreamingParquetImporter.importFile(
      this,
      filePath,
      tableName,
      batchSize: batchSize,
    );
  }

  // --- SQL MACROS REGISTRY ---
  final Map<String, CreateMacroStmt> _macros = {};
  void registerMacro(CreateMacroStmt stmt) =>
      _macros[stmt.name.toLowerCase()] = stmt;
  CreateMacroStmt? getMacro(String name) => _macros[name.toLowerCase()];

  // --- EVENT STREAMS ENGINE ---
  final Map<String, StreamController<List<DbValue>>> _eventStreams = {};

  Stream<List<DbValue>> getStream(String streamName) {
    final sName = streamName.toLowerCase();
    final controller = _eventStreams.putIfAbsent(
      sName,
      () => StreamController<List<DbValue>>.broadcast(),
    );
    return controller.stream;
  }

  void createStream(String streamName) {
    final sName = streamName.toLowerCase();
    _eventStreams.putIfAbsent(
      sName,
      () => StreamController<List<DbValue>>.broadcast(),
    );
  }

  void emitStream(String streamName, List<DbValue> values) {
    final sName = streamName.toLowerCase();
    final controller = _eventStreams[sName];
    if (controller != null && !controller.isClosed) {
      controller.add(values);
    }
  }

  // --- COPY-ON-WRITE DATABASE BRANCHING ---
  String _currentBranch = 'main';
  final Map<String, Set<String>> _branches = {'main': {}};

  String get currentBranch => _currentBranch;

  List<String> listBranches() => _branches.keys.toList();

  void createBranch(String branchName) {
    final bName = branchName.toLowerCase();
    if (_branches.containsKey(bName)) {
      throw Exception("Branch '$branchName' already exists.");
    }
    _branches[bName] = Set<String>.from(_branches[_currentBranch] ?? {});
  }

  void switchBranch(String branchName) {
    final bName = branchName.toLowerCase();
    if (!_branches.containsKey(bName)) {
      throw Exception("Branch '$branchName' does not exist.");
    }
    _currentBranch = bName;
  }

  void mergeBranch(String sourceBranch) {
    final src = sourceBranch.toLowerCase();
    if (!_branches.containsKey(src)) {
      throw Exception("Branch '$sourceBranch' does not exist.");
    }
    _branches[_currentBranch]?.addAll(_branches[src] ?? {});
  }

  void deleteBranch(String branchName) {
    final bName = branchName.toLowerCase();
    if (bName == 'main') {
      throw Exception("Cannot delete default 'main' branch.");
    }
    if (bName == _currentBranch) {
      throw Exception("Cannot delete currently active branch.");
    }
    _branches.remove(bName);
  }

  // --- NOSQL MULTI-MODEL SUBSYSTEM ---
  final Map<String, Collection> _collectionCache = {};
  KVStore? _kvStore;

  /// Returns a schema-less NoSQL document [Collection] with the given [name].
  Collection collection(String name) {
    return _collectionCache.putIfAbsent(
      name.toLowerCase(),
      () => Collection(name, this),
    );
  }

  /// Returns the names of all persistent document collections in the database.
  List<String> listCollections() {
    return catalog.tables.keys
        .where((t) => t.startsWith('_coll_'))
        .map((t) => t.substring('_coll_'.length))
        .toList();
  }

  /// Returns the persistent Key-Value store instance for this database.
  KVStore get kv => _kvStore ??= KVStore(this);

  final bool readOnly;
  final Duration lockTimeout;
  final bool requireAuth;

  Database(
    this.directory, {
    String? passphrase,
    AuthEnvelopeMode authEnvelopeMode = AuthEnvelopeMode.inPage,
    bool useWal = true,
    int maxCapacity = 50000,
    this.readOnly = false,
    this.lockTimeout = Duration.zero,
    this.requireAuth = false,
  }) {
    config = EngineConfig.defaultConfig();
    catalog = Catalog(directory)..readOnly = readOnly;
    cache = PageCache(
      maxCapacity: maxCapacity,
      dbDirectory: directory,
      useWal: useWal,
    ); // Configurable cache limit
    auditLogger = AuditLogger(directory)..enabled = config.enableAuditLogging;
    if (passphrase != null) {
      _initCrypto(passphrase, authEnvelopeMode);
    } else if (directory != ':memory:' && !identical(0, 0.0)) {
      final metaFile = File('$directory/security.meta');
      if (metaFile.existsSync()) {
        throw DatabaseIntegrityException(
          "Database is encrypted. Passphrase required.",
          filePath: metaFile.path,
        );
      }
    }
    planner = QueryPlanner(
      catalog: catalog,
      cache: cache,
      dbDirectory: directory,
      getMacro: getMacro,
    );
  }

  void createUser(String username, String password, {bool isAdmin = false}) {
    _assertWritable('CREATE USER');
    catalog.createUser(username, password, isAdmin: isAdmin);
    auditLogger.logSecurityEvent('system', "CREATE USER '$username' (admin=$isAdmin)");
  }

  void alterUserPassword(String username, String newPassword, {bool? isAdmin}) {
    _assertWritable('ALTER USER');
    catalog.alterUserPassword(username, newPassword, isAdmin: isAdmin);
    auditLogger.logSecurityEvent('system', "ALTER USER '$username'");
  }

  bool dropUser(String username) {
    _assertWritable('DROP USER');
    final removed = catalog.dropUser(username);
    if (removed) {
      auditLogger.logSecurityEvent('system', "DROP USER '$username'");
    }
    return removed;
  }

  bool verifyUser(String username, String password) {
    return catalog.verifyUserPassword(username, password);
  }

  void _initCrypto(String passphrase, AuthEnvelopeMode authEnvelopeMode) {
    if (directory == ':memory:') {
      final salt = CryptoSecurity.generateSalt(16);
      final derived = CryptoSecurity.pbkdf2DeriveKeys(
        passphrase,
        salt,
        iterations: CryptoSecurity.defaultIterations,
      );
      cache.setCryptoKeys(derived.encKey, derived.authKey, mode: authEnvelopeMode);
      catalog.encryptionKey = derived.encKey;
      catalog.authKey = derived.authKey;
      auditLogger.hmacKey = CryptoSecurity.deriveSubkey(derived.authKey, 'audit.log.hmac');
      return;
    }

    final metaFile = File('$directory/security.meta');
    const markerText = 'ULTSQL_VERIFY_OK_2026';
    final markerPlaintext = Uint8List.fromList(utf8.encode(markerText));

    List<int> metaAuthPayload(
      int version,
      String saltB64,
      int iterations,
      String envelopeMode,
      String markerIvB64,
      String markerB64,
    ) =>
        utf8.encode('$version|$saltB64|$iterations|$envelopeMode|$markerIvB64|$markerB64');

    if (metaFile.existsSync()) {
      final content = metaFile.readAsStringSync();
      final json = jsonDecode(content) as Map<String, dynamic>;
      final version = json['version'] as int? ?? 1;
      final saltB64 = json['salt'] as String;
      final salt = base64Decode(saltB64);
      final iterations = json['iterations'] as int? ?? CryptoSecurity.defaultIterations;
      if (iterations < CryptoSecurity.defaultIterations) {
        throw DatabaseIntegrityException(
          "Security metadata PBKDF2 iterations ($iterations) below minimum floor (${CryptoSecurity.defaultIterations}).",
          filePath: metaFile.path,
        );
      }
      final modeStr = json['envelopeMode'] as String? ?? 'inPage';
      final mode = (modeStr == 'companion')
          ? AuthEnvelopeMode.companion
          : AuthEnvelopeMode.inPage;
      final markerB64 = json['verificationMarker'] as String;
      final markerCiphertext = base64Decode(markerB64);
      final expectedTag = base64Decode(json['verificationTag'] as String);

      final derived = CryptoSecurity.pbkdf2DeriveKeys(
        passphrase,
        salt,
        iterations: iterations,
      );

      final metaAuthKey = CryptoSecurity.deriveSubkey(derived.authKey, 'security.meta.auth');
      final metaEncKey = CryptoSecurity.deriveSubkey(derived.encKey, 'security.meta.enc');
      final aes = AesCtr(metaEncKey);
      try {
        if (version >= 2) {
          final markerIvB64 = json['markerIv'] as String? ?? '';
          final markerIv = base64Decode(markerIvB64);
          final payload = metaAuthPayload(
            version,
            saltB64,
            iterations,
            modeStr,
            markerIvB64,
            markerB64,
          );
          final calculatedTag = Hmac(sha256, metaAuthKey).convert(payload).bytes;
          if (!CryptoSecurity.constantTimeEquals(calculatedTag, expectedTag)) {
            derived.wipe();
            throw DatabaseIntegrityException(
              "Invalid database passphrase or corrupted security metadata.",
              filePath: metaFile.path,
            );
          }
          final decryptedMarker = Uint8List.fromList(markerCiphertext);
          aes.cryptWithIv(markerIv, decryptedMarker);
          if (utf8.decode(decryptedMarker, allowMalformed: true) != markerText) {
            derived.wipe();
            throw DatabaseIntegrityException(
              "Invalid database passphrase or corrupted security metadata.",
              filePath: metaFile.path,
            );
          }
        } else {
          final calculatedTag =
              Hmac(sha256, derived.authKey).convert(markerCiphertext).bytes;
          if (!CryptoSecurity.constantTimeEquals(calculatedTag, expectedTag)) {
            derived.wipe();
            throw DatabaseIntegrityException(
              "Invalid database passphrase or corrupted security metadata.",
              filePath: metaFile.path,
            );
          }
          final decryptedMarker = Uint8List.fromList(markerCiphertext);
          final legacyAes = AesCtr(derived.encKey);
          try {
            legacyAes.cryptPage(0, decryptedMarker);
          } finally {
            legacyAes.wipe();
          }
          if (utf8.decode(decryptedMarker, allowMalformed: true) != markerText) {
            derived.wipe();
            throw DatabaseIntegrityException(
              "Invalid database passphrase or corrupted security metadata.",
              filePath: metaFile.path,
            );
          }
        }
      } finally {
        aes.wipe();
        CryptoSecurity.wipe(metaAuthKey);
        CryptoSecurity.wipe(metaEncKey);
      }

      cache.setCryptoKeys(derived.encKey, derived.authKey, mode: mode);
      catalog.encryptionKey = derived.encKey;
      catalog.authKey = derived.authKey;
      auditLogger.hmacKey = CryptoSecurity.deriveSubkey(derived.authKey, 'audit.log.hmac');
    } else {
      metaFile.parent.createSync(recursive: true);
      final salt = CryptoSecurity.generateSalt(16);
      final saltB64 = base64Encode(salt);
      final derived = CryptoSecurity.pbkdf2DeriveKeys(
        passphrase,
        salt,
        iterations: CryptoSecurity.defaultIterations,
      );
      final metaAuthKey = CryptoSecurity.deriveSubkey(derived.authKey, 'security.meta.auth');
      final metaEncKey = CryptoSecurity.deriveSubkey(derived.encKey, 'security.meta.enc');
      final aes = AesCtr(metaEncKey);
      final markerIv = CryptoSecurity.generateIv(16);
      final markerIvB64 = base64Encode(markerIv);
      final markerCiphertext = Uint8List.fromList(markerPlaintext);
      final modeStr =
          authEnvelopeMode == AuthEnvelopeMode.companion ? 'companion' : 'inPage';
      late final List<int> tag;
      try {
        aes.cryptWithIv(markerIv, markerCiphertext);
        final markerB64 = base64Encode(markerCiphertext);
        final payload = metaAuthPayload(
          2,
          saltB64,
          CryptoSecurity.defaultIterations,
          modeStr,
          markerIvB64,
          markerB64,
        );
        tag = Hmac(sha256, metaAuthKey).convert(payload).bytes;

        final data = {
          'version': 2,
          'salt': saltB64,
          'iterations': CryptoSecurity.defaultIterations,
          'envelopeMode': modeStr,
          'markerIv': markerIvB64,
          'verificationMarker': markerB64,
          'verificationTag': base64Encode(tag),
        };
        metaFile.writeAsStringSync(jsonEncode(data), flush: true);
      } finally {
        aes.wipe();
        CryptoSecurity.wipe(metaAuthKey);
        CryptoSecurity.wipe(metaEncKey);
      }
      cache.setCryptoKeys(derived.encKey, derived.authKey, mode: authEnvelopeMode);
      catalog.encryptionKey = derived.encKey;
      catalog.authKey = derived.authKey;
      auditLogger.hmacKey = CryptoSecurity.deriveSubkey(derived.authKey, 'audit.log.hmac');
    }
  }

  static final Map<String, int> _inProcessExclusiveLocks = {};
  static final Map<String, int> _inProcessSharedLocks = {};

  Future<void> init() async {
    if (directory != ':memory:' && !identical(0, 0.0)) {
      final lockPath = '$directory/ultsql.lock';
      final normKey =
          File(lockPath).absolute.path.replaceAll('/', '\\').toLowerCase();
      final lockFile = File(lockPath);
      if (!lockFile.existsSync()) {
        try {
          lockFile.parent.createSync(recursive: true);
          lockFile.createSync();
        } catch (_) {}
      }

      final lockType = readOnly ? FileLock.shared : FileLock.exclusive;
      final openMode = readOnly ? FileMode.read : FileMode.write;

      if (lockTimeout == Duration.zero) {
        final hasExclusiveInProcess =
            (_inProcessExclusiveLocks[normKey] ?? 0) > 0;
        final hasSharedInProcess = (_inProcessSharedLocks[normKey] ?? 0) > 0;
        if (readOnly ? hasExclusiveInProcess : (hasExclusiveInProcess || hasSharedInProcess)) {
          throw DatabaseLockException(
            "Database at '$directory' is locked by another process.",
          );
        }
        try {
          _lockFile = lockFile.openSync(mode: openMode);
          _lockFile!.lockSync(lockType);
          if (readOnly) {
            _inProcessSharedLocks[normKey] =
                (_inProcessSharedLocks[normKey] ?? 0) + 1;
          } else {
            _inProcessExclusiveLocks[normKey] = 1;
          }
        } catch (_) {
          try {
            _lockFile?.closeSync();
          } catch (_) {}
          _lockFile = null;
          throw DatabaseLockException(
            "Database at '$directory' is locked by another process.",
          );
        }
      } else {
        final sw = Stopwatch()..start();
        bool lockAcquired = false;
        int backoffMs = 25;

        while (sw.elapsed < lockTimeout) {
          final hasExclusiveInProcess =
              (_inProcessExclusiveLocks[normKey] ?? 0) > 0;
          final hasSharedInProcess = (_inProcessSharedLocks[normKey] ?? 0) > 0;

          if (readOnly) {
            if (hasExclusiveInProcess) {
              await Future.delayed(Duration(milliseconds: backoffMs));
              backoffMs = (backoffMs * 1.5).toInt().clamp(25, 250);
              continue;
            }
          } else {
            if (hasExclusiveInProcess || hasSharedInProcess) {
              await Future.delayed(Duration(milliseconds: backoffMs));
              backoffMs = (backoffMs * 1.5).toInt().clamp(25, 250);
              continue;
            }
          }

          try {
            _lockFile = lockFile.openSync(mode: openMode);
            _lockFile!.lockSync(lockType);
            if (readOnly) {
              _inProcessSharedLocks[normKey] =
                  (_inProcessSharedLocks[normKey] ?? 0) + 1;
            } else {
              _inProcessExclusiveLocks[normKey] = 1;
            }
            lockAcquired = true;
            break;
          } catch (_) {
            try {
              _lockFile?.closeSync();
            } catch (_) {}
            _lockFile = null;
            await Future.delayed(Duration(milliseconds: backoffMs));
            backoffMs = (backoffMs * 1.5).toInt().clamp(25, 250);
          }
        }

        if (!lockAcquired) {
          try {
            _lockFile?.closeSync();
          } catch (_) {}
          _lockFile = null;
          throw DatabaseLockException(
            "Database at '$directory' is locked by another process (timed out after ${lockTimeout.inMilliseconds}ms).",
          );
        }
      }
    }
    await catalog.load();
    cache.recoverSync(catalog);
    if (directory != ':memory:' && !identical(0, 0.0)) {
      cache.ensureDeferredDropTimer();
      Catalog.ensureGlobalCatalogTimer();
    }
    await _ensureJitWarmedUp();
  }

  /// Synchronous database initialization for native C FFI callers.
  void initSync() {
    if (directory != ':memory:' && !identical(0, 0.0)) {
      final lockPath = '$directory/ultsql.lock';
      final normKey =
          File(lockPath).absolute.path.replaceAll('/', '\\').toLowerCase();
      final lockFile = File(lockPath);
      if (!lockFile.existsSync()) {
        try {
          lockFile.parent.createSync(recursive: true);
          lockFile.createSync();
        } catch (_) {}
      }
      final lockType = readOnly ? FileLock.shared : FileLock.exclusive;
      final openMode = readOnly ? FileMode.read : FileMode.write;
      final hasExclusiveInProcess =
          (_inProcessExclusiveLocks[normKey] ?? 0) > 0;
      final hasSharedInProcess = (_inProcessSharedLocks[normKey] ?? 0) > 0;
      if (readOnly
          ? hasExclusiveInProcess
          : (hasExclusiveInProcess || hasSharedInProcess)) {
        throw DatabaseLockException(
          "Database at '$directory' is locked by another process.",
        );
      }
      try {
        _lockFile = lockFile.openSync(mode: openMode);
        _lockFile!.lockSync(lockType);
        if (readOnly) {
          _inProcessSharedLocks[normKey] =
              (_inProcessSharedLocks[normKey] ?? 0) + 1;
        } else {
          _inProcessExclusiveLocks[normKey] = 1;
        }
      } catch (_) {
        try {
          _lockFile?.closeSync();
        } catch (_) {}
        _lockFile = null;
        throw DatabaseLockException(
          "Database at '$directory' is locked by another process.",
        );
      }
    }
    catalog.loadSync();
    cache.recoverSync(catalog);
    if (directory != ':memory:' && !identical(0, 0.0)) {
      cache.ensureDeferredDropTimer();
      Catalog.ensureGlobalCatalogTimer();
    }
  }

  static bool _jitWarmedUp = false;

  static Future<void> _ensureJitWarmedUp() async {
    if (_jitWarmedUp) return;
    _jitWarmedUp = true;
    try {
      // Pre-instantiate all DbValue subclasses and TypedData view classes so
      // Dart VM Class Hierarchy Analysis (CHA) and field guards never
      // deoptimize compiled methods later in the isolate lifecycle.
      final dummyBuf = Uint8List(16);
      final dummyTypes = <Object>[
        const DbNull(),
        DbInt(0),
        DbDouble(0.0),
        DbText(''),
        DbBool(false),
        DbVector(const [0.0]),
        DbJson(const <String, dynamic>{}),
        DbUuid(''),
        DbDateTime(DateTime.fromMillisecondsSinceEpoch(0)),
        DbBlob(dummyBuf),
        DbDecimal(0.0),
        dummyBuf.buffer.asUint8List(1, 4),
        ByteData.sublistView(dummyBuf, 1, 8),
        Float64List.sublistView(dummyBuf, 0, 8),
        Int32List.sublistView(dummyBuf, 0, 8),
      ];
      if (dummyTypes.isEmpty) return;

      final wDb = Database(':memory:', useWal: false, maxCapacity: 4000);
      await wDb.init();
      final it = Interpreter(wDb);
      await it.executeScript(
        'CREATE TABLE _w (id INT PRIMARY KEY, name TEXT, age INT, score DOUBLE);',
      );
      const n = 1000;
      final batchRows = List<List<DbValue>>.generate(n, (j) {
        final i = j + 1;
        return [
          DbInt(i),
          DbText('User_$i'),
          DbInt(18 + (i % 62)),
          DbDouble((i % 1000) / 10.0),
        ];
      });
      final ins = wDb.prepare('INSERT INTO _w VALUES (?, ?, ?, ?);');
      final lk = wDb.prepare('SELECT * FROM _w WHERE id = ?;');
      ins.executeBatchSync(batchRows);

      for (int k = 0; k < 95; k++) {
        final idxName = '_idx_w_$k';
        await it.executeScript('CREATE INDEX $idxName ON _w(age);');
        if (k < 94) {
          wDb.catalog.removeIndex(idxName, saveToFile: false);
          wDb._indexCache.remove(idxName);
          wDb.cache.clearCachedPagesForFile(':memory:/$idxName.idx');
        }
      }
      for (int k = 0; k < 90; k++) {
        await it.executeScript(
          'SELECT COUNT(*), AVG(score) FROM _w WHERE age >= 30 AND age <= 40;',
        );
      }
      for (int k = 0; k < 90; k++) {
        await it.executeScript(
          'SELECT age, COUNT(*), AVG(score) FROM _w GROUP BY age;',
        );
      }
      for (int k = 0; k < 95; k++) {
        final updName = (k & 1 == 0) ? 'U_25' : 'Updated';
        await it.executeScript("UPDATE _w SET name = '$updName' WHERE age = 25;");
      }
      for (int k = 1; k <= 400; k++) {
        lk.executeSync([DbInt((k % n) + 1)]);
      }
      final wPager = wDb.cache.getOrCreatePager(':memory:/_w.db');
      for (int k = 0; k < 95; k++) {
        await it.executeScript('DELETE FROM _w WHERE age = 25;');
        for (final p in wPager.cachedPages.values) {
          final bData = p.byteData;
          final rc = bData.getUint16(1);
          for (int s = 0; s < rc; s++) {
            final off = bData.getUint16(5 + s * 4);
            if (off < 4096) bData.setUint32(off + 4, 0);
          }
        }
      }
      for (int k = 0; k < 80; k++) {
        await it.executeScript('CREATE TABLE _w_d (id INT PRIMARY KEY, age INT);');
        wDb.catalog.addIndex(
          IndexSchema(name: '_idx_w_d', tableName: '_w_d', columnName: 'age'),
          saveToFile: false,
        );
        await it.executeScript('DROP TABLE _w_d;');
      }
      if (!identical(0, 0.0)) {
        final wDiskDir = Directory.systemTemp.createTempSync('ult_w_disk_');
        try {
          final wDiskDb = Database('${wDiskDir.path}/db', useWal: true, maxCapacity: 500);
          await wDiskDb.init();
          final diskIt = Interpreter(wDiskDb);
          await diskIt.executeScript('CREATE TABLE _w_d (id INT PRIMARY KEY, name TEXT, age INT, score DOUBLE);');
          final dIns = wDiskDb.prepare('INSERT INTO _w_d VALUES (?, ?, ?, ?);');
          final dRows = List<List<DbValue>>.generate(
            500,
            (j) => [DbInt(j + 1), DbText('U_$j'), DbInt(18 + (j % 62)), DbDouble((j % 1000) / 10.0)],
          );
          dIns.executeBatchSync(dRows);
          for (int k = 0; k < 70; k++) {
            await diskIt.executeScript('CREATE INDEX _idx_w_d ON _w_d(age);');
            await diskIt.executeScript('SELECT age, COUNT(*), AVG(score) FROM _w_d GROUP BY age;');
            await diskIt.executeScript('SELECT COUNT(*), AVG(score) FROM _w_d WHERE age >= 30 AND age <= 40;');
            final uName = (k & 1 == 0) ? 'U_New' : 'Updated';
            await diskIt.executeScript("UPDATE _w_d SET name = '$uName' WHERE age = 25;");
            await diskIt.executeScript('DELETE FROM _w_d WHERE age = 26;');
            if (k < 69) {
              await diskIt.executeScript('DROP INDEX _idx_w_d;');
            }
          }
          await diskIt.executeScript('DROP TABLE _w_d;');
          for (int k = 0; k < 30; k++) {
            await diskIt.executeScript('CREATE TABLE _tmp_d (id INT PRIMARY KEY, age INT);');
            await diskIt.executeScript('CREATE INDEX _idx_tmp_d ON _tmp_d(age);');
            await diskIt.executeScript('DROP TABLE _tmp_d;');
          }
          await wDiskDb.close();
        } finally {
          try { wDiskDir.deleteSync(recursive: true); } catch (_) {}
        }
      }

      // Warm up batch insert & BTree bottom-up build LAST so no subsequent
      // class loading or field guard change can deoptimize them.
      await it.executeScript(
        'CREATE TABLE _w_pk (id INT PRIMARY KEY, name TEXT, age INT, score DOUBLE);',
      );
      final pkIns = wDb.prepare('INSERT INTO _w_pk VALUES (?, ?, ?, ?);');
      for (int k = 0; k < 85; k++) {
        pkIns.executeBatchSync(batchRows);
        wDb.cache.clearCachedPagesForFile(':memory:/_w_pk.db');
        wDb.cache.clearCachedPagesForFile(':memory:/idx__w_pk_id.idx');
        wDb._indexCache.remove('idx__w_pk_id');
      }
      await it.executeScript('DROP TABLE _w_pk;');

      await it.executeScript(
        'CREATE TABLE _w_raw (k INT, name TEXT, age INT, score DOUBLE);',
      );
      final rawIns = wDb.prepare('INSERT INTO _w_raw VALUES (?, ?, ?, ?);');
      for (int k = 0; k < 60; k++) {
        rawIns.executeBatchSync(batchRows);
        wDb.cache.clearCachedPagesForFile(':memory:/_w_raw.db');
      }
      await it.executeScript('DROP TABLE _w_raw;');

      await it.executeScript('DROP TABLE _w;');
      await wDb.close();
      PageCache.prewarmPagePool(1024);
      await Future<void>.delayed(const Duration(milliseconds: 10));
    } catch (_) {}
  }

  BTreeIndex getOrInitIndexSync(String nameOrIndexName) {
    final name = nameOrIndexName.toLowerCase();
    if (_indexCache.containsKey(name)) {
      return _indexCache[name]!;
    }

    int columnsCount = 1;
    String finalIndexName = name;

    final idxSchema = catalog.getIndex(name);
    if (idxSchema != null) {
      columnsCount = idxSchema.columnName.split(',').length;
    } else {
      final primaryIdxSchema = catalog.getIndex('idx_${name}_id');
      if (primaryIdxSchema != null) {
        finalIndexName = 'idx_${name}_id';
        columnsCount = primaryIdxSchema.columnName.split(',').length;
      }
    }

    final indexFile = '$directory/$finalIndexName.idx';
    final btree = BTreeIndex(
      cache: cache,
      indexPath: indexFile,
      keyColumns: columnsCount,
    );
    btree.initSync();
    _indexCache[name] = btree;
    _indexCache[finalIndexName] = btree;
    return btree;
  }

  void closeSync() {
    catalog.save();
    Catalog.stopGlobalCatalogTimerIfClean();
    auditLogger.closeSync();
    if (auditLogger.hmacKey != null) {
      CryptoSecurity.wipe(auditLogger.hmacKey!);
      auditLogger.hmacKey = null;
    }
    _indexCache.clear();
    cache.closeAllSync();
    cache.wipeCryptoKeys();
    catalog.encryptionKey = null;
    catalog.authKey = null;
    final hadLock = _lockFile != null;
    if (_lockFile != null) {
      try {
        _lockFile!.unlockSync();
        _lockFile!.closeSync();
      } catch (_) {}
      _lockFile = null;
    }
    if (hadLock && directory != ':memory:' && !identical(0, 0.0)) {
      final lockPath = '$directory/ultsql.lock';
      final normKey =
          File(lockPath).absolute.path.replaceAll('/', '\\').toLowerCase();
      if (readOnly) {
        final cur = _inProcessSharedLocks[normKey] ?? 0;
        if (cur <= 1) {
          _inProcessSharedLocks.remove(normKey);
        } else {
          _inProcessSharedLocks[normKey] = cur - 1;
        }
      } else {
        _inProcessExclusiveLocks.remove(normKey);
      }
    }
  }

  Future<void> close() async {
    await catalog.flushPendingSave();
    Catalog.stopGlobalCatalogTimerIfClean();
    auditLogger.closeSync();
    if (auditLogger.hmacKey != null) {
      CryptoSecurity.wipe(auditLogger.hmacKey!);
      auditLogger.hmacKey = null;
    }
    _indexCache.clear();
    cache.closeAllSync();
    cache.wipeCryptoKeys();
    catalog.encryptionKey = null;
    catalog.authKey = null;
    final hadLock = _lockFile != null;
    if (_lockFile != null) {
      try {
        _lockFile!.unlockSync();
        _lockFile!.closeSync();
      } catch (_) {}
      _lockFile = null;
    }
    if (hadLock && directory != ':memory:' && !identical(0, 0.0)) {
      final lockPath = '$directory/ultsql.lock';
      final normKey =
          File(lockPath).absolute.path.replaceAll('/', '\\').toLowerCase();
      if (readOnly) {
        final cur = _inProcessSharedLocks[normKey] ?? 0;
        if (cur <= 1) {
          _inProcessSharedLocks.remove(normKey);
        } else {
          _inProcessSharedLocks[normKey] = cur - 1;
        }
      } else {
        _inProcessExclusiveLocks.remove(normKey);
      }
    }
  }

  PreparedStatement prepare(String sql) {
    final lexer = Lexer(sql);
    final tokens = lexer.tokenize();
    final errors = tokens.where((t) => t.type == TokenType.invalid).toList();
    if (errors.isNotEmpty) {
      throw Exception(
        "Lexer error: ${errors.first.lexeme} at Line ${errors.first.line}:${errors.first.column}",
      );
    }
    final parser = Parser(tokens);
    final statements = parser.parseScript();
    if (statements.isEmpty) {
      throw Exception("No statement found to prepare.");
    }
    return PreparedStatement(this, statements.first);
  }
}

class _FastPointLookupPlan {
  final TableSchema schema;
  final RowTableFile rowTable;
  final Pager rowPager;
  final BTreeIndex btree;
  final int colIndex;
  final int? placeholderParamIndex;
  final double? literalKey;
  final String? literalText;
  final List<int> projectedColIndices;
  final List<String> columnNames;
  final bool isPrimaryKey;
  final bool isAllColumns;
  final bool hasDefaults;
  final bool isTextKey;

  _FastPointLookupPlan({
    required this.schema,
    required this.rowTable,
    required this.rowPager,
    required this.btree,
    required this.colIndex,
    this.placeholderParamIndex,
    this.literalKey,
    this.literalText,
    required this.projectedColIndices,
    required this.columnNames,
    required this.isPrimaryKey,
    required this.isAllColumns,
    required this.hasDefaults,
    this.isTextKey = false,
  });
}

class PreparedStatement {
  final Database db;
  final ASTNode statement;
  late final Interpreter _interpreter;
  _FastPointLookupPlan? _pointPlan;
  final Map<Object, List<DbValue>> _hotRowCache = {};
  late final List<List<DbValue>> _pointRowsContainer = [const []];
  QueryResult? _pointResultHit;
  QueryResult? _pointResultEmpty;

  PreparedStatement(this.db, this.statement) {
    _interpreter = Interpreter(db);
    _pointPlan = _initPointPlan();
    if (_pointPlan != null) {
      _pointResultHit = QueryResult(
        columns: _pointPlan!.columnNames,
        rows: _pointRowsContainer,
        message: '1 row selected.',
      );
      _pointResultEmpty = QueryResult(
        columns: _pointPlan!.columnNames,
        rows: const [],
        message: '0 rows selected.',
      );
      final tName = _pointPlan!.schema.name.toLowerCase();
      db.onTableMutated((table) {
        if (table == tName || table == '*') {
          _hotRowCache.clear();
        }
      });
    }
  }

  _FastPointLookupPlan? _initPointPlan() {
    if (statement is! SelectStmt) return null;
    final stmt = statement as SelectStmt;
    if (stmt.join != null ||
        stmt.withRelationship != null ||
        stmt.groupBy != null ||
        stmt.orderBy != null ||
        stmt.limit != null ||
        stmt.fromFunction != null ||
        stmt.whereCondition == null) {
      return null;
    }
    for (final p in stmt.projections) {
      if (p.expr is FunctionCallExpr) return null;
    }

    final tableName = stmt.tableName.toLowerCase();
    final schema = db.catalog.getTableSchema(tableName);
    if (schema == null || schema.isColumnar) return null;

    final cond = stmt.whereCondition;
    if (cond is! BinaryExpr || cond.operator != '=') return null;

    VariableExpr? varExpr;
    Expression? valExpr;
    if (cond.left is VariableExpr) {
      varExpr = cond.left as VariableExpr;
      valExpr = cond.right;
    } else if (cond.right is VariableExpr) {
      varExpr = cond.right as VariableExpr;
      valExpr = cond.left;
    } else {
      return null;
    }

    if (varExpr.path.length > 2) return null;
    if (varExpr.path.length == 2 && varExpr.path.first.toLowerCase() != tableName) {
      return null;
    }
    final colName = varExpr.path.last.toLowerCase();
    final cIdx = schema.columnNamesLower.indexOf(colName);
    if (cIdx == -1) return null;

    final idx = db.catalog.getIndexForColumn(tableName, colName);
    if (idx == null) return null;

    int? placeholderIdx;
    double? literalVal;
    String? literalText;
    if (valExpr is PlaceholderExpr) {
      placeholderIdx = valExpr.index ?? 0;
    } else if (valExpr is LiteralExpr) {
      final v = valExpr.value;
      if (v is num) {
        literalVal = v.toDouble();
      } else if (v is String) {
        literalVal = BTreeIndex.stringToKey(v);
        literalText = v;
      } else {
        return null;
      }
    } else {
      return null;
    }

    final projectedIndices = <int>[];
    final colNames = <String>[];

    if (stmt.projections.length == 1 &&
        stmt.projections[0].expr is VariableExpr &&
        (stmt.projections[0].expr as VariableExpr).path.length == 1 &&
        (stmt.projections[0].expr as VariableExpr).path.first == '*') {
      for (int i = 0; i < schema.columnNames.length; i++) {
        projectedIndices.add(i);
        colNames.add(schema.columnNames[i]);
      }
    } else {
      for (final p in stmt.projections) {
        if (p.expr is VariableExpr) {
          final vPath = (p.expr as VariableExpr).path;
          final pCol = vPath.last.toLowerCase();
          final pIdx = schema.columnNamesLower.indexOf(pCol);
          if (pIdx == -1) return null;
          projectedIndices.add(pIdx);
          colNames.add(p.alias ?? schema.columnNames[pIdx]);
        } else {
          return null;
        }
      }
    }

    final rowTable = _interpreter._rowTableCache.putIfAbsent(
      tableName,
      () => RowTableFile(
        cache: db.cache,
        tableName: schema.name,
        dbDirectory: db.directory,
      ),
    );

    final btree = db.getOrInitIndexSync(idx.name.toLowerCase());
    final isPk = cIdx < schema.columnPrimaryKey.length && schema.columnPrimaryKey[cIdx];
    bool isAllCols = projectedIndices.length == schema.columnNames.length;
    if (isAllCols) {
      for (int i = 0; i < projectedIndices.length; i++) {
        if (projectedIndices[i] != i) {
          isAllCols = false;
          break;
        }
      }
    }
    final hasDefaults = schema.columnDefaultValues.any((d) => d != null);

    final rowPager = db.cache.getOrCreatePager(rowTable.filePath);

    final colType = schema.columnTypes[cIdx];
    final isTextKey = colType == DataType.text ||
        colType == DataType.uuid ||
        colType == DataType.datetime ||
        colType == DataType.json ||
        literalText != null;

    return _FastPointLookupPlan(
      schema: schema,
      rowTable: rowTable,
      rowPager: rowPager,
      btree: btree,
      colIndex: cIdx,
      placeholderParamIndex: placeholderIdx,
      literalKey: literalVal,
      literalText: literalText,
      projectedColIndices: projectedIndices,
      columnNames: colNames,
      isPrimaryKey: isPk,
      isAllColumns: isAllCols,
      hasDefaults: hasDefaults,
      isTextKey: isTextKey,
    );
  }

  QueryResult _executePointLookup(List<dynamic> params) {
    final plan = _pointPlan!;
    double? dKey = plan.literalKey;
    String? expectedText = plan.literalText;
    if (plan.placeholderParamIndex != null) {
      final pIdx = plan.placeholderParamIndex!;
      if (pIdx >= params.length) {
        return _pointResultEmpty ?? QueryResult(columns: plan.columnNames, rows: [], message: '0 rows selected.');
      }
      final pVal = params[pIdx];
      if (pVal is DbInt) {
        dKey = pVal.value.toDouble();
      } else if (pVal is int) {
        dKey = pVal.toDouble();
      } else if (pVal is DbDouble) {
        dKey = pVal.value;
      } else if (pVal is double) {
        dKey = pVal;
      } else if (pVal is num) {
        dKey = pVal.toDouble();
      } else if (pVal is DbText) {
        expectedText = pVal.value;
        dKey = BTreeIndex.stringToKey(expectedText);
      } else if (pVal is String) {
        expectedText = pVal;
        dKey = BTreeIndex.stringToKey(expectedText);
      } else {
        dKey = pVal.hashCode.toDouble();
        expectedText = pVal.toString();
      }
    }

    if (dKey == null) {
      return _pointResultEmpty ?? QueryResult(columns: plan.columnNames, rows: [], message: '0 rows selected.');
    }

    final Object cacheKey = (plan.isTextKey && expectedText != null) ? expectedText : dKey;
    bool verifyTextMatch(ByteData bd, int rowStart, int rowLen) {
      if (expectedText == null && !plan.isTextKey) return true;
      if (expectedText == null) return true;
      final cell = RecordSerializer.deserializeCellFromView(
        bd,
        rowStart,
        rowLen,
        plan.colIndex,
        plan.rowTable.toastManager,
      );
      if (cell is DbText) return cell.value == expectedText;
      if (cell is DbNull) return false;
      return cell.toString() == expectedText;
    }

    final currentTx = db.cache.currentMvccTx;
    final txManager = db.cache.mvccTxManager;
    final currentTxId = currentTx?.txId ?? 0;
    final activeTxIds = currentTx?.activeTxIds ?? const <int>{};

    if (plan.isPrimaryKey) {
      if (currentTxId == 0 && activeTxIds.isEmpty) {
        final cached = _hotRowCache[cacheKey];
        if (cached != null) {
          if (_pointResultHit != null) {
            _pointRowsContainer[0] = cached;
            return _pointResultHit!;
          }
          return QueryResult(columns: plan.columnNames, rows: [cached], message: '1 row selected.');
        }
      }
      final candidatePtrs = <int>[];
      if (plan.btree.keyColumns == 1 && expectedText == null) {
        final packed = plan.btree.searchKey1PackedSync(dKey);
        if (packed != -1) candidatePtrs.add(packed);
      } else {
        final ptrs = plan.btree.searchRangeSync([dKey], [dKey]);
        for (final ptr in ptrs) {
          candidatePtrs.add((ptr.pageId << 16) | ptr.slotId);
        }
        if (candidatePtrs.isEmpty) {
          final ptr = plan.btree.searchSync([dKey]);
          if (ptr != null) candidatePtrs.add((ptr.pageId << 16) | ptr.slotId);
        }
      }
      if (candidatePtrs.isEmpty) {
        return _pointResultEmpty ?? QueryResult(columns: plan.columnNames, rows: [], message: '0 rows selected.');
      }
      for (final packed in candidatePtrs) {
        final pageId = packed >> 16;
        final slotId = packed & 0xFFFF;

        final Page page = plan.rowPager.lastPage?.pageId == pageId
            ? plan.rowPager.lastPage!
            : (plan.rowPager.getCachedPage(pageId) ?? db.cache.pinPagerPageSync(plan.rowPager, pageId));
        plan.rowPager.lastPage = page;
        final data = page.byteData;
        final slotOffset = SlottedPageHelper.headerSize + slotId * 4;
        if (slotOffset + 4 <= page.data.length) {
          final recOffset = data.getUint16(slotOffset);
          final recLen = data.getUint16(slotOffset + 2);
          if (recLen >= 12 && recOffset + recLen <= page.data.length) {
            final xmax = data.getUint32(recOffset + 4);
            final bool isVis = (currentTxId == 0 && activeTxIds.isEmpty && xmax == 0 && !txManager.hasActiveTx && !txManager.hasAbortedTx) ||
                txManager.isVisible(data.getUint32(recOffset), xmax, currentTxId, activeTxIds);
            if (isVis) {
              final rowStart = recOffset + 12;
              final rowLen = recLen - 12;
              if (!verifyTextMatch(data, rowStart, rowLen)) {
                continue;
              }
              final List<DbValue> row;
              if (plan.isAllColumns && !plan.hasDefaults) {
                row = RecordSerializer.deserializeRowFromView(
                  data,
                  rowStart,
                  rowLen,
                  plan.schema.columnNames.length,
                  plan.rowTable.toastManager,
                );
              } else {
                row = List<DbValue>.generate(plan.projectedColIndices.length, (i) {
                  final cIdx = plan.projectedColIndices[i];
                  DbValue val = RecordSerializer.deserializeCellFromView(
                    data,
                    rowStart,
                    rowLen,
                    cIdx,
                    plan.rowTable.toastManager,
                  );
                  if (val is DbNull &&
                      cIdx < plan.schema.columnDefaultValues.length &&
                      plan.schema.columnDefaultValues[cIdx] != null) {
                    val = evaluateExpression(plan.schema.columnDefaultValues[cIdx]!, {});
                  }
                  return val;
                });
              }
              if (currentTxId == 0 && activeTxIds.isEmpty && _hotRowCache.length < 50000) {
                _hotRowCache[cacheKey] = row;
              }
              if (_pointResultHit != null) {
                _pointRowsContainer[0] = row;
                return _pointResultHit!;
              }
              return QueryResult(columns: plan.columnNames, rows: [row], message: '1 row selected.');
            }
          }
        }
      }
      return _pointResultEmpty ?? QueryResult(columns: plan.columnNames, rows: [], message: '0 rows selected.');
    } else {
      final ptrs = plan.btree.searchRangeSync([dKey], [dKey]);
      if (ptrs.isEmpty) {
        return QueryResult(columns: plan.columnNames, rows: [], message: '0 rows selected.');
      }
      final rows = <List<DbValue>>[];
      for (final ptr in ptrs) {
        final page = db.cache.pinPagerPageSync(plan.rowPager, ptr.pageId);
        try {
          final recBytes = SlottedPageHelper.getRecord(page, ptr.slotId);
          if (recBytes != null) {
            int rowStartOffset = 0;
            if (recBytes.length >= 12) {
              final bdRec = ByteData.sublistView(recBytes);
              final xmin = bdRec.getUint32(0);
              final xmax = bdRec.getUint32(4);
              if (!txManager.isVisible(xmin, xmax, currentTxId, activeTxIds)) {
                continue;
              }
              rowStartOffset = 12;
            }

            final Uint8List rowPayload = rowStartOffset == 0
                ? recBytes
                : Uint8List.view(
                    recBytes.buffer,
                    recBytes.offsetInBytes + rowStartOffset,
                    recBytes.length - rowStartOffset,
                  );
            final bd = ByteData.sublistView(rowPayload);
            final rowLength = rowPayload.length;
            if (!verifyTextMatch(bd, 0, rowLength)) {
              continue;
            }

            final List<DbValue> row;
            if (plan.isAllColumns && !plan.hasDefaults) {
              row = RecordSerializer.deserializeRow(
                rowPayload,
                plan.schema.columnNames.length,
                plan.rowTable.toastManager,
              );
            } else {
              row = List<DbValue>.generate(plan.projectedColIndices.length, (i) {
                final cIdx = plan.projectedColIndices[i];
                DbValue val = RecordSerializer.deserializeCellFromView(
                  bd,
                  0,
                  rowLength,
                  cIdx,
                  plan.rowTable.toastManager,
                );
                if (val is DbNull &&
                    cIdx < plan.schema.columnDefaultValues.length &&
                    plan.schema.columnDefaultValues[cIdx] != null) {
                  val = evaluateExpression(plan.schema.columnDefaultValues[cIdx]!, {});
                }
                return val;
              });
            }
            rows.add(row);
          }
        } finally {
          db.cache.unpinPage(page, isDirty: false);
        }
      }
      return QueryResult(columns: plan.columnNames, rows: rows, message: '${rows.length} rows selected.');
    }
  }

  void _auditPrepared(String kind, List<dynamic> params) {
    if (!db.config.enableAuditLogging) return;
    final isSelect = statement is SelectStmt;
    if (isSelect && !db.config.auditSelectQueries) return;
    db.auditLogger.logQuery(
      _interpreter.currentUser,
      '[$kind params=${params.length} redacted] ${statement.runtimeType}',
    );
  }

  Future<QueryResult> execute([List<dynamic> params = const []]) async {
    final sw = db.config.slowQueryThresholdMs > 0 ? (Stopwatch()..start()) : null;
    if (_pointPlan != null) {
      _auditPrepared('PREPARED_POINT', params);
      final res = _executePointLookup(params);
      if (sw != null) {
        sw.stop();
        if (sw.elapsedMilliseconds >= db.config.slowQueryThresholdMs) {
          db.config.onSlowQuery?.call('PREPARED_POINT ${statement.runtimeType}', sw.elapsed);
        }
      }
      return res;
    }
    _auditPrepared('PREPARED', params);
    final List<DbValue> dbParams = params is List<DbValue>
        ? params
        : params.map<DbValue>((p) => p is DbValue ? p : DbValue.parseLiteral(p)).toList();
    JitCompiler.currentParams = dbParams;
    try {
      var res = (statement is InsertStmt)
          ? _interpreter._executeInsert(statement as InsertStmt)
          : _interpreter._executeNodeSync(statement);
      if (res is Function) {
        res = await (res as dynamic)();
      }
      if (res is Future) {
        res = await res;
      }
      _interpreter._flushDelayedIndexUpdates();
      if (!_interpreter.db.cache.isTransactionActive) {
        _interpreter._flushActiveTablePages();
      }
      if (res is QueryResult) {
        return res;
      }
      return QueryResult(columns: [], rows: [], message: res.toString());
    } finally {
      JitCompiler.currentParams = null;
      if (sw != null) {
        sw.stop();
        if (sw.elapsedMilliseconds >= db.config.slowQueryThresholdMs) {
          db.config.onSlowQuery?.call('PREPARED ${statement.runtimeType}', sw.elapsed);
        }
      }
    }
  }

  QueryResult executeSync([List<dynamic> params = const []]) {
    final sw = db.config.slowQueryThresholdMs > 0 ? (Stopwatch()..start()) : null;
    if (_pointPlan != null) {
      _auditPrepared('PREPARED_POINT_SYNC', params);
      final res = _executePointLookup(params);
      if (sw != null) {
        sw.stop();
        if (sw.elapsedMilliseconds >= db.config.slowQueryThresholdMs) {
          db.config.onSlowQuery?.call('PREPARED_POINT_SYNC ${statement.runtimeType}', sw.elapsed);
        }
      }
      return res;
    }
    _auditPrepared('PREPARED_SYNC', params);
    final List<DbValue> dbParams = params is List<DbValue>
        ? params
        : params.map<DbValue>((p) => p is DbValue ? p : DbValue.parseLiteral(p)).toList();
    JitCompiler.currentParams = dbParams;
    try {
      final res = (statement is InsertStmt)
          ? _interpreter._executeInsert(statement as InsertStmt)
          : _interpreter._executeNodeSync(statement);
      if (res is Future) {
        throw Exception("Asynchronous operation encountered in executeSync.");
      }
      _interpreter._flushDelayedIndexUpdates();
      if (!_interpreter.db.cache.isTransactionActive) {
        _interpreter._flushActiveTablePages();
      }
      if (res is QueryResult) {
        return res;
      }
      return QueryResult(columns: [], rows: [], message: res.toString());
    } finally {
      JitCompiler.currentParams = null;
      if (sw != null) {
        sw.stop();
        if (sw.elapsedMilliseconds >= db.config.slowQueryThresholdMs) {
          db.config.onSlowQuery?.call('PREPARED_SYNC ${statement.runtimeType}', sw.elapsed);
        }
      }
    }
  }

  QueryResult executeBatchSync(List<List<DbValue>> batchParams) {
    db._assertWritable('executeBatchSync');
    if (statement is! InsertStmt) {
      throw Exception(
        "Batch execution is only supported for INSERT statements.",
      );
    }
    final insertStmt = statement as InsertStmt;
    final tableName = insertStmt.tableName.toLowerCase();
    if (db.config.enableAuditLogging) {
      db.auditLogger.logQuery(
        _interpreter.currentUser,
        '[PREPARED_BATCH table=$tableName rows=${batchParams.length} redacted]',
      );
    }
    final schema = db.catalog.getTableSchema(tableName);
    if (schema == null) {
      throw Exception("Table '$tableName' does not exist.");
    }

    // Check if we can use a fast path: all values are simple placeholders in order (e.g. ?, ?, ?)
    bool isSimplePlaceholders = true;
    for (int i = 0; i < insertStmt.values.length; i++) {
      final expr = insertStmt.values[i];
      if (expr is! PlaceholderExpr || expr.index != i) {
        isSimplePlaceholders = false;
        break;
      }
    }

    final currentTxId = db.cache.currentMvccTx?.txId ?? 0;

    // Evaluate row values for all parameter rows
    final List<List<DbValue>> rowsValues;
    if (isSimplePlaceholders) {
      if (batchParams.isNotEmpty) {
        final colTypes = schema.columnTypes;
        final numCols = colTypes.length;
        bool needsCoercion = false;
        final firstRow = batchParams[0];
        for (int i = 0; i < numCols && i < firstRow.length; i++) {
          if (firstRow[i] is! DbNull && firstRow[i].type != colTypes[i]) {
            needsCoercion = true;
            break;
          }
        }
        if (needsCoercion) {
          for (int r = 0; r < batchParams.length; r++) {
            final params = batchParams[r];
            for (int i = 0; i < numCols; i++) {
              final val = params[i];
              final expectedType = colTypes[i];
              if (val is! DbNull && val.type != expectedType) {
                if (expectedType == DataType.double && val is DbInt) {
                  params[i] = DbDouble(val.value.toDouble());
                } else if (expectedType == DataType.json && val is DbText) {
                  try {
                    params[i] = DbJson(json.decode(val.value));
                  } catch (_) {}
                } else if (expectedType == DataType.vector && val is DbText) {
                  final vec = _parseVectorFromString(val.value);
                  if (vec != null) params[i] = vec;
                }
              }
            }
          }
        }
      }
      rowsValues = batchParams;
    } else {
      rowsValues = <List<DbValue>>[];
      final valueJits = insertStmt.values
          .map((expr) => JitCompiler.compile(expr))
          .toList();
      for (int r = 0; r < batchParams.length; r++) {
        final params = batchParams[r];
        JitCompiler.currentParams = params;
        final rowValues = <DbValue>[];
        for (int i = 0; i < valueJits.length; i++) {
          final val = valueJits[i](_interpreter._env);
          final expectedType = schema.columnTypes[i];
          DbValue coercedVal = val;
          if (coercedVal is! DbNull && coercedVal.type != expectedType) {
            if (expectedType == DataType.double && coercedVal is DbInt) {
              coercedVal = DbDouble(coercedVal.value.toDouble());
            } else if (expectedType == DataType.json && coercedVal is DbText) {
              try {
                coercedVal = DbJson(json.decode(coercedVal.value));
              } catch (_) {}
            } else if (expectedType == DataType.vector &&
                coercedVal is DbText) {
              final vec = _parseVectorFromString(coercedVal.value);
              if (vec != null) coercedVal = vec;
            }
          }
          rowValues.add(coercedVal);
        }
        rowsValues.add(rowValues);
      }
      JitCompiler.currentParams = null;
    }

    if (schema.isColumnar) {
      final colTable = _interpreter._colTableCache.putIfAbsent(
        tableName,
        () => ColumnTableFile(
          cache: db.cache,
          tableName: schema.name,
          dbDirectory: db.directory,
          schema: schema,
        ),
      );
      final startLogicalRow = colTable.insertBatchSync(rowsValues);
      final stats = db.catalog.getOrCreateStats(tableName);
      stats.rowCount += rowsValues.length;

      final tableIndexes = db.catalog.getIndexesForTable(tableName);
      for (final idx in tableIndexes) {
        final cIdx = schema.columnNamesLower.indexOf(idx.columnName.toLowerCase());
        if (cIdx == -1) continue;
        if (idx.usingMethod == 'hnsw') {
          final indexFile = '${db.directory}/${idx.name.toLowerCase()}.hnsw';
          final hnsw = _interpreter._hnswCache.putIfAbsent(indexFile, () {
            final h = HnswIndex(
              indexPath: indexFile,
              autoSave: false,
              encryptionKey: db.cache.encryptionKey,
              authKey: db.cache.authKey,
            );
            h.initSync();
            return h;
          });
          for (int r = 0; r < rowsValues.length; r++) {
            final val = rowsValues[r][cIdx];
            if (val is DbVector) {
              final rowIdx = startLogicalRow + r;
              hnsw.insertSync(val, rowIdx >> 16, rowIdx & 0xFFFF);
            }
          }
          _interpreter._dirtyHnswIndexes.add(indexFile);
        } else if (idx.usingMethod == 'ivf_flat' || idx.usingMethod == 'ivf') {
          final indexFile = '${db.directory}/${idx.name.toLowerCase()}.ivf_flat';
          final ivf = IvfFlatIndex(
            indexPath: indexFile,
            autoSave: false,
            encryptionKey: db.cache.encryptionKey,
            authKey: db.cache.authKey,
          );
          ivf.initSync();
          for (int r = 0; r < rowsValues.length; r++) {
            final val = rowsValues[r][cIdx];
            if (val is DbVector) {
              final rowIdx = startLogicalRow + r;
              ivf.insertSync(val, rowIdx >> 16, rowIdx & 0xFFFF);
            }
          }
          ivf.saveSync();
        }
      }
      db.notifyTableMutated(tableName);
      return QueryResult(
        columns: [],
        rows: [],
        message: "${rowsValues.length} rows inserted into columnar table '$tableName'.",
      );
    }

    final rowTable = _interpreter._rowTableCache.putIfAbsent(
      tableName,
      () => RowTableFile(
        cache: db.cache,
        tableName: schema.name,
        dbDirectory: db.directory,
      ),
    );

    // Queue index updates if needed
    final tableIndexes = db.catalog.getIndexesForTable(tableName);
    final needsPointers = tableIndexes.isNotEmpty;
    final outPageIds = needsPointers ? Int32List(rowsValues.length) : null;
    final outSlotIds = needsPointers ? Int32List(rowsValues.length) : null;

    // Insert all rows in batch
    final pointers = rowTable.insertBatchSync(
      rowsValues,
      xmin: currentTxId,
      generatePointers: needsPointers,
      outPageIds: outPageIds,
      outSlotIds: outSlotIds,
    );

    // Update stats
    final stats = db.catalog.getOrCreateStats(tableName);
    stats.rowCount += batchParams.length;

    if (needsPointers) {
      final pts = pointers;
      for (int idxPos = 0; idxPos < tableIndexes.length; idxPos++) {
        final idx = tableIndexes[idxPos];
        final indexName = _interpreter._indexFileNameCache.putIfAbsent(
          idx,
          () => idx.name.toLowerCase(),
        );
        final cols = idx.columnName.split(',');
        final cIndexes = <int>[];
        for (int c = 0; c < cols.length; c++) {
          final colClean = cols[c].trim().toLowerCase();
          cIndexes.add(schema.columnNamesLower.indexOf(colClean));
        }
        final btree = db.getOrInitIndexSync(indexName);
        final pIdx = (
          indexName: indexName,
          columnName: idx.columnName,
          colIndexes: cIndexes,
          btree: btree,
        );
        if (pIdx.colIndexes.length == 1 && rowsValues.length >= 100) {
          final cIdx = pIdx.colIndexes.first;
          final keysList = Float64List(rowsValues.length);
          int validCount = 0;
          bool isMonotonic = true;
          double prevKey = -double.infinity;

          for (int r = 0; r < rowsValues.length; r++) {
            final rawVal = rowsValues[r][cIdx];
            double? dKey;
            if (rawVal is DbInt) {
              dKey = rawVal.value.toDouble();
            } else if (rawVal is DbDouble) {
              dKey = rawVal.value;
            } else if (rawVal is DbText) {
              dKey = BTreeIndex.stringToKey(rawVal.value);
            }
            if (dKey != null) {
              if (dKey < prevKey) {
                isMonotonic = false;
              }
              prevKey = dKey;
              keysList[validCount++] = dKey;
            }
          }

          if (validCount == rowsValues.length) {
            if (isMonotonic) {
              btree.insertSortedBatchSync(keysList, outPageIds!, outSlotIds!, 1);
              continue;
            } else {
              double minK = keysList[0];
              double maxK = keysList[0];
              bool allInts = true;
              for (int i = 0; i < validCount; i++) {
                final k = keysList[i];
                if (k < minK) minK = k;
                if (k > maxK) maxK = k;
                if (k != k.floorToDouble()) {
                  allInts = false;
                  break;
                }
              }
              final span = (maxK - minK).toInt();
              if (allInts && span >= 0 && span <= 65536) {
                final minInt = minK.toInt();
                final counts = Int32List(span + 2);
                for (int i = 0; i < validCount; i++) {
                  counts[keysList[i].toInt() - minInt + 1]++;
                }
                for (int i = 1; i < counts.length; i++) {
                  counts[i] += counts[i - 1];
                }
                final sortedKeys = Float64List(validCount);
                final sortedPageIds = Int32List(validCount);
                final sortedSlotIds = Int32List(validCount);
                for (int i = 0; i < validCount; i++) {
                  final bin = keysList[i].toInt() - minInt;
                  final destIdx = counts[bin]++;
                  sortedKeys[destIdx] = keysList[i];
                  sortedPageIds[destIdx] = outPageIds![i];
                  sortedSlotIds[destIdx] = outSlotIds![i];
                }
                btree.insertSortedBatchSync(sortedKeys, sortedPageIds, sortedSlotIds, 1);
                continue;
              } else {
                final order = List<int>.generate(validCount, (i) => i);
                order.sort((a, b) => keysList[a].compareTo(keysList[b]));
                final sortedKeys = Float64List(validCount);
                final sortedPageIds = Int32List(validCount);
                final sortedSlotIds = Int32List(validCount);
                for (int i = 0; i < validCount; i++) {
                  final origIdx = order[i];
                  sortedKeys[i] = keysList[origIdx];
                  sortedPageIds[i] = outPageIds![origIdx];
                  sortedSlotIds[i] = outSlotIds![origIdx];
                }
                btree.insertSortedBatchSync(sortedKeys, sortedPageIds, sortedSlotIds, 1);
                continue;
              }
            }
          }
        }

        for (int r = 0; r < rowsValues.length; r++) {
          final rowValues = rowsValues[r];
          final pointerPageId = outPageIds != null ? outPageIds[r] : pts![r].pageId;
          final pointerSlotId = outSlotIds != null ? outSlotIds[r] : pts![r].slotId;
          final compositeKey = List<double>.filled(pIdx.colIndexes.length, 0.0);
          bool hasAllKeys = true;
          for (int i = 0; i < pIdx.colIndexes.length; i++) {
            final cIdx = pIdx.colIndexes[i];
            if (cIdx == -1) {
              hasAllKeys = false;
              break;
            }
            final keyVal = rowValues[cIdx];
            double? dKey;
            if (keyVal is DbInt) {
              dKey = keyVal.value.toDouble();
            } else if (keyVal is DbDouble) {
              dKey = keyVal.value;
            } else if (keyVal is DbText) {
              dKey = BTreeIndex.stringToKey(keyVal.value);
            }
            if (dKey == null) {
              hasAllKeys = false;
              break;
            }
            compositeKey[i] = dKey;
          }
          if (hasAllKeys) {
            _interpreter._delayedIndexUpdates.add(
              _IndexUpdate(
                indexName: pIdx.indexName,
                tableName: tableName,
                columnName: pIdx.columnName.toLowerCase(),
                key: compositeKey,
                pageId: pointerPageId,
                slotId: pointerSlotId,
              ),
            );
          }
        }
      }
    }

    _interpreter._flushDelayedIndexUpdates();

    return QueryResult(
      columns: [],
      rows: [],
      message: "${batchParams.length} rows inserted in batch successfully.",
    );
  }
}

/// High-performance SQL and PL/SQL script executor for UltSQL.
class Interpreter {
  static const int _maxAstCacheSize = 2000;
  static final Map<String, List<ASTNode>> _astCache = {};
  static final RegExp _fastDeleteRegex = RegExp(
    r'^delete\s+from\s+([a-zA-Z0-9_]+)\s+where\s+([a-zA-Z0-9_]+)\s*=\s*([0-9]+)$',
  );
  static final RegExp _fastUpdateRegex = RegExp(
    r"^update\s+([a-zA-Z0-9_]+)\s+set\s+([a-zA-Z0-9_]+)\s*=\s*'([^']*)'\s+where\s+([a-zA-Z0-9_]+)\s*=\s*([0-9]+)$",
    caseSensitive: false,
  );
  static final RegExp _fastCreateIndexRegex = RegExp(
    r'^create\s+index\s+([a-zA-Z0-9_]+)\s+on\s+([a-zA-Z0-9_]+)\s*\(([a-zA-Z0-9_,\s]+)\)$',
  );

  Database db;
  String currentUser = 'admin';

  // Local environment for PL/SQL variables
  final Map<String, DbValue> _env = {};
  Map<String, DbValue> get env => _env;

  // Console print log (DBMS_OUTPUT)
  final List<String> dbmsOutputLog = [];

  final List<_IndexUpdate> _delayedIndexUpdates = [];

  // Performance caches
  final Map<Expression, JitClosure> _jitCache = {};
  final Map<String, RowTableFile> _rowTableCache = {};
  final Map<String, ColumnTableFile> _colTableCache = {};
  final Map<String, bool> _indexExistsCache = {};
  final Map<IndexSchema, int> _indexColIdxCache = {};
  final Map<IndexSchema, List<int>> _indexColIndicesCache = {};
  final Map<IndexSchema, String> _indexFileNameCache = {};
  final Map<String, HnswIndex> _hnswCache = {};
  final Set<String> _dirtyHnswIndexes = {};

  final Map<InsertStmt, TableSchema> _insertSchemaCache = {};
  final Map<InsertStmt, List<JitClosure>> _insertClosuresCache = {};
  final Map<InsertStmt, List<int>?> _insertPlaceholderIndicesCache = {};
  List<DbValue>? _reusedInsertRowValues;
  final Map<String, bool> _referencingTablesCache = {};
  final Map<String, DbValue> _rowContextCache = {};
  final Map<String, Map<String, int>> _schemaKeyToIndexCache = {};
  final Map<String, _CursorState> _cursorMap = {};

  static Int64List _sharedIntKeys = Int64List(32768);
  static Int32List _sharedPageIds = Int32List(32768);
  static Int32List _sharedSlotIds = Int32List(32768);
  static Float64List _sharedOutKeys = Float64List(32768);
  static Int32List _sharedOutPages = Int32List(32768);
  static Int32List _sharedOutSlots = Int32List(32768);
  static Int32List _sharedCounts = Int32List(65538);
  static Uint8List _sharedCountReadBuffer = Uint8List(256 * 4096);
  static ByteData _sharedCountReadByteData = ByteData.sublistView(_sharedCountReadBuffer);

  bool _isTableReferencedByAnyForeignKey(String parentTableName) {
    final parentLower = parentTableName.toLowerCase();
    return _referencingTablesCache.putIfAbsent(parentLower, () {
      for (final schema in db.catalog.getTablesInternal().values) {
        for (final refTable in schema.columnReferencesTable) {
          if (refTable != null && refTable.toLowerCase() == parentLower) {
            return true;
          }
        }
      }
      return false;
    });
  }

  bool _areKeysEqual(List<double> a, List<double> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  late SessionTxContext _sessionContext;
  final Map<SelectStmt, PlanNode> _selectPlanCache = {};

  Interpreter(this.db, {String? initialUser}) {
    currentUser = initialUser ??
        ((db.requireAuth || db.catalog.hasAnyUsers()) ? 'public' : 'admin');
    _sessionContext = db.cache.createSessionContext();
    db.onTableMutated((_) {
      _selectPlanCache.clear();
    });
  }

  /// Synchronous SQL script execution for native C FFI callers.
  QueryResult executeScriptSync(String sqlScript) {
    db.cache.activeDirectContext = _sessionContext;
    final stopwatch = Stopwatch()..start();
    dbmsOutputLog.clear();
    _env.clear();
    bool catalogModified = false;
    bool hadMutations = false;
    QueryResult? lastResult;
    final messages = <String>[];
    try {
      List<ASTNode> statements;
      if (_astCache.containsKey(sqlScript)) {
        statements = _astCache[sqlScript]!;
      } else {
        final lexer = Lexer(sqlScript);
        final tokens = lexer.tokenize();
        final errors = tokens.where((t) => t.type == TokenType.invalid).toList();
        if (errors.isNotEmpty) {
          throw Exception(
            "Lexer error: ${errors.first.lexeme} at Line ${errors.first.line}:${errors.first.column}",
          );
        }
        final parser = Parser(tokens);
        statements = parser.parseScript();
      }
      if (statements.isEmpty) {
        throw Exception("No SQL statements found to execute.");
      }
      for (final stmt in statements) {
        if (stmt is CreateTableStmt ||
            stmt is CreateRelationshipStmt ||
            stmt is CreateIndexStmt ||
            stmt is CreatePolicyStmt ||
            stmt is CreateProcedureStmt ||
            stmt is CreateFunctionStmt ||
            stmt is AlterTableStmt ||
            stmt is CreateUserStmt ||
            stmt is AlterUserStmt ||
            stmt is DropUserStmt) {
          catalogModified = true;
        }
        if (stmt is InsertStmt ||
            stmt is UpdateStmt ||
            stmt is DeleteStmt ||
            stmt is TruncateTableStmt) {
          hadMutations = true;
        }
        final res = _executeNodeSync(stmt);
        if (res is Future) {
          throw UnsupportedError(
            'Async statement is not supported in executeScriptSync.',
          );
        }
        if (res is QueryResult) {
          lastResult = res;
          if (res.message.isNotEmpty) messages.add(res.message);
        }
      }
      if (hadMutations) {
        _flushDelayedIndexUpdates();
        _flushActiveTablePages();
      }
      if (catalogModified) {
        if (db.directory != ':memory:' && !identical(0, 0.0)) {
          db.catalog.save();
        }
        _referencingTablesCache.clear();
        _insertSchemaCache.clear();
        _insertClosuresCache.clear();
        _jitCache.clear();
        _schemaKeyToIndexCache.clear();
        db.planner.invalidateCaches();
      }
      if (hadMutations && !db.cache.isTransactionActive && !db.cache.useWal) {
        db.cache.flushAllSync();
      }
      stopwatch.stop();
      final combinedMessage = messages.join('\n');
      return QueryResult(
        columns: lastResult?.columns ?? [],
        rows: lastResult?.rows ?? [],
        message: combinedMessage.isEmpty
            ? 'Statement executed successfully.'
            : combinedMessage,
        executionTime: stopwatch.elapsed,
        dbmsOutputLog: List<String>.from(dbmsOutputLog),
      );
    } catch (_) {
      stopwatch.stop();
      _delayedIndexUpdates.clear();
      _flushActiveTablePages();
      db.cache.rollbackTransactionSync(db.catalog);
      rethrow;
    }
  }

  FlightRecorderReport? lastTelemetryReport;

  Future<QueryResult> executeScript(String sqlScript) async {
    db.cache.activeDirectContext = _sessionContext;
    final recordTelemetry = FlightRecorder.isActive;
    final stopwatch = Stopwatch()..start();
      dbmsOutputLog.clear();
      _env.clear();

      bool catalogModified = false;

      final trimmedSql = sqlScript.trim();
      final lowerSqlTrimmed = trimmedSql.toLowerCase();
      if (lowerSqlTrimmed.startsWith('copy ') && lowerSqlTrimmed.contains(' from ')) {
        return await _executeCopyFrom(trimmedSql);
      }
      if (lowerSqlTrimmed.startsWith('drop table ')) {
        final clean = lowerSqlTrimmed.endsWith(';')
            ? lowerSqlTrimmed.substring(0, lowerSqlTrimmed.length - 1).trim()
            : lowerSqlTrimmed;
        var rest = clean.substring(11).trim();
        final ifExists = rest.startsWith('if exists ');
        if (ifExists) {
          rest = rest.substring(10).trim();
        }
        if (!rest.contains(' ') && rest.isNotEmpty) {
          db._assertWritable('DROP TABLE');
          final res = _executeDropTable(DropTableStmt(rest, ifExists: ifExists));
          stopwatch.stop();
          if (db.config.enableAuditLogging) {
            db.auditLogger.logQuery(currentUser, sqlScript);
          }
          return QueryResult(
            columns: res.columns,
            rows: res.rows,
            message: res.message,
            executionTime: stopwatch.elapsed,
          );
        }
      }

      if (lowerSqlTrimmed.startsWith('delete from ') && !lowerSqlTrimmed.contains(';.*')) {
        final clean = lowerSqlTrimmed.endsWith(';')
            ? lowerSqlTrimmed.substring(0, lowerSqlTrimmed.length - 1).trim()
            : lowerSqlTrimmed;
        final m = _fastDeleteRegex.firstMatch(clean);
        if (m != null) {
          db._assertWritable('DELETE');
          final tName = m.group(1)!;
          final cName = m.group(2)!;
          final val = int.parse(m.group(3)!);
          final stmt = DeleteStmt(tName, BinaryExpr('=', VariableExpr([cName]), LiteralExpr(val)));
          final res = _executeDelete(stmt);
          stopwatch.stop();
          _flushDelayedIndexUpdates();
          _flushActiveTablePages();
          if (db.config.enableAuditLogging) {
            db.auditLogger.logQuery(currentUser, sqlScript);
          }
          return QueryResult(
            columns: res.columns,
            rows: res.rows,
            message: res.message,
            executionTime: stopwatch.elapsed,
          );
        }
      }

      if (lowerSqlTrimmed.startsWith('update ') && lowerSqlTrimmed.contains(' set ') && lowerSqlTrimmed.contains(' where ')) {
        final clean = trimmedSql.endsWith(';')
            ? trimmedSql.substring(0, trimmedSql.length - 1).trim()
            : trimmedSql;
        final m = _fastUpdateRegex.firstMatch(clean);
        if (m != null) {
          db._assertWritable('UPDATE');
          final tName = m.group(1)!;
          final setCol = m.group(2)!;
          final setVal = m.group(3)!;
          final whereCol = m.group(4)!;
          final whereVal = int.parse(m.group(5)!);
          final stmt = UpdateStmt(
            tName,
            setCol,
            LiteralExpr(setVal),
            BinaryExpr('=', VariableExpr([whereCol]), LiteralExpr(whereVal)),
          );
          final res = _executeUpdate(stmt);
          stopwatch.stop();
          _flushDelayedIndexUpdates();
          _flushActiveTablePages();
          if (db.config.enableAuditLogging) {
            db.auditLogger.logQuery(currentUser, sqlScript);
          }
          return QueryResult(
            columns: res.columns,
            rows: res.rows,
            message: res.message,
            executionTime: stopwatch.elapsed,
          );
        }
      }

      if (lowerSqlTrimmed.startsWith('create index ') && !lowerSqlTrimmed.contains(' using ')) {
        final clean = lowerSqlTrimmed.endsWith(';')
            ? lowerSqlTrimmed.substring(0, lowerSqlTrimmed.length - 1).trim()
            : lowerSqlTrimmed;
        final m = _fastCreateIndexRegex.firstMatch(clean);
        if (m != null) {
          db._assertWritable('CREATE INDEX');
          final idxName = m.group(1)!;
          final tName = m.group(2)!;
          final cName = m.group(3)!.replaceAll(' ', '');
          final stmt = CreateIndexStmt(idxName, tName, cName);
          final res = _executeCreateIndex(stmt);
          stopwatch.stop();
          if (db.config.enableAuditLogging) {
            db.auditLogger.logQuery(currentUser, sqlScript);
          }
          return QueryResult(
            columns: res.columns,
            rows: res.rows,
            message: res.message,
            executionTime: stopwatch.elapsed,
          );
        }
      }


      if (db.config.enableAuditLogging &&
          ((db.config.auditSelectQueries && lowerSqlTrimmed.startsWith('select')) ||
          lowerSqlTrimmed.contains('insert') ||
          lowerSqlTrimmed.contains('update') ||
          lowerSqlTrimmed.contains('delete') ||
          lowerSqlTrimmed.contains('create') ||
          lowerSqlTrimmed.contains('alter') ||
          lowerSqlTrimmed.contains('drop'))) {
        db.auditLogger.logQuery(currentUser, sqlScript);
      }

      try {
        List<ASTNode> statements;
        if (_astCache.containsKey(sqlScript)) {
          statements = _astCache[sqlScript]!;
        } else {
          final lexer = Lexer(sqlScript);
          final tokens = lexer.tokenize();

          final errors = tokens
              .where((t) => t.type == TokenType.invalid)
              .toList();
          if (errors.isNotEmpty) {
            throw Exception(
              "Lexer error: ${errors.first.lexeme} at Line ${errors.first.line}:${errors.first.column}",
            );
          }

          final parser = Parser(tokens);
          statements = parser.parseScript();

          if (!sqlScript.toLowerCase().contains('set engine_option')) {
            if (_astCache.length >= _maxAstCacheSize) {
              _astCache.remove(_astCache.keys.first);
            }
            _astCache[sqlScript] = statements;
          }
        }

        if (statements.isEmpty) {
          throw Exception("No SQL statements found to execute.");
        }

        QueryResult? lastResult;
        final messages = <String>[];
        bool hadMutations = false;

        for (final stmt in statements) {
          try {
            if (stmt is CreateTableStmt ||
                stmt is CreateRelationshipStmt ||
                stmt is CreateIndexStmt ||
                stmt is CreatePolicyStmt ||
                stmt is CreateProcedureStmt ||
                stmt is CreateFunctionStmt ||
                stmt is AlterTableStmt) {
              catalogModified = true;
            }
            if (stmt is InsertStmt ||
                stmt is UpdateStmt ||
                stmt is DeleteStmt ||
                stmt is TruncateTableStmt) {
              hadMutations = true;
            }
            var res = _executeNodeSync(stmt);
            if (res is Function) {
              res = await (res as dynamic)();
            }
            if (res is Future) {
              res = await res;
            }
            if (res is QueryResult) {
              lastResult = res;
              if (res.message.isNotEmpty) {
                messages.add(res.message);
              }
            }
          } catch (e) {
            _delayedIndexUpdates.clear();
            if (hadMutations) _flushActiveTablePages();
            db.cache.rollbackTransactionSync(db.catalog);
            rethrow;
          }
        }

        if (hadMutations) {
          _flushDelayedIndexUpdates();
          _flushActiveTablePages();
        }

        if (catalogModified) {
          if (db.directory != ':memory:' && !identical(0, 0.0)) {
            db.catalog.save();
          }
          _referencingTablesCache.clear();
          _insertSchemaCache.clear();
          _insertClosuresCache.clear();
          _jitCache.clear();
          _schemaKeyToIndexCache.clear();
          db.planner.invalidateCaches();
        }

        if (hadMutations && !db.cache.isTransactionActive && !db.cache.useWal) {
          db.cache.flushAllSync();
        }

        stopwatch.stop();
        if (db.config.slowQueryThresholdMs > 0 &&
            stopwatch.elapsedMilliseconds >= db.config.slowQueryThresholdMs) {
          db.config.onSlowQuery?.call(sqlScript, stopwatch.elapsed);
        }
        if (recordTelemetry) {
          lastTelemetryReport = FlightRecorder.stop(
            rowsReturned: lastResult?.rows.length ?? 0,
          );
        }

        final combinedMessage = messages.join('\n');

        if (lastResult != null) {
          return QueryResult(
            columns: lastResult.columns,
            rows: lastResult.rows,
            message: combinedMessage.isEmpty
                ? 'Script executed successfully.'
                : combinedMessage,
            executionTime: stopwatch.elapsed,
            dbmsOutputLog: List<String>.from(dbmsOutputLog),
          );
        }

        return QueryResult(
          columns: [],
          rows: [],
          message: combinedMessage.isEmpty
              ? 'Statement executed successfully.'
              : combinedMessage,
          executionTime: stopwatch.elapsed,
          dbmsOutputLog: List<String>.from(dbmsOutputLog),
        );
      } catch (e) {
        stopwatch.stop();
        _delayedIndexUpdates.clear();
        _flushActiveTablePages();
        db.cache.rollbackTransactionSync(db.catalog);
        rethrow;
      }
  }

  Future<QueryResult> _executeCopyFrom(String sql) async {
    final match = RegExp(
      r"^copy\s+([a-zA-Z0-9_]+)\s+from\s+'([^']+)'(?:\s+with\s*\(([^)]+)\))?;?$",
      caseSensitive: false,
    ).firstMatch(sql.trim());

    if (match == null) {
      throw Exception("Syntax error in COPY statement: '$sql'");
    }

    final tableName = match.group(1)!;
    final filePath = match.group(2)!;
    final withClause = match.group(3) ?? '';

    bool isParquet = filePath.toLowerCase().endsWith('.parquet');
    bool hasHeader = true;
    String delimiter = ',';

    if (withClause.isNotEmpty) {
      final options = withClause.split(',');
      for (final opt in options) {
        final pair = opt.trim().split(RegExp(r'\s+'));
        final key = pair[0].toUpperCase();
        if (key == 'FORMAT' && pair.length > 1) {
          final fmt = pair[1].toUpperCase();
          if (fmt == 'PARQUET') isParquet = true;
          if (fmt == 'CSV') isParquet = false;
        } else if (key == 'HEADER') {
          if (pair.length > 1) {
            hasHeader = pair[1].toLowerCase() != 'false';
          } else {
            hasHeader = true;
          }
        } else if (key == 'DELIMITER' && pair.length > 1) {
          delimiter = pair[1].replaceAll("'", '').replaceAll('"', '');
        }
      }
    }

    int count;
    if (isParquet) {
      count = await StreamingParquetImporter.importFile(db, filePath, tableName);
    } else {
      count = await StreamingCsvImporter.importFile(
        db,
        filePath,
        tableName,
        hasHeader: hasHeader,
        delimiter: delimiter,
      );
    }

    return QueryResult(
      columns: [],
      rows: [],
      message: "COPY: $count rows successfully imported into table '$tableName'.",
    );
  }

  dynamic executeNodeSync(ASTNode node) => _executeNodeSync(node);

  dynamic _executeNodeSync(ASTNode node) {
    JitCompiler.activeInterpreter = this;
    if (db.readOnly &&
        (node is CreateTableStmt ||
            node is CreateForeignTableStmt ||
            node is CreateViewStmt ||
            node is DropViewStmt ||
            node is RefreshMaterializedViewStmt ||
            node is AlterTableStmt ||
            node is CreateIndexStmt ||
            node is InsertStmt ||
            node is DeleteStmt ||
            node is UpdateStmt ||
            node is DropTableStmt ||
            node is DropIndexStmt ||
            node is TruncateTableStmt ||
            node is CreateProcedureStmt ||
            node is CreateFunctionStmt ||
            node is CreateTriggerStmt ||
            node is CreateRelationshipStmt ||
            node is CreatePolicyStmt ||
            node is CreateMacroStmt ||
            node is GrantStmt ||
            node is RevokeStmt ||
            node is CreateUserStmt ||
            node is AlterUserStmt ||
            node is DropUserStmt ||
            node is VacuumStmt ||
            node is GenerateStmt ||
            node is CreateDatabaseStmt)) {
      throw DatabaseReadOnlyException(
        'Cannot execute ${node.runtimeType}: database is opened in read-only mode.',
      );
    }
    if (node is CreateViewStmt) {
      return _executeCreateView(node);
    }
    if (node is DropViewStmt) {
      return _executeDropView(node);
    }
    if (node is RefreshMaterializedViewStmt) {
      return _executeRefreshMaterializedView(node);
    }
    if (node is ReturnStmt) {
      final valFn = _jitCache.putIfAbsent(
        node.expr,
        () => JitCompiler.compile(node.expr),
      );
      final val = valFn(_env);
      throw ReturnException(val);
    }
    if (node is CreateMacroStmt) {
      db.registerMacro(node);
      return QueryResult(
        columns: [],
        rows: [],
        message: "Macro '${node.name}' created successfully.",
      );
    }
    if (node is CreateStreamStmt) {
      db.createStream(node.streamName);
      return QueryResult(
        columns: [],
        rows: [],
        message: "Event stream '${node.streamName}' created successfully.",
      );
    }
    if (node is EmitStreamStmt) {
      final evaluatedValues = node.values.map((e) {
        final valFn = _jitCache.putIfAbsent(e, () => JitCompiler.compile(e));
        return valFn(_env);
      }).toList();
      db.emitStream(node.streamName, evaluatedValues);
      return QueryResult(
        columns: [],
        rows: [],
        message: "Event emitted to stream '${node.streamName}' successfully.",
      );
    }
    if (node is CreateProcedureStmt) {
      return _executeCreateProcedure(node);
    }
    if (node is CreateFunctionStmt) {
      return _executeCreateFunction(node);
    }
    if (node is CallStmt) {
      return _executeCall(node);
    }
    if (node is ExplainStmt) {
      return _executeExplain(node);
    }
    if (node is AnalyzeStmt) {
      return _executeAnalyze(node);
    }
    if (node is CreateTableStmt) {
      return _executeCreateTable(node);
    }
    if (node is CreateForeignTableStmt) {
      return _executeCreateForeignTable(node);
    }
    if (node is AlterTableStmt) {
      return _executeAlterTable(node);
    }
    if (node is CreateIndexStmt) {
      return _executeCreateIndex(node);
    }
    if (node is ShowTablesStmt) {
      return _executeShowTables();
    }
    if (node is ShowIndexesStmt) {
      return _executeShowIndexes(node);
    }
    if (node is InsertStmt) {
      return _executeInsert(node);
    }
    if (node is DeleteStmt) {
      return _executeDelete(node);
    }
    if (node is UpdateStmt) {
      return _executeUpdate(node);
    }
    if (node is SelectStmt) {
      return _executeSelect(node);
    }
    if (node is UnionStmt ||
        node is IntersectStmt ||
        node is ExceptStmt ||
        node is CteSelectStmt) {
      return _executeUnionOrSetOperation(node as Stmt);
    }
    if (node is PlSqlBlock) {
      return _executePlSqlBlockSync(node);
    }
    if (node is AssignStmt) {
      return _executeAssign(node);
    }
    if (node is IfStmt) {
      return _executeIfSync(node);
    }
    if (node is WhileStmt) {
      return _executeWhileSync(node);
    }
    if (node is ForLoopStmt) {
      return _executeForSync(node);
    }
    if (node is DescribeTableStmt) {
      return _executeDescribeTable(node);
    }
    if (node is ShowColumnsStmt) {
      return _executeShowColumns(node);
    }
    if (node is ShowSchemasStmt) {
      return _executeShowSchemas();
    }
    if (node is PragmaTableInfoStmt) {
      return _executePragmaTableInfo(node);
    }
    if (node is TruncateTableStmt) {
      return _executeTruncateTable(node);
    }
    if (node is DropTableStmt) {
      return _executeDropTable(node);
    }
    if (node is DropIndexStmt) {
      return _executeDropIndex(node);
    }
    if (node is DbmsOutputStmt) {
      return _executeDbmsOutput(node);
    }
    if (node is NullStmt) {
      return QueryResult(
        columns: [],
        rows: [],
        message: 'PL/SQL NULL statement executed successfully.',
      );
    }
    if (node is BeginTxStmt) {
      if (!db.cache.isTransactionActive) {
        db.cache.startTransaction(db.catalog);
      }
      return QueryResult(
        columns: [],
        rows: [],
        message: 'Transaction started.',
      );
    }
    if (node is CommitTxStmt) {
      _flushActiveTablePages();
      _flushDelayedIndexUpdates();
      db.cache.commitTransaction();
      return QueryResult(
        columns: [],
        rows: [],
        message: 'Transaction committed.',
      );
    }
    if (node is RollbackTxStmt) {
      _delayedIndexUpdates.clear();
      _resetActiveTablePages();
      db.cache.rollbackTransactionSync(db.catalog);
      _rowTableCache.clear();
      return QueryResult(
        columns: [],
        rows: [],
        message: 'Transaction rolled back.',
      );
    }
    if (node is SavepointStmt) {
      _flushActiveTablePages();
      db.cache.createSavepoint(node.name, db.catalog);
      return QueryResult(
        columns: [],
        rows: [],
        message: 'Savepoint ${node.name} created.',
      );
    }
    if (node is RollbackToSavepointStmt) {
      _delayedIndexUpdates.clear();
      _resetActiveTablePages();
      db.cache.rollbackToSavepoint(node.name, db.catalog);
      _rowTableCache.clear();
      return QueryResult(
        columns: [],
        rows: [],
        message: 'Rolled back to savepoint ${node.name}.',
      );
    }
    if (node is ReleaseSavepointStmt) {
      db.cache.releaseSavepoint(node.name);
      return QueryResult(
        columns: [],
        rows: [],
        message: 'Savepoint ${node.name} released.',
      );
    }
    if (node is CreateRelationshipStmt) {
      return _executeCreateRelationship(node);
    }
    if (node is CreatePolicyStmt) {
      return _executeCreatePolicy(node);
    }
    if (node is CreateTriggerStmt) {
      return _executeCreateTrigger(node);
    }
    if (node is OpenCursorStmt) {
      return _executeOpenCursor(node);
    }
    if (node is FetchCursorStmt) {
      return _executeFetchCursor(node);
    }
    if (node is CloseCursorStmt) {
      return _executeCloseCursor(node);
    }
    if (node is GenerateStmt) {
      return _executeGenerate();
    }
    if (node is CreateUserStmt) {
      if (!db.catalog.isUserAdmin(currentUser)) {
        db.auditLogger.logSecurityEvent(
          currentUser,
          "DENIED CREATE USER '${node.username}'",
        );
        throw Exception(
          "Permission denied: admin privilege required to execute CREATE USER.",
        );
      }
      db.catalog.createUser(node.username, node.password, isAdmin: node.isAdmin);
      db.auditLogger.logSecurityEvent(
        currentUser,
        "CREATE USER '${node.username}' (admin=${node.isAdmin})",
      );
      return QueryResult(
        columns: [],
        rows: [],
        message: "User '${node.username}' created.",
      );
    }
    if (node is AlterUserStmt) {
      if (!db.catalog.isUserAdmin(currentUser)) {
        db.auditLogger.logSecurityEvent(
          currentUser,
          "DENIED ALTER USER '${node.username}'",
        );
        throw Exception(
          "Permission denied: admin privilege required to execute ALTER USER.",
        );
      }
      db.catalog.alterUserPassword(
        node.username,
        node.password,
        isAdmin: node.isAdmin,
      );
      db.auditLogger.logSecurityEvent(
        currentUser,
        "ALTER USER '${node.username}'",
      );
      return QueryResult(
        columns: [],
        rows: [],
        message: "User '${node.username}' updated.",
      );
    }
    if (node is DropUserStmt) {
      if (!db.catalog.isUserAdmin(currentUser)) {
        db.auditLogger.logSecurityEvent(
          currentUser,
          "DENIED DROP USER '${node.username}'",
        );
        throw Exception(
          "Permission denied: admin privilege required to execute DROP USER.",
        );
      }
      final removed = db.catalog.dropUser(node.username);
      if (!removed && !node.ifExists) {
        throw Exception("User '${node.username}' does not exist.");
      }
      db.auditLogger.logSecurityEvent(
        currentUser,
        "DROP USER '${node.username}'",
      );
      return QueryResult(
        columns: [],
        rows: [],
        message: removed
            ? "User '${node.username}' dropped."
            : "User '${node.username}' did not exist.",
      );
    }
    if (node is GrantStmt) {
      if (!db.catalog.isUserAdmin(currentUser)) {
        db.auditLogger.logSecurityEvent(
          currentUser,
          "DENIED GRANT ${node.privilege} ON ${node.tableName} TO '${node.user}'",
        );
        throw Exception(
          "Permission denied: admin privilege required to execute GRANT.",
        );
      }
      db.catalog.grantPrivilege(node.user, node.tableName, node.privilege);
      db.auditLogger.logSecurityEvent(
        currentUser,
        "GRANT ${node.privilege} ON ${node.tableName} TO '${node.user}'",
      );
      return QueryResult(columns: [], rows: [], message: 'Grant succeeded.');
    }
    if (node is RevokeStmt) {
      if (!db.catalog.isUserAdmin(currentUser)) {
        db.auditLogger.logSecurityEvent(
          currentUser,
          "DENIED REVOKE ${node.privilege} ON ${node.tableName} FROM '${node.user}'",
        );
        throw Exception(
          "Permission denied: admin privilege required to execute REVOKE.",
        );
      }
      db.catalog.revokePrivilege(node.user, node.tableName, node.privilege);
      db.auditLogger.logSecurityEvent(
        currentUser,
        "REVOKE ${node.privilege} ON ${node.tableName} FROM '${node.user}'",
      );
      return QueryResult(columns: [], rows: [], message: 'Revoke succeeded.');
    }
    if (node is SetUserStmt) {
      final target = node.username.trim();
      final targetLower = target.toLowerCase();
      final callerIsAdmin = db.catalog.isUserAdmin(currentUser);
      final targetIsRegistered = db.catalog.hasUser(targetLower);
      final targetIsAdmin = db.catalog.isUserAdmin(targetLower);

      if (node.password != null) {
        if (!targetIsRegistered ||
            !db.catalog.verifyUserPassword(targetLower, node.password!)) {
          db.auditLogger.logSecurityEvent(
            currentUser,
            "DENIED SET USER '$target' (invalid credentials)",
          );
          throw Exception(
            "Permission denied: invalid credentials for user '$target'.",
          );
        }
      } else if (!callerIsAdmin || targetIsAdmin && targetLower != currentUser.toLowerCase()) {
        db.auditLogger.logSecurityEvent(
          currentUser,
          "DENIED SET USER '$target' (authentication required)",
        );
        throw Exception(
          "Permission denied: authentication required to switch to user '$target'.",
        );
      } else if (targetIsRegistered && !callerIsAdmin) {
        db.auditLogger.logSecurityEvent(
          currentUser,
          "DENIED SET USER '$target' (password required)",
        );
        throw Exception(
          "Permission denied: password required for user '$target'.",
        );
      }

      final prev = currentUser;
      currentUser = target;
      db.auditLogger.logSecurityEvent(prev, "SET USER '$currentUser'");
      return QueryResult(
        columns: [],
        rows: [],
        message: 'User changed to $currentUser.',
      );
    }
    if (node is SetEngineOptionStmt) {
      if (!db.catalog.isUserAdmin(currentUser)) {
        db.auditLogger.logSecurityEvent(
          currentUser,
          "DENIED SET ENGINE_OPTION '${node.optionName}'",
        );
        throw Exception(
          "Permission denied: admin privilege required to modify engine options.",
        );
      }
      final name = node.optionName
          .toLowerCase()
          .replaceAll("'", "")
          .replaceAll('"', '')
          .trim();
      if (name == 'enableblockcompression' || name == 'blockcompression')
        db.config.enableBlockCompression = node.optionValue;
      else if (name == 'enableautovacuum' || name == 'autovacuum')
        db.config.enableAutovacuum = node.optionValue;
      else if (name == 'enableauditlogging' || name == 'auditlogging')
        db.config.enableAuditLogging = node.optionValue;
      else if (name == 'enabledatamasking' || name == 'datamasking')
        db.config.enableDataMasking = node.optionValue;
      else if (name == 'enablecostbasedoptimizer' ||
          name == 'costbasedoptimizer' ||
          name == 'cbo')
        db.config.enableCostBasedOptimizer = node.optionValue;
      else if (name == 'enabletlsencryption' ||
          name == 'tlsencryption' ||
          name == 'tls')
        db.config.enableTlsEncryption = node.optionValue;
      else
        throw Exception('Unknown engine option: ${node.optionName}');
      db.auditLogger.logSecurityEvent(
        currentUser,
        "SET ENGINE_OPTION '$name' = ${node.optionValue ? 'ON' : 'OFF'}",
      );
      return QueryResult(
        columns: [],
        rows: [],
        message:
            'Engine option ${node.optionName} set to ${node.optionValue ? "ON" : "OFF"}.',
      );
    }
    if (node is CreateDatabaseStmt) {
      return _executeCreateDatabase(node);
    }
    if (node is UseDatabaseStmt) {
      return _executeUseDatabase(node);
    }
    if (node is VacuumStmt) {
      if (node.tableName.isNotEmpty) {
        VacuumManager(db).vacuumTable(node.tableName, full: node.full);
      } else {
        for (final t in db.catalog.tables.keys) {
          VacuumManager(db).vacuumTable(t, full: node.full);
        }
      }
      return QueryResult(
        columns: [],
        rows: [],
        message: 'VACUUM completed successfully.',
      );
    }
    throw Exception("Unsupported AST Node type: ${node.runtimeType}");
  }

  Future<QueryResult> _executeGenerate() async {
    // 1. Close active connections and wipe directory
    await db.close();

    if (db.directory != ':memory:' && !identical(0, 0.0)) {
      final dir = Directory(db.directory);
      if (dir.existsSync()) {
        for (final file in dir.listSync()) {
          try {
            file.deleteSync(recursive: true);
          } catch (_) {}
        }
      }
    }

    // 2. Re-initialize
    db.catalog.restoreBackupState({'tables': {}, 'relationships': {}});
    await db.init();

    // 3. Execute the generator script
    final script = '''
CREATE TABLE depts (id INT, name TEXT);
INSERT INTO depts VALUES (1, 'Engineering');
INSERT INTO depts VALUES (2, 'Marketing');

CREATE TABLE employees (id INT, name TEXT, dept_id INT);
INSERT INTO employees VALUES (101, 'Alice', 1);
INSERT INTO employees VALUES (102, 'Bob', 1);
INSERT INTO employees VALUES (103, 'Charlie', 2);

CREATE TABLE customers (id INT, info JSON);
INSERT INTO customers VALUES (1, '{"name": "Alice", "age": 28, "address": {"city": "New York"}}');
INSERT INTO customers VALUES (2, '{"name": "Bob", "age": 22, "address": {"city": "Boston"}}');
INSERT INTO customers VALUES (3, '{"name": "Charlie", "age": 35, "address": {"city": "Chicago"}}');

CREATE TABLE products (id INT, name TEXT, embedding VECTOR);
INSERT INTO products VALUES (1, 'Tech Running Shoes', '[0.1, 0.85, -0.2]');
INSERT INTO products VALUES (2, 'Quantum Physics Book', '[0.9, 0.1, 0.1]');
INSERT INTO products VALUES (3, 'Classic Cotton T-Shirt', '[0.15, 0.7, -0.1]');

CREATE RELATIONSHIP works_in FROM employees TO depts ON dept_id = id;

DECLARE
  counter INT := 0;
  total INT := 0;
BEGIN
  DBMS_OUTPUT.PUT_LINE('Generating sample data successfully.');
  WHILE counter < 10 LOOP
    counter := counter + 1;
    total := total + counter;
    IF counter % 2 = 0 THEN
      DBMS_OUTPUT.PUT_LINE('Counter ' || counter || ' is EVEN');
    ELSE
      DBMS_OUTPUT.PUT_LINE('Counter ' || counter || ' is ODD');
    END IF;
  END LOOP;
  DBMS_OUTPUT.PUT_LINE('PL/SQL Cumulative Total: ' || total);
END;
''';

    // Temporary clear output log so we don't mix previous prints
    final savedOutputs = List<String>.from(dbmsOutputLog);
    dbmsOutputLog.clear();

    final res = await executeScript(script);

    // Combine output message
    final buffer = StringBuffer();
    buffer.writeln('=== GENERATION SUCCESSFUL ===');
    buffer.writeln('1. Relational Tables created (depts, employees).');
    buffer.writeln('2. NoSQL Table created (customers with info JSON).');
    buffer.writeln('3. AI Vector Table created (products with embeddings).');
    buffer.writeln('4. Graph Relationship created (works_in).');
    buffer.writeln('5. PL/SQL logic executed.');
    if (dbmsOutputLog.isNotEmpty) {
      buffer.writeln('\nPL/SQL Output:');
      for (final line in dbmsOutputLog) {
        buffer.writeln('  $line');
      }
    }

    // Restore and append
    dbmsOutputLog.insertAll(0, savedOutputs);

    return QueryResult(
      columns: ['status'],
      rows: [
        [DbText('SUCCESS')],
      ],
      message: buffer.toString(),
      executionTime: res.executionTime,
    );
  }

  QueryResult _executeCreateProcedure(CreateProcedureStmt stmt) {
    final name = stmt.name.toLowerCase();
    if (db.catalog.hasProcedure(name)) {
      throw Exception("Procedure '$name' already exists.");
    }
    final schema = ProcedureSchema(name: stmt.name, sql: stmt.sql);
    db.catalog.addProcedure(schema);
    return QueryResult(
      columns: [],
      rows: [],
      message: "Procedure '${stmt.name}' created successfully.",
    );
  }

  QueryResult _executeCreateFunction(CreateFunctionStmt stmt) {
    final name = stmt.name.toLowerCase();
    if (db.catalog.hasFunction(name)) {
      throw Exception("Function '$name' already exists.");
    }
    final schema = FunctionSchema(name: stmt.name, sql: stmt.sql);
    db.catalog.addFunction(schema);
    return QueryResult(
      columns: [],
      rows: [],
      message: "Function '${stmt.name}' created successfully.",
    );
  }

  QueryResult _executeCall(CallStmt stmt) {
    final procSchema = db.catalog.getProcedure(stmt.name);
    if (procSchema == null) {
      throw Exception("Procedure '${stmt.name}' does not exist.");
    }

    final args = stmt.args.map((a) {
      final fn = _jitCache.putIfAbsent(a, () => JitCompiler.compile(a));
      return fn(_env);
    }).toList();

    final savedEnv = Map<String, DbValue>.from(_env);
    _env.clear();

    for (int i = 0; i < procSchema.params.length; i++) {
      final param = procSchema.params[i];
      final argVal = i < args.length ? args[i] : DbNull();
      _env[param.name] = argVal;
    }

    QueryResult? lastResult;
    try {
      for (final s in procSchema.body) {
        final res = _executeNodeSync(s);
        if (res is Future) {
          throw Exception(
            "Asynchronous operations are not supported inside procedures.",
          );
        }
        if (res is QueryResult) {
          lastResult = res;
        }
      }
    } on ReturnException catch (_) {
      // Early return from procedure
    } finally {
      _env.clear();
      _env.addAll(savedEnv);
    }

    return QueryResult(
      columns: lastResult?.columns ?? [],
      rows: lastResult?.rows ?? [],
      message: "Procedure '${stmt.name}' executed successfully.",
    );
  }

  QueryResult _executeCreateTable(CreateTableStmt stmt) {
    final tableName = stmt.tableName.toLowerCase();
    if (db.catalog.hasTable(tableName)) {
      if (stmt.ifNotExists) {
        return QueryResult(
          columns: [],
          rows: [],
          message: "Table '${stmt.tableName}' already exists.",
        );
      }
      throw Exception("Table '$tableName' already exists.");
    }

    if (stmt.partitionOf?.parentTableName != null && stmt.columns.isEmpty) {
      final parentSchema = db.catalog.getTableSchema(
        stmt.partitionOf!.parentTableName.toLowerCase(),
      );
      if (parentSchema != null) {
        for (int i = 0; i < parentSchema.columnNames.length; i++) {
          stmt.columns.add(
            ColumnDef(parentSchema.columnNames[i], parentSchema.columnTypes[i]),
          );
        }
      }
    }

    bool isColumnar = stmt.columns.any((c) => c.type == DataType.vector);

    final schema = TableSchema(
      name: stmt.tableName,
      columnNames: stmt.columns.map((c) => c.name).toList(),
      columnTypes: stmt.columns.map((c) => c.type).toList(),
      isColumnar: isColumnar,
      columnPrimaryKey: stmt.columns.map((c) => c.isPrimaryKey).toList(),
      columnUnique: stmt.columns.map((c) => c.isUnique).toList(),
      columnNotNull: stmt.columns.map((c) => c.isNotNull).toList(),
      columnReferencesTable: stmt.columns
          .map((c) => c.referencesTable)
          .toList(),
      columnReferencesColumn: stmt.columns
          .map((c) => c.referencesColumn)
          .toList(),
      columnOnDeleteCascade: stmt.columns
          .map((c) => c.onDeleteCascade)
          .toList(),
      columnDefaultValues: stmt.columns.map((c) => c.defaultValue).toList(),
      columnCheckExpressions: stmt.columns
          .map((c) => c.checkExpression)
          .toList(),
      columnMaskedWith: stmt.columns.map((c) => c.maskedWith).toList(),
      partitionByColumn: stmt.partitionBy?.columnName,
      partitionOfParent: stmt.partitionOf?.parentTableName,
      partitionFromValue: stmt.partitionOf?.fromValue,
      partitionToValue: stmt.partitionOf?.toValue,
    );

    if (schema.partitionOfParent != null) {
      final parentSchema = db.catalog.getTableSchema(
        schema.partitionOfParent!.toLowerCase(),
      );
      if (parentSchema == null) {
        throw Exception(
          "Parent table '${schema.partitionOfParent}' does not exist.",
        );
      }
      parentSchema.partitionChildren.add(stmt.tableName);
      db.catalog.addTable(parentSchema, saveToFile: false);
    }

    db.catalog.addTable(schema, saveToFile: true);
    if (!isColumnar) {
      db.cache
          .getOrCreatePager('${db.directory}/${stmt.tableName}.db')
          .updatePageCountAfterBulkBuildSync(0);
    }

    // Auto-provision indexes for primary key and unique columns
    for (final col in stmt.columns) {
      if (col.isPrimaryKey || col.isUnique) {
        final idxName = 'idx_${tableName}_${col.name.toLowerCase()}';
        if (!db.catalog.hasIndex(idxName)) {
          db.catalog.addIndex(
            IndexSchema(
              name: idxName,
              tableName: stmt.tableName,
              columnName: col.name,
            ),
            saveToFile: col.isPrimaryKey,
          );
          db.cache
              .getOrCreatePager('${db.directory}/$idxName.idx')
              .updatePageCountAfterBulkBuildSync(0);
          db.getOrInitIndexSync(idxName);
        }
      }
    }

    // Initialize index if it has an 'id' column as first column (legacy fallback compatibility)
    if (stmt.columns.isNotEmpty && stmt.columns[0].name.toLowerCase() == 'id') {
      final idxName = 'idx_${tableName}_id';
      if (!db.catalog.hasIndex(idxName)) {
        db.catalog.addIndex(
          IndexSchema(
            name: idxName,
            tableName: stmt.tableName,
            columnName: stmt.columns[0].name,
          ),
          saveToFile: false,
        );
        db.cache
            .getOrCreatePager('${db.directory}/$idxName.idx')
            .updatePageCountAfterBulkBuildSync(0);
        db.getOrInitIndexSync(idxName);
      }
    }

    return QueryResult(
      columns: [],
      rows: [],
      message:
          "Table '${stmt.tableName}' created successfully${isColumnar ? ' (optimized Columnar store)' : ' (Row store)'}.",
    );
  }

  QueryResult _executeCreateForeignTable(CreateForeignTableStmt stmt) {
    final tableName = stmt.tableName.toLowerCase();
    if (db.catalog.hasTable(tableName)) {
      throw Exception("Table '$tableName' already exists.");
    }
    final schema = TableSchema(
      name: stmt.tableName,
      columnNames: stmt.columns.map((c) => c.name).toList(),
      columnTypes: stmt.columns.map((c) => c.type).toList(),
      isForeign: true,
      foreignServer: stmt.serverName,
      foreignOptions: stmt.options,
    );
    db.catalog.addTable(schema, saveToFile: true);
    return QueryResult(
      columns: [],
      rows: [],
      message: "Foreign table '${stmt.tableName}' created successfully.",
    );
  }

  QueryResult _executeAlterTable(AlterTableStmt stmt) {
    final tableName = stmt.tableName.toLowerCase();
    final schema = db.catalog.getTableSchema(tableName);
    if (schema == null) {
      throw Exception("Table '$tableName' does not exist.");
    }

    if (stmt.action == AlterAction.add) {
      final colToAdd = stmt.columnToAdd!;
      if (schema.columnNamesLower.contains(colToAdd.name.toLowerCase())) {
        throw Exception(
          "Column '${colToAdd.name}' already exists in table '$tableName'.",
        );
      }

      // Update catalog schema
      final newSchema = schema.addColumn(colToAdd);
      db.catalog.addTable(newSchema, saveToFile: false);

      // Clear caches
      _referencingTablesCache.clear();
      _insertSchemaCache.clear();
      _insertClosuresCache.clear();
      _schemaKeyToIndexCache.clear();
      _rowTableCache.remove(tableName);

      return QueryResult(
        columns: [],
        rows: [],
        message:
            "Column '${colToAdd.name}' added to table '$tableName' successfully.",
      );
    } else if (stmt.action == AlterAction.drop) {
      final colName = stmt.columnToDrop!;
      final colIdx = schema.columnNamesLower.indexOf(colName.toLowerCase());
      if (colIdx == -1) {
        throw Exception("Column '$colName' not found in table '$tableName'.");
      }

      if (schema.columnPrimaryKey[colIdx]) {
        throw Exception("Cannot drop primary key column '$colName'.");
      }

      // First, remove associated index if any
      final idxSchema = db.catalog.getIndexForColumn(tableName, colName);
      if (idxSchema != null) {
        db.catalog.removeIndex(idxSchema.name, saveToFile: false);
        if (db.directory != ':memory:' && !identical(0, 0.0)) {
          final idxFile = File(
            '${db.directory}/${idxSchema.name.toLowerCase()}.idx',
          );
          if (idxFile.existsSync()) {
            try {
              idxFile.deleteSync();
            } catch (_) {}
          }
        }
      }

      // Rewrite the table data
      if (schema.isColumnar) {
        final colCount = schema.columnNames.length;
        // Evict column files from cache
        for (int i = colIdx; i < colCount; i++) {
          final filePath = '${db.directory}/${schema.name}.col_$i';
          db.cache.evictTableSync(filePath);
        }

        if (db.directory != ':memory:' && !identical(0, 0.0)) {
          // Delete the file and crypto sidecars for the dropped column
          for (final ext in const ['', '.iv', '.auth', '.pgj']) {
            final fileToDelete =
                File('${db.directory}/${schema.name}.col_$colIdx$ext');
            if (fileToDelete.existsSync()) {
              try {
                fileToDelete.deleteSync();
              } catch (_) {}
            }
          }

          // Rename remaining column files and their crypto sidecars
          for (int i = colIdx + 1; i < colCount; i++) {
            for (final ext in const ['', '.iv', '.auth', '.pgj']) {
              final oldFile = File('${db.directory}/${schema.name}.col_$i$ext');
              if (oldFile.existsSync()) {
                oldFile.renameSync(
                  '${db.directory}/${schema.name}.col_${i - 1}$ext',
                );
              }
            }
          }
        }
      } else {
        final rowTable = RowTableFile(
          cache: db.cache,
          tableName: schema.name,
          dbDirectory: db.directory,
        );
        final pager = db.cache.getOrCreatePager(rowTable.filePath);
        final pageCount = pager.getPageCountSync();

        final records = <MvccRecord>[];
        for (int p = 0; p < pageCount; p++) {
          final page = db.cache.pinPageSync(rowTable.filePath, p);
          final rowCount = SlottedPageHelper.getRowCount(page);
          for (int s = 0; s < rowCount; s++) {
            final recBytes = SlottedPageHelper.getRecord(page, s);
            if (recBytes != null) {
              try {
                final mvccRec = MvccRecord.fromBytes(recBytes);
                final rowValues = List<DbValue>.from(
                  RecordSerializer.deserializeRow(mvccRec.rowData),
                );
                while (rowValues.length < schema.columnNames.length) {
                  rowValues.add(const DbNull());
                }
                if (colIdx < rowValues.length) {
                  rowValues.removeAt(colIdx);
                }
                final newRowData = RecordSerializer.serializeRow(rowValues);
                records.add(
                  MvccRecord(
                    xmin: mvccRec.xmin,
                    xmax: mvccRec.xmax,
                    rollPtr: mvccRec.rollPtr,
                    rowData: newRowData,
                  ),
                );
              } catch (_) {
                final rowValues = List<DbValue>.from(
                  RecordSerializer.deserializeRow(recBytes),
                );
                while (rowValues.length < schema.columnNames.length) {
                  rowValues.add(const DbNull());
                }
                if (colIdx < rowValues.length) {
                  rowValues.removeAt(colIdx);
                }
                final newRowData = RecordSerializer.serializeRow(rowValues);
                records.add(
                  MvccRecord(xmin: 0, xmax: 0, rollPtr: 0, rowData: newRowData),
                );
              }
            }
          }
          db.cache.unpinPageSync(rowTable.filePath, p, isDirty: false);
        }

        // Evict table from cache
        db.cache.evictTableSync(rowTable.filePath);

        // Delete original file and stale crypto sidecars
        if (db.directory != ':memory:' && !identical(0, 0.0)) {
          for (final ext in const ['', '.iv', '.auth', '.pgj']) {
            final sidePath = ext.isEmpty
                ? rowTable.filePath
                : (rowTable.filePath.endsWith('.db')
                    ? '${rowTable.filePath.substring(0, rowTable.filePath.length - 3)}$ext'
                    : '${rowTable.filePath}$ext');
            final file = File(sidePath);
            if (file.existsSync()) {
              try {
                file.deleteSync();
              } catch (_) {}
            }
          }
        }

        // Write records to a fresh file
        final newRowTable = RowTableFile(
          cache: db.cache,
          tableName: schema.name,
          dbDirectory: db.directory,
        );
        for (final rec in records) {
          newRowTable.insertRawRecordSync(rec.toBytes());
        }
        newRowTable.flushActivePageSync();
      }

      // Update catalog schema
      final newSchema = schema.dropColumn(colName);
      db.catalog.addTable(newSchema, saveToFile: false);

      // Clear caches
      _referencingTablesCache.clear();
      _insertSchemaCache.clear();
      _insertClosuresCache.clear();
      _schemaKeyToIndexCache.clear();
      _rowTableCache.remove(tableName);
      _colTableCache.remove(tableName);
      _hnswCache.clear();
      _dirtyHnswIndexes.clear();

      // Rebuild remaining indexes so pointers match newly written physical slots.
      db.rebuildIndexesForTableSync(tableName);
      db.notifyTableMutated(tableName);

      return QueryResult(
        columns: [],
        rows: [],
        message:
            "Column '$colName' dropped from table '$tableName' successfully.",
      );
    } else if (stmt.action == AlterAction.renameColumn) {
      final oldCol = stmt.oldColumnName!;
      final newCol = stmt.newColumnName!;
      final newSchema = schema.renameColumn(oldCol, newCol);
      db.catalog.addTable(newSchema, saveToFile: false);
      _referencingTablesCache.clear();
      _insertSchemaCache.clear();
      _insertClosuresCache.clear();
      _schemaKeyToIndexCache.clear();
      _rowTableCache.remove(tableName);
      return QueryResult(
        columns: [],
        rows: [],
        message:
            "Column '$oldCol' renamed to '$newCol' successfully in table '$tableName'.",
      );
    } else if (stmt.action == AlterAction.alterColumnType) {
      final colName = stmt.targetColumnName!;
      final newType = stmt.newDataType!;
      final newSchema = schema.alterColumnType(colName, newType);
      db.catalog.addTable(newSchema, saveToFile: false);
      _referencingTablesCache.clear();
      _insertSchemaCache.clear();
      _insertClosuresCache.clear();
      _schemaKeyToIndexCache.clear();
      _rowTableCache.remove(tableName);
      return QueryResult(
        columns: [],
        rows: [],
        message:
            "Column '$colName' type altered successfully in table '$tableName'.",
      );
    } else {
      throw Exception("Unsupported ALTER TABLE action.");
    }
  }

  QueryResult _executeCreateRelationship(CreateRelationshipStmt stmt) {
    final relName = stmt.name.toLowerCase();
    if (db.catalog.hasRelationship(relName)) {
      throw Exception("Relationship '$relName' already exists.");
    }
    if (!db.catalog.hasTable(stmt.fromTable)) {
      throw Exception("Source table '${stmt.fromTable}' does not exist.");
    }
    if (!db.catalog.hasTable(stmt.toTable)) {
      throw Exception("Destination table '${stmt.toTable}' does not exist.");
    }

    // Verify key columns exist
    final fromSchema = db.catalog.getTableSchema(stmt.fromTable)!;
    if (!fromSchema.columnNamesLower.contains(stmt.fromKey.toLowerCase())) {
      throw Exception(
        "Key column '${stmt.fromKey}' does not exist in table '${stmt.fromTable}'.",
      );
    }
    final toSchema = db.catalog.getTableSchema(stmt.toTable)!;
    if (!toSchema.columnNamesLower.contains(stmt.toKey.toLowerCase())) {
      throw Exception(
        "Key column '${stmt.toKey}' does not exist in table '${stmt.toTable}'.",
      );
    }

    final rel = RelationshipSchema(
      name: stmt.name,
      fromTable: stmt.fromTable,
      toTable: stmt.toTable,
      fromKey: stmt.fromKey,
      toKey: stmt.toKey,
    );

    db.catalog.addRelationship(rel, saveToFile: false);

    return QueryResult(
      columns: [],
      rows: [],
      message: "Relationship '${stmt.name}' created successfully.",
    );
  }

  QueryResult _executeCreatePolicy(CreatePolicyStmt stmt) {
    final tableName = stmt.tableName.toLowerCase();
    final schema = db.catalog.getTableSchema(tableName);
    if (schema == null) {
      throw Exception("Table '$tableName' does not exist.");
    }
    if (schema.policies.any(
      (p) => p.name.toLowerCase() == stmt.name.toLowerCase(),
    )) {
      throw Exception(
        "Policy '${stmt.name}' already exists on table '${stmt.tableName}'.",
      );
    }
    schema.policies.add(
      PolicySchema(name: stmt.name, condition: stmt.condition),
    );
    return QueryResult(
      columns: [],
      rows: [],
      message:
          "Policy '${stmt.name}' created successfully on table '${stmt.tableName}'.",
    );
  }

  QueryResult _executeCreateTrigger(CreateTriggerStmt stmt) {
    final trigSchema = TriggerSchema(
      name: stmt.name,
      timing: stmt.timing,
      event: stmt.event,
      tableName: stmt.tableName,
      forEachRow: stmt.forEachRow,
      sql: stmt.sql,
    );
    db.catalog.addTrigger(trigSchema, saveToFile: true);
    return QueryResult(
      columns: [],
      rows: [],
      message:
          "Trigger '${stmt.name}' created successfully on table '${stmt.tableName}'.",
    );
  }

  void _executeTriggerSync(
    TriggerSchema trig,
    TableSchema schema,
    List<DbValue> rowValues,
  ) {
    final savedEnv = Map<String, DbValue>.from(_env);
    for (int i = 0; i < schema.columnNames.length; i++) {
      final colName = schema.columnNames[i];
      _env['new.${colName.toLowerCase()}'] = rowValues[i];
      _env['new.$colName'] = rowValues[i];
    }

    try {
      for (final decl in trig.declarations) {
        DbValue initialVal = DbNull();
        if (decl.initialValue != null) {
          final fn = _jitCache.putIfAbsent(
            decl.initialValue!,
            () => JitCompiler.compile(decl.initialValue!),
          );
          initialVal = fn(_env);
        }
        _env[decl.name] = initialVal;
      }
      for (final s in trig.body) {
        _executeNodeSync(s);
      }
      for (int i = 0; i < schema.columnNames.length; i++) {
        final colName = schema.columnNames[i];
        final keyLower = 'new.${colName.toLowerCase()}';
        final key = 'new.$colName';
        if (_env.containsKey(keyLower)) {
          rowValues[i] = _env[keyLower]!;
        } else if (_env.containsKey(key)) {
          rowValues[i] = _env[key]!;
        }
      }
    } finally {
      _env.clear();
      _env.addAll(savedEnv);
    }
  }

  QueryResult _executeOpenCursor(OpenCursorStmt stmt) {
    final cName = stmt.cursorName.toLowerCase();
    final cur = _cursorMap[cName];
    if (cur == null) throw Exception("Cursor '$cName' not declared.");
    cur.isOpen = true;
    cur.result = _executeSelect(cur.selectStmt);
    cur.cursorIndex = 0;
    cur.found = cur.result!.rows.isNotEmpty;
    _env['$cName%found'] = DbInt(cur.found ? 1 : 0);
    _env['$cName%notfound'] = DbInt(cur.found ? 0 : 1);
    return QueryResult(
      columns: [],
      rows: [],
      message: "Cursor '$cName' opened.",
    );
  }

  QueryResult _executeFetchCursor(FetchCursorStmt stmt) {
    final cName = stmt.cursorName.toLowerCase();
    final cur = _cursorMap[cName];
    if (cur == null || !cur.isOpen || cur.result == null) {
      throw Exception("Cursor '$cName' is not open.");
    }

    if (cur.cursorIndex < cur.result!.rows.length) {
      final row = cur.result!.rows[cur.cursorIndex++];
      for (int i = 0; i < stmt.targetVars.length && i < row.length; i++) {
        _env[stmt.targetVars[i]] = row[i];
      }
      cur.found = true;
      _env['$cName%found'] = DbInt(1);
      _env['$cName%notfound'] = DbInt(0);
    } else {
      cur.found = false;
      _env['$cName%found'] = DbInt(0);
      _env['$cName%notfound'] = DbInt(1);
    }
    return QueryResult(
      columns: [],
      rows: [],
      message: "Fetched from cursor '$cName'.",
    );
  }

  QueryResult _executeCloseCursor(CloseCursorStmt stmt) {
    final cName = stmt.cursorName.toLowerCase();
    final cur = _cursorMap[cName];
    if (cur != null) {
      cur.isOpen = false;
      cur.result = null;
      cur.cursorIndex = 0;
      _env.remove('$cName%found');
      _env.remove('$cName%notfound');
    }
    return QueryResult(
      columns: [],
      rows: [],
      message: "Cursor '$cName' closed.",
    );
  }

  Future<QueryResult> _executeCreateDatabase(CreateDatabaseStmt stmt) async {
    final dbDir = '${stmt.name}_db';
    final directory = Directory(dbDir);
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    final newDb = Database(dbDir);
    await newDb.init();
    await newDb.close(); // Release file locks
    return QueryResult(
      columns: [],
      rows: [],
      message: "Database '${stmt.name}' created successfully.",
    );
  }

  Future<QueryResult> _executeUseDatabase(UseDatabaseStmt stmt) async {
    final dbDir = stmt.name == ':memory:' ? ':memory:' : '${stmt.name}_db';
    if (dbDir != ':memory:') {
      final directory = Directory(dbDir);
      if (!directory.existsSync()) {
        throw Exception("Database '${stmt.name}' does not exist.");
      }
    }
    // 1. Close current database
    await db.close();

    // 2. Instantiate and initialize target database
    final newDb = Database(dbDir);
    await newDb.init();
    db = newDb;

    // 3. Clear interpreter caches
    _rowTableCache.clear();
    _colTableCache.clear();
    _indexExistsCache.clear();
    _indexColIdxCache.clear();
    _indexColIndicesCache.clear();
    _indexFileNameCache.clear();
    _insertSchemaCache.clear();
    _insertClosuresCache.clear();
    _insertPlaceholderIndicesCache.clear();
    _referencingTablesCache.clear();
    _rowContextCache.clear();
    _schemaKeyToIndexCache.clear();
    _jitCache.clear();
    _selectPlanCache.clear();
    newDb.onTableMutated((_) {
      _selectPlanCache.clear();
    });

    // 4. Update session transaction context
    _sessionContext = db.cache.createSessionContext();

    return QueryResult(
      columns: [],
      rows: [],
      message: "Switched to database '${stmt.name}'.",
    );
  }

  DbValue _coerceDbValue(DbValue val, DataType expectedType, String colName) {
    if (val is DbNull || val.type == expectedType) return val;

    if (expectedType == DataType.double && val is DbInt) {
      return DbDouble(val.value.toDouble());
    }
    if (expectedType == DataType.json && val is DbText) {
      try {
        return DbJson(json.decode(val.value));
      } catch (_) {
        throw Exception(
          "Type mismatch for column '$colName'. Expected $expectedType, found ${val.type}.",
        );
      }
    }
    if (expectedType == DataType.vector && val is DbText) {
      final vec = _parseVectorFromString(val.value);
      if (vec != null) return vec;
      throw Exception(
        "Type mismatch for column '$colName'. Expected $expectedType, found ${val.type}.",
      );
    }
    if (expectedType == DataType.boolean) {
      if (val is DbInt) return DbBool(val.value != 0);
      if (val is DbText)
        return DbBool(val.value.toLowerCase() == 'true' || val.value == '1');
    }
    if (expectedType == DataType.uuid && val is DbText) {
      return DbUuid(val.value);
    }
    if (expectedType == DataType.datetime && val is DbText) {
      final dt = DateTime.tryParse(val.value);
      if (dt != null) return DbDateTime(dt);
    }
    if (expectedType == DataType.blob) {
      if (val is DbText)
        return DbBlob(Uint8List.fromList(utf8.encode(val.value)));
    }
    if (expectedType == DataType.decimal) {
      if (val is DbInt) return DbDecimal(val.value.toDouble());
      if (val is DbDouble) return DbDecimal(val.value);
      if (val is DbText) {
        final d = double.tryParse(val.value);
        if (d != null) return DbDecimal(d);
      }
    }
    throw Exception(
      "Type mismatch for column '$colName'. Expected $expectedType, found ${val.type}.",
    );
  }

  /// High-throughput public batch insert API accepting record maps.
  Future<QueryResult> insertBatchRecords(
    String tableName,
    List<Map<String, dynamic>> records,
  ) async {
    return insertBatchRecordsSync(tableName, records);
  }

  /// Synchronous high-throughput public batch insert API accepting record maps.
  QueryResult insertBatchRecordsSync(
    String tableName,
    List<Map<String, dynamic>> records,
  ) {
    if (records.isEmpty) {
      return QueryResult(
        columns: [],
        rows: [],
        message: "0 rows inserted into table '$tableName'.",
      );
    }

    final tName = tableName.toLowerCase();
    var schema = db.catalog.getTableSchema(tName);
    if (schema == null) {
      final first = records.first;
      final colDefs = first.entries.map((e) {
        final val = e.value;
        if (val is int) return '${e.key} INT';
        if (val is double) return '${e.key} DOUBLE';
        if (val is bool) return '${e.key} BOOLEAN';
        return '${e.key} TEXT';
      }).join(', ');
      final tokens = Lexer(
        "CREATE TABLE IF NOT EXISTS $tableName ($colDefs)",
      ).tokenize();
      final stmts = Parser(tokens).parseScript();
      for (final s in stmts) {
        _executeNodeSync(s);
      }
      schema = db.catalog.getTableSchema(tName);
    }

    if (schema == null) {
      throw Exception("Failed to find or create table '$tName'.");
    }

    final colNames = schema.columnNames;
    final rows = <List<dynamic>>[];
    for (int r = 0; r < records.length; r++) {
      final rec = records[r];
      final row = <dynamic>[];
      for (int c = 0; c < colNames.length; c++) {
        final col = colNames[c];
        row.add(rec[col] ?? rec[col.toLowerCase()] ?? rec[col.toUpperCase()]);
      }
      rows.add(row);
    }
    return insertBatchSync(tableName, rows, columnNames: colNames);
  }

  /// High-throughput public batch insert API.
  Future<QueryResult> insertBatch(
    String tableName,
    List<List<dynamic>> rows, {
    List<String>? columnNames,
  }) async {
    return insertBatchSync(tableName, rows, columnNames: columnNames);
  }

  /// Synchronous high-throughput public batch insert API.
  QueryResult insertBatchSync(
    String tableName,
    List<List<dynamic>> rows, {
    List<String>? columnNames,
  }) {
    if (rows.isEmpty) {
      return QueryResult(
        columns: [],
        rows: [],
        message: "0 rows inserted into table '$tableName'.",
      );
    }

    final tName = tableName.toLowerCase();
    final schema = db.catalog.getTableSchema(tName);
    if (schema == null) {
      throw Exception("Table '$tName' does not exist.");
    }

    if (!db.catalog.hasPrivilege(currentUser, tableName, 'insert')) {
      throw Exception(
        "Permission denied: INSERT privilege required on table '$tableName' for user '$currentUser'.",
      );
    }

    final numCols = schema.columnNames.length;
    List<int>? colMap;
    if (columnNames != null) {
      colMap = columnNames.map((c) {
        final idx = schema.columnNamesLower.indexOf(c.toLowerCase());
        if (idx == -1) {
          throw Exception("Column '$c' not found in table '$tName'.");
        }
        return idx;
      }).toList();
    }

    final expectedLen = colMap != null ? colMap.length : numCols;
    final colTypes = schema.columnTypes;
    final colNames = schema.columnNames;

    final rowTable = _rowTableCache.putIfAbsent(
      tName,
      () => RowTableFile(
        cache: db.cache,
        tableName: schema.name,
        dbDirectory: db.directory,
      ),
    );

    final tableIndexes = db.catalog.getIndexesForTable(tName);
    final needsPointers = tableIndexes.isNotEmpty;
    final currentTxId = db.cache.currentMvccTx?.txId ?? 0;

    if (colMap == null) {
      // Turbo Bulk Fast Path: Direct zero-heap-allocation slotted-page writing
      final outPageIds = needsPointers ? Int32List(rows.length) : null;
      final outSlotIds = needsPointers ? Int32List(rows.length) : null;
      rowTable.turboInsertBatchSync(
        rows,
        colTypes,
        xmin: currentTxId,
        generatePointers: needsPointers,
        outPageIds: outPageIds,
        outSlotIds: outSlotIds,
      );

      final stats = db.catalog.getOrCreateStats(tName);
      stats.rowCount += rows.length;

      if (needsPointers && outPageIds != null && outSlotIds != null) {
        final preparedIndexes = <({String indexName, String columnName, List<int> colIndexes, BTreeIndex btree})>[];
        for (int i = 0; i < tableIndexes.length; i++) {
          final idx = tableIndexes[i];
          final indexName = _indexFileNameCache.putIfAbsent(
            idx,
            () => idx.name.toLowerCase(),
          );
          final cols = idx.columnName.split(',');
          final cIndexes = <int>[];
          for (int c = 0; c < cols.length; c++) {
            final colClean = cols[c].trim().toLowerCase();
            cIndexes.add(schema.columnNamesLower.indexOf(colClean));
          }
          preparedIndexes.add((
            indexName: indexName,
            columnName: idx.columnName,
            colIndexes: cIndexes,
            btree: db.getOrInitIndexSync(indexName),
          ));
        }

        for (final pIdx in preparedIndexes) {
          final btree = pIdx.btree;
          if (pIdx.colIndexes.length == 1 && rows.length >= 100) {
            final cIdx = pIdx.colIndexes.first;
            final keysList = Float64List(rows.length);
            final pageIds = Int32List(rows.length);
            final slotIds = Int32List(rows.length);
            int validCount = 0;
            bool isMonotonic = true;
            double prevKey = -double.infinity;

            for (int r = 0; r < rows.length; r++) {
              final rawVal = rows[r][cIdx];
              double? dKey;
              if (rawVal is int) {
                dKey = rawVal.toDouble();
              } else if (rawVal is double) {
                dKey = rawVal;
              } else if (rawVal is DbInt) {
                dKey = rawVal.value.toDouble();
              } else if (rawVal is DbDouble) {
                dKey = rawVal.value;
              } else if (rawVal is String) {
                dKey = BTreeIndex.stringToKey(rawVal);
              } else if (rawVal is DbText) {
                dKey = BTreeIndex.stringToKey(rawVal.value);
              }
              if (dKey != null) {
                if (dKey < prevKey) {
                  isMonotonic = false;
                }
                prevKey = dKey;
                keysList[validCount] = dKey;
                pageIds[validCount] = outPageIds[r];
                slotIds[validCount] = outSlotIds[r];
                validCount++;
              }
            }

            if (validCount == rows.length) {
              if (isMonotonic) {
                btree.insertSortedBatchSync(keysList, pageIds, slotIds, 1);
                continue;
              } else {
                double minK = keysList[0];
                double maxK = keysList[0];
                bool allInts = true;
                for (int i = 0; i < validCount; i++) {
                  final k = keysList[i];
                  if (k < minK) minK = k;
                  if (k > maxK) maxK = k;
                  if (k != k.floorToDouble()) {
                    allInts = false;
                    break;
                  }
                }
                final span = (maxK - minK).toInt();
                if (allInts && span >= 0 && span <= 65536) {
                  final minInt = minK.toInt();
                  final counts = Int32List(span + 2);
                  for (int i = 0; i < validCount; i++) {
                    counts[keysList[i].toInt() - minInt + 1]++;
                  }
                  for (int i = 1; i <= span; i++) {
                    counts[i] += counts[i - 1];
                  }
                  final sortedKeys = Float64List(validCount);
                  final sortedPageIds = Int32List(validCount);
                  final sortedSlotIds = Int32List(validCount);
                  for (int i = 0; i < validCount; i++) {
                    final pos = counts[keysList[i].toInt() - minInt]++;
                    sortedKeys[pos] = keysList[i];
                    sortedPageIds[pos] = pageIds[i];
                    sortedSlotIds[pos] = slotIds[i];
                  }
                  btree.insertSortedBatchSync(sortedKeys, sortedPageIds, sortedSlotIds, 1);
                  continue;
                } else if (allInts && minK >= 0 && maxK <= 9007199254740991.0) {
                  // O(N) 8-bit LSD radix sort for non-negative 53-bit integer keys
                  // (including BTreeIndex.stringToKey hashes).
                  var curKeys = Int64List(validCount);
                  var curPages = Int32List(validCount);
                  var curSlots = Int32List(validCount);
                  var nextKeys = Int64List(validCount);
                  var nextPages = Int32List(validCount);
                  var nextSlots = Int32List(validCount);
                  final maxInt = maxK.toInt();
                  for (int i = 0; i < validCount; i++) {
                    curKeys[i] = keysList[i].toInt();
                    curPages[i] = pageIds[i];
                    curSlots[i] = slotIds[i];
                  }
                  final counts = Int32List(256);
                  for (int shift = 0; shift <= 48; shift += 8) {
                    if (shift > 0 && (maxInt >> shift) == 0) break;
                    counts.fillRange(0, 256, 0);
                    for (int i = 0; i < validCount; i++) {
                      counts[(curKeys[i] >> shift) & 0xFF]++;
                    }
                    int sum = 0;
                    for (int b = 0; b < 256; b++) {
                      final c = counts[b];
                      counts[b] = sum;
                      sum += c;
                    }
                    for (int i = 0; i < validCount; i++) {
                      final k = curKeys[i];
                      final pos = counts[(k >> shift) & 0xFF]++;
                      nextKeys[pos] = k;
                      nextPages[pos] = curPages[i];
                      nextSlots[pos] = curSlots[i];
                    }
                    final tk = curKeys; curKeys = nextKeys; nextKeys = tk;
                    final tp = curPages; curPages = nextPages; nextPages = tp;
                    final ts = curSlots; curSlots = nextSlots; nextSlots = ts;
                  }
                  final sortedKeys = Float64List(validCount);
                  for (int i = 0; i < validCount; i++) {
                    sortedKeys[i] = curKeys[i].toDouble();
                  }
                  btree.insertSortedBatchSync(sortedKeys, curPages, curSlots, 1);
                  continue;
                } else {
                  final order = List<int>.generate(validCount, (i) => i);
                  order.sort((a, b) => keysList[a].compareTo(keysList[b]));
                  final sortedKeys = Float64List(validCount);
                  final sortedPageIds = Int32List(validCount);
                  final sortedSlotIds = Int32List(validCount);
                  for (int i = 0; i < validCount; i++) {
                    final origIdx = order[i];
                    sortedKeys[i] = keysList[origIdx];
                    sortedPageIds[i] = pageIds[origIdx];
                    sortedSlotIds[i] = slotIds[origIdx];
                  }
                  btree.insertSortedBatchSync(sortedKeys, sortedPageIds, sortedSlotIds, 1);
                  continue;
                }
              }
            }
          }

          final compositeKey = List<double>.filled(pIdx.colIndexes.length, 0.0);
          for (int r = 0; r < rows.length; r++) {
            final rawRow = rows[r];
            bool hasAllKeys = true;
            for (int i = 0; i < pIdx.colIndexes.length; i++) {
              final cIdx = pIdx.colIndexes[i];
              if (cIdx == -1 || cIdx >= rawRow.length) {
                hasAllKeys = false;
                break;
              }
              final rawVal = rawRow[cIdx];
              double? dKey;
              if (rawVal is int) {
                dKey = rawVal.toDouble();
              } else if (rawVal is double) {
                dKey = rawVal;
              } else if (rawVal is DbInt) {
                dKey = rawVal.value.toDouble();
              } else if (rawVal is DbDouble) {
                dKey = rawVal.value;
              } else if (rawVal is String) {
                dKey = BTreeIndex.stringToKey(rawVal);
              } else if (rawVal is DbText) {
                dKey = BTreeIndex.stringToKey(rawVal.value);
              }
              if (dKey == null) {
                hasAllKeys = false;
                break;
              }
              compositeKey[i] = dKey;
            }
            if (hasAllKeys) {
              btree.insertSync(compositeKey, outPageIds[r], outSlotIds[r]);
            }
          }
        }
      }

      db.notifyTableMutated(tName);
      return QueryResult(
        columns: [],
        rows: [],
        message: "${rows.length} rows inserted into table '$tableName'.",
      );
    }

    final rowsValues = <List<DbValue>>[];

    for (int r = 0; r < rows.length; r++) {
      final rawRow = rows[r];
      if (rawRow.length != expectedLen) {
        throw Exception(
          "Column count mismatch at row $r. Expected $expectedLen values, found ${rawRow.length}.",
        );
      }
      final rowValues = List<DbValue>.filled(numCols, DbNull());
      for (int i = 0; i < rawRow.length; i++) {
        final targetColIdx = colMap[i];
        final rawVal = rawRow[i];
        DbValue val;
        if (rawVal is DbValue) {
          val = rawVal;
        } else if (rawVal == null) {
          val = DbNull();
        } else if (rawVal is int) {
          val = DbInt(rawVal);
        } else if (rawVal is double) {
          val = DbDouble(rawVal);
        } else if (rawVal is String) {
          val = DbText(rawVal);
        } else if (rawVal is bool) {
          val = DbBool(rawVal);
        } else if (rawVal is List<double>) {
          val = DbVector(rawVal);
        } else if (rawVal is Uint8List) {
          val = DbBlob(rawVal);
        } else {
          val = DbText(rawVal.toString());
        }

        final expectedType = colTypes[targetColIdx];
        if (val is! DbNull && val.type != expectedType) {
          val = _coerceDbValue(val, expectedType, colNames[targetColIdx]);
        }
        rowValues[targetColIdx] = val;
      }

      for (int c = 0; c < numCols; c++) {
        if (rowValues[c] is DbNull && c < schema.columnDefaultValues.length) {
          final defaultExpr = schema.columnDefaultValues[c];
          if (defaultExpr != null) {
            rowValues[c] = JitCompiler.compile(defaultExpr)(_env);
          }
        }
      }
      rowsValues.add(rowValues);
    }

    final pointers = rowTable.insertBatchSync(
      rowsValues,
      xmin: currentTxId,
      generatePointers: needsPointers,
    );

    final stats = db.catalog.getOrCreateStats(tName);
    stats.rowCount += rowsValues.length;

    if (needsPointers && pointers != null) {
      final preparedIndexes = <({String indexName, String columnName, List<int> colIndexes})>[];
      for (int i = 0; i < tableIndexes.length; i++) {
        final idx = tableIndexes[i];
        final indexName = _indexFileNameCache.putIfAbsent(
          idx,
          () => idx.name.toLowerCase(),
        );
        final cols = idx.columnName.split(',');
        final cIndexes = <int>[];
        for (int c = 0; c < cols.length; c++) {
          final colClean = cols[c].trim().toLowerCase();
          cIndexes.add(schema.columnNamesLower.indexOf(colClean));
        }
        preparedIndexes.add((
          indexName: indexName,
          columnName: idx.columnName,
          colIndexes: cIndexes,
        ));
      }

      for (int r = 0; r < rowsValues.length; r++) {
        final rowValues = rowsValues[r];
        final pointer = pointers[r];
        for (final pIdx in preparedIndexes) {
          final compositeKey = List<double>.filled(pIdx.colIndexes.length, 0.0);
          bool hasAllKeys = true;
          for (int i = 0; i < pIdx.colIndexes.length; i++) {
            final cIdx = pIdx.colIndexes[i];
            if (cIdx == -1) {
              hasAllKeys = false;
              break;
            }
            final keyVal = rowValues[cIdx];
            double? dKey;
            if (keyVal is DbInt) {
              dKey = keyVal.value.toDouble();
            } else if (keyVal is DbDouble) {
              dKey = keyVal.value;
            } else if (keyVal is DbText) {
              dKey = BTreeIndex.stringToKey(keyVal.value);
            }
            if (dKey == null) {
              hasAllKeys = false;
              break;
            }
            compositeKey[i] = dKey;
          }
          if (hasAllKeys) {
            _delayedIndexUpdates.add(
              _IndexUpdate(
                indexName: pIdx.indexName,
                tableName: tName,
                columnName: pIdx.columnName.toLowerCase(),
                key: compositeKey,
                pageId: pointer.pageId,
                slotId: pointer.slotId,
              ),
            );
          }
        }
      }
      _flushDelayedIndexUpdates();
    }

    _flushActiveTablePages();
    db.notifyTableMutated(tName);

    return QueryResult(
      columns: [],
      rows: [],
      message: "${rowsValues.length} rows inserted into table '$tableName'.",
    );
  }

  QueryResult _executeInsert(InsertStmt stmt) {
    db._assertWritable('INSERT');
    if (stmt.multiValues != null && stmt.multiValues!.length > 1) {
      if (!db.catalog.hasPrivilege(currentUser, stmt.tableName, 'insert')) {
        throw Exception(
          "Permission denied: INSERT privilege required on table '${stmt.tableName}' for user '$currentUser'.",
        );
      }

      final tName = stmt.tableName.toLowerCase();
      final schema = db.catalog.getTableSchema(tName);
      if (schema == null) {
        throw Exception("Table '$tName' does not exist.");
      }

      final tableIndexes = db.catalog.getIndexesForTable(tName);
      final hasComplexIndex = tableIndexes.any((idx) =>
          idx.usingMethod == 'fts' ||
          idx.usingMethod == 'trigram' ||
          idx.usingMethod == 'hnsw' ||
          (idx.usingMethod?.replaceAll('_', '').toLowerCase() ?? '') == 'ivf' ||
          (idx.usingMethod?.replaceAll('_', '').toLowerCase() ?? '') == 'ivfflat');

      final canBatch = !schema.isColumnar &&
          !schema.isForeign &&
          schema.policies.isEmpty &&
          !schema.columnCheckExpressions.any((e) => e != null) &&
          !schema.columnNotNull.any((b) => b) &&
          (schema.partitionChildren.isEmpty || schema.partitionByColumn == null) &&
          !stmt.isReplace &&
          stmt.updateAssignments == null &&
          !stmt.onConflictDoNothing &&
          !schema.hasUniqueOrPrimaryKey &&
          !schema.hasForeignKeys &&
          !hasComplexIndex &&
          db.catalog.getTriggersForTable(tName, 'BEFORE', 'INSERT').isEmpty &&
          db.catalog.getTriggersForTable(tName, 'AFTER', 'INSERT').isEmpty;

      if (canBatch) {
        final numCols = schema.columnNames.length;
        List<int>? colMap;
        if (stmt.columnNames != null) {
          colMap = stmt.columnNames!.map((c) {
            final idx = schema.columnNamesLower.indexOf(c.toLowerCase());
            if (idx == -1) {
              throw Exception("Column '$c' not found in table '$tName'.");
            }
            return idx;
          }).toList();
        }

        final expectedLen = colMap != null ? colMap.length : numCols;
        final rowsValues = <List<DbValue>>[];
        final colTypes = schema.columnTypes;
        final colNames = schema.columnNames;

        for (int r = 0; r < stmt.multiValues!.length; r++) {
          final rowExprs = stmt.multiValues![r];
          if (rowExprs.length != expectedLen) {
            throw Exception(
              "Column count mismatch. Expected $expectedLen values, found ${rowExprs.length}.",
            );
          }
          final rowValues = List<DbValue>.filled(numCols, DbNull());
          for (int i = 0; i < rowExprs.length; i++) {
            final targetColIdx = colMap != null ? colMap[i] : i;
            final expr = rowExprs[i];
            DbValue val;
            if (expr is LiteralExpr) {
              val = DbValue.parseLiteral(expr.value);
            } else {
              val = JitCompiler.compile(expr)(_env);
            }
            final expectedType = colTypes[targetColIdx];
            if (val is! DbNull && val.type != expectedType) {
              val = _coerceDbValue(val, expectedType, colNames[targetColIdx]);
            }
            rowValues[targetColIdx] = val;
          }

          if (colMap != null) {
            for (int c = 0; c < numCols; c++) {
              if (rowValues[c] is DbNull && c < schema.columnDefaultValues.length) {
                final defaultExpr = schema.columnDefaultValues[c];
                if (defaultExpr != null) {
                  rowValues[c] = JitCompiler.compile(defaultExpr)(_env);
                }
              }
            }
          }
          rowsValues.add(rowValues);
        }

        final rowTable = _rowTableCache.putIfAbsent(
          tName,
          () => RowTableFile(
            cache: db.cache,
            tableName: schema.name,
            dbDirectory: db.directory,
          ),
        );

        final needsPointers = tableIndexes.isNotEmpty;
        final currentTxId = db.cache.currentMvccTx?.txId ?? 0;

        final pointers = rowTable.insertBatchSync(
          rowsValues,
          xmin: currentTxId,
          generatePointers: needsPointers,
        );

        final stats = db.catalog.getOrCreateStats(tName);
        stats.rowCount += rowsValues.length;

        if (needsPointers && pointers != null) {
          final preparedIndexes = <({String indexName, String columnName, List<int> colIndexes})>[];
          for (int i = 0; i < tableIndexes.length; i++) {
            final idx = tableIndexes[i];
            final indexName = _indexFileNameCache.putIfAbsent(
              idx,
              () => idx.name.toLowerCase(),
            );
            final cols = idx.columnName.split(',');
            final cIndexes = <int>[];
            for (int c = 0; c < cols.length; c++) {
              final colClean = cols[c].trim().toLowerCase();
              cIndexes.add(schema.columnNamesLower.indexOf(colClean));
            }
            preparedIndexes.add((
              indexName: indexName,
              columnName: idx.columnName,
              colIndexes: cIndexes,
            ));
          }

          for (int r = 0; r < rowsValues.length; r++) {
            final rowValues = rowsValues[r];
            final pointer = pointers[r];
            for (final pIdx in preparedIndexes) {
              final compositeKey = List<double>.filled(pIdx.colIndexes.length, 0.0);
              bool hasAllKeys = true;
              for (int i = 0; i < pIdx.colIndexes.length; i++) {
                final cIdx = pIdx.colIndexes[i];
                if (cIdx == -1) {
                  hasAllKeys = false;
                  break;
                }
                final keyVal = rowValues[cIdx];
                double? dKey;
                if (keyVal is DbInt) {
                  dKey = keyVal.value.toDouble();
                } else if (keyVal is DbDouble) {
                  dKey = keyVal.value;
                } else if (keyVal is DbText) {
                  dKey = BTreeIndex.stringToKey(keyVal.value);
                }
                if (dKey == null) {
                  hasAllKeys = false;
                  break;
                }
                compositeKey[i] = dKey;
              }
              if (hasAllKeys) {
                _delayedIndexUpdates.add(
                  _IndexUpdate(
                    indexName: pIdx.indexName,
                    tableName: tName,
                    columnName: pIdx.columnName.toLowerCase(),
                    key: compositeKey,
                    pageId: pointer.pageId,
                    slotId: pointer.slotId,
                  ),
                );
              }
            }
          }
          _flushDelayedIndexUpdates();
        }

        db.notifyTableMutated(tName);

        return QueryResult(
          columns: [],
          rows: [],
          message: "${rowsValues.length} rows inserted into table '${stmt.tableName}'.",
        );
      }

      int insertedCount = 0;
      for (final rowExprs in stmt.multiValues!) {
        final singleInsert = InsertStmt(
          stmt.tableName,
          rowExprs,
          stmt.columnNames,
          stmt.isReplace,
          stmt.onConflictDoNothing,
          stmt.conflictTargetColumn,
          stmt.updateAssignments,
        );
        _executeInsert(singleInsert);
        insertedCount++;
      }
      return QueryResult(
        columns: [],
        rows: [],
        message: "$insertedCount rows inserted into table '${stmt.tableName}'.",
      );
    }

    if (!db.catalog.hasPrivilege(currentUser, stmt.tableName, 'insert')) {
      throw Exception(
        "Permission denied: INSERT privilege required on table '${stmt.tableName}' for user '$currentUser'.",
      );
    }
    var schema = _insertSchemaCache.putIfAbsent(stmt, () {
      final tName = stmt.tableName.toLowerCase();
      final s = db.catalog.getTableSchema(tName);
      if (s == null) {
        throw Exception("Table '$tName' does not exist.");
      }
      return s;
    });

    var tableName = schema.name.toLowerCase();

    final List<DbValue> rowValues;
    if (stmt.columnNames != null) {
      final colMap = stmt.columnNames!.map((c) {
        final idx = schema.columnNamesLower.indexOf(c.toLowerCase());
        if (idx == -1) {
          throw Exception("Column '$c' not found in table '$tableName'.");
        }
        return idx;
      }).toList();
      if (stmt.values.length != colMap.length) {
        throw Exception(
          "Column count mismatch. Expected ${colMap.length} values, found ${stmt.values.length}.",
        );
      }
      rowValues = List<DbValue>.filled(schema.columnNames.length, const DbNull());
      final closures = _insertClosuresCache.putIfAbsent(stmt, () {
        return stmt.values.map((expr) => JitCompiler.compile(expr)).toList();
      });
      for (int i = 0; i < colMap.length; i++) {
        final targetIdx = colMap[i];
        final val = closures[i](_env);
        rowValues[targetIdx] = _coerceDbValue(
          val,
          schema.columnTypes[targetIdx],
          schema.columnNames[targetIdx],
        );
      }
      for (int c = 0; c < schema.columnNames.length; c++) {
        if (!colMap.contains(c) &&
            c < schema.columnDefaultValues.length &&
            schema.columnDefaultValues[c] != null) {
          final defVal = JitCompiler.compile(schema.columnDefaultValues[c]!)(_env);
          rowValues[c] = _coerceDbValue(
            defVal,
            schema.columnTypes[c],
            schema.columnNames[c],
          );
        }
      }
    } else {
      if (stmt.values.length != schema.columnNames.length) {
        throw Exception(
          "Column count mismatch. Expected ${schema.columnNames.length} values, found ${stmt.values.length}.",
        );
      }

      final len = stmt.values.length;
      if (_reusedInsertRowValues == null ||
          _reusedInsertRowValues!.length != len) {
        _reusedInsertRowValues = List<DbValue>.filled(len, const DbNull(), growable: true);
      }
      rowValues = _reusedInsertRowValues!;
      List<int>? placeholderIndices;
      if (_insertPlaceholderIndicesCache.containsKey(stmt)) {
        placeholderIndices = _insertPlaceholderIndicesCache[stmt];
      } else {
        bool isAllPlaceholders = true;
        final list = <int>[];
        for (final expr in stmt.values) {
          if (expr is PlaceholderExpr && expr.index != null) {
            list.add(expr.index!);
          } else {
            isAllPlaceholders = false;
            break;
          }
        }
        placeholderIndices = isAllPlaceholders ? list : null;
        _insertPlaceholderIndicesCache[stmt] = placeholderIndices;
      }

      if (placeholderIndices != null) {
        final params = JitCompiler.currentParams;
        if (params != null) {
          for (int i = 0; i < len; i++) {
            final paramIdx = placeholderIndices[i];
            final val = paramIdx < params.length ? params[paramIdx] : DbNull();
            final expectedType = schema.columnTypes[i];
            rowValues[i] = _coerceDbValue(
              val,
              expectedType,
              schema.columnNames[i],
            );
          }
        }
      } else {
        final closures = _insertClosuresCache.putIfAbsent(stmt, () {
          return stmt.values.map((expr) => JitCompiler.compile(expr)).toList();
        });
        for (int i = 0; i < len; i++) {
          final val = closures[i](_env);
          final expectedType = schema.columnTypes[i];
          rowValues[i] = _coerceDbValue(val, expectedType, schema.columnNames[i]);
        }
      }
    }

    // Handle Partition Routing
    if (schema.partitionChildren.isNotEmpty &&
        schema.partitionByColumn != null) {
      final partColIdx = schema.columnNamesLower.indexOf(
        schema.partitionByColumn!.toLowerCase(),
      );
      if (partColIdx == -1)
        throw Exception(
          "Partition column ${schema.partitionByColumn} not found in table $tableName.",
        );
      final val = rowValues[partColIdx];
      String valStr = val.toString();
      if (val is DbText) valStr = val.value;

      bool found = false;
      for (final child in schema.partitionChildren) {
        final childSchema = db.catalog.getTableSchema(child.toLowerCase());
        if (childSchema != null &&
            childSchema.partitionFromValue != null &&
            childSchema.partitionToValue != null) {
          if (valStr.compareTo(childSchema.partitionFromValue!) >= 0 &&
              valStr.compareTo(childSchema.partitionToValue!) <= 0) {
            schema = childSchema;
            tableName = childSchema.name.toLowerCase();
            found = true;
            break;
          }
        }
      }
      if (!found) {
        throw Exception(
          "No matching partition found for row in partitioned table '$tableName'. Partition value: '$valStr'",
        );
      }
    }

    // Execute BEFORE INSERT triggers
    final beforeTriggers = db.catalog.getTriggersForTable(
      tableName,
      'BEFORE',
      'INSERT',
    );
    for (final trig in beforeTriggers) {
      _executeTriggerSync(trig, schema, rowValues);
    }

    // Enforce NOT NULL and CHECK constraints
    _validateRowConstraints(schema, rowValues);

    // Enforce UNIQUE and PRIMARY KEY constraints
    if (schema.hasUniqueOrPrimaryKey) {
      _flushDelayedIndexUpdates();
      int? conflictPageId;
      int? conflictSlotId;
      List<DbValue>? conflictingRowValues;
      bool conflictFound = false;
      String? conflictCol;
      DbValue? conflictVal;

      for (int i = 0; i < schema.columnNames.length; i++) {
        if (schema.columnPrimaryKey[i] || schema.columnUnique[i]) {
          final val = rowValues[i];
          if (val is DbNull) {
            if (schema.columnPrimaryKey[i]) {
              throw Exception(
                "Primary key column '${schema.columnNames[i]}' cannot be NULL.",
              );
            }
            continue; // Null values are allowed in UNIQUE columns (unless primary key)
          }

          final idx = db.catalog.getIndexForColumn(
            tableName,
            schema.columnNames[i],
          );
          bool checkedWithIndex = false;
          if (idx != null) {
            double? dKey;
            if (val is DbInt) {
              dKey = val.value.toDouble();
            } else if (val is DbDouble) {
              dKey = val.value;
            } else if (val is DbText) {
              dKey = BTreeIndex.stringToKey(val.value);
            }
            if (dKey != null) {
              final rowTable = _rowTableCache.putIfAbsent(
                tableName,
                () => RowTableFile(
                  cache: db.cache,
                  tableName: schema.name,
                  dbDirectory: db.directory,
                ),
              );
              final btree = db.getOrInitIndexSync(idx.name);
              final ptrs = btree.searchRangeSync([dKey], [dKey]);
              final singlePtr = btree.searchSync([dKey]);
              if (singlePtr != null && !ptrs.any((p) => p.pageId == singlePtr.pageId && p.slotId == singlePtr.slotId)) {
                ptrs.add(singlePtr);
              }
              for (final ptr in ptrs) {
                final page = db.cache.pinPageSync(
                  rowTable.filePath,
                  ptr.pageId,
                );
                final recBytes = SlottedPageHelper.getRecord(page, ptr.slotId);
                if (recBytes != null) {
                  try {
                    final mvccRecord = MvccRecord.fromBytes(recBytes);
                    final currentTx = db.cache.currentMvccTx;
                    final txManager = db.cache.mvccTxManager;
                    final currentTxId = currentTx?.txId ?? 0;
                    final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
                    if (txManager.isVisible(
                      mvccRecord.xmin,
                      mvccRecord.xmax,
                      currentTxId,
                      activeTxIds,
                    )) {
                      final deserialized = RecordSerializer.deserializeRow(
                        mvccRecord.rowData,
                      );
                      if (deserialized.length > i && (deserialized[i] == val || deserialized[i].compareTo(val) == 0)) {
                        conflictFound = true;
                        conflictPageId = ptr.pageId;
                        conflictSlotId = ptr.slotId;
                        conflictingRowValues = deserialized;
                        conflictCol = schema.columnNames[i];
                        conflictVal = val;
                        db.cache.unpinPageSync(
                          rowTable.filePath,
                          ptr.pageId,
                          isDirty: false,
                        );
                        break;
                      }
                    }
                  } catch (_) {
                    final deserialized = RecordSerializer.deserializeRow(
                      recBytes,
                    );
                    if (deserialized.length > i && (deserialized[i] == val || deserialized[i].compareTo(val) == 0)) {
                      conflictFound = true;
                      conflictPageId = ptr.pageId;
                      conflictSlotId = ptr.slotId;
                      conflictingRowValues = deserialized;
                      conflictCol = schema.columnNames[i];
                      conflictVal = val;
                      db.cache.unpinPageSync(
                        rowTable.filePath,
                        ptr.pageId,
                        isDirty: false,
                      );
                      break;
                    }
                  }
                }
                db.cache.unpinPageSync(
                  rowTable.filePath,
                  ptr.pageId,
                  isDirty: false,
                );
                if (conflictFound) break;
              }
              checkedWithIndex = true;
            }
          }

          if (!checkedWithIndex && !conflictFound) {
            // Fallback: sequential scan check
            final rowTable = _rowTableCache.putIfAbsent(
              tableName,
              () => RowTableFile(
                cache: db.cache,
                tableName: schema.name,
                dbDirectory: db.directory,
              ),
            );
            final pager = db.cache.getOrCreatePager(rowTable.filePath);
            final pageCount = pager.getPageCountSync();
            for (int pageId = 0; pageId < pageCount; pageId++) {
              final page = db.cache.pinPageSync(rowTable.filePath, pageId);
              final rowCount = SlottedPageHelper.getRowCount(page);
              for (int slotId = 0; slotId < rowCount; slotId++) {
                final recBytes = SlottedPageHelper.getRecord(page, slotId);
                if (recBytes != null) {
                  List<DbValue>? existingRow;
                  try {
                    final mvccRecord = MvccRecord.fromBytes(recBytes);
                    final currentTx = db.cache.currentMvccTx;
                    final txManager = db.cache.mvccTxManager;
                    final currentTxId = currentTx?.txId ?? 0;
                    final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
                    if (txManager.isVisible(
                      mvccRecord.xmin,
                      mvccRecord.xmax,
                      currentTxId,
                      activeTxIds,
                    )) {
                      existingRow = RecordSerializer.deserializeRow(
                        mvccRecord.rowData,
                      );
                    }
                  } catch (_) {
                    existingRow = RecordSerializer.deserializeRow(recBytes);
                  }
                  if (existingRow == null) continue;
                  if (i < existingRow.length) {
                    final existingVal = existingRow[i];
                    if (existingVal.compareTo(val) == 0) {
                      conflictFound = true;
                      conflictPageId = pageId;
                      conflictSlotId = slotId;
                      conflictingRowValues = existingRow;
                      conflictCol = schema.columnNames[i];
                      conflictVal = val;
                      db.cache.unpinPageSync(
                        rowTable.filePath,
                        pageId,
                        isDirty: false,
                      );
                      break;
                    }
                  }
                }
              }
              if (!conflictFound) {
                db.cache.unpinPageSync(rowTable.filePath, pageId, isDirty: false);
              }
              if (conflictFound) break;
            }
          }
          if (conflictFound) break;
        }
      }

      if (conflictFound) {
        if (stmt.onConflictDoNothing) {
          return QueryResult(
            columns: [],
            rows: [],
            message: "0 rows inserted (conflict ignored).",
          );
        }

        if ((stmt.isReplace || stmt.updateAssignments != null) &&
            conflictPageId != null &&
            conflictSlotId != null &&
            conflictingRowValues != null) {
          final rowTable = _rowTableCache.putIfAbsent(
            tableName,
            () => RowTableFile(
              cache: db.cache,
              tableName: schema.name,
              dbDirectory: db.directory,
            ),
          );
          final currentTx = db.cache.currentMvccTx;
          final currentTxId = currentTx?.txId ?? 1;

          List<DbValue> targetRowValues = rowValues;
          if (stmt.updateAssignments != null &&
              stmt.updateAssignments!.isNotEmpty) {
            final updated = List<DbValue>.from(conflictingRowValues);
            final env = <String, DbValue>{};
            for (int c = 0; c < schema.columnNames.length; c++) {
              final col = schema.columnNames[c].toLowerCase();
              env[col] = conflictingRowValues[c];
              env['$tableName.$col'] = conflictingRowValues[c];
              env['excluded.$col'] = rowValues[c];
            }
            stmt.updateAssignments!.forEach((colName, expr) {
              final colIdx = schema.columnNamesLower.indexOf(
                colName.toLowerCase(),
              );
              if (colIdx != -1) {
                final closure = JitCompiler.compile(expr);
                final newVal = closure(env);
                updated[colIdx] = _coerceDbValue(
                  newVal,
                  schema.columnTypes[colIdx],
                  schema.columnNames[colIdx],
                );
              }
            });
            targetRowValues = updated;
          }

          // Delete old record version
          rowTable.deleteRecordSync(
            conflictPageId,
            conflictSlotId,
            currentTxId,
          );

          // Insert updated record version
          final newPtr = rowTable.insertSync(
            targetRowValues,
            xmin: currentTxId,
          );

          // Queue updated index pointers
          final tableIndexes = db.catalog.getIndexesForTable(tableName);
          for (final idx in tableIndexes) {
            final indexName = _indexFileNameCache.putIfAbsent(
              idx,
              () => idx.name.toLowerCase(),
            );
            final rawCols = idx.columnName.split(',');
            final keyList = <double>[];
            for (int c = 0; c < rawCols.length; c++) {
              final col = rawCols[c].trim().toLowerCase();
              final cIdx = schema.columnNames.indexWhere(
                (n) => n.toLowerCase() == col,
              );
              if (cIdx != -1) {
                final v = targetRowValues[cIdx];
                double? dKey;
                if (v is DbInt) {
                  dKey = v.value.toDouble();
                } else if (v is DbDouble) {
                  dKey = v.value;
                } else if (v is DbText) {
                  dKey = BTreeIndex.stringToKey(v.value);
                }
                if (dKey != null) {
                  keyList.add(dKey);
                }
              }
            }
            if (keyList.isNotEmpty) {
              _delayedIndexUpdates.add(
                _IndexUpdate(
                  indexName: indexName,
                  tableName: tableName,
                  columnName: idx.columnName,
                  key: keyList,
                  pageId: newPtr.pageId,
                  slotId: newPtr.slotId,
                ),
              );
            }
          }

          _flushDelayedIndexUpdates();
          _flushActiveTablePages();
          return QueryResult(
            columns: [],
            rows: [],
            message: stmt.isReplace
                ? "1 row replaced into table '${stmt.tableName}'."
                : "1 row updated (on conflict).",
          );
        }

        throw Exception(
          "Unique constraint violation: value '${conflictVal.toString()}' already exists in unique column '$conflictCol'.",
        );
      }
    }

    // Enforce FOREIGN KEY references constraints on insert
    if (schema.hasForeignKeys) {
      for (int i = 0; i < schema.columnNames.length; i++) {
        final refTable = schema.columnReferencesTable[i];
        final refCol = schema.columnReferencesColumn[i];
        if (refTable != null && refCol != null) {
          final val = rowValues[i];
          if (val is DbNull)
            continue; // Null foreign keys are allowed (unless also primary key/not null)

          final refSchema = db.catalog.getTableSchema(refTable);
          if (refSchema == null) {
            throw Exception(
              "Foreign key constraint error: referenced table '$refTable' does not exist.",
            );
          }
          final refColIdx = refSchema.columnNamesLower.indexOf(
            refCol.toLowerCase(),
          );
          if (refColIdx == -1) {
            throw Exception(
              "Foreign key constraint error: referenced column '$refCol' does not exist in table '$refTable'.",
            );
          }

          final idx = db.catalog.getIndexForColumn(refTable, refCol);
          bool verifiedWithIndex = false;
          if (idx != null && (val is DbInt || val is DbDouble)) {
            final double? dKey = val is DbInt
                ? val.value.toDouble()
                : (val is DbDouble ? val.value : null);
            if (dKey != null) {
              final btree = db.getOrInitIndexSync(idx.name);
              final ptr = btree.searchSync([dKey]);
              if (ptr != null) {
                verifiedWithIndex = true;
              }
            }
          }

          if (!verifiedWithIndex) {
            // Sequential scan verification
            final refRowTable = _rowTableCache.putIfAbsent(
              refTable.toLowerCase(),
              () => RowTableFile(
                cache: db.cache,
                tableName: refSchema.name,
                dbDirectory: db.directory,
              ),
            );
            final pager = db.cache.getOrCreatePager(refRowTable.filePath);
            final pageCount = pager.getPageCountSync();
            bool found = false;
            for (int pageId = 0; pageId < pageCount; pageId++) {
              final page = db.cache.pinPageSync(refRowTable.filePath, pageId);
              final rowCount = SlottedPageHelper.getRowCount(page);
              for (int slotId = 0; slotId < rowCount; slotId++) {
                final recBytes = SlottedPageHelper.getRecord(page, slotId);
                if (recBytes != null) {
                  List<DbValue>? refRow;
                  try {
                    final mvccRecord = MvccRecord.fromBytes(recBytes);
                    final currentTx = db.cache.currentMvccTx;
                    final txManager = db.cache.mvccTxManager;
                    final currentTxId = currentTx?.txId ?? 0;
                    final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
                    if (txManager.isVisible(
                      mvccRecord.xmin,
                      mvccRecord.xmax,
                      currentTxId,
                      activeTxIds,
                    )) {
                      refRow = RecordSerializer.deserializeRow(
                        mvccRecord.rowData,
                      );
                    }
                  } catch (_) {
                    refRow = RecordSerializer.deserializeRow(recBytes);
                  }
                  if (refRow == null) continue;
                  if (refColIdx < refRow.length) {
                    final refVal = refRow[refColIdx];
                    if (refVal.compareTo(val) == 0) {
                      found = true;
                      break;
                    }
                  }
                }
              }
              db.cache.unpinPageSync(
                refRowTable.filePath,
                pageId,
                isDirty: false,
              );
              if (found) break;
            }
            if (!found) {
              throw Exception(
                "Foreign key constraint violation: value '${val.toString()}' in column '${schema.columnNames[i]}' does not exist in referenced column '$refTable($refCol)'.",
              );
            }
          }
        }
      }
    }

    int recordPageId = 0;
    int recordSlotId = 0;

    final autoWal = db.cache.useWal &&
        !db.cache.isTransactionActive &&
        db.directory != ':memory:' &&
        !identical(0, 0.0);
    if (autoWal) {
      db.cache.startDmlAutoCommitWal();
    }
    try {
      if (schema.isColumnar) {
        final colTable = _colTableCache.putIfAbsent(
          tableName,
          () => ColumnTableFile(
            cache: db.cache,
            tableName: schema.name,
            dbDirectory: db.directory,
            schema: schema,
          ),
        );
        final logicalRow = colTable.insertSync(rowValues);
        recordPageId = logicalRow >> 16;
        recordSlotId = logicalRow & 0xFFFF;
      } else {
        final rowTable = _rowTableCache.putIfAbsent(
          tableName,
          () => RowTableFile(
            cache: db.cache,
            tableName: schema.name,
            dbDirectory: db.directory,
          ),
        );

        final currentTxId = db.cache.currentMvccTx?.txId ?? 0;
        final pointer = rowTable.insertSync(rowValues, xmin: currentTxId);
        recordPageId = pointer.pageId;
        recordSlotId = pointer.slotId;
      }
      if (autoWal) {
        db.cache.commitTransaction();
      }
    } catch (_) {
      if (autoWal) {
        db.cache.rollbackTransactionSync(db.catalog);
      }
      rethrow;
    }

    // Update table statistics
    final stats = db.catalog.getOrCreateStats(tableName);
    stats.rowCount++;

    // Update B+ Tree indexes if present (Delayed WAL-style index updates)
    final tableIndexes = db.catalog.getIndexesForTable(tableName);
    for (final idx in tableIndexes) {
      final indexName = _indexFileNameCache.putIfAbsent(
        idx,
        () => idx.name.toLowerCase(),
      );
      final indexCols = idx.columnName.split(',');
      final List<double> compositeKey = [];
      bool hasAllKeys = true;
      for (final col in indexCols) {
        final colClean = col.trim().toLowerCase();
        final cIdx = schema.columnNamesLower.indexOf(colClean);
        if (cIdx == -1) {
          hasAllKeys = false;
          break;
        }
        final keyVal = rowValues[cIdx];
        double? dKey;
        if (keyVal is DbInt) {
          dKey = keyVal.value.toDouble();
        } else if (keyVal is DbDouble) {
          dKey = keyVal.value;
        } else if (keyVal is DbText) {
          dKey = BTreeIndex.stringToKey(keyVal.value);
        }
        if (dKey == null) {
          hasAllKeys = false;
          break;
        }
        compositeKey.add(dKey);
      }
      if (idx.usingMethod == 'fts') {
        final cIdx = schema.columnNamesLower.indexOf(
          idx.columnName.toLowerCase(),
        );
        if (cIdx != -1 && cIdx < rowValues.length) {
          final val = rowValues[cIdx];
          if (val is DbText) {
            final ftsFile = '${db.directory}/${idx.name.toLowerCase()}.fts';
            final fts = FtsIndex(
              indexPath: ftsFile,
              autoSave: true,
              encryptionKey: db.cache.encryptionKey,
              authKey: db.cache.authKey,
            );
            fts.initSync();
            fts.addDocumentSync(val.value, recordPageId, recordSlotId);
          }
        }
      } else if (idx.usingMethod == 'trigram') {
        final cIdx = schema.columnNamesLower.indexOf(
          idx.columnName.toLowerCase(),
        );
        if (cIdx != -1 && cIdx < rowValues.length) {
          final val = rowValues[cIdx];
          if (val is DbText) {
            final trgmFile = '${db.directory}/${idx.name.toLowerCase()}.trgm';
            final trgm = TrigramIndex(
              indexPath: trgmFile,
              encryptionKey: db.cache.encryptionKey,
              authKey: db.cache.authKey,
            );
            trgm.initSync();
            trgm.addDocumentSync(val.value, recordPageId, recordSlotId);
          }
        }
      } else if ((idx.usingMethod?.replaceAll('_', '').toLowerCase() ?? '') ==
              'ivf' ||
          (idx.usingMethod?.replaceAll('_', '').toLowerCase() ?? '') ==
              'ivfflat') {
        final cIdx = schema.columnNamesLower.indexOf(
          idx.columnName.toLowerCase(),
        );
        if (cIdx != -1 && cIdx < rowValues.length) {
          final val = rowValues[cIdx];
          if (val is DbVector) {
            final indexFile =
                '${db.directory}/${idx.name.toLowerCase()}.ivf_flat';
            final ivf = IvfFlatIndex(
              indexPath: indexFile,
              autoSave: false,
              encryptionKey: db.cache.encryptionKey,
              authKey: db.cache.authKey,
            );
            ivf.initSync();
            ivf.insertSync(val, recordPageId, recordSlotId);
            ivf.saveSync();
          }
        }
      } else if (idx.usingMethod == 'hnsw') {
        final cIdx = schema.columnNamesLower.indexOf(
          idx.columnName.toLowerCase(),
        );
        if (cIdx != -1 && cIdx < rowValues.length) {
          final val = rowValues[cIdx];
          if (val is DbVector) {
            final indexFile = '${db.directory}/${idx.name.toLowerCase()}.hnsw';
            final hnsw = _hnswCache.putIfAbsent(indexFile, () {
              final h = HnswIndex(
                indexPath: indexFile,
                autoSave: false,
                encryptionKey: db.cache.encryptionKey,
                authKey: db.cache.authKey,
              );
              h.initSync();
              return h;
            });
            hnsw.insertSync(val, recordPageId, recordSlotId);
            _dirtyHnswIndexes.add(indexFile);
          }
        }
      } else if (hasAllKeys && compositeKey.length == indexCols.length) {
        _delayedIndexUpdates.add(
          _IndexUpdate(
            indexName: indexName,
            tableName: tableName,
            columnName: idx.columnName.toLowerCase(),
            key: compositeKey,
            pageId: recordPageId,
            slotId: recordSlotId,
          ),
        );
      }
    }

    // Execute AFTER INSERT triggers
    final afterTriggers = db.catalog.getTriggersForTable(
      tableName,
      'AFTER',
      'INSERT',
    );
    for (final trig in afterTriggers) {
      _executeTriggerSync(trig, schema, rowValues);
    }

    db.notifyTableMutated(tableName);
    return QueryResult(
      columns: [],
      rows: [],
      message: "1 row inserted successfully.",
    );
  }

  QueryResult _executeDelete(DeleteStmt stmt) {
    if (!db.catalog.hasPrivilege(currentUser, stmt.tableName, 'delete')) {
      throw Exception(
        "Permission denied: DELETE privilege required on table '${stmt.tableName}' for user '$currentUser'.",
      );
    }
    _flushDelayedIndexUpdates();
    final tableName = stmt.tableName.toLowerCase();
    final schema = db.catalog.getTableSchema(tableName);
    if (schema == null) {
      throw Exception("Table '$tableName' does not exist.");
    }
    if (schema.isColumnar) {
      throw Exception("Deletes are not supported on columnar tables.");
    }

    final hasReferencing = _isTableReferencedByAnyForeignKey(schema.name);
    final wasTxActive = db.cache.isTransactionActive;
    final needsTx = wasTxActive || hasReferencing;
    if (needsTx && !wasTxActive) {
      db.cache.startTransaction(db.catalog);
    }

    int currentTxId = needsTx
        ? (db.cache.currentMvccTx?.txId ?? 0)
        : db.cache.mvccTxManager.allocateCommittedTxId();
    int deletedCount = 0;

    try {
      final rowTable = _rowTableCache.putIfAbsent(
        tableName,
        () => RowTableFile(
          cache: db.cache,
          tableName: schema.name,
          dbDirectory: db.directory,
        ),
      );

      final pager = rowTable.pager;

      // Fast-path for tables without referencing foreign keys (zero heap allocation, batch page pinning)
      if (!hasReferencing) {
        final cond = stmt.whereCondition;
        IndexRange? range;
        if (cond != null) {
          range = db.planner.planIndexRange(tableName, cond);
        }

        final currentTx = db.cache.currentMvccTx;
        final txManager = db.cache.mvccTxManager;
        final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
        final fastMvcc = !wasTxActive &&
            activeTxIds.isEmpty &&
            !txManager.hasActiveTx &&
            !txManager.hasAbortedTx;

        if (range != null) {
          final btree = db.getOrInitIndexSync(
            range.indexSchema.name.toLowerCase(),
          );
          final packed = btree.searchRangePackedSync(range.low, range.high);

          int curPageId = -1;
          Page? curPage;
          ByteData? curByteData;
          bool curPageDirty = false;

          for (int i = 0; i < packed.length; i++) {
            final p = packed[i];
            final pageId = (p >> 32) & 0xFFFFFFFF;
            final slotId = p & 0xFFFFFFFF;

            if (pageId != curPageId) {
              if (curPage != null) {
                db.cache.unpinPage(curPage, isDirty: curPageDirty);
              }
              curPageId = pageId;
              curPage = db.cache.pinPagerPageSync(pager, pageId);
              curByteData = curPage.byteData;
              curPageDirty = false;
            }

            final bData = curByteData!;
            final slotOffset = SlottedPageHelper.headerSize + slotId * 4;
            final offset = bData.getUint16(slotOffset);
            if (offset >= 4096) continue;

            final xmax = bData.getUint32(offset + 4);
            final bool isVis;
            if (fastMvcc) {
              isVis = xmax == 0;
            } else {
              final xmin = bData.getUint32(offset);
              isVis = txManager.isVisible(xmin, xmax, currentTxId, activeTxIds);
            }
            if (isVis) {
              if (!curPageDirty) {
                if (needsTx) {
                  db.cache.logPageBeforeModifySync(rowTable.filePath, pageId);
                }
                curPageDirty = true;
              }
              bData.setUint32(offset + 4, currentTxId);
              curPage!.isDirty = true;
              deletedCount++;
            }
          }

          if (curPage != null) {
            db.cache.unpinPage(curPage, isDirty: curPageDirty);
          }
        } else {
          // Sequential scan fast path
          final pageCount = pager.getPageCountSync();
          for (int pageId = 0; pageId < pageCount; pageId++) {
            final page = db.cache.pinPagerPageSync(pager, pageId);
            final rowCount = SlottedPageHelper.getRowCount(page);
            bool pageDirty = false;

            for (int slotId = 0; slotId < rowCount; slotId++) {
              final recBytes = SlottedPageHelper.getRecord(page, slotId);
              if (recBytes != null) {
                final slotOffset = SlottedPageHelper.headerSize + slotId * 4;
                final offset = page.byteData.getUint16(slotOffset);
                if (offset >= 4096) continue;

                final xmin = page.byteData.getUint32(offset);
                final xmax = page.byteData.getUint32(offset + 4);
                if (!txManager.isVisible(xmin, xmax, needsTx ? currentTxId : 0, activeTxIds)) continue;

                bool matches = true;
                if (stmt.whereCondition != null) {
                  final mvccRecord = MvccRecord.fromBytes(recBytes);
                  final rowValues = RecordSerializer.deserializeRow(mvccRecord.rowData);
                  final keyToIndex = _schemaKeyToIndexCache.putIfAbsent(
                    schema.name.toLowerCase(),
                    () {
                      final map = <String, int>{};
                      for (int i = 0; i < schema.columnNames.length; i++) {
                        map['${schema.name}.${schema.columnNames[i]}'] = i;
                        map[schema.columnNames[i]] = i;
                      }
                      return map;
                    },
                  );
                  final rowMap = RowMap(rowValues, keyToIndex);
                  final condFn = _jitCache.putIfAbsent(
                    stmt.whereCondition!,
                    () => JitCompiler.compile(stmt.whereCondition!),
                  );
                  final condVal = condFn(rowMap);
                  matches =
                      (condVal is DbBool && condVal.value) ||
                      (condVal is DbInt && condVal.value == 1) ||
                      (condVal is DbDouble && condVal.value > 0.0);
                }

                if (matches) {
                  if (!pageDirty) {
                    if (needsTx) {
                      db.cache.logPageBeforeModifySync(rowTable.filePath, pageId);
                    }
                    pageDirty = true;
                  }
                  page.byteData.setUint32(offset + 4, currentTxId);
                  page.isDirty = true;
                  deletedCount++;
                }
              }
            }

            db.cache.unpinPage(page, isDirty: pageDirty);
          }
        }

        final stats = db.catalog.getOrCreateStats(schema.name);
        stats.rowCount = (stats.rowCount > deletedCount) ? stats.rowCount - deletedCount : 0;
      } else {
        final pageCount = pager.getPageCountSync();
        // Fallback with FK cascade tracking
        final toDelete = <_DeleteTarget>[];
        final cond = stmt.whereCondition;
        IndexRange? range;
        if (cond != null) {
          range = db.planner.planIndexRange(tableName, cond);
        }

        if (range != null) {
          final btree = db.getOrInitIndexSync(
            range.indexSchema.name.toLowerCase(),
          );
          final packed = btree.searchRangePackedSync(range.low, range.high);
          int curPageId = -1;
          Page? curPage;

          for (int i = 0; i < packed.length; i++) {
            final p = packed[i];
            final pageId = (p >> 32) & 0xFFFFFFFF;
            final slotId = p & 0xFFFFFFFF;

            if (pageId != curPageId) {
              if (curPage != null) {
                db.cache.unpinPageSync(rowTable.filePath, curPageId, isDirty: false);
              }
              curPageId = pageId;
              curPage = db.cache.pinPageSync(rowTable.filePath, pageId);
            }

            final recBytes = SlottedPageHelper.getRecord(curPage!, slotId);
            if (recBytes != null) {
              List<DbValue>? rowValues;
              try {
                final mvccRecord = MvccRecord.fromBytes(recBytes);
                final currentTx = db.cache.currentMvccTx;
                final txManager = db.cache.mvccTxManager;
                final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
                if (txManager.isVisible(
                  mvccRecord.xmin,
                  mvccRecord.xmax,
                  currentTxId,
                  activeTxIds,
                )) {
                  rowValues = RecordSerializer.deserializeRow(mvccRecord.rowData);
                }
              } catch (_) {
                rowValues = RecordSerializer.deserializeRow(recBytes);
              }
              if (rowValues != null) {
                toDelete.add(_DeleteTarget(pageId, slotId, rowValues));
              }
            }
          }
          if (curPage != null) {
            db.cache.unpinPageSync(rowTable.filePath, curPageId, isDirty: false);
          }
        } else {
          for (int pageId = 0; pageId < pageCount; pageId++) {
            final page = db.cache.pinPageSync(rowTable.filePath, pageId);
            final rowCount = SlottedPageHelper.getRowCount(page);
            for (int slotId = 0; slotId < rowCount; slotId++) {
              final recBytes = SlottedPageHelper.getRecord(page, slotId);
              if (recBytes != null) {
                List<DbValue>? rowValues;
                try {
                  final mvccRecord = MvccRecord.fromBytes(recBytes);
                  final currentTx = db.cache.currentMvccTx;
                  final txManager = db.cache.mvccTxManager;
                  final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
                  if (txManager.isVisible(
                    mvccRecord.xmin,
                    mvccRecord.xmax,
                    currentTxId,
                    activeTxIds,
                  )) {
                    rowValues = RecordSerializer.deserializeRow(
                      mvccRecord.rowData,
                    );
                  }
                } catch (_) {
                  rowValues = RecordSerializer.deserializeRow(recBytes);
                }

                if (rowValues != null) {
                  bool matches = true;
                  if (stmt.whereCondition != null) {
                    final keyToIndex = _schemaKeyToIndexCache.putIfAbsent(
                      schema.name.toLowerCase(),
                      () {
                        final map = <String, int>{};
                        for (int i = 0; i < schema.columnNames.length; i++) {
                          map['${schema.name}.${schema.columnNames[i]}'] = i;
                          map[schema.columnNames[i]] = i;
                        }
                        return map;
                      },
                    );
                    final rowMap = RowMap(rowValues, keyToIndex);
                    final condFn = _jitCache.putIfAbsent(
                      stmt.whereCondition!,
                      () => JitCompiler.compile(stmt.whereCondition!),
                    );
                    final condVal = condFn(rowMap);
                    matches =
                        (condVal is DbBool && condVal.value) ||
                        (condVal is DbInt && condVal.value == 1) ||
                        (condVal is DbDouble && condVal.value > 0.0);
                  }

                  if (matches) {
                    toDelete.add(_DeleteTarget(pageId, slotId, rowValues));
                  }
                }
              }
            }
            db.cache.unpinPageSync(rowTable.filePath, pageId, isDirty: false);
          }
        }

        final stats = db.catalog.getOrCreateStats(schema.name);
        final visitedTables = <String>{};
        for (final target in toDelete) {
          rowTable.deleteRecordSync(target.pageId, target.slotId, currentTxId);
          deletedCount++;

          stats.rowCount = (stats.rowCount > 0) ? stats.rowCount - 1 : 0;

          for (int k = 0; k < schema.columnNames.length; k++) {
            _cascadeDeleteSync(
              schema.name,
              schema.columnNames[k],
              target.rowValues[k],
              currentTxId,
              visitedTables,
            );
          }
        }
      }

      if (needsTx && !wasTxActive) {
        db.cache.commitTransaction();
      }

      db.notifyTableMutated(tableName);
      return QueryResult(
        columns: [],
        rows: [],
        message: "$deletedCount rows deleted successfully.",
      );
    } catch (e) {
      if (needsTx && !wasTxActive) {
        db.cache.rollbackTransactionSync(db.catalog);
      }
      rethrow;
    }
  }

  QueryResult _executeUpdate(UpdateStmt stmt) {
    if (!db.catalog.hasPrivilege(currentUser, stmt.tableName, 'update')) {
      throw Exception(
        "Permission denied: UPDATE privilege required on table '${stmt.tableName}' for user '$currentUser'.",
      );
    }
    _flushDelayedIndexUpdates();
    final tableName = stmt.tableName.toLowerCase();
    final schema = db.catalog.getTableSchema(tableName);
    if (schema == null) {
      throw Exception("Table '$tableName' does not exist.");
    }
    if (schema.isColumnar) {
      throw Exception("Updates are not supported on columnar tables.");
    }

    final colIndex = schema.columnNames.indexWhere(
      (c) => c.toLowerCase() == stmt.columnName.toLowerCase(),
    );
    if (colIndex == -1) {
      throw Exception(
        "Column '${stmt.columnName}' does not exist on table '$tableName'.",
      );
    }

    final wasTxActive = db.cache.isTransactionActive;
    final cond = stmt.whereCondition;
    IndexRange? range;
    if (cond != null) {
      range = db.planner.planIndexRange(tableName, cond);
    }

    final tableIndexes = db.catalog.getIndexesForTable(tableName);
    final targetColLower = stmt.columnName.toLowerCase();
    bool isIndexedCol = false;
    for (int i = 0; i < tableIndexes.length; i++) {
      final cols = tableIndexes[i].columnName.split(',');
      for (int j = 0; j < cols.length; j++) {
        if (cols[j].trim().toLowerCase() == targetColLower) {
          isIndexedCol = true;
          break;
        }
      }
      if (isIndexedCol) break;
    }
    final beforeUpdTriggers = db.catalog.getTriggersForTable(
      tableName,
      'BEFORE',
      'UPDATE',
    );
    final afterUpdTriggers = db.catalog.getTriggersForTable(
      tableName,
      'AFTER',
      'UPDATE',
    );
    bool hasCheckExpr = false;
    for (int i = 0; i < schema.columnCheckExpressions.length; i++) {
      if (schema.columnCheckExpressions[i] != null) {
        hasCheckExpr = true;
        break;
      }
    }
    final isConstrainedCol = schema.columnPrimaryKey[colIndex] ||
        schema.columnUnique[colIndex] ||
        (colIndex < schema.columnNotNull.length && schema.columnNotNull[colIndex]) ||
        schema.columnReferencesTable[colIndex] != null;
    final isLiteralExpr = stmt.valueExpr is LiteralExpr;
    final canFastAutoCommit = !wasTxActive &&
        range != null &&
        !isIndexedCol &&
        isLiteralExpr &&
        beforeUpdTriggers.isEmpty &&
        afterUpdTriggers.isEmpty &&
        !hasCheckExpr &&
        !isConstrainedCol;
    final needsTx = !canFastAutoCommit;
    if (needsTx && !wasTxActive) {
      db.cache.startTransaction(db.catalog);
    }

    int currentTxId = needsTx ? (db.cache.currentMvccTx?.txId ?? 0) : 0;
    int updatedCount = 0;

    try {
      final rowTable = db.planner.getOrInitRowTableSync(schema.name);
      final pager = rowTable.pager;

      if (range != null && !isIndexedCol) {
        final btree = db.getOrInitIndexSync(
          range.indexSchema.name.toLowerCase(),
        );
        final packed = btree.searchRangePackedSync(range.low, range.high);

        final expectedType = schema.columnTypes[colIndex];
        JitClosure? valFn;
        Map<String, int>? keyToIndex;

        final currentTx = db.cache.currentMvccTx;
        final txManager = db.cache.mvccTxManager;
        final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
        final fastMvcc = !wasTxActive &&
            activeTxIds.isEmpty &&
            !txManager.hasActiveTx &&
            !txManager.hasAbortedTx;

        int curPageId = -1;
        Page? curPage;
        ByteData? curByteData;
        bool curPageDirty = false;

        Uint8List? precomputedCellBytes;
        final hasTriggers = beforeUpdTriggers.isNotEmpty;
        if (isLiteralExpr) {
          final rawLit = (stmt.valueExpr as LiteralExpr).value;
          DbValue litVal;
          if (rawLit is int) {
            litVal = DbInt(rawLit);
          } else if (rawLit is double) {
            litVal = DbDouble(rawLit);
          } else if (rawLit is String) {
            litVal = DbText(rawLit);
          } else if (rawLit is bool) {
            litVal = DbBool(rawLit);
          } else {
            litVal = const DbNull();
          }
          if (litVal is! DbNull && litVal.type != expectedType) {
            if (expectedType == DataType.double && litVal is DbInt) {
              litVal = DbDouble(litVal.value.toDouble());
            } else if (expectedType == DataType.json && litVal is DbText) {
              try {
                litVal = DbJson(json.decode(litVal.value));
              } catch (_) {}
            }
          }
          precomputedCellBytes = RecordSerializer.serializeCell(litVal);
        }

        for (int i = 0; i < packed.length; i++) {
          final p = packed[i];
          final pageId = (p >> 32) & 0xFFFFFFFF;
          final slotId = p & 0xFFFFFFFF;

          if (pageId != curPageId) {
            if (curPage != null) {
              db.cache.unpinPage(curPage, isDirty: curPageDirty);
            }
            curPageId = pageId;
            curPage = db.cache.pinPagerPageSync(pager, pageId);
            curByteData = curPage.byteData;
            curPageDirty = false;
          }

          final page = curPage!;
          final data = curByteData!;
          final slotOffset = SlottedPageHelper.headerSize + slotId * 4;
          final oldOffset = data.getUint16(slotOffset);
          final oldLen = data.getUint16(slotOffset + 2);
          if (oldOffset >= 4096 || oldLen < 12 || oldOffset + oldLen > page.data.length) continue;

          final xmax = data.getUint32(oldOffset + 4);
          int xmin = 0;
          if (fastMvcc) {
            if (xmax != 0) continue;
          } else {
            xmin = data.getUint32(oldOffset);
            if (!txManager.isVisible(xmin, xmax, currentTxId, activeTxIds)) continue;
          }

          final canInPlace = !wasTxActive || xmin == currentTxId;
          if (canInPlace &&
              isLiteralExpr &&
              !hasTriggers &&
              !hasCheckExpr &&
              !isConstrainedCol &&
              precomputedCellBytes != null) {
            if (page.data[oldOffset + 12] == RecordSerializer.compactMagic) {
              final cCount = page.data[oldOffset + 13];
              if (colIndex < cCount && precomputedCellBytes.length == 9 && precomputedCellBytes[0] == 2) {
                final typesStart = oldOffset + 14;
                if (page.data[typesStart + colIndex] == 8) {
                  int off = typesStart + cCount;
                  for (int k = 0; k < colIndex; k++) {
                    off += RecordSerializer.compactSerialLen[page.data[typesStart + k]];
                  }
                  if (!curPageDirty) {
                    if (needsTx) {
                      db.cache.logPageBeforeModifySync(rowTable.filePath, curPageId);
                    }
                    curPageDirty = true;
                  }
                  page.data.setRange(off, off + 8, precomputedCellBytes, 1);
                  page.isDirty = true;
                  updatedCount++;
                  continue;
                }
              }
            } else {
              final count = data.getUint16(oldOffset + 12);
              if (colIndex < count) {
                final relOffset = data.getUint16(oldOffset + 14 + colIndex * 2);
                final absOffset = oldOffset + 12 + relOffset;
                final nextRelOffset = (colIndex + 1 < count)
                    ? data.getUint16(oldOffset + 14 + (colIndex + 1) * 2)
                    : (oldLen - 12);
                final oldCellLen = (oldOffset + 12 + nextRelOffset) - absOffset;
                if (precomputedCellBytes.length == oldCellLen) {
                  if (!curPageDirty) {
                    if (needsTx) {
                      db.cache.logPageBeforeModifySync(rowTable.filePath, curPageId);
                    }
                    curPageDirty = true;
                  }
                  page.data.setRange(absOffset, absOffset + oldCellLen, precomputedCellBytes);
                  page.isDirty = true;
                  updatedCount++;
                  continue;
                }
              }
            }
            final patchedLen = RecordSerializer.patchMvccRowDirect(
              dest: sharedTempBuffer,
              srcData: data,
              srcBytes: page.data,
              srcOffset: oldOffset,
              srcLen: oldLen,
              colIndex: colIndex,
              newColBytes: precomputedCellBytes,
            );
            if (patchedLen > 0) {
              if (patchedLen <= oldLen) {
                if (!curPageDirty) {
                  if (needsTx) {
                    db.cache.logPageBeforeModifySync(rowTable.filePath, curPageId);
                  }
                  curPageDirty = true;
                }
                page.data.setRange(oldOffset, oldOffset + patchedLen, sharedTempBuffer, 0);
                data.setUint16(slotOffset + 2, patchedLen);
                page.isDirty = true;
                updatedCount++;
                continue;
              } else {
                final extraNeeded = patchedLen - oldLen;
                final pData = page.data;
                final freeSpaceOffset = (pData[3] << 8) | pData[4];
                final rowCount = (pData[1] << 8) | pData[2];
                final slotEnd = 5 + rowCount * 4;
                if (freeSpaceOffset - slotEnd >= extraNeeded) {
                  if (!curPageDirty) {
                    if (needsTx) {
                      db.cache.logPageBeforeModifySync(rowTable.filePath, curPageId);
                    }
                    curPageDirty = true;
                  }
                  final newFreeSpace = freeSpaceOffset - extraNeeded;
                  if (oldOffset > freeSpaceOffset) {
                    pData.setRange(newFreeSpace, oldOffset - extraNeeded, pData, freeSpaceOffset);
                  }
                  for (int s = 0; s < rowCount; s++) {
                    final sOff = 5 + s * 4;
                    final recOff = (pData[sOff] << 8) | pData[sOff + 1];
                    final recLen = (pData[sOff + 2] << 8) | pData[sOff + 3];
                    if (recLen > 0 && recOff >= freeSpaceOffset && recOff < oldOffset) {
                      final nOff = recOff - extraNeeded;
                      pData[sOff] = (nOff >> 8) & 0xFF;
                      pData[sOff + 1] = nOff & 0xFF;
                    }
                  }
                  final newOffset = oldOffset - extraNeeded;
                  pData.setRange(newOffset, newOffset + patchedLen, sharedTempBuffer, 0);
                  pData[slotOffset] = (newOffset >> 8) & 0xFF;
                  pData[slotOffset + 1] = newOffset & 0xFF;
                  pData[slotOffset + 2] = (patchedLen >> 8) & 0xFF;
                  pData[slotOffset + 3] = patchedLen & 0xFF;
                  pData[3] = (newFreeSpace >> 8) & 0xFF;
                  pData[4] = newFreeSpace & 0xFF;
                  page.freeSpaceOffset = newFreeSpace;
                  page.isDirty = true;
                  updatedCount++;
                  continue;
                }
              }
            }
          }

          final rowValues = RecordSerializer.deserializeRowFromView(
            data,
            oldOffset + 12,
            oldLen - 12,
            schema.columnNames.length,
            rowTable.toastManager,
          );

          keyToIndex ??= _schemaKeyToIndexCache.putIfAbsent(
            schema.name.toLowerCase(),
            () {
              final map = <String, int>{};
              for (int i = 0; i < schema.columnNames.length; i++) {
                map['${schema.name}.${schema.columnNames[i]}'] = i;
                map[schema.columnNames[i]] = i;
              }
              return map;
            },
          );
          valFn ??= _jitCache.putIfAbsent(
            stmt.valueExpr,
            () => JitCompiler.compile(stmt.valueExpr),
          );
          final rowMap = RowMap(rowValues, keyToIndex);
          final newVal = valFn(rowMap);
          var coercedVal = newVal;
          if (coercedVal is! DbNull && coercedVal.type != expectedType) {
            if (expectedType == DataType.double && coercedVal is DbInt) {
              coercedVal = DbDouble(coercedVal.value.toDouble());
            } else if (expectedType == DataType.json && coercedVal is DbText) {
              try {
                coercedVal = DbJson(json.decode(coercedVal.value));
              } catch (_) {}
            }
          }

          final newRowValues = List<DbValue>.from(rowValues);
          while (newRowValues.length < schema.columnNames.length) {
            final idx = newRowValues.length;
            final defExpr = idx < schema.columnDefaultValues.length
                ? schema.columnDefaultValues[idx]
                : null;
            newRowValues.add(
              defExpr != null
                  ? JitCompiler.compile(defExpr)(_env)
                  : const DbNull(),
            );
          }
          newRowValues[colIndex] = coercedVal;

          for (final trig in beforeUpdTriggers) {
            _executeTriggerSync(trig, schema, newRowValues);
          }
          _validateRowConstraints(schema, newRowValues);

          final newLen = RecordSerializer.serializeMvccRowDirect(
            sharedTempBuffer,
            newRowValues,
            currentTxId,
            0,
            0,
            rowTable.toastManager,
          );

          if (canInPlace) {
            final slotOffset = SlottedPageHelper.headerSize + slotId * 4;
            final oldOffset = data.getUint16(slotOffset);
            final oldLen = data.getUint16(slotOffset + 2);
            final rowCount = data.getUint16(1);

            final upperLimit = slotId == 0
                ? page.data.length
                : data.getUint16(SlottedPageHelper.headerSize + (slotId - 1) * 4);
            final availableSlotSpace =
                upperLimit > oldOffset ? upperLimit - oldOffset : oldLen;

            if (newLen <= availableSlotSpace) {
              if (!curPageDirty) {
                if (needsTx) {
                  db.cache.logPageBeforeModifySync(rowTable.filePath, curPageId);
                }
                curPageDirty = true;
              }
              page.data.setRange(oldOffset, oldOffset + newLen, sharedTempBuffer, 0);
              data.setUint16(slotOffset + 2, newLen);
              page.isDirty = true;
              updatedCount++;
              continue;
            } else if (slotId == rowCount - 1) {
              final freeSpaceOffset = data.getUint16(3);
              final slotEnd = SlottedPageHelper.headerSize + rowCount * 4;
              final extraNeeded = newLen - oldLen;
              if (freeSpaceOffset - slotEnd >= extraNeeded) {
                if (!curPageDirty) {
                  if (needsTx) {
                    db.cache.logPageBeforeModifySync(rowTable.filePath, curPageId);
                  }
                  curPageDirty = true;
                }
                final newOffset = oldOffset - extraNeeded;
                page.data.setRange(newOffset, newOffset + newLen, sharedTempBuffer, 0);
                data.setUint16(slotOffset, newOffset);
                data.setUint16(slotOffset + 2, newLen);
                data.setUint16(3, newOffset);
                page.freeSpaceOffset = newOffset;
                page.isDirty = true;
                updatedCount++;
                continue;
              }
            } else {
              final freeSpaceOffset = data.getUint16(3);
              final slotEnd = SlottedPageHelper.headerSize + rowCount * 4;
              if (freeSpaceOffset - slotEnd >= newLen) {
                if (!curPageDirty) {
                  if (needsTx) {
                    db.cache.logPageBeforeModifySync(rowTable.filePath, curPageId);
                  }
                  curPageDirty = true;
                }
                final newOffset = freeSpaceOffset - newLen;
                page.data.setRange(newOffset, newOffset + newLen, sharedTempBuffer, 0);
                data.setUint16(slotOffset, newOffset);
                data.setUint16(slotOffset + 2, newLen);
                data.setUint16(3, newOffset);
                page.freeSpaceOffset = newOffset;
                page.isDirty = true;
                updatedCount++;
                continue;
              }
            }
          }

          // Out-of-page relocation (curPage is already pinned)
          if (currentTxId == 0) {
            currentTxId = db.cache.mvccTxManager.allocateCommittedTxId();
          }
          if (!curPageDirty) {
            if (needsTx) {
              db.cache.logPageBeforeModifySync(rowTable.filePath, curPageId);
            }
            curPageDirty = true;
          }
          data.setUint32(oldOffset + 4, currentTxId);
          page.isDirty = true;
          final newPtr = rowTable.insertSync(newRowValues, xmin: currentTxId);
          for (int idxPos = 0; idxPos < tableIndexes.length; idxPos++) {
            final idx = tableIndexes[idxPos];
            final indexName = _indexFileNameCache.putIfAbsent(
              idx,
              () => idx.name.toLowerCase(),
            );
            final colIndices = _indexColIndicesCache.putIfAbsent(idx, () {
              final rawCols = idx.columnName.split(',');
              final out = <int>[];
              for (int c = 0; c < rawCols.length; c++) {
                final cIdx = schema.columnNamesLower.indexOf(rawCols[c].trim().toLowerCase());
                if (cIdx != -1) out.add(cIdx);
              }
              return out;
            });
            final keyList = <double>[];
            for (int c = 0; c < colIndices.length; c++) {
              final v = newRowValues[colIndices[c]];
              double? dKey;
              if (v is DbInt) {
                dKey = v.value.toDouble();
              } else if (v is DbDouble) {
                dKey = v.value;
              } else if (v is DbText) {
                dKey = BTreeIndex.stringToKey(v.value);
              }
              if (dKey != null) {
                keyList.add(dKey);
              }
            }
            if (keyList.isNotEmpty) {
              _delayedIndexUpdates.add(
                _IndexUpdate(
                  indexName: indexName,
                  tableName: tableName,
                  columnName: idx.columnName,
                  key: keyList,
                  pageId: newPtr.pageId,
                  slotId: newPtr.slotId,
                ),
              );
            }
          }
          updatedCount++;
        }

        if (curPage != null) {
          db.cache.unpinPage(curPage, isDirty: curPageDirty);
        }

        if (_delayedIndexUpdates.isNotEmpty) {
          _flushDelayedIndexUpdates();
        }

        if (needsTx && !wasTxActive) {
          db.cache.commitTransaction();
        }

        db.notifyTableMutated(tableName);
        return QueryResult(
          columns: [],
          rows: [],
          message: "$updatedCount rows updated successfully.",
        );
      }

      // 1. Locate targets (pageId, slotId) to update
      final toUpdate = <_DeleteTarget>[];
      final pageCount = pager.getPageCountSync();

      if (range != null) {
        final btree = db.getOrInitIndexSync(
          range.indexSchema.name.toLowerCase(),
        );
        final packed = btree.searchRangePackedSync(range.low, range.high);

        int curPageId = -1;
        Page? curPage;

        for (int i = 0; i < packed.length; i++) {
          final p = packed[i];
          final pageId = (p >> 32) & 0xFFFFFFFF;
          final slotId = p & 0xFFFFFFFF;

          if (pageId != curPageId) {
            if (curPage != null) {
              db.cache.unpinPageSync(rowTable.filePath, curPageId, isDirty: false);
            }
            curPageId = pageId;
            curPage = db.cache.pinPageSync(rowTable.filePath, pageId);
          }

          final recBytes = SlottedPageHelper.getRecord(curPage!, slotId);
          if (recBytes != null) {
            List<DbValue>? rowValues;
            try {
              final mvccRecord = MvccRecord.fromBytes(recBytes);
              final currentTx = db.cache.currentMvccTx;
              final txManager = db.cache.mvccTxManager;
              final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
              if (txManager.isVisible(
                mvccRecord.xmin,
                mvccRecord.xmax,
                currentTxId,
                activeTxIds,
              )) {
                rowValues = RecordSerializer.deserializeRow(mvccRecord.rowData);
              }
            } catch (_) {
              rowValues = RecordSerializer.deserializeRow(recBytes);
            }
            if (rowValues != null) {
              toUpdate.add(_DeleteTarget(pageId, slotId, rowValues));
            }
          }
        }
        if (curPage != null) {
          db.cache.unpinPageSync(rowTable.filePath, curPageId, isDirty: false);
        }
      } else {
        // Fallback: sequential scan
        for (int pageId = 0; pageId < pageCount; pageId++) {
          final page = db.cache.pinPageSync(rowTable.filePath, pageId);
          final rowCount = SlottedPageHelper.getRowCount(page);
          for (int slotId = 0; slotId < rowCount; slotId++) {
            final recBytes = SlottedPageHelper.getRecord(page, slotId);
            if (recBytes != null) {
              List<DbValue>? rowValues;
              try {
                final mvccRecord = MvccRecord.fromBytes(recBytes);
                final currentTx = db.cache.currentMvccTx;
                final txManager = db.cache.mvccTxManager;
                final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
                if (txManager.isVisible(
                  mvccRecord.xmin,
                  mvccRecord.xmax,
                  currentTxId,
                  activeTxIds,
                )) {
                  rowValues = RecordSerializer.deserializeRow(
                    mvccRecord.rowData,
                  );
                }
              } catch (_) {
                rowValues = RecordSerializer.deserializeRow(recBytes);
              }

              if (rowValues != null) {
                bool matches = true;
                if (stmt.whereCondition != null) {
                  final keyToIndex = _schemaKeyToIndexCache.putIfAbsent(
                    schema.name.toLowerCase(),
                    () {
                      final map = <String, int>{};
                      for (int i = 0; i < schema.columnNames.length; i++) {
                        map['${schema.name}.${schema.columnNames[i]}'] = i;
                        map[schema.columnNames[i]] = i;
                      }
                      return map;
                    },
                  );
                  final rowMap = RowMap(rowValues, keyToIndex);
                  final condFn = _jitCache.putIfAbsent(
                    stmt.whereCondition!,
                    () => JitCompiler.compile(stmt.whereCondition!),
                  );
                  final condVal = condFn(rowMap);
                  matches =
                      (condVal is DbBool && condVal.value) ||
                      (condVal is DbInt && condVal.value == 1) ||
                      (condVal is DbDouble && condVal.value > 0.0);
                }

                if (matches) {
                  toUpdate.add(_DeleteTarget(pageId, slotId, rowValues));
                }
              }
            }
          }
          db.cache.unpinPageSync(rowTable.filePath, pageId, isDirty: false);
        }
      }

      // Compile set expression
      final valFn = _jitCache.putIfAbsent(
        stmt.valueExpr,
        () => JitCompiler.compile(stmt.valueExpr),
      );

      // 2. Perform updates using ISURA / WARP (In-Place Slotted Update & Relocation Algorithm)
      final keyToIndex = _schemaKeyToIndexCache.putIfAbsent(
        schema.name.toLowerCase(),
        () {
          final map = <String, int>{};
          for (int i = 0; i < schema.columnNames.length; i++) {
            map['${schema.name}.${schema.columnNames[i]}'] = i;
            map[schema.columnNames[i]] = i;
          }
          return map;
        },
      );

      int curUpdatePageId = -1;
      Page? curUpdatePage;
      bool curPageDirty = false;

      for (final target in toUpdate) {
        final rowMap = RowMap(target.rowValues, keyToIndex);
        final newVal = valFn(rowMap);
        final expectedType = schema.columnTypes[colIndex];
        DbValue coercedVal = newVal;
        if (coercedVal is! DbNull && coercedVal.type != expectedType) {
          if (expectedType == DataType.double && coercedVal is DbInt) {
            coercedVal = DbDouble(coercedVal.value.toDouble());
          } else if (expectedType == DataType.json && coercedVal is DbText) {
            try {
              coercedVal = DbJson(json.decode(coercedVal.value));
            } catch (_) {}
          }
        }

        // Construct new row values
        final newRowValues = List<DbValue>.from(target.rowValues);
        while (newRowValues.length < schema.columnNames.length) {
          final idx = newRowValues.length;
          final defExpr = idx < schema.columnDefaultValues.length
              ? schema.columnDefaultValues[idx]
              : null;
          newRowValues.add(
            defExpr != null
                ? JitCompiler.compile(defExpr)(_env)
                : const DbNull(),
          );
        }
        newRowValues[colIndex] = coercedVal;

        // Execute BEFORE UPDATE triggers
        final beforeUpdTriggers = db.catalog.getTriggersForTable(
          tableName,
          'BEFORE',
          'UPDATE',
        );
        for (final trig in beforeUpdTriggers) {
          _executeTriggerSync(trig, schema, newRowValues);
        }
        _validateRowConstraints(schema, newRowValues);

        // Serialize new record directly into shared buffer (zero-allocation)
        final newLen = RecordSerializer.serializeMvccRowDirect(
          sharedTempBuffer,
          newRowValues,
          currentTxId,
          0,
          0,
          rowTable.toastManager,
        );

        // Read existing record to check if it belongs to current transaction
        if (target.pageId != curUpdatePageId) {
          if (curUpdatePage != null) {
            db.cache.unpinPageSync(
              rowTable.filePath,
              curUpdatePageId,
              isDirty: curPageDirty,
            );
          }
          curUpdatePageId = target.pageId;
          curUpdatePage = db.cache.pinPageSync(rowTable.filePath, curUpdatePageId);
          curPageDirty = false;
        }

        final page = curUpdatePage!;
        final recBytes = SlottedPageHelper.getRecord(page, target.slotId);

        // WARP: In-place update is only safe if not inside an explicit transaction or if
        // the record was already created in the current transaction (preserves MVCC time-travel).
        bool canInPlace = false;
        if (recBytes != null && !isIndexedCol) {
          try {
            final mvccRec = MvccRecord.fromBytes(recBytes);
            canInPlace = !wasTxActive || mvccRec.xmin == currentTxId;
          } catch (_) {
            canInPlace = !wasTxActive;
          }
        }

        if (canInPlace) {
          final data = page.byteData;
          final slotOffset = SlottedPageHelper.headerSize + target.slotId * 4;
          final oldOffset = data.getUint16(slotOffset);
          final oldLen = data.getUint16(slotOffset + 2);
          final rowCount = data.getUint16(1);

          final upperLimit = target.slotId == 0
              ? page.data.length
              : data.getUint16(SlottedPageHelper.headerSize + (target.slotId - 1) * 4);
          final availableSlotSpace =
              upperLimit > oldOffset ? upperLimit - oldOffset : oldLen;

          if (newLen <= availableSlotSpace) {
            // WARP Case 1: In-Place Overwrite (fits in existing slot capacity, unindexed)
            if (!curPageDirty) {
              db.cache.logPageBeforeModifySync(rowTable.filePath, curUpdatePageId);
              curPageDirty = true;
            }
            page.data.setRange(oldOffset, oldOffset + newLen, sharedTempBuffer, 0);
            data.setUint16(slotOffset + 2, newLen);
            page.isDirty = true;
            updatedCount++;
            continue;
          } else if (target.slotId == rowCount - 1) {
            // Last slot in page can expand downwards into free space
            final freeSpaceOffset = data.getUint16(3);
            final slotEnd = SlottedPageHelper.headerSize + rowCount * 4;
            final extraNeeded = newLen - oldLen;
            if (freeSpaceOffset - slotEnd >= extraNeeded) {
              if (!curPageDirty) {
                db.cache.logPageBeforeModifySync(rowTable.filePath, curUpdatePageId);
                curPageDirty = true;
              }
              final newOffset = oldOffset - extraNeeded;
              page.data.setRange(newOffset, newOffset + newLen, sharedTempBuffer, 0);
              data.setUint16(slotOffset, newOffset);
              data.setUint16(slotOffset + 2, newLen);
              data.setUint16(3, newOffset);
              page.isDirty = true;
              updatedCount++;
              continue;
            }
          } else {
            // WARP Case 2: In-Page Relocation (fits in page free space, unindexed)
            final freeSpaceOffset = data.getUint16(3);
            final slotEnd = SlottedPageHelper.headerSize + rowCount * 4;

            if (freeSpaceOffset - slotEnd >= newLen) {
              if (!curPageDirty) {
                db.cache.logPageBeforeModifySync(rowTable.filePath, curUpdatePageId);
                curPageDirty = true;
              }
              final newOffset = freeSpaceOffset - newLen;
              page.data.setRange(newOffset, newOffset + newLen, sharedTempBuffer, 0);
              data.setUint16(slotOffset, newOffset);
              data.setUint16(slotOffset + 2, newLen);
              data.setUint16(3, newOffset);
              page.isDirty = true;
              updatedCount++;
              continue;
            }
          }
        }

        // Out-of-page relocation OR standard MVCC retirement:
        // Delete old record (retires old MVCC version by setting xmax = currentTxId)
        rowTable.deleteRecordSync(
          target.pageId,
          target.slotId,
          currentTxId,
        );

        // Insert new record (with xmin = currentTxId)
        final newPtr = rowTable.insertSync(newRowValues, xmin: currentTxId);

        // Queue new index pointer mapping (since physical location changed)
        final tableIndexes = db.catalog.getIndexesForTable(tableName);
        for (final idx in tableIndexes) {
          final indexName = _indexFileNameCache.putIfAbsent(
            idx,
            () => idx.name.toLowerCase(),
          );
          final rawCols = idx.columnName.split(',');
          final keyList = <double>[];
          for (int c = 0; c < rawCols.length; c++) {
            final col = rawCols[c].trim().toLowerCase();
            final cIdx = schema.columnNamesLower.indexOf(col);
            if (cIdx != -1) {
              final v = newRowValues[cIdx];
              double? dKey;
              if (v is DbInt) {
                dKey = v.value.toDouble();
              } else if (v is DbDouble) {
                dKey = v.value;
              } else if (v is DbText) {
                dKey = BTreeIndex.stringToKey(v.value);
              }
              if (dKey != null) {
                keyList.add(dKey);
              }
            }
          }
          if (keyList.isNotEmpty) {
            _delayedIndexUpdates.add(
              _IndexUpdate(
                indexName: indexName,
                tableName: tableName,
                columnName: idx.columnName,
                key: keyList,
                pageId: newPtr.pageId,
                slotId: newPtr.slotId,
              ),
            );
          }
        }
        updatedCount++;
      }
      if (curUpdatePage != null) {
        db.cache.unpinPageSync(
          rowTable.filePath,
          curUpdatePageId,
          isDirty: curPageDirty,
        );
      }

      if (needsTx && !wasTxActive) {
        db.cache.commitTransaction();
      }

      db.notifyTableMutated(tableName);
      return QueryResult(
        columns: [],
        rows: [],
        message: "$updatedCount rows updated successfully.",
      );
    } catch (e) {
      if (needsTx && !wasTxActive) {
        db.cache.rollbackTransactionSync(db.catalog);
      }
      rethrow;
    }
  }

  void _cascadeDeleteSync(
    String parentTableName,
    String parentColName,
    DbValue parentVal,
    int currentTxId,
    Set<String> visitedTables,
  ) {
    if (visitedTables.contains(parentTableName.toLowerCase())) return;
    visitedTables.add(parentTableName.toLowerCase());

    // Iterate over all tables in catalog to find referencing tables
    for (final schema in db.catalog.getTablesInternal().values) {
      for (int i = 0; i < schema.columnNames.length; i++) {
        final refTable = schema.columnReferencesTable[i];
        final refCol = schema.columnReferencesColumn[i];
        if (refTable != null && refCol != null) {
          if (refTable.toLowerCase() == parentTableName.toLowerCase() &&
              refCol.toLowerCase() == parentColName.toLowerCase()) {
            // Found a referencing column!
            _deleteRowsSync(
              schema.name,
              schema.columnNames[i],
              parentVal,
              currentTxId,
              visitedTables,
            );
          }
        }
      }
    }
    visitedTables.remove(parentTableName.toLowerCase());
  }

  void _deleteRowsSync(
    String tableName,
    String colName,
    DbValue targetVal,
    int currentTxId,
    Set<String> visitedTables,
  ) {
    final schema = db.catalog.getTableSchema(tableName.toLowerCase());
    if (schema == null) return;

    final rowTable = _rowTableCache.putIfAbsent(
      tableName.toLowerCase(),
      () => RowTableFile(
        cache: db.cache,
        tableName: schema.name,
        dbDirectory: db.directory,
      ),
    );

    final pager = db.cache.getOrCreatePager(rowTable.filePath);
    final pageCount = pager.getPageCountSync();

    final colIdx = schema.columnNamesLower.indexOf(colName.toLowerCase());
    if (colIdx == -1) return;

    final toDelete = <_DeleteTarget>[];

    for (int pageId = 0; pageId < pageCount; pageId++) {
      final page = db.cache.pinPageSync(rowTable.filePath, pageId);
      final rowCount = SlottedPageHelper.getRowCount(page);
      for (int slotId = 0; slotId < rowCount; slotId++) {
        final recBytes = SlottedPageHelper.getRecord(page, slotId);
        if (recBytes != null) {
          List<DbValue>? rowValues;
          try {
            final mvccRecord = MvccRecord.fromBytes(recBytes);
            final currentTx = db.cache.currentMvccTx;
            final txManager = db.cache.mvccTxManager;
            final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
            if (txManager.isVisible(
              mvccRecord.xmin,
              mvccRecord.xmax,
              currentTxId,
              activeTxIds,
            )) {
              rowValues = RecordSerializer.deserializeRow(mvccRecord.rowData);
            }
          } catch (_) {
            rowValues = RecordSerializer.deserializeRow(recBytes);
          }
          if (rowValues == null) continue;
          if (colIdx < rowValues.length) {
            final val = rowValues[colIdx];
            if (val.compareTo(targetVal) == 0) {
              toDelete.add(_DeleteTarget(pageId, slotId, rowValues));
            }
          }
        }
      }
      db.cache.unpinPageSync(rowTable.filePath, pageId, isDirty: false);
    }

    for (final target in toDelete) {
      rowTable.deleteRecordSync(target.pageId, target.slotId, currentTxId);

      // Update statistics
      final stats = db.catalog.getOrCreateStats(schema.name);
      stats.rowCount = (stats.rowCount > 0) ? stats.rowCount - 1 : 0;

      // Cascade delete recursively for each column of the deleted row
      for (int k = 0; k < schema.columnNames.length; k++) {
        _cascadeDeleteSync(
          schema.name,
          schema.columnNames[k],
          target.rowValues[k],
          currentTxId,
          visitedTables,
        );
      }
    }
  }

  dynamic _executeSelect(SelectStmt stmt) {
    if (!db.catalog.hasPrivilege(currentUser, stmt.tableName, 'select')) {
      throw Exception(
        "Permission denied: SELECT privilege required on table '${stmt.tableName}' for user '$currentUser'.",
      );
    }
    if (stmt.join != null) {
      if (!db.catalog.hasPrivilege(
        currentUser,
        stmt.join!.tableName,
        'select',
      )) {
        throw Exception(
          "Permission denied: SELECT privilege required on table '${stmt.join!.tableName}' for user '$currentUser'.",
        );
      }
    }
    var tableName = stmt.tableName.toLowerCase();
    if (stmt.fromFunction?.name.toLowerCase() == 'collection') {
      final args = stmt.fromFunction!.arguments;
      if (args.isNotEmpty) {
        final cVal = JitCompiler.compile(args[0])({});
        final cName = cVal.toString().replaceAll("'", "").replaceAll('"', '');
        tableName = '_coll_${cName.toLowerCase()}';
        stmt.tableName = tableName;
        stmt.fromFunction = null;
      }
    } else if (tableName.startsWith('collection(') && tableName.endsWith(')')) {
      final inner = tableName.substring(11, tableName.length - 1).trim();
      final cName = inner.replaceAll("'", "").replaceAll('"', '');
      tableName = '_coll_${cName.toLowerCase()}';
      stmt.tableName = tableName;
    }

    if (tableName.startsWith('_coll_') && !db.catalog.hasTable(tableName)) {
      db.collection(tableName.substring(6)).ensureTableSync();
    }

    if (tableName == 'information_schema.tables' ||
        tableName == 'information.tables') {
      final cols = [
        'table_catalog',
        'table_schema',
        'table_name',
        'table_type',
        'is_columnar',
      ];
      final rows = <List<DbValue>>[];
      db.catalog.getTablesInternal().forEach((name, s) {
        rows.add([
          DbText('ultsql'),
          DbText('public'),
          DbText(s.name),
          DbText('BASE TABLE'),
          DbBool(s.isColumnar),
        ]);
      });
      return QueryResult(
        columns: cols,
        rows: rows,
        message: "${rows.length} tables found.",
      );
    }
    if (tableName == 'information_schema.columns' ||
        tableName == 'information.columns') {
      final cols = [
        'table_catalog',
        'table_schema',
        'table_name',
        'column_name',
        'ordinal_position',
        'data_type',
        'is_nullable',
      ];
      final rows = <List<DbValue>>[];
      db.catalog.getTablesInternal().forEach((tblName, s) {
        for (int i = 0; i < s.columnNames.length; i++) {
          rows.add([
            DbText('ultsql'),
            DbText('public'),
            DbText(s.name),
            DbText(s.columnNames[i]),
            DbInt(i + 1),
            DbText(s.columnTypes[i].name.toUpperCase()),
            DbText('YES'),
          ]);
        }
      });
      return QueryResult(
        columns: cols,
        rows: rows,
        message: "${rows.length} columns found.",
      );
    }
    if (tableName == 'information_schema.schemata' ||
        tableName == 'information.schemata') {
      return QueryResult(
        columns: ['catalog_name', 'schema_name', 'schema_owner'],
        rows: [
          [DbText('ultsql'), DbText('public'), DbText(currentUser)],
        ],
        message: "1 schema found.",
      );
    }
    if (stmt.fromFunction?.name.toLowerCase() == 'generate_series' ||
        tableName == 'generate_series') {
      final func = stmt.fromFunction;
      final args = func?.arguments ?? [];
      int start = 1;
      int stop = 10;
      int step = 1;
      if (args.isNotEmpty) {
        final v0 = JitCompiler.compile(args[0])({});
        if (v0 is DbInt)
          start = v0.value;
        else
          start = int.tryParse(v0.toString()) ?? 1;
      }
      if (args.length > 1) {
        final v1 = JitCompiler.compile(args[1])({});
        if (v1 is DbInt)
          stop = v1.value;
        else
          stop = int.tryParse(v1.toString()) ?? 10;
      }
      if (args.length > 2) {
        final v2 = JitCompiler.compile(args[2])({});
        if (v2 is DbInt)
          step = v2.value;
        else
          step = int.tryParse(v2.toString()) ?? 1;
      }
      final rows = <List<DbValue>>[];
      if (step > 0) {
        for (int i = start; i <= stop; i += step) {
          rows.add([DbInt(i)]);
        }
      } else if (step < 0) {
        for (int i = start; i >= stop; i += step) {
          rows.add([DbInt(i)]);
        }
      }
      final colName = stmt.tableAlias ?? 'generate_series';
      return QueryResult(
        columns: [colName],
        rows: rows,
        message: "${rows.length} rows generated.",
      );
    }

    final schema = db.catalog.getTableSchema(tableName);

    bool isSingleCountStar = false;
    if (stmt.projections.length == 1 &&
        stmt.projections[0].expr is FunctionCallExpr) {
      final fn = stmt.projections[0].expr as FunctionCallExpr;
      if (fn.name.toLowerCase() == 'count') {
        if (fn.arguments.isEmpty) {
          isSingleCountStar = true;
        } else if (fn.arguments.length == 1) {
          final arg0 = fn.arguments[0];
          isSingleCountStar =
              (arg0 is VariableExpr &&
                  arg0.path.length == 1 &&
                  arg0.path[0] == '*') ||
              (arg0 is LiteralExpr && arg0.value == '*');
        }
      }
    }

    if (schema != null &&
        stmt is! CteSelectStmt &&
        schema.policies.isEmpty &&
        !schema.isColumnar &&
        schema.partitionChildren.isEmpty &&
        isSingleCountStar &&
        stmt.whereCondition == null &&
        stmt.fromSubquery == null &&
        stmt.fromFunction == null &&
        stmt.join == null &&
        stmt.joins.isEmpty &&
        stmt.withRelationship == null &&
        stmt.groupBy == null &&
        stmt.havingCondition == null &&
        stmt.orderBy == null &&
        stmt.limit == null &&
        stmt.offset == null &&
        !stmt.isDistinct &&
        stmt.asOfClause == null) {
      final rowTable = _rowTableCache.putIfAbsent(
        tableName,
        () => RowTableFile(
          cache: db.cache,
          tableName: schema.name,
          dbDirectory: db.directory,
        ),
      );
      final pager = rowTable.pager;
      final pageCount = pager.getPageCountSync();
      final currentTx = db.cache.currentMvccTx;
      final txManager = db.cache.mvccTxManager;
      final currentTxId = currentTx?.txId ?? 0;
      final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
      final fastMvcc = activeTxIds.isEmpty &&
          !txManager.hasActiveTx &&
          !txManager.hasAbortedTx;
      final pageSize = db.cache.pageSize;
      final canBulkRead = !pager.isMemoryMode &&
          pager.encryptionKey == null &&
          pageSize == 4096;
      int count = 0;
      int p = 0;
      while (p < pageCount) {
        final cached = pager.getCachedPage(p);
        if (cached != null) {
          final bd = cached.byteData;
          final rc = bd.getUint16(1);
          for (int s = 0; s < rc; s++) {
            final sOff = 5 + s * 4;
            final off = bd.getUint16(sOff);
            final len = bd.getUint16(sOff + 2);
            if (off >= pageSize || len < 12 || off + len > pageSize) continue;
            if (fastMvcc) {
              if (bd.getUint32(off + 4) == 0) count++;
            } else {
              final xmin = bd.getUint32(off);
              final xmax = bd.getUint32(off + 4);
              if (txManager.isVisible(xmin, xmax, currentTxId, activeTxIds)) {
                count++;
              }
            }
          }
          p++;
          continue;
        }
        if (canBulkRead) {
          int runEnd = p + 1;
          while (runEnd < pageCount &&
              runEnd - p < 256 &&
              pager.getCachedPage(runEnd) == null) {
            runEnd++;
          }
          final buf = _sharedCountReadBuffer;
          final readPages = pager.readPagesContiguousSync(p, runEnd - p, buf);
          if (readPages > 0) {
            final bdAll = _sharedCountReadByteData;
            for (int rp = 0; rp < readPages; rp++) {
              final base = rp * pageSize;
              final rc = bdAll.getUint16(base + 1);
              for (int s = 0; s < rc; s++) {
                final sOff = base + 5 + s * 4;
                final off = bdAll.getUint16(sOff);
                final len = bdAll.getUint16(sOff + 2);
                if (off >= pageSize || len < 12 || off + len > pageSize) continue;
                final recBase = base + off;
                if (fastMvcc) {
                  if (bdAll.getUint32(recBase + 4) == 0) count++;
                } else {
                  final xmin = bdAll.getUint32(recBase);
                  final xmax = bdAll.getUint32(recBase + 4);
                  if (txManager.isVisible(xmin, xmax, currentTxId, activeTxIds)) {
                    count++;
                  }
                }
              }
            }
            p += readPages;
            continue;
          }
        }
        final page = db.cache.pinPagerPageSync(pager, p);
        final bd = page.byteData;
        final rc = bd.getUint16(1);
        for (int s = 0; s < rc; s++) {
          final sOff = 5 + s * 4;
          final off = bd.getUint16(sOff);
          final len = bd.getUint16(sOff + 2);
          if (off >= pageSize || len < 12 || off + len > pageSize) continue;
          if (fastMvcc) {
            if (bd.getUint32(off + 4) == 0) count++;
          } else {
            final xmin = bd.getUint32(off);
            final xmax = bd.getUint32(off + 4);
            if (txManager.isVisible(xmin, xmax, currentTxId, activeTxIds)) {
              count++;
            }
          }
        }
        db.cache.unpinPage(page, isDirty: false);
        p++;
      }
      final alias = stmt.projections[0].alias ?? 'COUNT(*)';
      return QueryResult(
        columns: [alias],
        rows: [
          [DbInt(count)]
        ],
        message: "1 row returned.",
      );
    }

    if (schema != null &&
        stmt is! CteSelectStmt &&
        schema.policies.isEmpty &&
        !schema.isColumnar &&
        schema.partitionChildren.isEmpty &&
        stmt.whereCondition != null &&
        stmt.fromSubquery == null &&
        stmt.fromFunction == null &&
        stmt.join == null &&
        stmt.joins.isEmpty &&
        stmt.withRelationship == null &&
        stmt.groupBy == null &&
        stmt.havingCondition == null &&
        stmt.orderBy == null &&
        stmt.limit == null &&
        stmt.offset == null &&
        !stmt.isDistinct &&
        stmt.asOfClause == null &&
        (!_hasAggregate(stmt.projections) || isSingleCountStar)) {
      final cond = stmt.whereCondition;
      if (cond is BinaryExpr && cond.operator == '=') {
        VariableExpr? varExpr;
        Expression? valExpr;
        if (cond.left is VariableExpr) {
          varExpr = cond.left as VariableExpr;
          valExpr = cond.right;
        } else if (cond.right is VariableExpr) {
          varExpr = cond.right as VariableExpr;
          valExpr = cond.left;
        }
        if (varExpr != null &&
            (varExpr.path.length == 1 ||
             varExpr.path.first.toLowerCase() == tableName)) {
          final colName = varExpr.path.last.toLowerCase();
          final colIdx = schema.columnNamesLower.indexOf(colName);
          final isUniqueCol = colIdx != -1 &&
              ((colIdx < schema.columnPrimaryKey.length &&
                      schema.columnPrimaryKey[colIdx]) ||
                  (colIdx < schema.columnUnique.length &&
                      schema.columnUnique[colIdx]));
          final idx = db.catalog.getIndexForColumn(tableName, colName);
          if (idx != null && (isSingleCountStar || isUniqueCol)) {
            double? searchKey;
            if (valExpr is LiteralExpr) {
              final val = valExpr.value;
              searchKey = val is num ? val.toDouble() : (val is String ? double.tryParse(val) : null);
            } else if (valExpr is PlaceholderExpr) {
              final params = JitCompiler.currentParams;
              final pIdx = valExpr.index ?? 0;
              if (params != null && pIdx < params.length) {
                final p = params[pIdx];
                if (p is DbInt) {
                  searchKey = p.value.toDouble();
                } else if (p is DbDouble) {
                  searchKey = p.value;
                } else if (p is DbText) {
                  searchKey = double.tryParse(p.value);
                }
              }
            }
            if (searchKey != null && !searchKey.isNaN) {
              final indexName = idx.name.toLowerCase();
              final btree = db.getOrInitIndexSync(indexName);
              if (isSingleCountStar) {
                final currentTx = db.cache.currentMvccTx;
                final txManager = db.cache.mvccTxManager;
                final currentTxId = currentTx?.txId ?? 0;
                final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
                final txActive = currentTx != null &&
                    currentTxId != 0 &&
                    txManager.txStatusMap[currentTxId] == TxStatus.active;
                if (!txActive &&
                    activeTxIds.isEmpty &&
                    !txManager.hasActiveTx &&
                    !txManager.hasAbortedTx) {
                  final cnt = btree.countRangeSync([searchKey], [searchKey]);
                  final alias = stmt.projections[0].alias ?? 'COUNT(*)';
                  return QueryResult(
                    columns: [alias],
                    rows: [
                      [DbInt(cnt)]
                    ],
                    message: "Index scan completed successfully.",
                  );
                }
              } else {
                final ptr = btree.searchSync([searchKey]);

              if (ptr != null) {
                final rowTable = _rowTableCache.putIfAbsent(
                  tableName,
                  () => RowTableFile(
                    cache: db.cache,
                    tableName: schema.name,
                    dbDirectory: db.directory,
                  ),
                );
                final page = db.cache.pinPageSync(
                  rowTable.filePath,
                  ptr.pageId,
                );
                final recBytes = SlottedPageHelper.getRecord(
                  page,
                  ptr.slotId,
                );

                final rows = <List<DbValue>>[];
                if (recBytes != null) {
                  final currentTx = db.cache.currentMvccTx;
                  final txManager = db.cache.mvccTxManager;
                  final currentTxId = currentTx?.txId ?? 0;
                  final activeTxIds = currentTx?.activeTxIds ?? const <int>{};

                  int rowStartOffset = 0;
                  bool isVis = true;
                  if (recBytes.length >= 12) {
                    final bdRec = ByteData.sublistView(recBytes);
                    final xmin = bdRec.getUint32(0);
                    final xmax = bdRec.getUint32(4);
                    if (!txManager.isVisible(xmin, xmax, currentTxId, activeTxIds)) {
                      isVis = false;
                    }
                    rowStartOffset = 12;
                  }

                  if (isVis) {
                    final bd = ByteData.sublistView(recBytes, rowStartOffset);
                    final rowLength = recBytes.length - rowStartOffset;
                    bool allSimpleVars = true;
                    final projectedIndices = <int>[];
                    final columns = <String>[];

                    if (stmt.projections.length == 1 &&
                        stmt.projections[0].expr is VariableExpr &&
                        (stmt.projections[0].expr as VariableExpr).path.length == 1 &&
                        (stmt.projections[0].expr as VariableExpr).path.first == '*') {
                      for (int i = 0; i < schema.columnNames.length; i++) {
                        projectedIndices.add(i);
                        columns.add(schema.columnNames[i]);
                      }
                    } else {
                      for (final proj in stmt.projections) {
                        if (proj.expr is VariableExpr) {
                          final vCol = (proj.expr as VariableExpr).path.last.toLowerCase();
                          final cIdx = schema.columnNamesLower.indexOf(vCol);
                          if (cIdx != -1) {
                            projectedIndices.add(cIdx);
                            columns.add(proj.alias ?? schema.columnNames[cIdx]);
                          } else {
                            allSimpleVars = false;
                            break;
                          }
                        } else {
                          allSimpleVars = false;
                          break;
                        }
                      }
                    }

                    if (allSimpleVars) {
                      final projectedRow = List<DbValue>.generate(projectedIndices.length, (i) {
                        final cIdx = projectedIndices[i];
                        DbValue val = RecordSerializer.deserializeCellFromView(
                          bd,
                          0,
                          rowLength,
                          cIdx,
                          rowTable.toastManager,
                        );
                        if (val is DbNull &&
                            cIdx < schema.columnDefaultValues.length &&
                            schema.columnDefaultValues[cIdx] != null) {
                          val = evaluateExpression(schema.columnDefaultValues[cIdx]!, {});
                        }
                        return val;
                      });
                      rows.add(projectedRow);
                      db.cache.unpinPageSync(rowTable.filePath, ptr.pageId, isDirty: false);
                      _applyDataMasking(stmt, columns, rows);
                      return QueryResult(
                        columns: columns,
                        rows: rows,
                        message: "Index scan completed successfully.",
                      );
                    } else {
                      final fullRow = RecordSerializer.deserializeRow(
                        rowStartOffset > 0 ? recBytes.sublist(rowStartOffset) : recBytes,
                        schema.columnNames.length,
                        rowTable.toastManager,
                      );
                      final rowContext = <String, DbValue>{};
                      for (int i = 0; i < schema.columnNames.length; i++) {
                        DbValue val = (i < fullRow.length) ? fullRow[i] : DbNull();
                        if (val is DbNull &&
                            i < schema.columnDefaultValues.length &&
                            schema.columnDefaultValues[i] != null) {
                          val = evaluateExpression(schema.columnDefaultValues[i]!, {});
                        }
                        rowContext['${schema.name}.${schema.columnNames[i]}'] = val;
                        rowContext[schema.columnNames[i]] = val;
                      }
                      final projectedRow = <DbValue>[];
                      for (final proj in stmt.projections) {
                        final pVal = JitCompiler.compile(proj.expr)(rowContext);
                        projectedRow.add(pVal);
                        columns.add(proj.alias ?? (proj.expr is VariableExpr ? (proj.expr as VariableExpr).fullName : pVal.toString()));
                      }
                      rows.add(projectedRow);
                      db.cache.unpinPageSync(rowTable.filePath, ptr.pageId, isDirty: false);
                      _applyDataMasking(stmt, columns, rows);
                      return QueryResult(
                        columns: columns,
                        rows: rows,
                        message: "Index scan completed successfully.",
                      );
                    }
                  }
                }
                db.cache.unpinPageSync(
                  rowTable.filePath,
                  ptr.pageId,
                  isDirty: false,
                );
              }
            }
          }
        }
      }
    }
    }

    // Volcano execution
    db.planner.activeEnvNames = _env.keys.toSet();
    final planNode = _selectPlanCache.putIfAbsent(
      stmt,
      () => db.planner.planSelect(stmt),
    );

    bool hasParallel(PlanNode node) {
      if (node is ParallelScanNode) return true;
      if (node is FilterNode) return hasParallel(node.child);
      if (node is ProjectNode) return hasParallel(node.child);
      if (node is GroupByNode) return hasParallel(node.child);
      if (node is SortNode) return hasParallel(node.child);
      if (node is LimitNode) return hasParallel(node.child);
      if (node is HashJoinNode)
        return hasParallel(node.left) || hasParallel(node.right);
      if (node is IndexJoinNode) return hasParallel(node.left);
      if (node is GraphJoinNode) return hasParallel(node.left);
      return false;
    }

    if (hasParallel(planNode)) {
      return () async {
        Future<void> initParallelNodes(PlanNode node) async {
          if (node is ParallelScanNode) {
            await node.executeParallelScan();
          } else if (node is FilterNode) {
            await initParallelNodes(node.child);
          } else if (node is ProjectNode) {
            await initParallelNodes(node.child);
          } else if (node is GroupByNode) {
            await initParallelNodes(node.child);
          } else if (node is SortNode) {
            await initParallelNodes(node.child);
          } else if (node is LimitNode) {
            await initParallelNodes(node.child);
          } else if (node is HashJoinNode) {
            await initParallelNodes(node.left);
            await initParallelNodes(node.right);
          } else if (node is IndexJoinNode) {
            await initParallelNodes(node.left);
          } else if (node is GraphJoinNode) {
            await initParallelNodes(node.left);
          }
        }

        db.cache.flushAllSync();
        await initParallelNodes(planNode);
        planNode.open();

        final rows = <List<DbValue>>[];
        List<String> columns = [];
        bool colsInitialized = false;

        while (true) {
          final row = planNode.next();
          if (row == null) break;

          if (!colsInitialized) {
            columns = row.keys.toList();
            colsInitialized = true;
          }
          final rowCells = <DbValue>[];
          for (final col in columns) {
            rowCells.add(row[col] ?? DbNull());
          }
          rows.add(rowCells);
        }

        planNode.close();
        _applyDataMasking(stmt, columns, rows);
        return QueryResult(
          columns: columns,
          rows: rows,
          message: "${rows.length} rows returned.",
        );
      }();
    } else {
      planNode.open();

      final rows = <List<DbValue>>[];
      List<String> columns = [];
      bool colsInitialized = false;
      Int32List? colIndices;

      while (true) {
        final row = planNode.next();
        if (row == null) break;

        if (!colsInitialized) {
          columns = row.keys.toList();
          colsInitialized = true;
          if (row is RowMap) {
            colIndices = Int32List(columns.length);
            for (int i = 0; i < columns.length; i++) {
              colIndices[i] = row.keyToIndex[columns[i]] ?? -1;
            }
          }
        }
        if (row is RowMap && colIndices != null) {
          final rowVals = row.values;
          final rowCells = List<DbValue>.generate(
            columns.length,
            (i) {
              final idx = colIndices![i];
              return (idx >= 0 && idx < rowVals.length) ? rowVals[idx] : DbNull();
            },
            growable: false,
          );
          rows.add(rowCells);
        } else {
          rows.add(row.values.toList(growable: false));
        }
      }

      planNode.close();
      _applyDataMasking(stmt, columns, rows);
      bool hasIndexScan(PlanNode node) {
        if (node is IndexScanNode) return true;
        if (node is FilterNode) return hasIndexScan(node.child);
        if (node is ProjectNode) return hasIndexScan(node.child);
        if (node is GroupByNode) return hasIndexScan(node.child);
        if (node is SortNode) return hasIndexScan(node.child);
        if (node is LimitNode) return hasIndexScan(node.child);
        return false;
      }
      return QueryResult(
        columns: columns,
        rows: rows,
        message: hasIndexScan(planNode)
            ? "Index scan completed successfully."
            : "${rows.length} rows returned.",
      );
    }
  }

  QueryResult _executeUnionOrSetOperation(Stmt stmt) {
    _flushDelayedIndexUpdates();
    final planNode = db.planner.buildPlan(stmt);
    planNode.open();

    final rows = <List<DbValue>>[];
    List<String> columns = [];
    bool colsInitialized = false;

    while (true) {
      final row = planNode.next();
      if (row == null) break;

      if (!colsInitialized) {
        columns = row.keys.toList();
        colsInitialized = true;
      }
      final rowCells = <DbValue>[];
      for (final col in columns) {
        rowCells.add(row[col] ?? DbNull());
      }
      rows.add(rowCells);
    }

    planNode.close();
    return QueryResult(
      columns: columns,
      rows: rows,
      message: "${rows.length} rows returned.",
    );
  }

  void _executeAssign(AssignStmt stmt) {
    if (!_env.containsKey(stmt.varName)) {
      throw Exception("Variable '${stmt.varName}' is not declared.");
    }
    final fn = _jitCache.putIfAbsent(
      stmt.expr,
      () => JitCompiler.compile(stmt.expr),
    );
    _env[stmt.varName] = fn(_env);
  }

  void _executeDbmsOutput(DbmsOutputStmt stmt) {
    final fn = _jitCache.putIfAbsent(
      stmt.expr,
      () => JitCompiler.compile(stmt.expr),
    );
    final val = fn(_env);
    dbmsOutputLog.add(val.toString());
  }

  QueryResult _executeShowTables() {
    final cols = ['table_name', 'columns', 'type'];
    final rows = <List<DbValue>>[];

    db.catalog.getTablesInternal().forEach((name, schema) {
      rows.add([
        DbText(schema.name),
        DbText(schema.columnNames.join(', ')),
        DbText(schema.isColumnar ? 'Columnar' : 'Row'),
      ]);
    });

    return QueryResult(
      columns: cols,
      rows: rows,
      message: "${rows.length} tables found.",
    );
  }

  QueryResult _executeShowIndexes(ShowIndexesStmt stmt) {
    final cols = ['index_name', 'table_name', 'column_name', 'type'];
    final rows = <List<DbValue>>[];

    final indexes = stmt.tableName != null
        ? db.catalog.getIndexesForTable(stmt.tableName!)
        : db.catalog.getAllIndexes();

    for (final idx in indexes) {
      rows.add([
        DbText(idx.name),
        DbText(idx.tableName),
        DbText(idx.columnName),
        DbText('B+ Tree'),
      ]);
    }

    return QueryResult(
      columns: cols,
      rows: rows,
      message: "${rows.length} indexes found.",
    );
  }

  QueryResult _buildIntColumnBTreeIndexSync(
    CreateIndexStmt stmt,
    String indexName,
    String tableName,
    String colName,
    TableSchema schema,
    int colIndex,
    BTreeIndex btree,
    RowTableFile rowTable,
    int pageCount,
    TableStats stats,
  ) {
    int totalRowCount = stats.rowCount > 0
        ? stats.rowCount + 128
        : (pageCount + 1) * 260 + 1024;
    if (_sharedIntKeys.length < totalRowCount) {
      _sharedIntKeys = Int64List(totalRowCount);
      _sharedPageIds = Int32List(totalRowCount);
      _sharedSlotIds = Int32List(totalRowCount);
    }
    var intKeys = _sharedIntKeys;
    var pageIds = _sharedPageIds;
    var slotIds = _sharedSlotIds;

    final swScan = Stopwatch()..start();
    int destIdx = 0;
    final schemaLen = schema.columnNames.length;
    final colOffsetInRow = 14 + colIndex * 2;
    final nextColOffsetInRow = 14 + (colIndex + 1) * 2;
    final hasNextCol = colIndex + 1 < schemaLen;
    final pager = rowTable.pager;

    int minK = 0x7FFFFFFFFFFFFFFF;
    int maxK = -0x8000000000000000;

    for (int pageId = 0; pageId < pageCount; pageId++) {
      final cached = pager.getCachedPage(pageId);
      final page = cached ?? db.cache.pinPagerPageSync(pager, pageId);
      final byteData = page.byteData;
      final pageData = page.data;
      final rowCount = byteData.getUint16(1);

      for (int slotId = 0; slotId < rowCount; slotId++) {
        final slotOffset = 5 + slotId * 4;
        final recordOffset = byteData.getUint16(slotOffset);
        final recordLen = byteData.getUint16(slotOffset + 2);
        if (recordLen < 14 || recordOffset >= 4096) continue;

        int? k;
        if (pageData[recordOffset + 12] == RecordSerializer.compactMagic) {
          final cCount = pageData[recordOffset + 13];
          if (colIndex < cCount) {
            final typesStart = recordOffset + 14;
            int cOff = typesStart + cCount;
            for (int ci = 0; ci < colIndex; ci++) {
              cOff += RecordSerializer.compactSerialLen[pageData[typesStart + ci]];
            }
            k = RecordSerializer.readCompactInt(
              byteData,
              pageData,
              pageData[typesStart + colIndex],
              cOff,
            );
          }
        } else {
          final startOffset = byteData.getUint16(recordOffset + colOffsetInRow);
          final endOffset = hasNextCol
              ? byteData.getUint16(recordOffset + nextColOffsetInRow)
              : (recordLen - 12);
          final valLen = endOffset - startOffset - 1;
          if (valLen > 0) {
            final cellOffset = recordOffset + 12 + startOffset;
            if (pageData[cellOffset] == 1) {
              if (valLen == 1) {
                final u = pageData[cellOffset + 1];
                k = u > 127 ? u - 256 : u;
              } else if (valLen == 2) {
                k = byteData.getInt16(cellOffset + 1);
              } else if (valLen == 4) {
                k = byteData.getInt32(cellOffset + 1);
              } else {
                k = byteData.getInt64(cellOffset + 1);
              }
            }
          }
        }
        if (k != null) {
          if (destIdx >= totalRowCount) {
            final newSize = (totalRowCount * 1.5).toInt() + 100;
            final newKeys = Int64List(newSize)..setRange(0, destIdx, intKeys);
            final newPages = Int32List(newSize)..setRange(0, destIdx, pageIds);
            final newSlots = Int32List(newSize)..setRange(0, destIdx, slotIds);
            _sharedIntKeys = newKeys;
            _sharedPageIds = newPages;
            _sharedSlotIds = newSlots;
            intKeys = newKeys;
            pageIds = newPages;
            slotIds = newSlots;
            totalRowCount = newSize;
          }
          intKeys[destIdx] = k;
          pageIds[destIdx] = pageId;
          slotIds[destIdx] = slotId;
          destIdx++;
          if (k < minK) minK = k;
          if (k > maxK) maxK = k;
        }
      }
      if (cached == null) {
        db.cache.unpinPage(page, isDirty: false);
      }
    }
    swScan.stop();

    final actualRowCount = destIdx;
    final swSort = Stopwatch()..start();
    Float64List finalKeys;
    Int32List finalPageIds;
    Int32List finalSlotIds;
    int distinctCount = 0;

    final span = actualRowCount > 0 ? (maxK - minK) : -1;
    if (actualRowCount > 0 && span >= 0 && span <= 65536) {
      if (_sharedCounts.length < span + 2) {
        _sharedCounts = Int32List(span + 2);
      }
      final counts = _sharedCounts;
      counts.fillRange(0, span + 2, 0);
      for (int i = 0; i < actualRowCount; i++) {
        counts[intKeys[i] - minK + 1]++;
      }
      int dc = 0;
      for (int i = 1; i <= span + 1; i++) {
        if (counts[i] > 0) dc++;
        counts[i] += counts[i - 1];
      }
      distinctCount = dc;
      if (_sharedOutKeys.length < actualRowCount) {
        _sharedOutKeys = Float64List(actualRowCount);
        _sharedOutPages = Int32List(actualRowCount);
        _sharedOutSlots = Int32List(actualRowCount);
      }
      final outKeys = _sharedOutKeys;
      final outPages = _sharedOutPages;
      final outSlots = _sharedOutSlots;
      for (int b = 0; b <= span; b++) {
        final start = counts[b];
        final end = counts[b + 1];
        if (end > start) {
          final dVal = (minK + b).toDouble();
          for (int j = start; j < end; j++) {
            outKeys[j] = dVal;
          }
        }
      }
      for (int i = 0; i < actualRowCount; i++) {
        final idx = counts[intKeys[i] - minK]++;
        outPages[idx] = pageIds[i];
        outSlots[idx] = slotIds[i];
      }
      finalKeys = outKeys;
      finalPageIds = outPages;
      finalSlotIds = outSlots;
    } else {
      if (_sharedOutKeys.length < actualRowCount) {
        _sharedOutKeys = Float64List(actualRowCount);
      }
      final outKeys = _sharedOutKeys;
      for (int i = 0; i < actualRowCount; i++) {
        outKeys[i] = intKeys[i].toDouble();
      }
      finalPageIds = actualRowCount == totalRowCount
          ? pageIds
          : Int32List.sublistView(pageIds, 0, actualRowCount);
      finalSlotIds = actualRowCount == totalRowCount
          ? slotIds
          : Int32List.sublistView(slotIds, 0, actualRowCount);
      if (actualRowCount > 1) {
        _quickSort1Direct(outKeys, finalPageIds, finalSlotIds, 0, actualRowCount - 1);
      }
      finalKeys = outKeys;
      if (actualRowCount > 0) {
        distinctCount = 1;
        for (int i = 1; i < actualRowCount; i++) {
          if (finalKeys[i] != finalKeys[i - 1]) distinctCount++;
        }
      }
    }
    swSort.stop();

    stats.rowCount = actualRowCount;
    btree.buildBottomUpSync(finalKeys, finalPageIds, finalSlotIds, actualRowCount, K: 1);
    db._indexCache[indexName] = btree;

    final cStats = stats.columnStats.putIfAbsent(colName, () => MinMaxStats());
    cStats.distinctCount += distinctCount;
    if (actualRowCount > 0) {
      final minVal = finalKeys[0];
      final maxVal = finalKeys[actualRowCount - 1];
      if (cStats.min == null || minVal < cStats.min!) cStats.min = minVal;
      if (cStats.max == null || maxVal > cStats.max!) cStats.max = maxVal;
    }

    return QueryResult(
      columns: [],
      rows: [],
      message:
          "Index '${stmt.name}' created successfully on '$tableName($colName)' ($actualRowCount rows indexed).",
    );
  }

  QueryResult _executeCreateIndex(CreateIndexStmt stmt) {
    final indexName = stmt.name.toLowerCase();
    final tableName = stmt.tableName.toLowerCase();
    final colName = stmt.columnName.toLowerCase();

    if (db.catalog.hasIndex(indexName)) {
      final existing = db.catalog.getIndex(indexName);
      if (existing != null &&
          existing.tableName.toLowerCase() == tableName &&
          existing.columnName.toLowerCase() == colName) {
        db.catalog.addIndex(
          IndexSchema(
            name: stmt.name,
            tableName: stmt.tableName,
            columnName: stmt.columnName,
            usingMethod: stmt.usingMethod,
          ),
          saveToFile: false,
        );
        db.catalog.scheduleSaveAsync();
        return QueryResult(
          columns: [],
          rows: [],
          message: "Index '$indexName' created successfully.",
        );
      }
      if (stmt.ifNotExists) {
        return QueryResult(
          columns: [],
          rows: [],
          message: "Index '$indexName' already exists.",
        );
      }
      throw Exception("Index '$indexName' already exists.");
    }

    final schema = db.catalog.getTableSchema(tableName);
    if (schema == null) {
      throw Exception("Table '$tableName' does not exist.");
    }

    // Verify columns exist
    final indexCols = colName.split(',');
    final colIndexes = <int>[];
    for (final col in indexCols) {
      final colClean = col.trim();
      final cIdx = schema.columnNamesLower.indexOf(colClean);
      if (cIdx == -1 && !colClean.contains('->') && !colClean.contains('(')) {
        throw Exception(
          "Column '$colClean' does not exist in table '$tableName'.",
        );
      }
      if (cIdx != -1) colIndexes.add(cIdx);
    }

    final method = stmt.usingMethod?.replaceAll('_', '').toLowerCase() ?? '';
    final isVectorIndex =
        method == 'hnsw' || method == 'ivf' || method == 'ivfflat';
    if (schema.isColumnar && !isVectorIndex) {
      throw Exception("B+ Tree indexes are not supported on columnar tables.");
    }

    // Register index schema
    final idxSchema = IndexSchema(
      name: stmt.name,
      tableName: stmt.tableName,
      columnName: stmt.columnName,
      usingMethod: stmt.usingMethod,
    );
    db.catalog.addIndex(idxSchema, saveToFile: false);
    db.catalog.scheduleSaveAsync();

    if (method == 'ivf' || method == 'ivfflat') {
      final indexFile = '${db.directory}/$indexName.ivf_flat';
      final ivf = IvfFlatIndex(
        indexPath: indexFile,
        autoSave: false,
        encryptionKey: db.cache.encryptionKey,
        authKey: db.cache.authKey,
      );
      final colIdx = colIndexes.isNotEmpty ? colIndexes[0] : 0;
      if (schema.isColumnar) {
        final colTable = ColumnTableFile(
          cache: db.cache,
          tableName: schema.name,
          dbDirectory: db.directory,
          schema: schema,
        );
        final colFilePath = colTable.getColumnFilePath(colIdx);
        final pageCount = db.cache.getActualPageCountSync(colFilePath);
        int logicalRow = 0;
        for (int pageId = 0; pageId < pageCount; pageId++) {
          final page = db.cache.pinPageSync(colFilePath, pageId);
          final byteData = page.byteData;
          final rowCount = byteData.getUint16(1);
          for (int slotId = 0; slotId < rowCount; slotId++) {
            final recBytes = SlottedPageHelper.getRecord(page, slotId);
            if (recBytes != null) {
              final data = ByteData.sublistView(recBytes);
              final val = DbValue.fromBytes(data, 0, recBytes.length);
              if (val is DbVector) ivf.insertSync(val, logicalRow >> 16, logicalRow & 0xFFFF);
            }
            logicalRow++;
          }
          db.cache.unpinPageSync(colFilePath, pageId, isDirty: false);
        }
      }
      ivf.saveSync();
      return QueryResult(
        columns: [],
        rows: [],
        message: "IVF-FLAT Vector Index '$indexName' created successfully.",
      );
    }

    if (stmt.usingMethod == 'hnsw') {
      final indexFile = '${db.directory}/$indexName.hnsw';
      final hnsw = HnswIndex(
        indexPath: indexFile,
        autoSave: false,
        encryptionKey: db.cache.encryptionKey,
        authKey: db.cache.authKey,
      );
      final colIdx = colIndexes[0];

      if (schema.isColumnar) {
        final colTable = ColumnTableFile(
          cache: db.cache,
          tableName: schema.name,
          dbDirectory: db.directory,
          schema: schema,
        );
        final colFilePath = colTable.getColumnFilePath(colIdx);
        final pageCount = db.cache.getActualPageCountSync(colFilePath);
        int logicalRow = 0;
        for (int pageId = 0; pageId < pageCount; pageId++) {
          final page = db.cache.pinPageSync(colFilePath, pageId);
          final byteData = page.byteData;
          final rowCount = byteData.getUint16(1);
          for (int slotId = 0; slotId < rowCount; slotId++) {
            final slotOffset = 5 + slotId * 4;
            final recordOffset = byteData.getUint16(slotOffset);
            final recordLen = byteData.getUint16(slotOffset + 2);
            if (recordLen == 0 || recordOffset >= 4096) continue;
            final recBytes = SlottedPageHelper.getRecord(page, slotId);
            if (recBytes != null) {
              final data = ByteData.sublistView(recBytes);
              final val = DbValue.fromBytes(data, 0, recBytes.length);
              if (val is DbVector) {
                hnsw.insertSync(val, logicalRow >> 16, logicalRow & 0xFFFF);
              }
            }
            logicalRow++;
          }
          db.cache.unpinPageSync(colFilePath, pageId, isDirty: false);
        }
      } else {
        final rowTable = RowTableFile(
          cache: db.cache,
          tableName: schema.name,
          dbDirectory: db.directory,
        );
        final pageCount = db.cache.getActualPageCountSync(rowTable.filePath);
        for (int pageId = 0; pageId < pageCount; pageId++) {
          final page = db.cache.pinPageSync(rowTable.filePath, pageId);
          final byteData = page.byteData;
          final rowCount = byteData.getUint16(1);
          for (int slotId = 0; slotId < rowCount; slotId++) {
            final slotOffset = 5 + slotId * 4;
            final recordOffset = byteData.getUint16(slotOffset);
            final recordLen = byteData.getUint16(slotOffset + 2);
            if (recordLen == 0 || recordOffset >= 4096) continue;
            final recBytes = SlottedPageHelper.getRecord(page, slotId);
            if (recBytes != null) {
              final rowValues = RecordSerializer.deserializeRow(recBytes);
              if (colIdx < rowValues.length) {
                final val = rowValues[colIdx];
                if (val is DbVector) {
                  hnsw.insertSync(val, pageId, slotId);
                }
              }
            }
          }
          db.cache.unpinPageSync(rowTable.filePath, pageId, isDirty: false);
        }
      }
      hnsw.saveSync();
      return QueryResult(
        columns: [],
        rows: [],
        message: "HNSW Vector Index '$indexName' created successfully.",
      );
    }

    if (stmt.usingMethod?.toLowerCase() == 'trigram') {
      final indexFile = '${db.directory}/$indexName.trgm';
      final trgm = TrigramIndex(
        indexPath: indexFile,
        autoSave: false,
        encryptionKey: db.cache.encryptionKey,
        authKey: db.cache.authKey,
      );
      final colIdx = colIndexes.isNotEmpty ? colIndexes[0] : 0;
      final rowTable = _rowTableCache.putIfAbsent(
        tableName,
        () => RowTableFile(
          cache: db.cache,
          tableName: schema.name,
          dbDirectory: db.directory,
        ),
      );
      rowTable.flushActivePageSync();
      final pageCount = db.cache.getActualPageCountSync(rowTable.filePath);
      for (int pageId = 0; pageId < pageCount; pageId++) {
        final page = db.cache.pinPageSync(rowTable.filePath, pageId);
        final byteData = page.byteData;
        final rowCount = byteData.getUint16(1);
        for (int slotId = 0; slotId < rowCount; slotId++) {
          final slotOffset = 5 + slotId * 4;
          final recordOffset = byteData.getUint16(slotOffset);
          final recordLen = byteData.getUint16(slotOffset + 2);
          if (recordLen == 0 || recordOffset >= 4096) continue;
          final recBytes = SlottedPageHelper.getRecord(page, slotId);
          if (recBytes != null) {
            List<DbValue> rowValues;
            try {
              final mvccRecord = MvccRecord.fromBytes(recBytes);
              rowValues = RecordSerializer.deserializeRow(mvccRecord.rowData);
            } catch (_) {
              rowValues = RecordSerializer.deserializeRow(recBytes);
            }
            if (colIdx < rowValues.length) {
              final val = rowValues[colIdx];
              if (val is DbText) {
                trgm.addDocumentSync(val.value, pageId, slotId);
              }
            }
          }
        }
        db.cache.unpinPageSync(rowTable.filePath, pageId, isDirty: false);
      }
      trgm.saveSync();
      return QueryResult(
        columns: [],
        rows: [],
        message:
            "Trigram Index '$indexName' created successfully on '$tableName($colName)'.",
      );
    }

    // Initialize index file
    final indexFile = '${db.directory}/$indexName.idx';
    if (db.directory != ':memory:' && !identical(0, 0.0)) {
      try {
        final f = File(indexFile);
        if (!f.existsSync()) f.createSync(recursive: true);
      } catch (_) {}
    }
    final btree = BTreeIndex(
      cache: db.cache,
      indexPath: indexFile,
      keyColumns: indexCols.length,
    );

    // Scan table and populate index for existing rows
    final rowTable = _rowTableCache.putIfAbsent(
      tableName,
      () => RowTableFile(
        cache: db.cache,
        tableName: schema.name,
        dbDirectory: db.directory,
      ),
    );
    final pageCount = db.cache.getActualPageCountSync(rowTable.filePath);

    final K = indexCols.length;
    final stats = db.catalog.getOrCreateStats(tableName);

    if (K == 1 && colIndexes.isNotEmpty && schema.columnTypes[colIndexes[0]] == DataType.integer) {
      return _buildIntColumnBTreeIndexSync(
        stmt,
        indexName,
        tableName,
        colName,
        schema,
        colIndexes[0],
        btree,
        rowTable,
        pageCount,
        stats,
      );
    }

    int totalRowCount = stats.rowCount > 0
        ? stats.rowCount + 128
        : (pageCount + 1) * 260 + 1024;

    var keys = Float64List(totalRowCount * K);
    var pageIds = Int32List(totalRowCount);
    var slotIds = Int32List(totalRowCount);

    final swScan = Stopwatch()..start();
    int destIdx = 0;
    final schemaLen = schema.columnNames.length;
    double scanMinK = double.infinity;
    double scanMaxK = -double.infinity;
    bool scanAllInts = true;

    if (K == 1) {
      if (colIndexes.isEmpty) {
        for (int pageId = 0; pageId < pageCount; pageId++) {
          final page = db.cache.pinPageSync(rowTable.filePath, pageId);
          final rowCount = SlottedPageHelper.getRowCount(page);
          for (int slotId = 0; slotId < rowCount; slotId++) {
            final recBytes = SlottedPageHelper.getRecord(page, slotId);
            if (recBytes != null) {
              List<DbValue>? fullRow;
              try {
                final mvccRecord = MvccRecord.fromBytes(recBytes);
                fullRow = RecordSerializer.deserializeRow(mvccRecord.rowData);
              } catch (_) {
                fullRow = RecordSerializer.deserializeRow(recBytes);
              }
              if (fullRow.isNotEmpty) {
                final rowContext = <String, DbValue>{};
                for (int i = 0; i < schema.columnNames.length; i++) {
                  rowContext[schema.columnNames[i]] = fullRow[i];
                }
                final exprParts = colName.split("->>");
                if (exprParts.length == 2) {
                  final jsonCol = exprParts[0].replaceAll('(', '').trim();
                  final propName = exprParts[1]
                      .replaceAll("'", "")
                      .replaceAll('"', '')
                      .replaceAll(')', '')
                      .replaceAll('(', '')
                      .trim();
                  final jsonVal = rowContext[jsonCol];
                  if (jsonVal is DbJson) {
                    final extracted = jsonVal.extractPath([propName]);
                    double? dKey;
                    if (extracted is DbInt) {
                      dKey = extracted.value.toDouble();
                    } else if (extracted is DbDouble) {
                      dKey = extracted.value;
                    } else if (extracted is DbText) {
                      dKey = BTreeIndex.stringToKey(extracted.value);
                    }
                    if (dKey != null) {
                      if (destIdx >= keys.length) {
                        final newLen = keys.length * 2 + 100;
                        final newKeys = Float64List(newLen);
                        final newPageIds = Int32List(newLen);
                        final newSlotIds = Int32List(newLen);
                        newKeys.setRange(0, keys.length, keys);
                        newPageIds.setRange(0, pageIds.length, pageIds);
                        newSlotIds.setRange(0, slotIds.length, slotIds);
                        keys = newKeys;
                        pageIds = newPageIds;
                        slotIds = newSlotIds;
                      }
                      keys[destIdx] = dKey;
                      pageIds[destIdx] = pageId;
                      slotIds[destIdx] = slotId;
                      destIdx++;
                      if (dKey < scanMinK) scanMinK = dKey;
                      if (dKey > scanMaxK) scanMaxK = dKey;
                      if (scanAllInts && dKey != dKey.floorToDouble()) {
                        scanAllInts = false;
                      }
                    }
                  }
                }
              }
            }
          }
          db.cache.unpinPageSync(rowTable.filePath, pageId, isDirty: false);
        }
      } else {
        final colIndex = colIndexes[0];
        final colOffsetInRow = 14 + colIndex * 2;
        final nextColOffsetInRow = 14 + (colIndex + 1) * 2;
        final pager = rowTable.pager;
        for (int pageId = 0; pageId < pageCount; pageId++) {
          final cached = pager.getCachedPage(pageId);
          final page = cached ?? db.cache.pinPagerPageSync(pager, pageId);
          final byteData = page.byteData;
          final pageData = page.data;
          final rowCount = byteData.getUint16(1);

          for (int slotId = 0; slotId < rowCount; slotId++) {
            final slotOffset = 5 + slotId * 4;
            final recordOffset = byteData.getUint16(slotOffset);
            final recordLen = byteData.getUint16(slotOffset + 2);

            if (recordLen == 0 || recordOffset >= 4096) continue;

            double? dKey;
            bool isIntKey = false;
            if (recordLen >= 12 && byteData.getUint16(recordOffset + 12) == schemaLen) {
              final startOffset = byteData.getUint16(recordOffset + colOffsetInRow);
              final endOffset = (colIndex + 1 < schemaLen)
                  ? byteData.getUint16(recordOffset + nextColOffsetInRow)
                  : (recordLen - 12);
              final len = endOffset - startOffset;
              if (len > 0) {
                final cellOffset = recordOffset + 12 + startOffset;
                final typeCode = pageData[cellOffset];
                if (typeCode == 1) {
                  isIntKey = true;
                  final valLen = len - 1;
                  if (valLen == 1) {
                    final u = pageData[cellOffset + 1];
                    dKey = (u > 127 ? u - 256 : u).toDouble();
                  } else if (valLen == 2) {
                    dKey = byteData.getInt16(cellOffset + 1).toDouble();
                  } else if (valLen == 4) {
                    dKey = byteData.getInt32(cellOffset + 1).toDouble();
                  } else if (valLen == 8) {
                    dKey = byteData.getInt64(cellOffset + 1).toDouble();
                  }
                } else if (typeCode == 2) {
                  dKey = byteData.getFloat64(cellOffset + 1);
                } else if (typeCode == 3) {
                  final valOffset = cellOffset + 1;
                  final valLen = len - 1;
                  final bytes = byteData.buffer.asUint8List(
                    byteData.offsetInBytes + valOffset,
                    valLen,
                  );
                  dKey = BTreeIndex.stringToKey(utf8.decode(bytes));
                }
              }
            } else {
              int rowStartOffset = recordOffset;
              int rowLength = recordLen;
              if (recordLen >= 12) {
                final countAt12 = byteData.getUint16(recordOffset + 12);
                if (countAt12 == schemaLen ||
                    countAt12 == ((RecordSerializer.compactMagic << 8) | schemaLen)) {
                  rowStartOffset = recordOffset + 12;
                  rowLength = recordLen - 12;
                }
              }
              final pBytes = page.data;
              if (pBytes[rowStartOffset] == RecordSerializer.compactMagic) {
                final count = pBytes[rowStartOffset + 1];
                if (colIndex < count) {
                  final typesStart = rowStartOffset + 2;
                  int cOff = typesStart + count;
                  for (int k = 0; k < colIndex; k++) {
                    cOff += RecordSerializer.compactSerialLen[pBytes[typesStart + k]];
                  }
                  final serial = pBytes[typesStart + colIndex];
                  if (serial >= 1 && serial <= 7) {
                    isIntKey = true;
                    dKey = RecordSerializer.readCompactNumeric(byteData, pBytes, serial, cOff);
                  } else if (serial == 8 || (serial >= 128 && serial <= 131)) {
                    dKey = RecordSerializer.readCompactNumeric(byteData, pBytes, serial, cOff);
                  } else if (serial >= 11 && serial <= 127) {
                    final sLen = serial - 11;
                    dKey = BTreeIndex.stringToKey(
                      utf8.decode(Uint8List.sublistView(pBytes, cOff, cOff + sLen)),
                    );
                  }
                }
              } else {
                final count = byteData.getUint16(rowStartOffset);
                if (colIndex < count) {
                  final startOffset = byteData.getUint16(rowStartOffset + 2 + colIndex * 2);
                  final endOffset = (colIndex + 1 < count)
                      ? byteData.getUint16(rowStartOffset + 2 + (colIndex + 1) * 2)
                      : rowLength;
                  final len = endOffset - startOffset;
                  if (len > 0) {
                    final cellPageOffset = rowStartOffset + startOffset;
                    final typeCode = byteData.getUint8(cellPageOffset);
                    if (typeCode == 1) {
                      isIntKey = true;
                      final valLen = len - 1;
                      if (valLen == 1) {
                        dKey = byteData.getInt8(cellPageOffset + 1).toDouble();
                      } else if (valLen == 2) {
                        dKey = byteData.getInt16(cellPageOffset + 1).toDouble();
                      } else if (valLen == 4) {
                        dKey = byteData.getInt32(cellPageOffset + 1).toDouble();
                      } else if (valLen == 8) {
                        dKey = byteData.getInt64(cellPageOffset + 1).toDouble();
                      }
                    } else if (typeCode == 2) {
                      dKey = byteData.getFloat64(cellPageOffset + 1);
                    } else if (typeCode == 3) {
                      final valOffset = cellPageOffset + 1;
                      final valLen = len - 1;
                      final bytes = byteData.buffer.asUint8List(
                        byteData.offsetInBytes + valOffset,
                        valLen,
                      );
                      dKey = BTreeIndex.stringToKey(utf8.decode(bytes));
                    }
                  }
                }
              }
            }

            if (dKey != null) {
              if (destIdx >= totalRowCount) {
                final newSize = (totalRowCount * 1.5).toInt() + 100;
                final newKeys = Float64List(newSize);
                newKeys.setRange(0, destIdx, keys);
                final newPageIds = Int32List(newSize);
                newPageIds.setRange(0, destIdx, pageIds);
                final newSlotIds = Int32List(newSize);
                newSlotIds.setRange(0, destIdx, slotIds);
                keys = newKeys;
                pageIds = newPageIds;
                slotIds = newSlotIds;
                totalRowCount = newSize;
              }
              keys[destIdx] = dKey;
              pageIds[destIdx] = pageId;
              slotIds[destIdx] = slotId;
              destIdx++;
              if (dKey < scanMinK) scanMinK = dKey;
              if (dKey > scanMaxK) scanMaxK = dKey;
              if (!isIntKey && scanAllInts && dKey != dKey.floorToDouble()) {
                scanAllInts = false;
              }
            }
          }
          if (cached == null) {
            db.cache.unpinPage(page, isDirty: false);
          }
        }
      }
    } else {
      final compositeKey = List<double>.filled(K, 0.0);
      for (int pageId = 0; pageId < pageCount; pageId++) {
        final page = db.cache.pinPageSync(rowTable.filePath, pageId);
        final byteData = page.byteData;
        final rowCount = byteData.getUint16(1);

        for (int slotId = 0; slotId < rowCount; slotId++) {
          final slotOffset = 5 + slotId * 4;
          final recordOffset = byteData.getUint16(slotOffset);
          final recordLen = byteData.getUint16(slotOffset + 2);

          if (recordLen == 0 || recordOffset >= 4096) continue;

          int rowStartOffset = recordOffset;
          int rowLength = recordLen;

          if (recordLen >= 12) {
            final countAt12 = byteData.getUint16(recordOffset + 12);
            if (countAt12 == schemaLen ||
                countAt12 == ((RecordSerializer.compactMagic << 8) | schemaLen)) {
              rowStartOffset = recordOffset + 12;
              rowLength = recordLen - 12;
            }
          }

          final pBytes = page.data;
          final isCompact = pBytes[rowStartOffset] == RecordSerializer.compactMagic;
          final count = isCompact
              ? pBytes[rowStartOffset + 1]
              : byteData.getUint16(rowStartOffset);
          bool hasAllKeys = true;
          for (int i = 0; i < K; i++) {
            final cIdx = colIndexes[i];
            if (cIdx == -1 || cIdx >= count) {
              hasAllKeys = false;
              break;
            }

            double? dKey;
            if (isCompact) {
              final typesStart = rowStartOffset + 2;
              int cOff = typesStart + count;
              for (int k = 0; k < cIdx; k++) {
                cOff += RecordSerializer.compactSerialLen[pBytes[typesStart + k]];
              }
              final serial = pBytes[typesStart + cIdx];
              if (serial >= 11 && serial <= 127) {
                final sLen = serial - 11;
                dKey = BTreeIndex.stringToKey(
                  utf8.decode(Uint8List.sublistView(pBytes, cOff, cOff + sLen)),
                );
              } else {
                dKey = RecordSerializer.readCompactNumeric(byteData, pBytes, serial, cOff);
              }
            } else {
              final startOffset = byteData.getUint16(
                rowStartOffset + 2 + cIdx * 2,
              );
              final endOffset = (cIdx + 1 < count)
                  ? byteData.getUint16(rowStartOffset + 2 + (cIdx + 1) * 2)
                  : rowLength;

              final len = endOffset - startOffset;
              if (len <= 0) {
                hasAllKeys = false;
                break;
              }

              final cellPageOffset = rowStartOffset + startOffset;
              final typeCode = byteData.getUint8(cellPageOffset);
              if (typeCode == 1) {
                final valLen = len - 1;
                if (valLen == 1) {
                  dKey = byteData.getInt8(cellPageOffset + 1).toDouble();
                } else if (valLen == 2) {
                  dKey = byteData.getInt16(cellPageOffset + 1).toDouble();
                } else if (valLen == 4) {
                  dKey = byteData.getInt32(cellPageOffset + 1).toDouble();
                } else if (valLen == 8) {
                  dKey = byteData.getInt64(cellPageOffset + 1).toDouble();
                }
              } else if (typeCode == 2) {
                dKey = byteData.getFloat64(cellPageOffset + 1);
              } else if (typeCode == 3) {
                final valOffset = cellPageOffset + 1;
                final valLen = len - 1;
                final bytes = byteData.buffer.asUint8List(
                  byteData.offsetInBytes + valOffset,
                  valLen,
                );
                final str = utf8.decode(bytes);
                dKey = BTreeIndex.stringToKey(str);
              }
            }

            if (dKey == null) {
              hasAllKeys = false;
              break;
            }
            compositeKey[i] = dKey;
          }

          if (hasAllKeys) {
            if (destIdx >= totalRowCount) {
              final newSize = (totalRowCount * 1.5).toInt() + 100;
              final newKeys = Float64List(newSize * K);
              newKeys.setRange(0, destIdx * K, keys);
              final newPageIds = Int32List(newSize);
              newPageIds.setRange(0, destIdx, pageIds);
              final newSlotIds = Int32List(newSize);
              newSlotIds.setRange(0, destIdx, slotIds);
              keys = newKeys;
              pageIds = newPageIds;
              slotIds = newSlotIds;
              totalRowCount = newSize;
            }
            for (int i = 0; i < K; i++) {
              keys[destIdx * K + i] = compositeKey[i];
            }
            pageIds[destIdx] = pageId;
            slotIds[destIdx] = slotId;
            destIdx++;
          }
        }
        db.cache.unpinPageSync(rowTable.filePath, pageId, isDirty: false);
      }
    }
    final actualRowCount = destIdx;
    var finalKeys = keys;
    var finalPageIds = pageIds;
    var finalSlotIds = slotIds;

    swScan.stop();

    final swSort = Stopwatch()..start();
    Int32List? indices;
    int precountedDistinct = -1;
    if (K == 1) {
      bool sortedWithCounting = false;
      if (actualRowCount >= 100 && scanAllInts && scanMinK.isFinite && scanMaxK.isFinite) {
        final span = (scanMaxK - scanMinK).toInt();
        if (span >= 0 && span <= 65536) {
          final minInt = scanMinK.toInt();
          final counts = Int32List(span + 2);
          for (int i = 0; i < actualRowCount; i++) {
            counts[finalKeys[i].toInt() - minInt + 1]++;
          }
          int dc = 0;
          for (int i = 1; i <= span + 1; i++) {
            if (counts[i] > 0) dc++;
            counts[i] += counts[i - 1];
          }
          precountedDistinct = dc;
          final outKeys = Float64List(actualRowCount);
          final outPages = Int32List(actualRowCount);
          final outSlots = Int32List(actualRowCount);
          for (int i = 0; i < actualRowCount; i++) {
            final idx = counts[finalKeys[i].toInt() - minInt]++;
            outKeys[idx] = finalKeys[i];
            outPages[idx] = finalPageIds[i];
            outSlots[idx] = finalSlotIds[i];
          }
          finalKeys = outKeys;
          finalPageIds = outPages;
          finalSlotIds = outSlots;
          sortedWithCounting = true;
        }
      }
      if (!sortedWithCounting) {
        _quickSort1Direct(
          finalKeys,
          finalPageIds,
          finalSlotIds,
          0,
          actualRowCount - 1,
        );
      }
    } else {
      indices = Int32List(actualRowCount);
      for (int i = 0; i < actualRowCount; i++) {
        indices[i] = i;
      }
      _quickSortK(
        indices,
        finalKeys,
        finalPageIds,
        finalSlotIds,
        K,
        0,
        actualRowCount - 1,
      );
    }
    swSort.stop();

    totalRowCount = actualRowCount;
    stats.rowCount = actualRowCount;

    btree.buildBottomUpSync(
      finalKeys,
      finalPageIds,
      finalSlotIds,
      actualRowCount,
      K: K,
      indices: indices,
    );
    db._indexCache[indexName] = btree;

    final cStats = stats.columnStats.putIfAbsent(colName, () => MinMaxStats());

    int distinctCount = 0;
    if (precountedDistinct >= 0) {
      distinctCount = precountedDistinct;
    } else if (totalRowCount > 0) {
      distinctCount = 1;
      if (K == 1) {
        for (int i = 1; i < totalRowCount; i++) {
          if (finalKeys[i] != finalKeys[i - 1]) {
            distinctCount++;
          }
        }
      } else {
        for (int i = 1; i < totalRowCount; i++) {
          final idxCurr = indices![i];
          final idxPrev = indices[i - 1];
          bool diff = false;
          for (int k = 0; k < K; k++) {
            if (finalKeys[idxCurr * K + k] != finalKeys[idxPrev * K + k]) {
              diff = true;
              break;
            }
          }
          if (diff) {
            distinctCount++;
          }
        }
      }
    }

    cStats.distinctCount += distinctCount;
    if (totalRowCount > 0) {
      final minVal = K == 1 ? finalKeys[0] : finalKeys[indices![0] * K];
      final maxVal = K == 1 ? finalKeys[totalRowCount - 1] : finalKeys[indices![totalRowCount - 1] * K];
      if (cStats.min == null || minVal < cStats.min!) cStats.min = minVal;
      if (cStats.max == null || maxVal > cStats.max!) cStats.max = maxVal;
    }

    stats.rowCount = totalRowCount;
    final indexedCount = totalRowCount;

    return QueryResult(
      columns: [],
      rows: [],
      message:
          "Index '${stmt.name}' created successfully on '$tableName($colName)' ($indexedCount rows indexed).",
    );
  }

  static int _autoSavepointSeq = 0;

  QueryResult _executePlSqlBlockSync(PlSqlBlock block) {
    for (final cursor in block.cursors) {
      _cursorMap[cursor.name.toLowerCase()] = _CursorState(
        name: cursor.name,
        selectStmt: cursor.selectStmt,
      );
    }

    for (final decl in block.declarations) {
      DbValue initialVal = DbNull();
      if (decl.initialValue != null) {
        final fn = _jitCache.putIfAbsent(
          decl.initialValue!,
          () => JitCompiler.compile(decl.initialValue!),
        );
        initialVal = fn(_env);
        if (initialVal is! DbNull && initialVal.type != decl.type) {
          if (decl.type == DataType.double && initialVal is DbInt) {
            initialVal = DbDouble(initialVal.value.toDouble());
          } else {
            throw Exception(
              "Type mismatch in declaration of '${decl.name}'. Expected ${decl.type}, found ${initialVal.type}.",
            );
          }
        }
      }
      _env[decl.name] = initialVal;
    }

    final wasTxActive = db.cache.isTransactionActive;
    if (!wasTxActive) {
      db.cache.startTransaction(db.catalog);
    }

    String? autoSp;
    if (wasTxActive &&
        block.exceptionHandlers != null &&
        block.exceptionHandlers!.isNotEmpty) {
      autoSp = '_auto_sp_${_autoSavepointSeq++}';
      db.cache.createSavepoint(autoSp, db.catalog);
    }

    QueryResult? lastResult;
    try {
      for (final stmt in block.body) {
        final res = _executeNodeSync(stmt);
        if (res is Future) {
          throw Exception(
            "Asynchronous operations are not supported inside PL/SQL blocks.",
          );
        }
        if (res is QueryResult) {
          lastResult = res;
        }
      }
      _flushDelayedIndexUpdates();
      _flushActiveTablePages();
      if (!wasTxActive && db.cache.isTransactionActive) {
        db.cache.commitTransaction();
      }
    } catch (e) {
      _delayedIndexUpdates.clear();
      _flushActiveTablePages();
      if (!wasTxActive && db.cache.isTransactionActive) {
        db.cache.rollbackTransactionSync(db.catalog);
      } else if (autoSp != null) {
        db.cache.rollbackToSavepoint(autoSp, db.catalog);
      }
      _rowTableCache.clear();

      if (block.exceptionHandlers != null &&
          block.exceptionHandlers!.isNotEmpty) {
        final handler = block.exceptionHandlers!.firstWhere(
          (h) =>
              h.exceptionName.toLowerCase() == 'others' ||
              e.toString().toLowerCase().contains(
                h.exceptionName.toLowerCase(),
              ),
          orElse: () => block.exceptionHandlers!.first,
        );
        for (final stmt in handler.body) {
          final res = _executeNodeSync(stmt);
          if (res is Future) {
            throw Exception(
              "Asynchronous operations are not supported inside exception handlers.",
            );
          }
          if (res is QueryResult) {
            lastResult = res;
          }
        }
      } else {
        rethrow;
      }
    }

    return lastResult ??
        QueryResult(
          columns: [],
          rows: [],
          message: "PL/SQL block executed successfully.",
        );
  }

  void _executeIfSync(IfStmt stmt) {
    final condFn = _jitCache.putIfAbsent(
      stmt.condition,
      () => JitCompiler.compile(stmt.condition),
    );
    final cond = condFn(_env);
    if ((cond is DbInt && cond.value == 1) || (cond is DbBool && cond.value)) {
      for (final s in stmt.thenBranch) {
        final res = _executeNodeSync(s);
        if (res is Future) {
          throw Exception(
            "Asynchronous operations are not supported inside IF branches.",
          );
        }
      }
      return;
    }

    for (final branch in stmt.elsifBranches) {
      final elsifCondFn = _jitCache.putIfAbsent(
        branch.condition,
        () => JitCompiler.compile(branch.condition),
      );
      final elsifCond = elsifCondFn(_env);
      if ((elsifCond is DbInt && elsifCond.value == 1) ||
          (elsifCond is DbBool && elsifCond.value)) {
        for (final s in branch.body) {
          final res = _executeNodeSync(s);
          if (res is Future) {
            throw Exception(
              "Asynchronous operations are not supported inside ELSIF branches.",
            );
          }
        }
        return;
      }
    }

    if (stmt.elseBranch != null) {
      for (final s in stmt.elseBranch!) {
        final res = _executeNodeSync(s);
        if (res is Future) {
          throw Exception(
            "Asynchronous operations are not supported inside ELSE branches.",
          );
        }
      }
    }
  }

  void _executeWhileSync(WhileStmt stmt) {
    final condFn = _jitCache.putIfAbsent(
      stmt.condition,
      () => JitCompiler.compile(stmt.condition),
    );
    while (true) {
      final cond = condFn(_env);
      if ((cond is DbInt && cond.value == 1) || (cond is DbBool && cond.value)) {
        for (final s in stmt.body) {
          final res = _executeNodeSync(s);
          if (res is Future) {
            throw Exception(
              "Asynchronous operations are not supported inside WHILE loops.",
            );
          }
        }
      } else {
        break;
      }
    }
  }

  void _flushDelayedIndexUpdates() {
    if (_delayedIndexUpdates.isEmpty) return;
    final grouped = <String, List<_IndexUpdate>>{};
    for (final update in _delayedIndexUpdates) {
      grouped.putIfAbsent(update.indexName, () => []).add(update);
    }
    for (final entry in grouped.entries) {
      final indexName = entry.key;
      final btree = db.getOrInitIndexSync(indexName);
      final updates = entry.value;

      // Check if updates are already sorted (common for sequential auto-increment keys)
      bool isSorted = true;
      for (int i = 0; i < updates.length - 1; i++) {
        final a = updates[i].key;
        final b = updates[i + 1].key;
        final len = a.length < b.length ? a.length : b.length;
        int cmp = 0;
        for (int j = 0; j < len; j++) {
          cmp = a[j].compareTo(b[j]);
          if (cmp != 0) break;
        }
        if (cmp == 0) {
          cmp = a.length.compareTo(b.length);
        }
        if (cmp > 0) {
          isSorted = false;
          break;
        }
      }
      if (!isSorted) {
        updates.sort((a, b) {
          final len = a.key.length < b.key.length ? a.key.length : b.key.length;
          for (int i = 0; i < len; i++) {
            final cmp = a.key[i].compareTo(b.key[i]);
            if (cmp != 0) return cmp;
          }
          return a.key.length.compareTo(b.key.length);
        });
      }

      // Check if index is safe for batch loading
      bool canUseBatch = false;
      if (updates.isNotEmpty && updates[0].key.isNotEmpty) {
        btree.initSync();
        final minNewKey = updates[0].key[0];
        if (btree.isSafeForBatch(minNewKey)) {
          canUseBatch = true;
        }
      }

      if (canUseBatch) {
        final stats = db.catalog.getOrCreateStats(updates[0].tableName);
        final cStats = stats.columnStats.putIfAbsent(
          updates[0].columnName,
          () => MinMaxStats(),
        );

        final K = updates[0].key.length;
        final keys = Float64List(updates.length * K);
        final pageIds = Int32List(updates.length);
        final slotIds = Int32List(updates.length);

        int distinctCountDelta = 0;
        List<double>? lastKey;

        for (int i = 0; i < updates.length; i++) {
          final u = updates[i];
          for (int k = 0; k < K; k++) {
            keys[i * K + k] = u.key[k];
          }
          pageIds[i] = u.pageId;
          slotIds[i] = u.slotId;

          if (lastKey == null || !_areKeysEqual(lastKey, u.key)) {
            distinctCountDelta++;
            lastKey = u.key;
          }
        }

        btree.insertSortedBatchSync(keys, pageIds, slotIds, K);

        cStats.distinctCount += distinctCountDelta;
        if (updates.isNotEmpty && updates.first.key.isNotEmpty) {
          final minVal = updates.first.key[0];
          final maxVal = updates.last.key[0];
          if (cStats.min == null || minVal < cStats.min!) cStats.min = minVal;
          if (cStats.max == null || maxVal > cStats.max!) cStats.max = maxVal;
        }
      } else {
        for (final u in updates) {
          final isNewKey = btree.insertSync(u.key, u.pageId, u.slotId);
          if (isNewKey) {
            final stats = db.catalog.getOrCreateStats(u.tableName);
            final cStats = stats.columnStats.putIfAbsent(
              u.columnName,
              () => MinMaxStats(),
            );
            cStats.distinctCount++;
            if (u.key.isNotEmpty) {
              final keyVal = u.key[0];
              if (cStats.min == null || keyVal < cStats.min!)
                cStats.min = keyVal;
              if (cStats.max == null || keyVal > cStats.max!)
                cStats.max = keyVal;
            }
          }
        }
      }
    }
    _flushActiveTablePages();
    _delayedIndexUpdates.clear();
  }

  void _flushActiveTablePages() {
    for (final table in _rowTableCache.values) {
      table.flushActivePageSync();
    }
    for (final indexFile in _dirtyHnswIndexes) {
      final hnsw = _hnswCache[indexFile];
      if (hnsw != null) {
        hnsw.saveSync();
      }
    }
    _dirtyHnswIndexes.clear();
  }

  void _resetActiveTablePages() {
    for (final table in _rowTableCache.values) {
      table.resetActivePageSync();
    }
    _dirtyHnswIndexes.clear();
    _hnswCache.clear();
  }

  QueryResult _executeExplain(ExplainStmt stmt) {
    _flushDelayedIndexUpdates();
    final plan = db.planner.planSelect(stmt.selectStmt);
    final planStr = plan.getPlanString();
    return QueryResult(
      columns: ['QUERY PLAN'],
      rows: [
        [DbText(planStr)],
      ],
      message: 'Explain plan generated successfully.',
    );
  }

  QueryResult _executeAnalyze(AnalyzeStmt stmt) {
    final tableName = stmt.tableName.toLowerCase();
    final schema = db.catalog.getTableSchema(tableName);
    if (schema == null) {
      throw Exception("Table '$tableName' does not exist.");
    }
    if (schema.isColumnar) {
      throw Exception("Analyze is not supported on columnar tables.");
    }

    final stats = db.catalog.getOrCreateStats(schema.name);
    stats.rowCount = 0;
    stats.columnStats.clear();

    final rowTable = _rowTableCache.putIfAbsent(
      tableName,
      () => RowTableFile(
        cache: db.cache,
        tableName: schema.name,
        dbDirectory: db.directory,
      ),
    );

    final pager = db.cache.getOrCreatePager(rowTable.filePath);
    final pageCount = pager.getPageCountSync();

    final Map<int, Set<DbValue>> colValues = {};
    for (int i = 0; i < schema.columnNames.length; i++) {
      colValues[i] = <DbValue>{};
    }

    final currentTx = db.cache.currentMvccTx;
    final currentTxId = currentTx?.txId ?? 0;
    final activeTxIds = currentTx?.activeTxIds ?? const <int>{};
    final txManager = db.cache.mvccTxManager;

    for (int pageId = 0; pageId < pageCount; pageId++) {
      final page = db.cache.pinPageSync(rowTable.filePath, pageId);
      final rowCount = SlottedPageHelper.getRowCount(page);
      for (int slotId = 0; slotId < rowCount; slotId++) {
        final recBytes = SlottedPageHelper.getRecord(page, slotId);
        if (recBytes != null) {
          List<DbValue>? rowValues;
          try {
            final mvccRecord = MvccRecord.fromBytes(recBytes);
            if (txManager.isVisible(
              mvccRecord.xmin,
              mvccRecord.xmax,
              currentTxId,
              activeTxIds,
            )) {
              rowValues = RecordSerializer.deserializeRow(mvccRecord.rowData);
            }
          } catch (_) {
            rowValues = RecordSerializer.deserializeRow(recBytes);
          }

          if (rowValues != null) {
            stats.rowCount++;
            for (int i = 0; i < schema.columnNames.length; i++) {
              if (i < rowValues.length) {
                final val = rowValues[i];
                if (val is! DbNull) {
                  colValues[i]!.add(val);
                }
              }
            }
          }
        }
      }
      db.cache.unpinPageSync(rowTable.filePath, pageId, isDirty: false);
    }

    // Now populate MinMaxStats
    for (int i = 0; i < schema.columnNames.length; i++) {
      final colName = schema.columnNames[i].toLowerCase();
      final vals = colValues[i]!;
      if (vals.isNotEmpty) {
        final cStats = MinMaxStats();
        cStats.distinctCount = vals.length;

        double? minVal;
        double? maxVal;
        for (final val in vals) {
          final rawVal = val.value;
          if (rawVal is num) {
            final dVal = rawVal.toDouble();
            if (minVal == null || dVal < minVal) minVal = dVal;
            if (maxVal == null || dVal > maxVal) maxVal = dVal;
          }
        }
        cStats.min = minVal;
        cStats.max = maxVal;
        stats.columnStats[colName] = cStats;
      }
    }

    db.catalog.save();

    return QueryResult(
      columns: ['status'],
      rows: [
        [DbText('SUCCESS')],
      ],
      message: "Analyzed table '$tableName'. Row count: ${stats.rowCount}.",
    );
  }

  void _applyDataMasking(
    SelectStmt stmt,
    List<String> resultColumns,
    List<List<DbValue>> rows,
  ) {
    if (currentUser == 'admin' || currentUser == 'system') return;

    List<String?> maskTypes = List.filled(resultColumns.length, null);

    var localProjections = stmt.projections;
    if (localProjections.length == 1 &&
        localProjections[0].expr is VariableExpr &&
        (localProjections[0].expr as VariableExpr).path.first == '*') {
      final schema = db.catalog.getTableSchema(stmt.tableName);
      if (schema != null) {
        for (
          int i = 0;
          i < resultColumns.length && i < schema.columnNames.length;
          i++
        ) {
          final colName = resultColumns[i];
          final idx = schema.columnNamesLower.indexOf(colName.toLowerCase());
          if (idx != -1) {
            maskTypes[i] = schema.columnMaskedWith[idx];
          } else {
            maskTypes[i] = schema.columnMaskedWith[i];
          }
        }
      }
    } else {
      for (
        int i = 0;
        i < resultColumns.length && i < localProjections.length;
        i++
      ) {
        final expr = localProjections[i].expr;
        if (expr is VariableExpr) {
          String? tName;
          String cName = '';
          if (expr.path.length == 1) {
            cName = expr.path.first;
            var schema = db.catalog.getTableSchema(stmt.tableName);
            if (schema != null &&
                schema.columnNamesLower.contains(cName.toLowerCase())) {
              tName = stmt.tableName;
            } else if (stmt.joins.isNotEmpty) {
              for (final join in stmt.joins) {
                schema = db.catalog.getTableSchema(join.tableName);
                if (schema != null &&
                    schema.columnNamesLower.contains(cName.toLowerCase())) {
                  tName = join.tableName;
                  break;
                }
              }
            }
          } else if (expr.path.length >= 2) {
            tName = expr.path[expr.path.length - 2];
            cName = expr.path.last;
          }
          if (tName != null) {
            final schema = db.catalog.getTableSchema(tName);
            if (schema != null) {
              final idx = schema.columnNamesLower.indexOf(cName.toLowerCase());
              if (idx != -1) {
                maskTypes[i] = schema.columnMaskedWith[idx];
              }
            }
          }
        }
      }
    }

    for (int i = 0; i < maskTypes.length; i++) {
      final mask = maskTypes[i]?.toLowerCase();
      if (mask != null) {
        for (final row in rows) {
          final val = row[i];
          if (val is DbText) {
            final str = val.value;
            if (mask == 'credit_card') {
              if (str.length >= 4) {
                row[i] = DbText(
                  'XXXX-XXXX-XXXX-${str.substring(str.length - 4)}',
                );
              } else {
                row[i] = DbText('XXXX');
              }
            } else if (mask == 'email') {
              final parts = str.split('@');
              if (parts.length == 2 && parts[0].isNotEmpty) {
                row[i] = DbText('${parts[0][0]}***@${parts[1]}');
              } else {
                row[i] = DbText('***');
              }
            } else if (mask == 'default') {
              row[i] = DbText('XXXX');
            }
          }
        }
      }
    }
  }

  QueryResult _executeForSync(ForLoopStmt stmt) {
    final startFn = _jitCache.putIfAbsent(
      stmt.startExpr,
      () => JitCompiler.compile(stmt.startExpr),
    );
    final endFn = _jitCache.putIfAbsent(
      stmt.endExpr,
      () => JitCompiler.compile(stmt.endExpr),
    );
    final startVal = startFn(_env);
    final endVal = endFn(_env);
    int start = (startVal is DbInt)
        ? startVal.value
        : int.parse(startVal.toString());
    int end = (endVal is DbInt) ? endVal.value : int.parse(endVal.toString());
    for (int i = start; i <= end; i++) {
      _env[stmt.varName] = DbInt(i);
      for (final s in stmt.body) {
        _executeNodeSync(s);
      }
    }
    return QueryResult(columns: [], rows: [], message: 'FOR loop executed.');
  }
  void _validateRowConstraints(TableSchema schema, List<DbValue> rowValues) {
    for (int i = 0; i < schema.columnNames.length && i < rowValues.length; i++) {
      final isNotNull =
          i < schema.columnNotNull.length && schema.columnNotNull[i];
      if (isNotNull && rowValues[i] is DbNull) {
        throw Exception(
          "NOT NULL constraint violation: column '${schema.columnNames[i]}' cannot be NULL.",
        );
      }
    }

    bool hasCheck = false;
    for (final e in schema.columnCheckExpressions) {
      if (e != null) {
        hasCheck = true;
        break;
      }
    }
    if (hasCheck) {
      final rowMap = <String, DbValue>{};
      for (int c = 0; c < schema.columnNames.length && c < rowValues.length; c++) {
        rowMap[schema.columnNames[c]] = rowValues[c];
        rowMap['${schema.name}.${schema.columnNames[c]}'] = rowValues[c];
      }
      for (int i = 0; i < schema.columnCheckExpressions.length; i++) {
        final checkExpr = schema.columnCheckExpressions[i];
        if (checkExpr == null) continue;
        final res = JitCompiler.compile(checkExpr)(rowMap);
        final failed = (res is DbBool && !res.value) ||
            (res is DbInt && res.value == 0) ||
            (res is DbDouble && res.value == 0.0);
        if (failed) {
          throw Exception(
            "CHECK constraint violation on column '${schema.columnNames[i]}': ${exprToSqlString(checkExpr)}.",
          );
        }
      }
    }
  }

  QueryResult _executeCreateView(CreateViewStmt stmt) {
    final vName = stmt.viewName.toLowerCase();
    final alreadyExists = stmt.isMaterialized
        ? db.catalog.hasMaterializedView(vName)
        : db.catalog.hasView(vName);
    if (alreadyExists) {
      if (stmt.ifNotExists) {
        return QueryResult(
          columns: [],
          rows: [],
          message: "View '${stmt.viewName}' already exists.",
        );
      }
      if (!stmt.orReplace) {
        throw Exception("View '${stmt.viewName}' already exists.");
      }
    }

    final result = _executeSelect(stmt.selectStmt) as QueryResult;

    if (stmt.isMaterialized) {
      final backingTable = '_mv_$vName';
      if (db.catalog.hasTable(backingTable)) {
        _executeDropTable(DropTableStmt(backingTable, ifExists: true));
      }
      final colDefs = <ColumnDef>[];
      for (int i = 0; i < result.columns.length; i++) {
        final colName = result.columns[i].contains('.')
            ? result.columns[i].split('.').last
            : result.columns[i];
        DataType inferred = DataType.text;
        if (result.rows.isNotEmpty && i < result.rows.first.length) {
          final sample = result.rows.first[i];
          if (sample is DbInt) inferred = DataType.integer;
          else if (sample is DbDouble) inferred = DataType.double;
          else if (sample is DbBool) inferred = DataType.boolean;
          else if (sample is DbVector) inferred = DataType.vector;
          else if (sample is DbJson) inferred = DataType.json;
          else if (sample is DbBlob) inferred = DataType.blob;
          else if (sample is DbUuid) inferred = DataType.uuid;
          else if (sample is DbDateTime) inferred = DataType.datetime;
          else if (sample is DbDecimal) inferred = DataType.decimal;
        }
        colDefs.add(ColumnDef(colName, inferred));
      }
      _executeCreateTable(CreateTableStmt(backingTable, colDefs));
      if (result.rows.isNotEmpty) {
        final rowTable = RowTableFile(
          cache: db.cache,
          tableName: backingTable,
          dbDirectory: db.directory,
        );
        rowTable.insertBatchSync(result.rows, generatePointers: false);
        db.catalog.getOrCreateStats(backingTable).rowCount = result.rows.length;
      }
      db.catalog.addMaterializedView(vName, stmt.selectSql);
      return QueryResult(
        columns: [],
        rows: [],
        message: "Materialized view '${stmt.viewName}' created successfully (${result.rows.length} rows).",
      );
    } else {
      db.catalog.addView(vName, stmt.selectSql);
      return QueryResult(
        columns: [],
        rows: [],
        message: "View '${stmt.viewName}' created successfully.",
      );
    }
  }

  QueryResult _executeDropView(DropViewStmt stmt) {
    final vName = stmt.viewName.toLowerCase();
    if (stmt.isMaterialized) {
      if (!db.catalog.hasMaterializedView(vName)) {
        if (stmt.ifExists) {
          return QueryResult(columns: [], rows: [], message: "Materialized view '${stmt.viewName}' does not exist.");
        }
        throw Exception("Materialized view '${stmt.viewName}' does not exist.");
      }
      final backingTable = '_mv_$vName';
      if (db.catalog.hasTable(backingTable)) {
        _executeDropTable(DropTableStmt(backingTable, ifExists: true));
      }
      db.catalog.removeMaterializedView(vName);
      return QueryResult(columns: [], rows: [], message: "Materialized view '${stmt.viewName}' dropped.");
    } else {
      if (!db.catalog.hasView(vName)) {
        if (stmt.ifExists) {
          return QueryResult(columns: [], rows: [], message: "View '${stmt.viewName}' does not exist.");
        }
        throw Exception("View '${stmt.viewName}' does not exist.");
      }
      db.catalog.removeView(vName);
      return QueryResult(columns: [], rows: [], message: "View '${stmt.viewName}' dropped.");
    }
  }

  QueryResult _executeRefreshMaterializedView(RefreshMaterializedViewStmt stmt) {
    final vName = stmt.viewName.toLowerCase();
    final sql = db.catalog.getMaterializedViewSql(vName);
    if (sql == null) {
      throw Exception("Materialized view '${stmt.viewName}' does not exist.");
    }
    final selectStmt = Parser(Lexer(sql).tokenize()).parseScript().first as SelectStmt;
    return _executeCreateView(
      CreateViewStmt(
        viewName: stmt.viewName,
        selectStmt: selectStmt,
        selectSql: sql,
        isMaterialized: true,
        orReplace: true,
      ),
    );
  }

  QueryResult _executeDropTable(DropTableStmt stmt) {
    final cleanName = _cleanTableName(stmt.tableName);
    if (!db.catalog.hasTable(cleanName)) {
      if (stmt.ifExists) {
        return QueryResult(
          columns: [],
          rows: [],
          message: "Table '${stmt.tableName}' does not exist.",
        );
      }
      throw Exception("Table '${stmt.tableName}' does not exist.");
    }
    final cachedTable = _rowTableCache.remove(cleanName);
    cachedTable?.resetActivePageSync();

    final dir = db.directory;
    final checkDisk = db.catalog.loadedFromDisk &&
        dir != ':memory:' &&
        !identical(0, 0.0);
    final tableIndexes = db.catalog.getIndexesForTable(cleanName);
    db.catalog.removeTable(cleanName, saveToFile: false);
    if (tableIndexes.isNotEmpty) {
      for (int i = 0; i < tableIndexes.length; i++) {
        final idx = tableIndexes[i];
        db._indexCache.remove(idx.name.toLowerCase());
        final idxPath = '$dir/${idx.name}.idx';
        final idxPager = db.cache.evictFile(idxPath, flush: false, closeFile: false);
        db.cache.deferDropPager(idxPager, idxPath, checkDisk: checkDisk);
      }
      db.catalog.removeIndexes(tableIndexes, saveToFile: false);
    }
    db.catalog.scheduleSaveAsync();

    final tablePath = '$dir/$cleanName.db';
    final tablePager = db.cache.evictFile(tablePath, flush: false, closeFile: false);
    db.cache.deferDropPager(tablePager, tablePath, checkDisk: checkDisk);

    if (_insertSchemaCache.isNotEmpty) {
      _insertSchemaCache.clear();
    }
    if (_insertClosuresCache.isNotEmpty) {
      _insertClosuresCache.clear();
    }
    _schemaKeyToIndexCache.remove(cleanName);
    if (_referencingTablesCache.isNotEmpty) {
      _referencingTablesCache.clear();
    }
    _indexColIndicesCache.clear();
    db.planner.invalidateCaches();

    return QueryResult(
      columns: [],
      rows: [],
      message: "Table '${stmt.tableName}' dropped successfully.",
    );
  }

  QueryResult _executeDropIndex(DropIndexStmt stmt) {
    final idxName = stmt.indexName.toLowerCase();
    db.catalog.removeIndex(stmt.indexName, saveToFile: false);
    if (db.directory != ':memory:' && !identical(0, 0.0)) {
      unawaited(db.catalog.saveAsync());
    }
    final hnswPath = '${db.directory}/$idxName.hnsw';
    final idxPath = '${db.directory}/${stmt.indexName}.idx';
    _hnswCache.remove(hnswPath);
    _dirtyHnswIndexes.remove(hnswPath);
    db.cache.evictFile(idxPath, flush: false);
    db.cache.evictFile(hnswPath, flush: false);

    if (db.directory != ':memory:' && !identical(0, 0.0)) {
      final idxFile = File(idxPath);
      unawaited(idxFile.delete().catchError((e, s) => idxFile));
      final hnswFile = File(hnswPath);
      unawaited(hnswFile.delete().catchError((e, s) => hnswFile));
    }
    return QueryResult(
      columns: [],
      rows: [],
      message: "Index '${stmt.indexName}' dropped successfully.",
    );
  }

  String _cleanTableName(String raw) {
    var name = raw.trim();
    if (name.length >= 2 &&
        ((name.startsWith("'") && name.endsWith("'")) ||
            (name.startsWith('"') && name.endsWith('"')))) {
      name = name.substring(1, name.length - 1);
    }
    return name.toLowerCase();
  }

  QueryResult _executeDescribeTable(DescribeTableStmt stmt) {
    final cleanName = _cleanTableName(stmt.tableName);
    final s = db.catalog.getTableSchema(cleanName);
    if (s == null) {
      throw Exception("Table '${stmt.tableName}' does not exist.");
    }
    final cols = ['column_name', 'data_type', 'nullable'];
    final rows = <List<DbValue>>[];
    for (int i = 0; i < s.columnNames.length; i++) {
      rows.add([
        DbText(s.columnNames[i]),
        DbText(s.columnTypes[i].name.toUpperCase()),
        DbText('YES'),
      ]);
    }
    return QueryResult(
      columns: cols,
      rows: rows,
      message: "${rows.length} columns described.",
    );
  }

  QueryResult _executeShowColumns(ShowColumnsStmt stmt) {
    return _executeDescribeTable(
      DescribeTableStmt(_cleanTableName(stmt.tableName)),
    );
  }

  QueryResult _executeShowSchemas() {
    return QueryResult(
      columns: ['schema_name'],
      rows: [
        [DbText('public')],
        [DbText('information_schema')],
      ],
      message: "2 schemas found.",
    );
  }

  QueryResult _executePragmaTableInfo(PragmaTableInfoStmt stmt) {
    final cleanName = _cleanTableName(stmt.tableName);
    final s = db.catalog.getTableSchema(cleanName);
    if (s == null) {
      throw Exception("Table '${stmt.tableName}' does not exist.");
    }
    final cols = ['cid', 'name', 'type', 'notnull', 'dflt_value', 'pk'];
    final rows = <List<DbValue>>[];
    for (int i = 0; i < s.columnNames.length; i++) {
      rows.add([
        DbInt(i),
        DbText(s.columnNames[i]),
        DbText(s.columnTypes[i].name.toUpperCase()),
        DbInt(0),
        DbNull(),
        DbInt(0),
      ]);
    }
    return QueryResult(
      columns: cols,
      rows: rows,
      message: "${rows.length} columns found.",
    );
  }

  QueryResult _executeTruncateTable(TruncateTableStmt stmt) {
    final cleanName = _cleanTableName(stmt.tableName);
    final s = db.catalog.getTableSchema(cleanName);
    if (s == null) {
      throw Exception("Table '$cleanName' does not exist.");
    }
    _flushActiveTablePages();
    _resetActiveTablePages();
    _delayedIndexUpdates.removeWhere((u) => u.tableName.toLowerCase() == cleanName);
    _rowTableCache.remove(cleanName);
    _rowTableCache.remove(stmt.tableName.toLowerCase());
    _colTableCache.remove(cleanName);
    _colTableCache.remove(stmt.tableName.toLowerCase());
    _insertSchemaCache.clear();
    _insertClosuresCache.clear();
    _insertPlaceholderIndicesCache.clear();
    _jitCache.clear();
    _hnswCache.removeWhere((k, _) => k.contains(cleanName));
    _dirtyHnswIndexes.removeWhere((k) => k.contains(cleanName));

    db.cache.evictFile('${db.directory}/$cleanName.db');
    db.cache.evictFile('${db.directory}/$cleanName.toast');
    for (final col in s.columnNames) {
      db.cache.evictFile('${db.directory}/${cleanName}_col_$col.db');
    }
    final tableIndexes = db.catalog.getIndexesForTable(cleanName);
    db._indexCache.remove(cleanName);
    final pKeyIdxName = 'idx_${cleanName}_id';
    db._indexCache.remove(pKeyIdxName);
    db.cache.evictFile('${db.directory}/$pKeyIdxName.idx');
    if (db.directory != ':memory:' && !identical(0, 0.0)) {
      final pKeyFile = File('${db.directory}/$pKeyIdxName.idx');
      if (pKeyFile.existsSync()) {
        try { pKeyFile.deleteSync(); } catch (_) {}
      }
    }

    for (final idx in tableIndexes) {
      db._indexCache.remove(idx.name.toLowerCase());
      db.cache.evictFile('${db.directory}/${idx.name}.idx');
      db.cache.evictFile('${db.directory}/${idx.name}.hnsw');
      db.cache.evictFile('${db.directory}/${idx.name}.ivf');
      if (db.directory != ':memory:' && !identical(0, 0.0)) {
        final idxFile = File('${db.directory}/${idx.name}.idx');
        if (idxFile.existsSync()) {
          try { idxFile.deleteSync(); } catch (_) {}
        }
        final hnswFile = File('${db.directory}/${idx.name}.hnsw');
        if (hnswFile.existsSync()) {
          try { hnswFile.deleteSync(); } catch (_) {}
        }
      }
    }
    _indexExistsCache.clear();
    _indexColIdxCache.clear();
    _indexColIndicesCache.clear();
    _indexFileNameCache.clear();

    if (db.directory != ':memory:' && !identical(0, 0.0)) {
      final tableFile = File('${db.directory}/$cleanName.db');
      if (tableFile.existsSync()) {
        try {
          tableFile.deleteSync();
        } catch (_) {}
      }
      final toastFile = File('${db.directory}/$cleanName.toast');
      if (toastFile.existsSync()) {
        try {
          toastFile.deleteSync();
        } catch (_) {}
      }
      for (final col in s.columnNames) {
        final colFile = File('${db.directory}/${cleanName}_col_$col.db');
        if (colFile.existsSync()) {
          try { colFile.deleteSync(); } catch (_) {}
        }
      }
    }

    final stats = db.catalog.getOrCreateStats(cleanName);
    stats.rowCount = 0;
    stats.columnStats.clear();
    db.catalog.save();

    db.notifyTableMutated(cleanName);
    return QueryResult(
      columns: [],
      rows: [],
      message: "Table '$cleanName' truncated successfully.",
    );
  }
}

class _IndexUpdate {
  final String indexName;
  final String tableName;
  final String columnName;
  final List<double> key;
  final int pageId;
  final int slotId;

  _IndexUpdate({
    required this.indexName,
    required this.tableName,
    required this.columnName,
    required this.key,
    required this.pageId,
    required this.slotId,
  });
}

bool _hasAggregate(List<Projection> projections) {
  for (final proj in projections) {
    if (_hasAggregateExpr(proj.expr)) return true;
  }
  return false;
}

bool _hasAggregateExpr(Expression expr) {
  if (expr is FunctionCallExpr) {
    final name = expr.name.toLowerCase();
    if (name == 'count' ||
        name == 'sum' ||
        name == 'avg' ||
        name == 'min' ||
        name == 'max') {
      return true;
    }
  }
  if (expr is BinaryExpr) {
    return _hasAggregateExpr(expr.left) || _hasAggregateExpr(expr.right);
  }
  return false;
}

DbVector? _parseVectorFromString(String s) {
  final trimmed = s.trim();
  if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
    final body = trimmed.substring(1, trimmed.length - 1).trim();
    if (body.isEmpty) return DbVector([]);
    try {
      final elements = body
          .split(',')
          .map((e) => double.parse(e.trim()))
          .toList();
      return DbVector(elements);
    } catch (_) {
      return null;
    }
  }
  return null;
}

class _DeleteTarget {
  final int pageId;
  final int slotId;
  final List<DbValue> rowValues;
  _DeleteTarget(this.pageId, this.slotId, this.rowValues);
}

void _swapDirect(
  Float64List keys,
  Int32List pageIds,
  Int32List slotIds,
  int i,
  int j,
) {
  final tKey = keys[i]; keys[i] = keys[j]; keys[j] = tKey;
  final tPage = pageIds[i]; pageIds[i] = pageIds[j]; pageIds[j] = tPage;
  final tSlot = slotIds[i]; slotIds[i] = slotIds[j]; slotIds[j] = tSlot;
}

bool _isGreaterDirect(double k1, int p1, int s1, double k2, int p2, int s2) {
  if (k1 > k2) return true;
  if (k1 < k2) return false;
  if (p1 > p2) return true;
  if (p1 < p2) return false;
  return s1 > s2;
}

void _insertionSort1Direct(
  Float64List keys,
  Int32List pageIds,
  Int32List slotIds,
  int left,
  int right,
) {
  for (int i = left + 1; i <= right; i++) {
    final tempKey = keys[i];
    final tempPage = pageIds[i];
    final tempSlot = slotIds[i];

    int j = i - 1;
    while (j >= left) {
      final kJ = keys[j];
      bool isJGreaterThanTemp = false;
      if (kJ > tempKey) {
        isJGreaterThanTemp = true;
      } else if (kJ == tempKey) {
        final pJ = pageIds[j];
        if (pJ > tempPage) {
          isJGreaterThanTemp = true;
        } else if (pJ == tempPage) {
          if (slotIds[j] > tempSlot) {
            isJGreaterThanTemp = true;
          }
        }
      }

      if (!isJGreaterThanTemp) break;
      keys[j + 1] = keys[j];
      pageIds[j + 1] = pageIds[j];
      slotIds[j + 1] = slotIds[j];
      j--;
    }
    keys[j + 1] = tempKey;
    pageIds[j + 1] = tempPage;
    slotIds[j + 1] = tempSlot;
  }
}

void _quickSort1Direct(
  Float64List keys,
  Int32List pageIds,
  Int32List slotIds,
  int left,
  int right,
) {
  if (left >= right) return;
  if (right - left <= 15) {
    _insertionSort1Direct(keys, pageIds, slotIds, left, right);
    return;
  }

  final center = (left + right) >> 1;
  if (_isGreaterDirect(keys[left], pageIds[left], slotIds[left], keys[center], pageIds[center], slotIds[center])) {
    _swapDirect(keys, pageIds, slotIds, left, center);
  }
  if (_isGreaterDirect(keys[left], pageIds[left], slotIds[left], keys[right], pageIds[right], slotIds[right])) {
    _swapDirect(keys, pageIds, slotIds, left, right);
  }
  if (_isGreaterDirect(keys[center], pageIds[center], slotIds[center], keys[right], pageIds[right], slotIds[right])) {
    _swapDirect(keys, pageIds, slotIds, center, right);
  }

  final pivotKey = keys[center];
  final pivotPage = pageIds[center];
  final pivotSlot = slotIds[center];

  int i = left;
  int j = right;
  while (i <= j) {
    while (true) {
      final k = keys[i];
      if (k < pivotKey) {
        i++;
        continue;
      }
      if (k > pivotKey) break;
      final p = pageIds[i];
      if (p < pivotPage) {
        i++;
        continue;
      }
      if (p > pivotPage) break;
      if (slotIds[i] < pivotSlot) {
        i++;
        continue;
      }
      break;
    }
    while (true) {
      final k = keys[j];
      if (k > pivotKey) {
        j--;
        continue;
      }
      if (k < pivotKey) break;
      final p = pageIds[j];
      if (p > pivotPage) {
        j--;
        continue;
      }
      if (p < pivotPage) break;
      if (slotIds[j] > pivotSlot) {
        j--;
        continue;
      }
      break;
    }
    if (i <= j) {
      _swapDirect(keys, pageIds, slotIds, i, j);
      i++;
      j--;
    }
  }
  if (left < j) _quickSort1Direct(keys, pageIds, slotIds, left, j);
  if (i < right) _quickSort1Direct(keys, pageIds, slotIds, i, right);
}

void _quickSortK(
  Int32List indices,
  Float64List keys,
  Int32List pageIds,
  Int32List slotIds,
  int K,
  int left,
  int right,
) {
  if (left >= right) return;

  final center = (left + right) >> 1;
  if (_compareK(indices[left], indices[center], keys, pageIds, slotIds, K) >
      0) {
    _swap(indices, left, center);
  }
  if (_compareK(indices[left], indices[right], keys, pageIds, slotIds, K) > 0) {
    _swap(indices, left, right);
  }
  if (_compareK(indices[center], indices[right], keys, pageIds, slotIds, K) >
      0) {
    _swap(indices, center, right);
  }

  final pivotIdx = indices[center];
  int i = left;
  int j = right;
  while (i <= j) {
    while (_compareK(indices[i], pivotIdx, keys, pageIds, slotIds, K) < 0) {
      i++;
    }
    while (_compareK(indices[j], pivotIdx, keys, pageIds, slotIds, K) > 0) {
      j--;
    }
    if (i <= j) {
      final temp = indices[i];
      indices[i] = indices[j];
      indices[j] = temp;
      i++;
      j--;
    }
  }
  if (left < j) _quickSortK(indices, keys, pageIds, slotIds, K, left, j);
  if (i < right) _quickSortK(indices, keys, pageIds, slotIds, K, i, right);
}

int _compareK(
  int idxA,
  int idxB,
  Float64List keys,
  Int32List pageIds,
  Int32List slotIds,
  int K,
) {
  for (int k = 0; k < K; k++) {
    final cmp = keys[idxA * K + k].compareTo(keys[idxB * K + k]);
    if (cmp != 0) return cmp;
  }
  final cmpPage = pageIds[idxA].compareTo(pageIds[idxB]);
  if (cmpPage != 0) return cmpPage;
  return slotIds[idxA].compareTo(slotIds[idxB]);
}

void _swap(Int32List indices, int i, int j) {
  final temp = indices[i];
  indices[i] = indices[j];
  indices[j] = temp;
}

class _CursorState {
  final String name;
  final SelectStmt selectStmt;
  bool isOpen = false;
  QueryResult? result;
  int cursorIndex = 0;
  bool found = false;

  _CursorState({required this.name, required this.selectStmt});
}
