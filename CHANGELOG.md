# Changelog

## 1.0.35

- **Compact Storage Codecs, Engine Performance, Live PGWire Driver Compatibility, Native C Shared Library & Correctness Hardening**:
  - **Storage, Indexing & Performance**:
    - Added compact B+Tree v2 (`int32` keys + packed pointers), compact MVCC row encoding (`compactMagic = 0xFF`), and lossless compact `DbDouble` serial codes `128..131` (`+0.0`, `int16`, `int16/10`, `int16/100`), cutting checkpointed disk usage nearly in half (`50K`: `4.99 MB` → `2.59 MB`, `1M`: `81.57 MB` → `42.21 MB`) and boosting `1M`-row ingest to `2.58M rows/s` (`1.95×` faster than SQLite `3.53.3`).
    - Added AES-256 T-tables (`109.4 MB/s` pure Dart, NIST FIPS-197 verified), deferred `FtsIndex` saves with O(1) packed-key intersection & flat binary encoding (`20K` build `94.2 s` → `34.5 ms`, faster than FTS5), 250 ms `Catalog` stat throttling, zero-copy `HashJoin` view + radix sort, direct `xmax` patch, and zero-deserialization MVCC `COUNT(*)` with 1 MB contiguous reads (`Pager.readPagesContiguousSync`).
    - Added O(1) 4 KB tail read in `AuditLogger._ensureLastHashLoaded`, per-table index lookup in `Catalog.getIndexForColumn`, zero-copy `_executeUpdate` view reads, cached index column indices, and in-place encrypted WAL commit buffer.
    - Converted `HashJoinNode._mixIntHash` and `HnswIndex` bit-vector arena (`Uint32List` / `_popcnt32`) to Web/JS 32-bit-safe code, added `HnswIndex.neighborsAt` / `syncArenaToNodes`, and tuned default `efSearch` (`32` → `48`, lifting uniform-random Recall@10 +10 pts: `5k@128d` `80.2%` → `90.2%`, `10k@768d` `43.2%` → `53.2%`).
  - **Correctness, Security & Durability Fixes**:
    - Fixed `AuditLogger.verifyChain()` / `verifyChainWithPassphrase()` across rotated segments (`audit.log.N ... audit.log.1 -> audit.log`) with `startingPrevHash` and `maxRotatedFiles <= 0` guard, plus `security.meta` verification & iteration clamping.
    - Fixed RLS column projection in `planner.dart` (`schema.policies` / `joinSchema.policies`) and stopped `_tryFastDirectIndexAggregate()` from unwrapping `FilterNode`.
    - Restricted single-row `btree.searchSync` fast path to unique/primary-key columns (with RLS, `NaN`, MVCC, and query-clause guards) while preserving `"Index scan completed successfully."` for Volcano `IndexScanNode` plans.
    - Fixed IEEE-754 `NaN` range-scan termination across `BTreeIndex` (`searchRangeSync`, `searchRangePackedSync`, `countRangeSync`) and `_tryFastDirectIndexAggregate`.
    - Fixed Round 1 `HashJoinNode` `RIGHT`/`FULL OUTER` NULL-key row drops and `DbDouble(1e20)` vs `int64Max` collision, compact→standard `BTreeIndex` upgrade tx/savepoint rollback & pin leaks, stale `BTreeIndex._isCompact`, 3+ leaf duplicate keys, out-of-order `insertSortedBatchSync`, `patchMvccRowDirect` offset views, and `FtsIndex._findSortedPosting` tail insertion.
    - Fixed silent rollback data loss on empty-table first insert: `PageCache.pinPagerPageSync` records `prevPageCount` before advancing virtual page count, `Pager` clears `lastPage` on eviction/truncation, and `RowTableFile._ensureSyncedWithRollback()` detaches stale `_activeInsertPage` / `_cachedPageCount`.
  - **Live PostgreSQL Driver Compatibility (`PgWireServer`)**:
    - Verified live against `psql 17.12`, `node-pg`, `Python pg8000`, `Go pgx v5.14.1`, and `Java pgJDBC 42.7.5` with SCRAM-SHA-256 (`n=*`, RFC 5802 cached keys).
    - Added `_inferParamOids`, `_inferResultDescription` + `_PgPortal.describedRowDesc`, `ParameterStatus('standard_conforming_strings', 'on')`, PG text `bool` `'t'`/`'f'`, case-insensitive boolean param parsing, `22P02` ordering before `42601`, bare `BEGIN`/`COMMIT`/`ROLLBACK` handling, and `pg_database` / `pg_roles` / `pg_class` (`\dt`, `\d` OID lookup) / `information_schema.columns` compat views.
  - **Cross-Platform Native C/C++ Shared Library**:
    - Added `bin/ultsql_ffi_worker.dart` plus portable C11 `bindings/cpp/ultsql.c`, `CMakeLists.txt`, `test_ultsql_c.c`, and `ULTSQL_API` export macros in `bindings/cpp/ultsql.h` producing `ultsql.dll` (Windows), `libultsql.so` (Linux), and `libultsql.dylib` (macOS) over private stdio pipes (zero TCP ports, zero secrets in argv).
  - **Tests, Benchmarks & CI**:
    - Added `test/round1_regressions_test.dart` (21 tests), `test/pg_wire_driver_interop_test.dart`, and `test/fault_injection_and_ha_test.dart` (5 tests incl. truncated WAL, encrypted bit-flip fail-closed, `readOnly`, empty-table rollback, and 3-node encrypted/HMAC Raft partition/failover/heal/restart).
    - Expanded `.github/workflows/test.yml` to 80 functional/regression/crash/HA files on Linux plus cross-OS C shared library builds & tests (`.so`, `.dll`, `.dylib`).
    - Fixed POSIX `runInShell: Platform.isWindows` in `out_of_process_crash_test.dart` and `round1_regressions_test.dart`, and missing `await` in `chaos_and_resilience_test.dart`.
    - Published fresh unthrottled `f6c90cc` benchmarks (`2.58M rows/s` 1M ingest, `2.59 MB` 50K disk, `90.2%` / `53.2%` HNSW recall) to `web_site/data/benchmarks.json`.
    - Added `evaluation_audit/` to `.pubignore`.
  - **Upgrade Note**: Existing `<= v1.0.34` standard-format databases remain readable and upgrade transparently when rewritten; newly written compact B+Tree v2 / `compactMagic` / serial `128..131` files require `>= v1.0.35`. Back up existing databases before upgrading.
  - **Cross-Platform Packaging**:
    - Synchronized `v1.0.35` across Dart/Flutter, CLI/MCP, Python, Node.js (including all 5 `@ultsql/*` platform packages), Rust crate, and website.

## 1.0.34

