import 'dart:async';
import 'dart:convert';
import '../executor/interpreter.dart';
import '../executor/value.dart';
import '../storage/catalog.dart';
import '../storage/table_file.dart';
import '../storage/btree_index.dart';
import '../cache/page_cache.dart';
import '../parser/ast.dart';
import 'document.dart';
import 'query_filter.dart';
import 'document_mutator.dart';

/// Result summary of an update operation.
class UpdateResult {
  final int matchedCount;
  final int modifiedCount;
  final String? upsertedId;

  UpdateResult({
    required this.matchedCount,
    required this.modifiedCount,
    this.upsertedId,
  });

  @override
  String toString() =>
      'UpdateResult(matched: $matchedCount, modified: $modifiedCount, upsertedId: $upsertedId)';
}

/// A schema-less NoSQL Document Collection backed by ULTSQL's high-speed slotted-page engine.
class Collection {
  /// The collection name (e.g. 'users', 'orders').
  final String name;

  /// The underlying [Database] instance.
  final Database db;

  late final String tableName;
  bool _initialized = false;
  final Map<String, bool> _indexes = {};
  RowTableFile? _rowTable;
  final Map<String, Document> _hotCache = <String, Document>{};
  static const int _maxHotCache = 100000;

  Collection(this.name, this.db) {
    tableName = '_coll_${name.toLowerCase()}';
  }

  void _cacheDoc(Document doc) {
    if (_hotCache.length >= _maxHotCache) {
      _hotCache.remove(_hotCache.keys.first);
    }
    _hotCache[doc.id] = doc;
  }

  /// Ensures the internal backing table and primary key index exist.
  Future<void> ensureTable() async {
    ensureTableSync();
  }

  /// Synchronously ensures the internal table and B+ Tree index exist.
  void ensureTableSync() {
    if (_initialized) return;
    if (!db.catalog.hasTable(tableName)) {
      final schema = TableSchema(
        name: tableName,
        columnNames: ['_id', 'doc'],
        columnTypes: [DataType.text, DataType.json],
        columnPrimaryKey: [true, false],
      );
      db.catalog.addTable(schema);
    }
    final idxName = 'idx_${tableName}__id';
    if (!db.catalog.hasIndex(idxName)) {
      db.catalog.addIndex(
        IndexSchema(
          name: idxName,
          tableName: tableName,
          columnName: '_id',
        ),
      );
      db.getOrInitIndexSync(idxName);
    }
    _initialized = true;
  }

  /// Converts a field value to a numeric B+Tree index search key.
  double? _toIndexKey(dynamic val) {
    if (val == null) return null;
    if (val is num) return val.toDouble();
    return BTreeIndex.stringToKey(val.toString());
  }

  BTreePointer? _getPointerForDocId(String targetId) {
    ensureTableSync();
    final idxName = 'idx_${tableName}__id';
    final idx = db.catalog.getIndexForColumn(tableName, '_id') ??
        (db.catalog.hasIndex(idxName) ? db.catalog.getIndex(idxName) : null);
    if (idx != null) {
      final dKey = _toIndexKey(targetId);
      if (dKey != null) {
        final btree = db.getOrInitIndexSync(idx.name.toLowerCase());
        return btree.searchSync([dKey]);
      }
    }
    return null;
  }

