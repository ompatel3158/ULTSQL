/// UltSQL - 100% Pure Dart Multimodal Database Engine.
///
/// Combines Relational SQL, PL/SQL, NoSQL Dotted JSON, and HNSW Vector RAG
/// with zero C/C++ native dependencies.
library;

export 'src/engine/ult_sql_engine.dart';
export 'src/engine/executor/interpreter.dart'
    show
        Interpreter,
        QueryResult,
        PreparedStatement,
        Database,
        DatabaseLockException,
        DatabaseReadOnlyException;
export 'src/engine/executor/value.dart'
    show
        DbValue,
        DbInt,
        DbDouble,
        DbText,
        DbBool,
        DbBlob,
        DbJson,
        DbVector,
        DbNull,
        DbDateTime,
        DbUuid,
        DbDecimal;
export 'src/engine/parser/ast.dart' show DataType;
export 'src/engine/network/pg_wire_server.dart' show PgWireServer;
export 'src/engine/network/rest_server.dart' show RestServer;
export 'src/engine/cache/crypto_security.dart'
    show AuthEnvelopeMode, DatabaseIntegrityException;
export 'src/engine/nosql/document.dart' show Document;
export 'src/engine/nosql/collection.dart'
    show Collection, DocumentCursor, UpdateResult;
export 'src/engine/nosql/kv_store.dart' show KVStore;
export 'src/engine/nosql/query_filter.dart' show QueryFilter;
export 'src/engine/nosql/document_mutator.dart' show DocumentMutator;
export 'src/engine/executor/telemetry.dart'
    show FlightRecorder, FlightRecorderReport, FlightRecorderStep;
export 'src/version.dart';
export 'src/engine/security/zk_crypto.dart' show ZkCryptoEnclave;
export 'src/services/local_database_service.dart' show LocalDatabaseService;
export 'src/engine/storage/streaming_importer.dart'
    show StreamingCsvImporter, StreamingParquetImporter;
export 'src/engine/storage/trigram_index.dart'
    show TrigramIndex, TrigramPosting;
export 'src/engine/network/p2p_sync.dart'
    show HlcTimestamp, CrdtState, P2pSyncNode;
export 'src/engine/fdw/fdw_manager.dart'
    show FdwManager, Rfc4180Parser;
export 'src/engine/storage/universal_file_adapter.dart'
    show UniversalFileAdapter;
export 'src/engine/storage/wal_recovery.dart'
    show WalRecord, WalFrameReader, WalRecoveryEngine;
export 'src/engine/storage/audit_logger.dart' show AuditLogger;
export 'src/engine/network/raft_cluster.dart'
    show
        RaftClusterNode,
        RaftNodeRole,
        RaftLogEntry,
        RequestVoteArgs,
        RequestVoteReply,
        AppendEntriesArgs,
        AppendEntriesReply,
        RaftTransport,
        InMemoryRaftTransport,
        TwoPhaseCommitCoordinator;