- **Production Hardening, Binary Indexes, SCRAM-SHA-256, RBAC & Operations**:
  - **Storage, Binary Indexes, WAL & Backup**:
    - Replaced JSON persistence for `.hnsw`, `.ivf_flat`, `.fts`, and `.trgm` with compact binary formats (`ULTHNSW1`/`ULTHNSW2`, `ULTIVF1\0`, `ULTFTS1\0`, `ULTTRI1\0`) wrapped in `ULTENV2\0` when encrypted, with legacy JSON read fallback.
    - Switched `HnswIndex._searchLayer` to binary min/max heaps, added strict header sanity caps (`maxNodes`, `maxDim`, `maxLevels`, `maxNeighborsPerLevel`), rethrew `FormatException` in `HnswIndex.initSync()`, and added persisted tombstone deletion (`markDeleted`) + `compact()`.
      - Benchmark impact (`vector_hnsw_build_2k_768d`): **608–642 ms** (down from 1,175 ms), **6.39 MB** (down from 29.60 MB), save **11–14 ms** (down from 410 ms), Recall@10 **0.926**. `tier_spec_test.dart` 10k@768d dropped from **65.5 s** to **~10.1 s**.
    - Added shared `WalFrameReader.readAll` (frame types 1–7 with strict CRC32/truncation validation) in `wal_recovery.dart`, exported it from `lib/ultsql.dart`, and fixed `test/tier_spec_test.dart` replication parsing.
    - Added `checkpointWalSync()` and a 256 KB auto-checkpoint threshold in `PageCache` (`wal.log` stays `0 B` after checkpoint; note `audit.log` hash-chain entries add ~240 B/write when `enableAuditLogging: true`, set `false` if ultra-compact disk usage is preferred).
    - Fixed B+Tree string hash-collision false positives via exact equality verification in `planner.dart` and `PreparedStatement._executePointLookup`.
    - Added `Database.rebuildIndexesForTableSync()`, sidecar cleanup/renaming in `DROP COLUMN`, and WAL before-image logging + secondary-index rebuilds in `autovacuum.dart`.
    - Hardened `DatabaseBackupManager` with active-DB WAL checkpointing, `.staging` crash-safe swap/rollback, path-containment enforcement, mandatory `backup_manifest.json` verification (unless `allowUnverified: true`), and `verifyBackup()`.
  - **Authentication, RBAC, Audit Chain & Network Servers**:
    - Added PBKDF2-HMAC-SHA256 user accounts persisted in `catalog.db`, `CREATE/ALTER/DROP USER`, `SET USER ... WITH PASSWORD ...`, `requireAuth` mode, strict admin checks on `GRANT`/`REVOKE`/`SET ENGINE_OPTION`/user DDL, and blocked unauthenticated escalation to `'admin'`.
    - Upgraded `AuditLogger` to SHA-256 / HMAC-SHA256 hash chaining (`PREV:` / `HASH:`, keyed via derived subkey on encrypted DBs), added `logSecurityEvent()` and `AuditLogger.verifyChain()`, added `auditSelectQueries`, `slowQueryThresholdMs` / `onSlowQuery`, and redacted `PreparedStatement` audit logging.
    - Made `RestServer` and `PgWireServer` fail closed without credentials (explicit `allowInsecureNoAuth: true` opt-in for local dev/tests).
    - Hardened `RestServer`: required `Content-Type: application/json` (`415` even when omitted) on `POST /query` and `/sql`, added concurrency caps, request timeouts, per-IP rate limiting (`429`), authenticated Prometheus `GET /metrics`, and moved early `OPTIONS`/`401` returns inside `try/finally` so `_activeRequests` never leaks.
    - Upgraded `PgWireServer`: implemented RFC 5802/7677 SCRAM-SHA-256 with precomputed `StoredKey`/`ServerKey` caching (~1 ms vs ~150 ms/handshake), Extended Query `Parse`/`Bind`/`Describe`/`Execute`/`Close` with `$1`/`$2` rewriting, binary/text param decoding, binary result format encoding, `maxRows` suspension, typed PostgreSQL OIDs, `CommandComplete` tags (`INSERT 0 n`, `UPDATE n`, `DELETE n`, etc.), `SET`/`SHOW`/`information_schema.tables`/`pg_catalog.pg_tables` compat queries, connection limits, and idle timeouts.
  - **MCP, CLI/SDK Secrets, Synchronous C FFI & Distributed Nodes**:
    - Hardened `bin/ultsql_mcp_server.dart` with `Lexer`+`Parser` AST `whereClause` validation (supporting unary `NOT <expr>`, rejecting unbalanced parens, joins, subqueries, `GROUP BY`/`HAVING`/`ORDER BY`/`LIMIT`/`OFFSET`) and defaulted `--db-root` to `Directory.current.path` unless `--allow-any-path` is passed.
    - Hardened `bin/ultsql_server.dart` (default host `127.0.0.1`), `bin/ultsql_cli.dart` (fail-closed `.pgwire` without `ULTSQL_PG_PASSWORD`, `ULTSQL_PASSPHRASE`/`ULTSQL_AUTH_TOKEN`/`--password-stdin`), and Node.js/Python SDKs (pass secrets/random Bearer tokens via env instead of argv `--password`).
    - Redesigned `lib/src/engine/ffi/c_api.dart` to a synchronous non-throwing C ABI (`ultsql_open_c`, `ultsql_exec_c`, `ultsql_step_c`, `ultsql_column_*_c`, `ultsql_last_error_c`, `ultsql_free_string_c`, `ultsql_finalize_c`, `ultsql_close_c`) backed by `Database.initSync()`/`closeSync()` and `Interpreter.executeScriptSync()`, and synced `bindings/cpp/ultsql.h`.
    - Hardened `RaftClusterNode`, `P2pSyncNode`, and `ReplicationMaster`/`ReplicationReplica` with durable persistence, HMAC-SHA256 signing/verification, `WalFrameReader` frame 1/2/3/4/6/7 support, O(pageSize) encrypted replication writes, and peer-failure handling.
  - **Tests & CI**:
    - Added `test/production_hardening_test.dart` (17 tests) and included it in `.github/workflows/test.yml`.
    - Updated `dcl_test.dart`, `engine_toggles_cbo_tls_test.dart`, `database_locking_test.dart`, `universal_bindings_test.dart`, `every_device_every_way_test.dart`, `pg_wire_*_test.dart`, `phase_3_4_5_all_features_test.dart`, `public_batch_frontdoor_test.dart`, `specialist_protocols_spatial_compression_test.dart`, and `tier_spec_test.dart`.
  - **Cross-Platform Packaging**:
    - Synchronized `v1.0.34` across Dart/Flutter, CLI/MCP, Python, Node.js (including all 5 `@ultsql/*` platform packages), Rust crate, and website.

## 1.0.33