  Document? _fetchDocAtPointer(BTreePointer ptr) {
    final rowTable = _rowTable ??= RowTableFile(
      cache: db.cache,
      tableName: tableName,
      dbDirectory: db.directory,
    );

    final page = db.cache.pinPageSync(rowTable.filePath, ptr.pageId);
    try {
      final recBytes = SlottedPageHelper.getRecord(page, ptr.slotId);
      if (recBytes != null) {
        List<DbValue>? fullRow;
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
            fullRow = RecordSerializer.deserializeRow(
              mvccRecord.rowData,
              null,
              rowTable.toastManager,
            );
          }
        } catch (_) {
          fullRow = RecordSerializer.deserializeRow(
            recBytes,
            null,
            rowTable.toastManager,
          );
        }

        if (fullRow != null && fullRow.length >= 2) {
          return _docFromRow(fullRow);
        }
      }
    } finally {
      db.cache.unpinPageSync(rowTable.filePath, ptr.pageId, isDirty: false);
    }
    return null;
  }

  BTreeIndex _getOrInitFieldIndex(String fieldPath) {
    final sanitized = fieldPath.replaceAll('.', '_');
    final idxName = 'idx_${tableName}_$sanitized';
    return db.getOrInitIndexSync(idxName);
  }

  void _updateFieldIndexes(Document doc, BTreePointer ptr) {
    for (final fieldPath in _indexes.keys) {
      final val = doc.getByPath(fieldPath);
      if (val != null) {
        final dKey = _toIndexKey(val);
        if (dKey != null) {
          final btree = _getOrInitFieldIndex(fieldPath);
          btree.insertSync([dKey], ptr.pageId, ptr.slotId);
        }
      }
    }
  }

  void _pruneStalePrimaryKeyPointer(String docId, [BTreePointer? oldPtr]) {
    final idxName = 'idx_${tableName}__id';
    final idx = db.catalog.getIndexForColumn(tableName, '_id') ??
        (db.catalog.hasIndex(idxName) ? db.catalog.getIndex(idxName) : null);
    if (idx == null) return;
    final dKey = _toIndexKey(docId);
    if (dKey == null) return;

    final btree = db.getOrInitIndexSync(idx.name.toLowerCase());
    int currentPageId = btree.findLeafPageId([dKey]);
    if (currentPageId < 0) return;

    int pagesChecked = 0;
    while (currentPageId != -1 && pagesChecked < 3) {
      pagesChecked++;
      final page = db.cache.pinPageSync(btree.indexPath, currentPageId);
      bool isDirty = false;
      bool foundKeyInPage = false;
      int nextPageId = -1;
      try {
        int keyCount = page.byteData.getUint16(2);
        final isCompact = page.byteData.getUint8(0) == BTreeIndex.compactPageType;
        int i = 0;
        while (i < keyCount) {
          final double k = isCompact
              ? page.byteData.getInt32(4 + i * 4).toDouble()
              : page.byteData.getFloat64(4 + i * 8);
          if (k == dKey) {
            foundKeyInPage = true;
            final int pId;
            final int sId;
            if (isCompact) {
              final packed = page.byteData.getUint32(BTreeIndex.compactPtrOffset + i * 4);
              pId = packed >>> BTreeIndex.compactSlotBits;
              sId = packed & BTreeIndex.compactSlotMask;
            } else {
              pId = page.byteData.getInt32(btree.pageIdOffset + i * 4);
              sId = page.byteData.getUint16(btree.slotIdOffset + i * 2);
            }
            final ptr = BTreePointer(pId, sId);

            bool isStale = false;
            if (oldPtr != null && pId == oldPtr.pageId && sId == oldPtr.slotId) {
              isStale = true;
            } else {
              final doc = _fetchDocAtPointer(ptr);
              if (doc == null || doc.id != docId) {
                isStale = true;
              }
            }

            if (isStale) {
              if (isCompact) {
                for (int j = i; j < keyCount - 1; j++) {
                  page.byteData.setInt32(4 + j * 4, page.byteData.getInt32(4 + (j + 1) * 4));
                  page.byteData.setUint32(
                    BTreeIndex.compactPtrOffset + j * 4,
                    page.byteData.getUint32(BTreeIndex.compactPtrOffset + (j + 1) * 4),
                  );
                }
              } else {
                for (int j = i; j < keyCount - 1; j++) {
                  final nextKey = page.byteData.getFloat64(4 + (j + 1) * 8);
                  page.byteData.setFloat64(4 + j * 8, nextKey);
                  final nextPId =
                      page.byteData.getInt32(btree.pageIdOffset + (j + 1) * 4);
                  page.byteData.setInt32(btree.pageIdOffset + j * 4, nextPId);
                  final nextSId =
                      page.byteData.getUint16(btree.slotIdOffset + (j + 1) * 2);
                  page.byteData.setUint16(btree.slotIdOffset + j * 2, nextSId);
                }
              }
              keyCount--;
              page.byteData.setUint16(2, keyCount);
              page.markDirty();
              isDirty = true;
              continue;
            }
          } else if (foundKeyInPage && k > dKey) {
            break;
          }
          i++;
        }
        nextPageId = page.byteData.getInt32(
          isCompact ? BTreeIndex.compactSiblingOffset : btree.siblingOffset,
        );
      } finally {
        db.cache.unpinPageSync(btree.indexPath, currentPageId, isDirty: isDirty);
      }
      if (foundKeyInPage && nextPageId != -1) {
        currentPageId = nextPageId;
      } else {
        break;
      }
    }
  }

  /// Direct low-latency point-lookup on `_id` via hot cache & B+ Tree index.
  Document? _pointLookupById(String targetId) {
    ensureTableSync();

    // 1. Hot LRU Cache (< 1 µs)
    final cached = _hotCache[targetId];
    if (cached != null) return cached;

    // 2. Direct B-Tree Index Search (bypasses SQL parsing, AST, Lexer, Planner)
    final ptr = _getPointerForDocId(targetId);
    if (ptr != null) {
      final doc = _fetchDocAtPointer(ptr);
      if (doc != null && doc.id == targetId) {
        _cacheDoc(doc);
        return doc;
      }

      // If retrieved slot is dead or stale, search all matching pointers
      final idxName = 'idx_${tableName}__id';
      final idx = db.catalog.getIndexForColumn(tableName, '_id') ??
          (db.catalog.hasIndex(idxName) ? db.catalog.getIndex(idxName) : null);
      if (idx != null) {
        final dKey = _toIndexKey(targetId);
        if (dKey != null) {
          final btree = db.getOrInitIndexSync(idx.name.toLowerCase());
          final allPtrs = btree.searchRangeSync([dKey], [dKey]);
          for (final candidatePtr in allPtrs) {
            if (candidatePtr.pageId == ptr.pageId &&
                candidatePtr.slotId == ptr.slotId) {
              continue;
            }
            final candidateDoc = _fetchDocAtPointer(candidatePtr);
            if (candidateDoc != null && candidateDoc.id == targetId) {
              _pruneStalePrimaryKeyPointer(targetId, ptr);
              _cacheDoc(candidateDoc);
              return candidateDoc;
            }
          }
        }
      }
    }
    return null;
  }

  /// Inserts a single document into the collection.
  Future<Document> insertOne(Map<String, dynamic> docData) async {
    return insertOneSync(docData);
  }

  /// Synchronously inserts a single document into the collection.
  Document insertOneSync(Map<String, dynamic> docData) {
    ensureTableSync();
    final doc = Document.fromJson(docData);
    final stmt = db.prepare('INSERT INTO $tableName VALUES (?, ?);');
    stmt.executeSync([DbText(doc.id), DbJson(doc.data)]);
    _cacheDoc(doc);
    if (_indexes.isNotEmpty) {
      final ptr = _getPointerForDocId(doc.id);
      if (ptr != null) {
        _updateFieldIndexes(doc, ptr);
      }
    }
    return doc;
  }

  /// Inserts multiple documents with high-throughput batching.
  Future<List<Document>> insertMany(List<Map<String, dynamic>> docsData) async {
    return insertManySync(docsData);
  }

  /// Synchronously inserts multiple documents with high-throughput batching.
  List<Document> insertManySync(List<Map<String, dynamic>> docsData) {
    if (docsData.isEmpty) return [];
    ensureTableSync();

    final docs = <Document>[];
    final rows = List<List<dynamic>>.generate(docsData.length, (i) {
      final doc = Document.fromJson(docsData[i]);
      docs.add(doc);
      return [doc.id, doc.data];
    });

    db.turboInsertBatchSync(tableName, rows);
    for (final doc in docs) {
      if (_hotCache.length < _maxHotCache) {
        _hotCache[doc.id] = doc;
      }
    }
    if (_indexes.isNotEmpty) {
      for (final doc in docs) {
        final ptr = _getPointerForDocId(doc.id);
        if (ptr != null) {
          _updateFieldIndexes(doc, ptr);
        }
      }
    }
    return docs;
  }

  /// Creates a cursor to find documents satisfying [filter].
  DocumentCursor find([Map<String, dynamic>? filter]) {
    return DocumentCursor(collection: this, filter: filter);
  }

  /// Finds a single document matching [filter].
  Future<Document?> findOne([Map<String, dynamic>? filter]) async {
    return findOneSync(filter);
  }

  /// Synchronously finds a single document matching [filter].
  Document? findOneSync([Map<String, dynamic>? filter]) {
    ensureTableSync();

    // Fast path: Point-lookup on _id using direct B+ Tree index & hot cache
    if (filter != null && (filter.containsKey('_id') || filter.containsKey('id'))) {
      final targetId = (filter['_id'] ?? filter['id']).toString();
      final doc = _pointLookupById(targetId);
      if (doc != null) {
        if (QueryFilter.matches(doc, filter)) {
          return doc;
        }
      }
      return null;
    }

    final cursor = find(filter).limit(1);
    final results = cursor.toListSync();
    return results.isNotEmpty ? results.first : null;
  }

  /// Counts documents matching [filter].
  Future<int> countDocuments([Map<String, dynamic>? filter]) async {
    ensureTableSync();
    if (filter == null || filter.isEmpty) {
      final interpreter = Interpreter(db);
      final res = await interpreter.executeScript(
        'SELECT count(*) FROM $tableName;',
      );
      if (res.rows.isNotEmpty && res.rows[0].isNotEmpty) {
        final val = res.rows[0][0];
        if (val is DbInt) return val.value;
        return int.tryParse(val.toString()) ?? 0;
      }
      return 0;
    }

    final docs = await find(filter).toList();
    return docs.length;
  }

  /// Updates a single document matching [filter].
  Future<UpdateResult> updateOne({
    required Map<String, dynamic> filter,
    required Map<String, dynamic> update,
    bool upsert = false,
  }) async {
    ensureTableSync();
    final doc = findOneSync(filter);

    if (doc == null) {
      if (upsert) {
        final newMap = <String, dynamic>{};
        for (final entry in filter.entries) {
          if (!entry.key.startsWith(r'$')) {
            newMap[entry.key] = entry.value;
          }
        }
        if (update.containsKey(r'$set') && update[r'$set'] is Map) {
          newMap.addAll(update[r'$set'] as Map<String, dynamic>);
        }
        final inserted = insertOneSync(newMap);
        return UpdateResult(matchedCount: 0, modifiedCount: 0, upsertedId: inserted.id);
      }
      return UpdateResult(matchedCount: 0, modifiedCount: 0);
    }

    final mutated = DocumentMutator.applyUpdate(doc, update);
    if (mutated) {
      final oldPtr = _getPointerForDocId(doc.id);
      final stmt = db.prepare('REPLACE INTO $tableName VALUES (?, ?);');
      stmt.executeSync([DbText(doc.id), DbJson(doc.data)]);
      _pruneStalePrimaryKeyPointer(doc.id, oldPtr);
      _hotCache.remove(doc.id);
      _cacheDoc(doc);
      if (_indexes.isNotEmpty) {
        final ptr = _getPointerForDocId(doc.id);
        if (ptr != null) {
          _updateFieldIndexes(doc, ptr);
        }
      }
      return UpdateResult(matchedCount: 1, modifiedCount: 1);
    }

    return UpdateResult(matchedCount: 1, modifiedCount: 0);
  }

  /// Updates all documents matching [filter].
  Future<UpdateResult> updateMany({
    required Map<String, dynamic> filter,
    required Map<String, dynamic> update,
  }) async {
    ensureTableSync();
    final docs = await find(filter).toList();
    if (docs.isEmpty) return UpdateResult(matchedCount: 0, modifiedCount: 0);

    int modified = 0;
    final stmt = db.prepare('REPLACE INTO $tableName VALUES (?, ?);');
    for (final doc in docs) {
      final oldPtr = _getPointerForDocId(doc.id);
      final wasMutated = DocumentMutator.applyUpdate(doc, update);
      if (wasMutated) {
        stmt.executeSync([DbText(doc.id), DbJson(doc.data)]);
        _pruneStalePrimaryKeyPointer(doc.id, oldPtr);
        _hotCache.remove(doc.id);
        _cacheDoc(doc);
        if (_indexes.isNotEmpty) {
          final ptr = _getPointerForDocId(doc.id);
          if (ptr != null) {
            _updateFieldIndexes(doc, ptr);
          }
        }
        modified++;
      }
    }

    return UpdateResult(matchedCount: docs.length, modifiedCount: modified);
  }

  /// Deletes a single document matching [filter]. Returns count deleted (0 or 1).
  Future<int> deleteOne(Map<String, dynamic> filter) async {
    ensureTableSync();
    final doc = findOneSync(filter);
    if (doc == null) return 0;

    final oldPtr = _getPointerForDocId(doc.id);
    final stmt = db.prepare('DELETE FROM $tableName WHERE _id = ?;');
    stmt.executeSync([DbText(doc.id)]);
    _hotCache.remove(doc.id);
    _pruneStalePrimaryKeyPointer(doc.id, oldPtr);
    return 1;
  }

  /// Deletes all documents matching [filter]. Returns total deleted count.
  Future<int> deleteMany(Map<String, dynamic> filter) async {
    ensureTableSync();
    final docs = await find(filter).toList();
    if (docs.isEmpty) return 0;

    final interpreter = Interpreter(db);
    final stmt = db.prepare('DELETE FROM $tableName WHERE _id = ?;');
    final deleted = <(String, BTreePointer?)>[];
    await interpreter.executeScript('BEGIN TRANSACTION;');
    try {
      for (final doc in docs) {
        final oldPtr = _getPointerForDocId(doc.id);
        stmt.executeSync([DbText(doc.id)]);
        deleted.add((doc.id, oldPtr));
      }
      await interpreter.executeScript('COMMIT;');
    } catch (_) {
      await interpreter.executeScript('ROLLBACK;');
      rethrow;
    }
    for (final (id, oldPtr) in deleted) {
      _hotCache.remove(id);
      _pruneStalePrimaryKeyPointer(id, oldPtr);
    }

    return docs.length;
  }

  /// Creates a secondary B+Tree index on a nested document path (e.g. `'profile.tier'`).
  Future<void> createIndex(String fieldPath, {bool unique = false}) async {
    createIndexSync(fieldPath, unique: unique);
  }

  /// Synchronously creates a secondary B+Tree index on a nested document path.
  void createIndexSync(String fieldPath, {bool unique = false}) {
    ensureTableSync();
    _indexes[fieldPath] = unique;
    final sanitized = fieldPath.replaceAll('.', '_');
    final idxName = 'idx_${tableName}_$sanitized';
    if (!db.catalog.hasIndex(idxName)) {
      db.catalog.addIndex(
        IndexSchema(
          name: idxName,
          tableName: tableName,
          columnName: fieldPath,
        ),
      );
    }
    final btree = db.getOrInitIndexSync(idxName);

    // Populate index directly from row table scan with physical pointers
    final rowTable = _rowTable ??= RowTableFile(
      cache: db.cache,
      tableName: tableName,
      dbDirectory: db.directory,
    );

    final currentTx = db.cache.currentMvccTx;
    final cursor = rowTable.scanSync(
      currentTxId: currentTx?.txId ?? 0,
      activeTxIds: currentTx?.activeTxIds,
      txManager: db.cache.mvccTxManager,
      expectedColumnCount: 2,
    );

    for (final row in cursor) {
      if (row.length >= 2) {
        final doc = _docFromRow(row);
        final val = doc.getByPath(fieldPath);
        if (val != null) {
          final dKey = _toIndexKey(val);
          if (dKey != null) {
            final ptr = cursor.currentPointer;
            btree.insertSync([dKey], ptr.pageId, ptr.slotId);
          }
        }
      }
    }
  }

  /// Returns list of created secondary indexes.
  List<String> getIndexes() => _indexes.keys.toList();

  /// Drops this collection and its internal table.
  Future<void> drop() async {
    _hotCache.clear();
    if (db.catalog.hasTable(tableName)) {
      final interpreter = Interpreter(db);
      await interpreter.executeScript('DROP TABLE IF EXISTS $tableName;');
    }
    _initialized = false;
    _indexes.clear();
  }

  /// Fetches raw documents from the backing table.
  Future<List<Document>> fetchDocuments() async {
    return _fetchRawDocumentsSync();
  }

  List<Document> _fetchRawDocumentsSync() {
    ensureTableSync();
    final stats = db.catalog.getOrCreateStats(tableName);
    if (_hotCache.length == stats.rowCount && stats.rowCount > 0) {
      return _hotCache.values.toList();
    }
    final rowTable = _rowTable ??= RowTableFile(
      cache: db.cache,
      tableName: tableName,
      dbDirectory: db.directory,
    );

    final schema = db.catalog.getTableSchema(tableName);
    final currentTx = db.cache.currentMvccTx;
    final cursor = rowTable.scanSync(
      currentTxId: currentTx?.txId ?? 0,
      activeTxIds: currentTx?.activeTxIds,
      txManager: db.cache.mvccTxManager,
      expectedColumnCount: schema?.columnNames.length ?? 2,
    );

    final list = <Document>[];
    for (final row in cursor) {
      if (row.length >= 2) {
        list.add(_docFromRow(row));
      }
    }
    return list;
  }

  List<Document> _fetchFilteredDocumentsSync(Map<String, dynamic>? filter) {
    if (filter == null || filter.isEmpty) return _fetchRawDocumentsSync();
    ensureTableSync();
    final compiled = QueryFilter.compile(filter);
    final stats = db.catalog.getOrCreateStats(tableName);
    if (_hotCache.length == stats.rowCount && stats.rowCount > 0) {
      final list = <Document>[];
      for (final doc in _hotCache.values) {
        if (compiled.matches(doc)) {
          list.add(doc);
        }
      }
      return list;
    }
    final rowTable = _rowTable ??= RowTableFile(
      cache: db.cache,
      tableName: tableName,
      dbDirectory: db.directory,
    );

    final schema = db.catalog.getTableSchema(tableName);
    final currentTx = db.cache.currentMvccTx;
    final cursor = rowTable.scanSync(
      currentTxId: currentTx?.txId ?? 0,
      activeTxIds: currentTx?.activeTxIds,
      txManager: db.cache.mvccTxManager,
      expectedColumnCount: schema?.columnNames.length ?? 2,
    );

    final list = <Document>[];
    for (final row in cursor) {
      if (row.length >= 2) {
        final id = row[0] is DbText ? (row[0] as DbText).value : row[0].toString();
        final cached = _hotCache[id];
        if (cached != null) {
          if (compiled.matches(cached)) {
            list.add(cached);
          }
          continue;
        }
        final docVal = row[1];
        if (!compiled.matchesRaw(id, docVal)) {
          continue;
        }
        list.add(_docFromRow(row));
      }
    }
    return list;
  }

  Document _docFromRow(List<DbValue> row) {
    final id = row[0].toString();
    final cached = _hotCache[id];
    if (cached != null) return cached;
    final docVal = row[1];
    Map<String, dynamic> map;
    if (docVal is DbJson) {
      map = Map<String, dynamic>.from(docVal.value as Map);
    } else {
      try {
        map = jsonDecode(docVal.toString()) as Map<String, dynamic>;
      } catch (_) {
        map = {};
      }
    }
    map['_id'] = id;
    final doc = Document(id: id, data: map);
    _cacheDoc(doc);
    return doc;
  }
}