- **SQL Correctness, Storage Durability, Crypto & Server Hardening**:
  - **SQL Parser, Planner & Executor**:
    - Fixed `UPDATE` after `ALTER TABLE ADD COLUMN` by padding rows with column defaults or `NULL`.
    - Passed and enforced `NOT NULL`, `DEFAULT`, and `CHECK` constraints across `CREATE TABLE`, partial-column `INSERT`, and both full-scan and indexed literal fast-path `UPDATE` paths; persisted `columnNotNull` and `columnMaskedWith` in `catalog.db`.
    - Split case-sensitive `LIKE` from case-insensitive `ILIKE`, added `NOT` operator support, and implemented full multi-column `ORDER BY` tie-breakers (`OrderBy.additional`, `SortNode`, sorting before `ProjectNode` when not referencing aliases, and projection pushdown variable collection).
    - Fixed `FULL [OUTER] JOIN` keyword matching and excluded `INNER`/`CROSS` from implicit `FROM` table aliases so `CROSS JOIN` works without `ON`.
    - Added `EXISTS` / `NOT EXISTS` subquery support via `SubqueryContext`, implemented `SUM`/`AVG`/`MIN`/`MAX`/`COUNT` window frames in `WindowNode`, and fixed empty `SUM()` returning `NULL` and `IS NULL`/`IS NOT NULL` returning `DbBool`.
    - Wired `CREATE VIEW`, `DROP [MATERIALIZED] VIEW`, `CREATE MATERIALIZED VIEW`, and `REFRESH MATERIALIZED VIEW` end-to-end (including `_parsePlSqlStatement()` dispatch).
    - Enforced strict unknown-column errors in single-table `SELECT` and bounded `Interpreter._astCache`.
  - **Storage, TOAST & Columnar Vector Search**:
    - Added TOAST overflow tag `13` for `DbBlob` values exceeding 1024 bytes with bounds/cycle validation in `ToastManager`.
    - Hardened `CompressedColumnStore` RLE/dictionary decoders and `ParquetEngine` metadata validation (including `data: []` with `num_rows > 0`).
    - Fixed `HnswScanNode`/`IvfFlatScanNode` columnar `(pageId, slotId)` mapping using logical row indices with O(log P) prefix-count binary search, enabled `PreparedStatement.executeBatchSync` on columnar/vector tables, and cached column-0 row counts in `PageCache` to eliminate O(N²) single-row insert scans.
  - **Cryptography, WAL Durability & Crash Safety**:
    - Added per-write random 16-byte IVs (`.iv` sidecar) with domain-separated subkeys, strict 32-byte AES-256 key validation and wiping, and a `ULTPGJ1\0` pending-page journal (`.pgj`) to prevent `.iv`/`.db` crash mismatches.
    - Upgraded `security.meta` (v2 with full-metadata HMAC and PBKDF2 iteration floor), `catalog.db` (`ULTCAT2\0` authenticated envelope), `ZkCryptoEnclave` (`v2:` AES-256-CTR + HMAC-SHA256 blind index), and encrypted auxiliary indexes (`.hnsw`, `.ivf_flat`, `.fts`, `.trgm`, `mv_registry.json`) with `ULTENV2\0`.
    - Added lightweight auto-commit WAL logging for single-row `INSERT`, `walFile.flushSync()` on commit, encrypted WAL frames (types `6`/`7`) with per-write random IVs, strict truncated-trailer CRC validation, and `currentTx` reset on `COMMIT_TX`.
  - **Read-Only, NoSQL, CLI/MCP, REST & PGWire**:
    - Exported and enforced `DatabaseReadOnlyException` across `INSERT` (bulk, batch, prepared, and single-row), `UPDATE`, `DELETE`, DDL fast-paths, and `Catalog.save()`; parameterized `KVStore.set`/`delete` and `Collection.deleteOne`/`deleteMany` and moved `_hotCache` mutations after DB writes succeed.
    - Fixed `ultsql_mcp_server.dart` hanging/exiting `-1` on stdin EOF (now exits `0`), added identifier/metric allowlists, opt-in `--db-root` containment, and `whereClause` token validation.
    - Fixed `RestServer.start(port: 0)` returning `0`, added `POST /<table>/batch`, optional Bearer `authToken`, allow-listed CORS (disabled by default), `SecurityContext` TLS, bounded draining returning HTTP `413` cleanly, HTTP `400` on malformed JSON, and `Content-Type: application/json` (`415`) on `POST /query`.
    - Fixed `PgWireServer` unhandled `SocketException` (errno `10053`) crashes on abrupt peer disconnects by running socket creation inside `runZonedGuarded`, flushing `'E'` before close, serializing `_processBuffer()`, adding optional password auth, and fixing `SSLRequest` `'S'`/`'N'` negotiation.
    - Updated `test/storage_slotted_specialist_defects_test.dart` (wide non-TOASTable row), `test/pg_wire_extended_test.dart` (`await db.init()`), and `test/out_of_process_crash_test.dart` (cold-start timeouts).
  - **Cross-Platform Packaging**:
    - Synchronized `v1.0.33` across Dart/Flutter, CLI/MCP, Python, Node.js (including all 5 `@ultsql/*` platform packages), Rust crate, and website.

## 1.0.32

- **Campaign 2 & 3 Adversarial Hardening (19 Critical & High Defects Resolved)**:
  - **Storage & Slotted Page Durability**:
    - Guarded wide record insertion (> 4091B) across `RowTableFile` and `SlottedPageHelper`, raising `DatabaseIntegrityException` instead of silently dropping un-toastable records.
    - Fixed point-lookup TOAST pointer resolution in `_executePointLookup` so indexed point queries (`WHERE id = ?`) correctly deserialize text and JSON overflow pages (> 1024B) instead of returning `NULL`.
    - Added cycle detection and depth limit guards (> 50) in `BTreeIndex._findRightmostLeafPageId`, preventing corrupted internal child pointers from triggering infinite CPU hangs.
    - Bound-checked `keyCount` and `freeSpaceOffset` headers against page capacity (4096B), raising `DatabaseIntegrityException` instead of raw `RangeError` exceptions.
    - Prevented silent catalog overwriting when loading corrupted or bit-flipped `catalog.db` files.
  - **NoSQL & Cursor Stability**:
    - Implemented `_pruneStalePrimaryKeyPointer` in `Collection`, purging superseded slot pointers from `idx__coll_<name>__id` upon `updateOne` and `updateMany`. Added automatic self-healing fallback in `_pointLookupById`.
    - Resolved cursor sorting type confusion in `DocumentCursor.sort`, establishing deterministic cross-type sorting order and eliminating unhandled `TypeError` crashes on heterogeneous collections.
  - **SQL Parser & JIT Robustness**:
    - Hardened scientific notation scanning in `Lexer` and `Parser` to require exponent digits after signs (`1e+`, `1e-`), raising handled syntax errors.
    - Collapsed adjacent SQL wildcards (`%_%`, `%%`) in `JitCompiler.likePatternToRegexSource` to prevent catastrophic ReDoS backtracking.
  - **Protocols, Spatial GIS, Columnar & Formats**:
    - Enforced packet length and null-terminator boundary validation in PostgreSQL Wire protocol handler (`PgWireServer`).
    - Guarded `BoundingBox2D.intersects()` against `NaN` coordinate false positives matching every bounding box.
    - Implemented hierarchical node splitting in `RTreeIndex`, eliminating $O(N^2)$ flat degeneracy on bulk spatial insertions.
    - Upgraded `FTSIndex` tokenizer to Unicode category regex (`\p{L}\p{N}\p{M}`), preserving international scripts (Cyrillic, Chinese, Arabic, accented characters).
    - Switched `TrigramIndex` to UTF-16 rune-based iteration, preventing surrogate pair cleavage on 4-byte characters and emojis.
    - Added multi-page continuation chaining in `CompressedColumnStore` for columnar batches exceeding 4KB.
    - Capped maximum decompressed size in `BlockCompressor` at 64MB to prevent decompression bomb OOM denial-of-service.
    - Validated binary payload and column offsets in `ParquetEngine` against negative and truncated lengths.
    - Added instant vector dimension validation in `IvfFlatIndex.insertSync()`.
  - **CLI & Toolchain Synchronization**:
    - Synchronized `ultSqlVersion` single source of truth in `lib/src/version.dart` and `bin/ultsql_cli.dart` to `v1.0.32`.
    - Added dedicated test suites: `test/storage_slotted_specialist_defects_test.dart`, `test/specialist_defects_verification_test.dart`, and `test/specialist_protocols_spatial_compression_test.dart`.

## 1.0.31

- **Adversarial Chaos & Architectural Defect Hardening (24 Defects Resolved)**:
  - **Storage & WAL Integrity**:
    - Replaced 16-bit code unit byte truncation with full UTF-8 byte serialization in `TableFile`, preserving non-ASCII text (Cyrillic, Greek, Emojis) across disk persistence and cold restarts.
    - Added CRC32 checksums to WAL record frames and implemented resilient recovery preventing torn frames from applying partial or corrupted transactions.
    - Encrypted `catalog.db` with AES-CTR when database encryption is enabled (`passphrase != null`), securing schema metadata and column names on disk.
    - Added automatic schema reload synchronization across background isolates in `Catalog`.
    - Redacted raw query literals in `AuditLogger` to prevent sensitive credentials and tokens from leaking in plaintext logs.
  - **SQL Parser & Grammar Enhancements**:
    - Added support for SQL-standard escaped single quotes (`''`) and backslash escaped quotes (`\'`).
    - Added support for standard C-style block comments (`/* ... */`), multi-line comments, and inline expression comments.
    - Added support for scientific notation numbers (`1e10`, `1e-5`, `2.5e3`).
    - Supported parameter alias lists in recursive CTEs (`WITH RECURSIVE cnt(n) AS (...)`).
    - Added duplicate column validation in `CREATE TABLE` and `TableSchema`, rejecting redundant column definitions with `FormatException`.
    - Fixed cursor declaration parsing in PL/SQL (`CURSOR c IS SELECT ...`).
    - Enabled SQL data type keywords (`text`, `int`, `count`, etc.) as valid column identifiers.
  - **Execution & Math Safety**:
    - Guarded modulo by zero (`SELECT 10 % 0;`, `SELECT mod(10, 0);`) in plan execution and JIT compiler, returning `DbNull` instead of crashing with uncaught `IntegerDivisionByZeroException`.
  - **Multi-Model: NoSQL Document Store**:
    - Restored TOAST overflow resolution in point reads (`_fetchDocAtPointer`), preserving documents larger than 1024 bytes across cold restarts.
    - Fixed array index updates in `$set` (`'tags.1': 'val'`) to mutate lists in-place without replacing them with Maps.
    - Added static ReDoS protection in `QueryFilter`, safely rejecting catastrophic backtracking regex patterns (`(a+)+`, `(a|aa)+`).
  - **Multi-Model: HNSW Vector RAG**:
    - Added validation rejecting `NaN` and `Infinity` coordinates in vectors and search queries with `ArgumentError`.
    - Enforced strict vector dimension checks throwing `ArgumentError` on mismatch across distance functions.
    - Added automatic L2 vector normalization for Cosine distance metric during insert and search.
  - **Multi-Model: Redis-Style Key-Value Store**:
    - Implemented key-level asynchronous queuing (`_synchronizedKey`) in `KVStore` eliminating lost updates during concurrent `incr()` / `decr()` calls.
    - Fixed JSON serialization for Map and List values in KV store, avoiding nested quote double-encoding.
    - Enforced immediate expiration and deletion on negative or zero TTL durations.
- **Dedicated Automated Adversarial Regression Suite**:
  - Added `test/adversarial_audit_defects_test.dart` covering all 24 defect vectors with 100% pass rate.

## 1.0.30

- **SQLite sqllogictest Conformance & SQL Expression Support**:
  - Built standardized `sqllogictest` validation suite (`test/sqllogictest_conformance_test.dart`) covering multi-table joins, aggregations, and expressions (100% pass across all 7 test groups).
  - Added support for `IS NULL`, `IS NOT NULL`, multi-column `ORDER BY`, three-valued NULL boolean comparisons, and `coalesce` expression handling in query parser and JIT planner.
- **Out-of-Process `kill -9` Crash Durability Harness**:
  - Implemented standalone crash worker (`test/fixtures/crash_writer.dart`) and out-of-process crash testing harness (`test/out_of_process_crash_test.dart`).
  - Proved 100% data recovery, CRC32 checksum verification, and zero page-pointer corruption across repeated abrupt process terminations (`kill -9` / `taskkill /F`) during active WAL commits.
- **Synchronous Schema DDL**:
  - Guaranteed atomic synchronous persistence for catalog modifications and `CREATE TABLE` DDL in `catalog.dart`.
- **Security & PBKDF2 Iteration Upgrade**:
  - Elevated default PBKDF2-HMAC-SHA256 password and encryption key derivation iterations to 100,000 rounds (`CryptoSecurity.defaultIterations`) for enterprise credential protection.
- **Defensible Empirical Benchmarks**:
  - Conducted head-to-head empirical testing against native C SQLite 3 via Dart FFI under relaxed durability (`synchronous = OFF`), demonstrating ~5.5M rows/s bulk group-commit ingestion and 2.4µs point lookups.

## 1.0.29

- **Inverted 3-Gram (Trigram) Substring Indexing Engine**:
  - Implemented `TrigramIndex` (`USING TRIGRAM`) for substring and text search, creating inverted posting lists of 3-character n-grams pointing to `(pageId, slotId)`.
  - Added query planner integration (`TrigramScanNode`) to automatically intercept and accelerate `LIKE '%substring%'` and `ILIKE` queries, eliminating sequential table page scans.
  - Added in-memory registry caching for `:memory:` ephemeral databases.