/// A fluent query cursor for documents supporting sorting, skip, limit, and projection.
class DocumentCursor {
  final Collection collection;
  final Map<String, dynamic>? filter;
  Map<String, int>? _sortSpec;
  int? _skipCount;
  int? _limitCount;
  Map<String, int>? _projection;

  DocumentCursor({required this.collection, this.filter});

  /// Sorts documents by field path. Value `1` for ascending, `-1` for descending.
  DocumentCursor sort(Map<String, int> sortSpec) {
    _sortSpec = sortSpec;
    return this;
  }

  /// Skips the first [count] matching documents.
  DocumentCursor skip(int count) {
    _skipCount = count;
    return this;
  }

  /// Limits the result set to [count] documents.
  DocumentCursor limit(int count) {
    _limitCount = count;
    return this;
  }

  /// Restricts fields returned: `{ 'name': 1, 'email': 1 }` or `{ 'password': 0 }`.
  DocumentCursor project(Map<String, int> projection) {
    _projection = projection;
    return this;
  }

  /// Executes query and resolves matching documents into a List.
  Future<List<Document>> toList() async {
    return toListSync();
  }

  /// Synchronously executes query and resolves matching documents into a List.
  List<Document> toListSync() {
    List<Document>? candidates;
    if (filter != null && filter!.isNotEmpty) {
      for (final entry in filter!.entries) {
        final path = entry.key;
        if (!path.startsWith(r'$') && collection._indexes.containsKey(path)) {
          final filterVal = entry.value;
          if (filterVal is! Map) {
            // Point lookup on indexed field
            final dKey = collection._toIndexKey(filterVal);
            if (dKey != null) {
              final btree = collection._getOrInitFieldIndex(path);
              final ptrs = btree.searchRangeSync([dKey], [dKey]);
              candidates = [];
              for (final ptr in ptrs) {
                final doc = collection._fetchDocAtPointer(ptr);
                if (doc != null) {
                  candidates.add(doc);
                }
              }
              break;
            }
          }
        }
      }
    }

    final allDocs = candidates ?? collection._fetchFilteredDocumentsSync(filter);
    final filtered = candidates != null
        ? allDocs.where((doc) => QueryFilter.matches(doc, filter)).toList()
        : allDocs;

    // 2. Sorting
    if (_sortSpec != null && _sortSpec!.isNotEmpty) {
      filtered.sort((a, b) {
        for (final entry in _sortSpec!.entries) {
          final path = entry.key;
          final direction = entry.value >= 0 ? 1 : -1;
          final valA = a.getByPath(path);
          final valB = b.getByPath(path);

          if (valA == null && valB == null) continue;
          if (valA == null) return -1 * direction;
          if (valB == null) return 1 * direction;

          int cmp = 0;
          if (valA is num && valB is num) {
            cmp = valA.compareTo(valB);
          } else if (valA is String && valB is String) {
            cmp = valA.compareTo(valB);
          } else if (valA is bool && valB is bool) {
            cmp = (valA ? 1 : 0).compareTo(valB ? 1 : 0);
          } else if (valA is DateTime && valB is DateTime) {
            cmp = valA.compareTo(valB);
          } else {
            // Deterministic type order for heterogeneous comparison:
            // null < bool < num < String < List < Map < other
            int typeRank(dynamic v) {
              if (v == null) return 0;
              if (v is bool) return 1;
              if (v is num) return 2;
              if (v is String) return 3;
              if (v is List) return 4;
              if (v is Map) return 5;
              return 6;
            }

            final rankA = typeRank(valA);
            final rankB = typeRank(valB);
            if (rankA != rankB) {
              cmp = rankA.compareTo(rankB);
            } else {
              cmp = valA.toString().compareTo(valB.toString());
            }
          }

          if (cmp != 0) return cmp * direction;
        }
        return 0;
      });
    }

    // 3. Skip & Limit
    var results = filtered;
    if (_skipCount != null && _skipCount! > 0) {
      results = results.skip(_skipCount!).toList();
    }
    if (_limitCount != null && _limitCount! >= 0) {
      results = results.take(_limitCount!).toList();
    }

    // 4. Projection
    if (_projection != null && _projection!.isNotEmpty) {
      final isInclusive = _projection!.values.any((v) => v > 0);
      results = results.map((doc) {
        final projected = <String, dynamic>{'_id': doc.id};
        if (isInclusive) {
          for (final p in _projection!.entries) {
            if (p.value > 0) {
              final val = doc.getByPath(p.key);
              if (val != null) projected[p.key] = val;
            }
          }
        } else {
          projected.addAll(doc.data);
          for (final p in _projection!.entries) {
            if (p.value <= 0) {
              projected.remove(p.key);
            }
          }
        }
        return Document(id: doc.id, data: projected);
      }).toList();
    }

    return results;
  }

  /// Converts matching documents into an asynchronous stream.
  Stream<Document> stream() async* {
    final list = toListSync();
    for (final doc in list) {
      yield doc;
    }
  }
}