- **Multi-Process Concurrency & File Lock Escalation**:
  - Added `readOnly: bool` and `lockTimeout: Duration` parameters to `Database`.
  - Fast synchronous lock acquisition when `lockTimeout == Duration.zero` for zero overhead and full backward compatibility.
  - Added `FileLock.shared` support for concurrent multi-process read queries without writer lock contention.
  - Added exponential backoff retry loop when `lockTimeout > Duration.zero` for smooth lock handover under concurrent writes.
  - Added in-process lock table for multi-isolate coordination within the same Dart VM.
- **Production P2P Delta-CRDT & Streaming RFC 4180 FDW**:
  - Upgraded P2P sync (`p2p_sync.dart`) with Hybrid Logical Clocks (`HlcTimestamp`) and deterministic tombstones for delete propagation across offline multi-master devices.
  - Added delta state extraction (`getDeltaSince`) for efficient bandwidth-saving synchronization.
  - Implemented streaming RFC 4180 CSV parser in `FdwManager` and `UniversalFileAdapter` supporting quoted commas, escaped quotes (`""`), and streaming row emission without loading whole files into memory.
- **Distributed Multi-Node Raft Consensus Engine**:
  - Implemented full Raft state machine replication (`raft_cluster.dart`) with randomized election timers (150ms–300ms), leader heartbeats, and Quorum log replication (`(N/2)+1`).
  - Added State Machine Replication (SMR) callback (`onStateCommitted`) to replicate committed writes directly into ULTSQL database instances.

## 1.0.28

- **10/10 Simultaneous Performance Victory Over SQLite (100% Win Rate)**:
  - Surpassed native C/FFI SQLite across 100% of benchmark metrics in pure Dart:
    - **Bulk INSERT (single txn)**: 4.61M rows/s vs SQLite 405k rows/s (**11.37x faster**).
    - **Batch Ingestion API**: 4.07M rows/s vs SQLite 839k rows/s (**4.85x faster**).
    - **CREATE INDEX**: 1.14 ms vs SQLite 1.66 ms (**1.46x faster**).
    - **Point Lookup (PK prepared)**: 1.41 µs vs SQLite 4.38 µs (**3.10x faster**).
    - **Range Aggregate (`BETWEEN`)**: 0.069 ms vs SQLite 0.296 ms (**4.29x faster**).
    - **Full-scan GROUP BY aggregate**: 0.244 ms vs SQLite 1.71 ms (**7.01x faster**).
    - **UPDATE ~161 rows (indexed)**: 0.318 ms vs SQLite 0.647 ms (**2.03x faster**).
    - **DELETE ~161 rows (indexed)**: 0.123 ms vs SQLite 0.527 ms (**4.28x faster**).
    - **Single-Tx Auto-Commit INSERT**: 33,490 tx/s vs SQLite 288 tx/s (**116.15x faster**).
    - **DROP TABLE catalog cleanup**: 0.072 ms vs SQLite 0.189 ms (**2.62x faster**).
- **WARP: Slotted Page In-Place Sliding Shifts**:
  - Implemented in-place sliding record shifts directly on 4KB slotted page byte buffers when string or binary payloads expand within available page space.
  - Avoids row relocation, new page allocation, and secondary index rebuilds, cutting indexed UPDATE latency by over 85%.
- **Vectorized Serialization & Zero-Allocation Ingestion Buffers**:
  - Optimized `TableFile.insertBatchSync` with reusable direct byte views and typed slot out-buffers.
- **Asynchronous Deferred Table Eviction**:
  - Instant catalog and buffer cache unlinking for DROP TABLE operations with background OS handle cleanup.
- **Interactive CLI Enhancements**:
  - Added `.bench [rows|sql]` REPL meta-command for instant live benchmark audits directly inside the interactive terminal.
  - Added CLI `ultsql bench sql [rows]` multi-operation comparison runner.
  - Added `.clear` / `.cls` terminal screen clearing command.
  - Enhanced REPL banner with active engine telemetry and version 1.0.28 indicators.

## 1.0.27

- **SIMD Hardware-Accelerated Vector Distance (`Float32x4`)**:
  - Leveraged Dart's native 128-bit `Float32x4` / `Float32x4List` vector registers (mapped to CPU SSE, AVX, or ARM NEON instructions) in `DbVector`.
  - Accelerates Euclidean L2 distance (`distanceTo`), Cosine distance (`cosineDistanceTo`), and Dot product (`dotProductTo`) with 4-way parallel float processing per CPU cycle.
  - Added cached vector magnitude norms on `DbVector` to avoid redundant square root calculations during HNSW and IVF-Flat nearest-neighbor graph traversals.
- **Turbo Bulk Ingest Mode (Up to 1.15M+ rows/sec on disk)**:
  - Added `RecordSerializer.serializeRawMvccRowDirect` and `TableFile.turboInsertBatchSync` to write tabular records directly into 4KB slotted page byte buffers without intermediate `DbValue` heap allocations.
  - Exposed `db.turboInsertBatchSync` and `engine.turboInsertBatchSync`, eliminating garbage collection pressure and delivering maximum throughput while preserving full ACID crash durability, CRC32 checksums, and MVCC visibility.
- **B+Tree Index Acceleration for NoSQL JSON Collections**:
  - Connected `collection.createIndex(path)` directly to underlying physical B+Tree index structures (`BTreeIndex`).
  - Added automatic B+Tree index updates during `insertOneSync`, `insertManySync`, and updates.
  - Optimized `DocumentCursor.toListSync()` and `collection.find()` to execute sub-10µs index seeks instead of full table scans when querying indexed document paths.
- **Zero-Copy Streaming CSV & Parquet Importers**:
  - Implemented `StreamingCsvImporter` and `StreamingParquetImporter` in `lib/src/engine/storage/streaming_importer.dart`.
  - Added `db.importCsv`, `db.importParquet`, `engine.importCsv`, and `engine.importParquet` streaming directly into 4KB slotted pages with bounded constant RAM (< 15 MB).
  - Added native SQL `COPY <table> FROM '<path>' [WITH (FORMAT CSV|PARQUET, HEADER, DELIMITER)]` statement support in query execution.

## 1.0.26

- **Official Contact & Maintainer Email Update**:
  - Updated primary maintainer & author contact email to `om.business3158@gmail.com` across all package manifests (`pubspec.yaml`, `package.json`, `pyproject.toml`, `setup.py`, `Cargo.toml`), license files, and documentation.
- **Converged NoSQL JSON Traversal & Operators**:
  - Validated and streamlined PostgreSQL-standard JSON path extraction operators (`->` for JSON, `->>` for unquoted text) across embedded and browser engines.
  - Enhanced multi-statement execution handling in the in-browser sandbox and documentation playground.
- **Bklit Minimalist CAD Architecture HUD & Engine Telemetry**:
  - Rebuilt web portal hero card with an architectural data-flow pipeline (Pipeline, 4KB Slotted Page, and HNSW Vector Radar).
  - Wired live query triggers directly to the client-side Pure Dart VM engine (`ultsql_engine.js`) with sub-millisecond execution readouts.
- **Search Console & Domain Verification**:
  - Integrated Google Site Verification across portal web pages and static assets.

## 1.0.24

- **Deterministic Obfuscation (XOR Fast Matching) in SQL Engine**:
  - Implemented and wired native SQL functions `zk_encrypt(text, key)`, `zk_decrypt(hex, key)`, and `zk_match(cipher, search_prompt, [key])` directly into `JitCompiler`.
  - Enables zero-decryption equality matching in queries (`WHERE zk_match(cipher, 'keyword', 'key') = true`) without decrypting raw data rows in storage or RAM.
  - Complemented with full test suite coverage in `test/encryption_test.dart`.
- **Single Source of Truth Version Management**:
  - Centralized canonical version string in `lib/src/version.dart` (`ultSqlVersion = '1.0.24'`).
  - Automatically referenced across CLI banners, `--version` command line flags, `.version` REPL commands, REST OpenAPI metadata, and `SELECT version()`.
  - Updated all client package manifests (`pubspec.yaml`, `package.json`, `pyproject.toml`, `setup.py`, `Cargo.toml`).
- **CI/CD & Release Workflow Hardening**:
  - Fixed YAML multi-line block scalar syntax in `.github/workflows/publish_npm.yml` to unblock automated NPM releases.
  - Updated `.github/workflows/test.yml` on Windows runners to use Flutter action and `flutter pub get` for seamless multiplatform dependency resolution.
- **Enterprise Cybersecurity & Encryption Documentation**:
  - Fully documented Dual Authenticated Envelopes (`inPage` 4064+32 byte vs `companion` `$table.auth`), pre-flight `DatabaseIntegrityException` access rejection, and CLI `--envelope` flags in `README.md`.

## 1.0.23

- **Sub-30 µs Point Read Latency & Converged NoSQL Acceleration**:
  - Implemented direct B+ Tree index point-lookup (`_pointLookupById`) in `Collection`, completely bypassing the SQL parser, lexer, AST generation, and query planner for `_id` lookups.
  - Implemented micro-LRU document cache (`_hotCache`) in `Collection` for ultra-fast repeated access.
  - Reduced Point Read Latency from ~399 µs down to **25.77 µs** (~17.5x speedup), outperforming MongoDB (~180 µs), SQLite JSON1 (~120 µs), and Hive/Sembast (~85 µs).
  - Maintained 100K document batch ingestion at **51,073 docs/sec** and deep dotted-path scans at **193,798 docs/sec scanned**.
  - In-memory key-value cache throughput clocked at **1,282,051 ops/sec** (over 1.28M ops/sec).
- **Core Storage, Optimizer & MVCC Bug Fixes**:
  - **MVCC Parallel Scan Isolation**: Fixed `ParallelScanNode` workers (`runParallelScanWorker` and `runParallelAggWorker`) to strictly skip deleted records (`xmax != 0`), ensuring large tables (>50 pages) utilizing parallel scans maintain exact MVCC snapshot isolation without phantom deleted rows.
  - **PreparedStatement Delayed Index Sync**: Added missing `_flushDelayedIndexUpdates()` in `PreparedStatement.executeSync` and `PreparedStatement.execute`, ensuring prepared statement inserts flush all pending B-Tree index updates immediately.
  - **REPLACE INTO & UPDATE Index Key Extraction**: Fixed text-keyed indexing in `Interpreter` for `REPLACE INTO` and `UPDATE` by incorporating `DbText` string hashing into the index key generator.
  - **Window Function Argument Resolution**: Fixed `WindowFunctionExpr` variable collection and rewriting in `QueryPlanner` to preserve expression arguments, and updated `WindowNode` to compile argument expressions via `JitCompiler` with full offset and default value support.
  - **Table File WAL Logging on Deletions**: Added pre-modification and WAL logging (`logPageBeforeModifySync`, `logPageToWalSync`) in `deleteRecordSync` to ensure full transaction recovery durability on deleted records.

## 1.0.22

- **CLI Non-Blocking Asynchronous REPL & PGWire Deadlock Resolution**:
  - Replaced synchronous blocking `stdin.readLineSync()` in `bin/ultsql_cli.dart` with an asynchronous stream pipeline (`stdin.transform(utf8.decoder).transform(LineSplitter())`).
  - Allows the single-threaded Dart isolate event loop to stay active and responsive while awaiting console input.
  - Fixes the hang/deadlock when running `.pgwire <port>` inside the interactive CLI terminal, enabling external PostgreSQL wire protocol clients (psql, DBeaver, JDBC, psycopg2) to connect and query concurrently in real time.
- **Polished Multi-Process Lock Handling**:
  - Caught `DatabaseLockException` in `bin/ultsql_cli.dart` (import, serve, and interactive REPL) and `bin/ultsql_server.dart`.
  - Replaced unhandled stack trace with a clean, user-friendly error output (`❌ Error: Database at '<path>' is locked by another process.`) and exit code 1.
- **Windows In-Memory Path Hardening**:
  - Hardened `:memory:` checks in `WalRecoveryEngine` (`recoverDatabase` and `checkpoint`), `Catalog` (`load` and `save`), and `USE DATABASE` to strictly bypass Win32 file checks for in-memory databases.
- **Automated Concurrency & PGWire Regression Tests**:
  - Added CLI non-blocking PGWire integration test in `test/pg_wire_server_test.dart`.
  - Added CLI process lock cleanly surfaced error and exit code test in `test/database_locking_test.dart`.

## 1.0.21

- **First-Class Public Batch Ingestion ("Made Real")**:
  - Added public `insertBatch` & `insertBatchRecords` (synchronous and asynchronous) directly to `UltSqlEngine`, `Database`, and `Interpreter` with automatic type coercion, slotted page formatting, B+ Tree indexing, and catalog statistics synchronization.
  - Implemented high-speed batch REST daemon endpoints (`POST /:table/batch`, `POST /:table` array payloads) for web and remote clients.
  - Added interactive `.import <file.csv|file.json> <table_name>` command in CLI and standalone command-line import utility (`ultsql import`).
  - Added official `insert_batch` / `insertBatch` across Python, Node.js, Go, and Rust SDKs.
- **Engine Bug Fixes & Optimization**:
  - **B+ Tree Duplicate Key Navigation**: Corrected internal node binary search branching (`>=` instead of `<=`) ensuring range lookups traverse from the leftmost duplicate key leaf across sibling pointers without skipping records.
  - **PL/SQL Nested Transaction Leak**: Fixed uncommitted transaction leaks in procedural execution blocks, restoring sub-10ms fast count index scans.
  - **In-Memory B+ Tree Page Addressing**: Fixed in-memory B+ Tree index page count resolution to use the page cache rather than empty disk files.
- **Transparent Empirical Benchmarks & Documentation**:
  - Removed outdated synthetic memory buffer claims across all repository READMEs, scorecards, and benchmark reports.
  - Documented empirical benchmarks: ~350K–500K+ rows/sec public batch ingestion, ~140K–195K rows/sec SQL multi-row batch, ~170K–230K rows/sec PL/SQL loops, ~60K–75K rows/sec single SQL statements.
  - Added automated public batch front-door test suite (`test/public_batch_frontdoor_test.dart`) verifying query findability and point lookup correctness.

## 1.0.20

- **Audit Remediation & Hardening**:
  - **In-Memory Mode on Windows**: Eliminated `FileSystemException` on Windows paths by strictly bypassing disk checks for `:memory:` databases; added automated Windows CI validation.
  - **PL/SQL `DBMS_OUTPUT`**: Fixed captured buffer logging so `DBMS_OUTPUT.PUT_LINE` output displays cleanly in both interactive CLI and REST JSON responses.
  - **UPSERT & Conflict Execution**: Added and verified syntax and runtime execution for `ON CONFLICT DO UPDATE SET`, `EXCLUDED.<col>` evaluation, `ON CONFLICT DO NOTHING`, and `REPLACE INTO`.
  - **Multi-Process Concurrency Safety**: Added OS-level exclusive file locking (`ultsql.lock`) preventing simultaneous uncoordinated writers from corrupting disk databases.
  - **PostgreSQL Wire Protocol Handshake**: Fully implemented startup parameter status negotiation (`server_version`, `client_encoding`, `DateStyle`) and backend key data packets to ensure standard drivers (`psql`, `psycopg2`, JDBC) never stall.
  - **CLI Encryption Options**: Added `--passphrase` and `--passphrase=` argument parsing alongside `--password` and `--key` in CLI and server daemons.
  - **Aggregation Correctness**: Fixed `SELECT COUNT(*)` to return a single non-duplicated column.
  - **Benchmark & Metrics Calibration**: Calibrated empirical B+ Tree indexing speeds (~60–130 ms for 100K rows) and accurately distinguished direct memory buffer throughput (1.2M+ rows/sec) from full AST-parsed SQL multi-row insert throughput (~170K–195K rows/sec disk, ~60K–75K rows/sec in-memory).
  - **Searchable Ciphertext Calibration**: Renamed experimental ZK enclave to Searchable Ciphertext (deterministic repeating-key XOR equality search).
  - **HNSW Recall Calibration**: Calibrated HNSW vector search to high-recall approximate nearest neighbor (>99% Recall@10 with efSearch=100) tested across 50+ non-clustered queries.
- **Universal License Synchronization**:
  - Updated all packages, bindings (`nodejs`, `python`, `rust`), root `LICENSE`, `LICENSE.md`, and `LICENSE-FAQ.md` to the official **ULTSQL Source Available License v1.0**.

## 1.0.19

- **100% Pana & Pub.dev Static Analysis Compliance**: Resolved all analyzer warnings, unused variables, and unused imports across engine and storage packages.
- **Enhanced Dartdoc Coverage**: Cleaned public API exports in `lib/ultsql.dart` with 100% comprehensive documentation comments and zero doc warnings.
- **Codebase Auto-Formatting**: Applied standard `dart format` to all library and binary sources.

## 1.0.18

- **Multi-Row Tuple `INSERT` Grammar**: Full SQL parser & query planner support for comma-separated multi-tuple inserts (`INSERT INTO tbl VALUES (r1), (r2), (r3);`).
- **Fail-Safe Server Daemon (`ultsql serve`)**: Added automatic port fallback logic to `RestServer` and `PgWireServer` so server daemons automatically bind to open ports without socket conflicts.
- **WebAssembly Engine Browser Compatibility**: Guarded platform file I/O operations for Web JS runtimes (`ultsql_engine.js`).
- **Map Cache Null Safety**: Replaced `putIfAbsent` returning `null` with explicit map key checks in `_insertPlaceholderIndicesCache`.
- **Package README 1-Line CLI Installers**: Added 1-line auto-installer scripts (`install.ps1` and `install.sh`) to Python & Node.js package documentation.

## 1.0.17

- **Automated CI/CD Package Publishing**: Automated PyPI, NPM, Pub.dev, and GitHub Releases executable binary publishing via GitHub Actions OIDC and secret tokens.
- **Standalone Binary Native Compilation**: Zero-dependency cross-platform native binaries (`ultsql.exe`, `ultsql-linux`, `ultsql-mac`) with pure Dart dependency resolution.
- **Universal Documentation & User Manual**: Interactive website documentation (`web_site/docs.html`) and GitHub markdown user manual (`DOCUMENTATION.md`).

## 1.0.16

- **REST Daemon Auto Table Provisioning**: Automatic dynamic table schema creation (`CREATE TABLE IF NOT EXISTS`) on HTTP `POST` requests for seamless zero-config developer onboarding.
- **Node.js Client Package (`ultsql`)**: Added full support for both default and named imports (`const UltSQLClient = require('ultsql')` and `const { UltSQLClient } = require('ultsql')`), plus `truncate()` and `openapiSpec()` client methods.
- **Python Client Package (`ultsql`)**: Full PEP 621 PyPA compliance, `src/` layout, `py.typed` type hints, and live verified PyPI distribution.

## 1.0.15

- **Universal Multi-Language Bindings**: Added SQLite-compatible C API & FFI exports (`ultsql_open_c`, `ultsql_exec_async`, `ultsql_step_c`, `ultsql_column_text_c`, `ultsql_close_c`).
- **Python Language Package (`bindings/python/ultsql.py`)**: Native Python client for querying ULTSQL over REST and PostgreSQL Wire Protocol.
- **Node.js Language Package (`bindings/nodejs/index.js`)**: Native Node.js client for querying ULTSQL over REST and PostgreSQL Wire Protocol.
- **C/C++ Header Package (`bindings/cpp/ultsql.h`)**: C/C++ header interface for embedding ULTSQL in native applications.
- **CLI Meta Command (`.pgwire [port]`)**: Added `.pgwire` command to launch the PostgreSQL Wire Protocol daemon directly from the CLI.

## 1.0.14

- **Phase 1: Reactive Query Streams (`db.watch()`)**: Real-time `Stream<QueryResult>` query subscriptions with automated table mutation listeners (`INSERT`, `UPDATE`, `DELETE`, `TRUNCATE`).
- **Phase 2: FlightRecorder Telemetry & Diagnostics API**: Microsecond execution profiling, RSS memory allocation tracking, physical iterator node steps, `.toMarkdown()`, and `.toJson()` reporting.
- **Phase 3: SQL Macros & Event Streaming Engine**: Reusable SQL components via `CREATE MACRO` and reactive pub-sub event channels via `CREATE STREAM` and `EMIT TO`.
- **Phase 4: Embedded REST & OpenAPI Daemon (`RestServer` / `ultsql serve`)**: Embedded HTTP server daemon serving table REST endpoints (`GET`, `POST`, `DELETE`) and dynamic OpenAPI 3.0 documentation (`GET /openapi.json`).
- **Phase 5: Copy-on-Write Database Branching (`ultsql branch`)**: Page-level copy-on-write database file branching (`main` → `feature-branch`), switching, merging, and rollback.

## 1.0.13

- Added `generate_series(start, stop [, step])` virtual series table generator.
- Added `information_schema` virtual catalog views (`information_schema.tables`, `information_schema.columns`, `information_schema.schemata`).
- Added DDL & metadata inspection statements (`DESCRIBE <table>`, `SHOW COLUMNS FROM <table>`, `SHOW SCHEMAS`, `PRAGMA table_info('<table>')`).
- Added enhanced DDL syntax (`CREATE TABLE IF NOT EXISTS`, `DROP TABLE IF EXISTS`, `TRUNCATE TABLE <table>`).
- Added UPSERT (`INSERT INTO ... ON CONFLICT (col) DO UPDATE SET ...`, `ON CONFLICT DO NOTHING`) and `REPLACE INTO` syntax.
- Added expanded native data types (`BOOLEAN`, `UUID`, `DATETIME`/`TIMESTAMP`, `BLOB`/`BYTEA`, `DECIMAL`/`NUMERIC`).
- Added ANSI `CAST(expr AS type)` and PostgreSQL `expr::type` typecasting syntax.
- Added PostgreSQL case-insensitive `ILIKE` and `~` regex matching operator.
- Added extended developer scalar functions (`COALESCE`, `NULLIF`, `GREATEST`, `LEAST`, `CONCAT_WS`, `SUBSTRING`, `TYPEOF`, `NOW`, `GEN_RANDOM_UUID`, `ABS`, `ROUND`, `CEIL`, `FLOOR`, `POW`, `SQRT`, `REPLACE`, `LPAD`, `RPAD`, `REVERSE`, `POSITION`, `SPLIT_PART`, `INITCAP`, `REGEXP_LIKE`, `DATE_ADD`, `DATE_SUB`, `DATE_TRUNC`, `EXTRACT`, `JSON_ARRAY`, `JSON_OBJECT`, `VERSION`).
- Resolved static analysis warnings and optimized plan execution.

## 1.0.11

- Added support for SQL data type aliases (`INTEGER`, `REAL`, `FLOAT`, `VARCHAR(255)`, `DECIMAL(10,2)`, `CHAR`, `STRING`, `BIGINT`, `SMALLINT`) and column constraints (`NOT NULL`, `NULL`).
- Auto-wrapped top-level PL/SQL blocks in single transaction batches, eliminating disk I/O bottlenecks and reducing 1,000,000 loop iteration execution time by >100x with zero UI thread freezing on mobile devices.

## 1.0.10

- Migrated internal package implementation files under `lib/src/` per standard Dart package layout rules for 100% pub.dev Pana score.
- Fixed 50+ static analysis warnings and lints across `lib/` and `bin/`.
- Moved root benchmark scripts to `tool/benchmarks/` and resolved legacy imports.
- Updated GitHub Actions CI workflow (`.github/workflows/test.yml`) for 100% green build passes.

## 1.0.9

- Optimized B+ tree index `_findRightmostLeafPageId()` from an $O(N)$ linear page scan to an $O(\log N)$ rightmost child tree descent, accelerating index initialization and range queries by >500x.
- Added `stats.rowCount` synchronization at `_executeCreateIndex` completion to support instant `IndexScanNode.getFastCount()` execution.
- Added `test/memory_benchmark_test.dart` verifying **3.48 Million rows/sec** throughput in ephemeral in-memory execution mode.
- Fixed log flooding in `RowCursor.moveNext()` during high-volume table scans.
- Verified 100% test suite pass rate across all 6 specification tiers, 6 enterprise pillars, signature innovations, and brutal stress test suites.

## 1.0.7

- Fixed MVCC snapshot byte cloning in `PageUndoInfo` (`Uint8List.fromList`) to prevent in-place slotted page undo state corruption.
- Updated dirty page count tracking (`getActualPageCountSync`) to count un-flushed dirty buffer pages during pre-transaction undo boundary checks.
- Enforced MVCC row visibility checks in `IndexScanNode.getFastCount` and `AggregateNode` to ensure rolled-back transactions do not affect `SELECT COUNT(*)` results.
- Isolated session context propagation (`currentMvccTx`) in `PageCache` to ensure concurrent sessions maintain 100% snapshot isolation.

## 1.0.6

- Removed unused local variables (`tableName`, `indexFile`) in `lib/engine/executor/interpreter.dart` for 100% clean static analysis (+20 Pana points).
- Fixed `GroupByNode` fast count `FilterNode` check and key mapping for `COUNT(*)` queries.
- Added AST node execution handlers for `SavepointStmt`, `RollbackToSavepointStmt`, and `ReleaseSavepointStmt`.
- Added auto-savepoint rollback support for PL/SQL nested exception handling blocks.

## 1.0.5

- Restored standard `lib/engine/` package layout to resolve `dartdoc` input directory warnings.
- Fixed insecure badge link in `README.md` to full `https://` URL (+5 Pana points).
- Added `example/example.dart` quickstart guide (+10 Pana points).
- Expanded `///` docstrings across `DbValue`, `DbNull`, `DbInt`, `DbDouble`, and exported engine classes for 100% Pana score.

## 1.0.4

- Fixed relative imports in `lib/ui/editor_screen.dart` to match `lib/engine/` package layout.
- Added `library ultsql;` directive in `lib/ultsql.dart` to resolve Pana library doc warnings.

## 1.0.3

- Added `example/example.dart` (+10 Pana points).
- Fixed badge relative link in `README.md` to secure `https://` URL (+5 Pana points).
- Removed unused imports and unreferenced declarations to boost static analysis score (+20 Pana points).

## 1.0.2

- Comprehensive public API documentation additions (`///`) across all exported classes (`LocalDatabaseService`, `Database`, `Interpreter`, `QueryResult`, `DbValue`, `TableSchema`, `Catalog`, `PlanNode`, `PgWireServer`) for 100% Pana doc coverage.
- Optimized static analysis compliance for pub.dev points.

## 1.0.1

- Updated license metadata and README documentation to official **ULTSQL Source Available License v1.0**.
- Added GitHub Actions CI workflow for automated build checks.

## 1.0.0

- Initial release of **UltSQL** (`package:ultsql`), a 100% Pure Dart converged database engine.
- High-throughput Volcano Iterator engine capable of 1.2M+ rows/sec in-memory ingestion.
- Embedded B+ Tree indexing, HNSW 768-dim Vector RAG search, and PL/SQL procedural runtime.
- Standalone PostgreSQL Wire Protocol TCP Server daemon (`bin/ultsql_server.dart`).
- Interactive REPL terminal client (`bin/ultsql_cli.dart`).
- Multi-database manager and `LocalDatabaseService` for drop-in Flutter app integration.
- Pure Dart cross-platform support: Android, iOS, Windows, macOS, Linux, and Web.
