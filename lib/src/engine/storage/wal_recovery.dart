import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';
import '../cache/page_cache.dart';
import '../cache/crc32.dart';
import '../storage/catalog.dart';

class WalRecord {
  final int
  type; // 1 = START_TX, 2 = PAGE_RECORD, 3 = COMMIT_TX, 4 = REDO_PAGE_RECORD, 5 = CHECKPOINT, 6 = ENC_PAGE_RECORD, 7 = ENC_REDO_PAGE_RECORD
  final String filePath;
  final int pageId;
  final Uint8List? ivBefore;
  final Uint8List? beforeData;
  final Uint8List? ivAfter;
  final Uint8List? afterData;
  final String? extraJson;
  final int checksum;
  final bool crcValid;

  WalRecord({
    required this.type,
    this.filePath = '',
    this.pageId = 0,
    this.ivBefore,
    this.beforeData,
    this.ivAfter,
    this.afterData,
    this.extraJson,
    required this.checksum,
    this.crcValid = true,
  });
}

/// Shared strict WAL wire-format decoder used by crash recovery and replication.
class WalFrameReader {
  static ({List<WalRecord> records, bool hasCorruptedRecords}) readAll(
    Uint8List bytes, {
    int pageSize = 4096,
  }) {
    final records = <WalRecord>[];
    bool hasCorrupted = false;
    int offset = 0;

    while (offset < bytes.length) {
      final type = bytes[offset];
      offset += 1;

      if (type == 1) {
        // START_TX: [u32 jsonLen][jsonBytes][u32 crc32]
        if (offset + 4 > bytes.length) {
          hasCorrupted = true;
          break;
        }
        final jsonLen = ByteData.sublistView(bytes, offset, offset + 4)
            .getUint32(0, Endian.big);
        offset += 4;
        if (jsonLen < 0 || offset + jsonLen + 4 > bytes.length) {
          hasCorrupted = true;
          break;
        }
        final jsonBytes = bytes.sublist(offset, offset + jsonLen);
        offset += jsonLen;
        final storedCrc = ByteData.sublistView(bytes, offset, offset + 4)
            .getUint32(0, Endian.big);
        offset += 4;
        final computedCrc = Crc32.compute(jsonBytes);
        if (storedCrc != computedCrc) {
          hasCorrupted = true;
          break;
        }
        records.add(
          WalRecord(
            type: 1,
            extraJson: utf8.decode(jsonBytes),
            checksum: computedCrc,
          ),
        );
      } else if (type == 2) {
        // PAGE_RECORD: [u32 pathLen][u32 pageId][pathBytes][before][after][u32 crc32]
        if (offset + 8 > bytes.length) {
          hasCorrupted = true;
          break;
        }
        final pathLen = ByteData.sublistView(bytes, offset, offset + 4)
            .getUint32(0, Endian.big);
        final pageId = ByteData.sublistView(bytes, offset + 4, offset + 8)
            .getUint32(0, Endian.big);
        offset += 8;
        if (pathLen < 0 || offset + pathLen + pageSize * 2 + 4 > bytes.length) {
          hasCorrupted = true;
          break;
        }
        final filePath = utf8.decode(bytes.sublist(offset, offset + pathLen));
        offset += pathLen;
        final beforeData =
            Uint8List.fromList(bytes.sublist(offset, offset + pageSize));
        offset += pageSize;
        final afterData =
            Uint8List.fromList(bytes.sublist(offset, offset + pageSize));
        offset += pageSize;
        final storedCrc = ByteData.sublistView(bytes, offset, offset + 4)
            .getUint32(0, Endian.big);
        offset += 4;
        final computedCrc = Crc32.compute(afterData);
        final ok = storedCrc == computedCrc;
        if (!ok) hasCorrupted = true;
        records.add(
          WalRecord(
            type: 2,
            filePath: filePath,
            pageId: pageId,
            beforeData: beforeData,
            afterData: afterData,
            checksum: computedCrc,
            crcValid: ok,
          ),
        );
      } else if (type == 4) {
        // REDO_PAGE_RECORD: [u32 pathLen][u32 pageId][pathBytes][after][u32 crc32]
        if (offset + 8 > bytes.length) {
          hasCorrupted = true;
          break;
        }
        final pathLen = ByteData.sublistView(bytes, offset, offset + 4)
            .getUint32(0, Endian.big);
        final pageId = ByteData.sublistView(bytes, offset + 4, offset + 8)
            .getUint32(0, Endian.big);
        offset += 8;
        if (pathLen < 0 || offset + pathLen + pageSize + 4 > bytes.length) {
          hasCorrupted = true;
          break;
        }
        final filePath = utf8.decode(bytes.sublist(offset, offset + pathLen));
        offset += pathLen;
        final afterData =
            Uint8List.fromList(bytes.sublist(offset, offset + pageSize));
        offset += pageSize;
        final storedCrc = ByteData.sublistView(bytes, offset, offset + 4)
            .getUint32(0, Endian.big);
        offset += 4;
        final computedCrc = Crc32.compute(afterData);
        final ok = storedCrc == computedCrc;
        if (!ok) hasCorrupted = true;
        records.add(
          WalRecord(
            type: 4,
            filePath: filePath,
            pageId: pageId,
            afterData: afterData,
            checksum: computedCrc,
            crcValid: ok,
          ),
        );
      } else if (type == 6) {
        // ENCRYPTED_PAGE_RECORD: [u32 pathLen][u32 pageId][pathBytes][ivBefore 16][before][ivAfter 16][after][u32 crc32]
        if (offset + 8 > bytes.length) {
          hasCorrupted = true;
          break;
        }
        final pathLen = ByteData.sublistView(bytes, offset, offset + 4)
            .getUint32(0, Endian.big);
        final pageId = ByteData.sublistView(bytes, offset + 4, offset + 8)
            .getUint32(0, Endian.big);
        offset += 8;
        if (pathLen < 0 ||
            offset + pathLen + (16 + pageSize) * 2 + 4 > bytes.length) {
          hasCorrupted = true;
          break;
        }
        final filePath = utf8.decode(bytes.sublist(offset, offset + pathLen));
        offset += pathLen;
        final ivBefore = Uint8List.fromList(bytes.sublist(offset, offset + 16));
        offset += 16;
        final beforeData =
            Uint8List.fromList(bytes.sublist(offset, offset + pageSize));
        offset += pageSize;
        final ivAfter = Uint8List.fromList(bytes.sublist(offset, offset + 16));
        offset += 16;
        final afterData =
            Uint8List.fromList(bytes.sublist(offset, offset + pageSize));
        offset += pageSize;
        final storedCrc = ByteData.sublistView(bytes, offset, offset + 4)
            .getUint32(0, Endian.big);
        offset += 4;
        final crcBuf = BytesBuilder(copy: false)
          ..add(ivBefore)
          ..add(ivAfter)
          ..add(afterData);
        final computedCrc = Crc32.compute(crcBuf.takeBytes());
        final ok = storedCrc == computedCrc;
        if (!ok) hasCorrupted = true;
        records.add(
          WalRecord(
            type: 6,
            filePath: filePath,
            pageId: pageId,
            ivBefore: ivBefore,
            beforeData: beforeData,
            ivAfter: ivAfter,
            afterData: afterData,
            checksum: computedCrc,
            crcValid: ok,
          ),
        );
      } else if (type == 7) {
        // ENCRYPTED_REDO_PAGE_RECORD: [u32 pathLen][u32 pageId][pathBytes][ivAfter 16][after][u32 crc32]
        if (offset + 8 > bytes.length) {
          hasCorrupted = true;
          break;
        }
        final pathLen = ByteData.sublistView(bytes, offset, offset + 4)
            .getUint32(0, Endian.big);
        final pageId = ByteData.sublistView(bytes, offset + 4, offset + 8)
            .getUint32(0, Endian.big);
        offset += 8;
        if (pathLen < 0 ||
            offset + pathLen + 16 + pageSize + 4 > bytes.length) {
          hasCorrupted = true;
          break;
        }
        final filePath = utf8.decode(bytes.sublist(offset, offset + pathLen));
        offset += pathLen;
        final ivAfter = Uint8List.fromList(bytes.sublist(offset, offset + 16));
        offset += 16;
        final afterData =
            Uint8List.fromList(bytes.sublist(offset, offset + pageSize));
        offset += pageSize;
        final storedCrc = ByteData.sublistView(bytes, offset, offset + 4)
            .getUint32(0, Endian.big);
        offset += 4;
        final crcBuf = BytesBuilder(copy: false)
          ..add(ivAfter)
          ..add(afterData);
        final computedCrc = Crc32.compute(crcBuf.takeBytes());
        final ok = storedCrc == computedCrc;
        if (!ok) hasCorrupted = true;
        records.add(
          WalRecord(
            type: 7,
            filePath: filePath,
            pageId: pageId,
            ivAfter: ivAfter,
            afterData: afterData,
            checksum: computedCrc,
            crcValid: ok,
          ),
        );
      } else if (type == 3 || type == 5) {
        records.add(WalRecord(type: type, checksum: 0));
      } else {
        hasCorrupted = true;
        break;
      }
    }

    return (records: records, hasCorruptedRecords: hasCorrupted);
  }
}

/// Advanced WAL Crash Recovery & Checkpoint Manager.
class WalRecoveryEngine {
  static const int walMagic = 0x554c5457; // 'ULTW' (ULTSQL WAL)
  static const int walVersion = 2;

  /// Inspects and recovers database files from a WAL log.
  static Map<String, dynamic> recoverDatabase({
    required String dbDirectory,
    required PageCache pageCache,
    required Catalog catalog,
  }) {
    if (dbDirectory == ':memory:' ||
        dbDirectory.startsWith(':memory:') ||
        identical(0, 0.0)) {
      return {'status': 'no_wal_found', 'recovered_transactions': 0};
    }
    final walFile = File('$dbDirectory/wal.log');
    if (!walFile.existsSync() || walFile.lengthSync() == 0) {
      return {'status': 'no_wal_found', 'recovered_transactions': 0};
    }

    print(
      '🛡️ [ULTSQL Recovery Engine] Active WAL log detected ($dbDirectory/wal.log). Inspecting...',
    );
    final bytes = walFile.readAsBytesSync();
    final decoded = WalFrameReader.readAll(bytes, pageSize: pageCache.pageSize);
    int totalRecords = 0;
    int committedTransactions = 0;
    int rolledBackTransactions = 0;

    String? lastCatalogBackup;
    final List<WalRecord> currentTxRecords = [];
    bool txCommitted = false;

    for (final rec in decoded.records) {
      if (rec.type == 1) {
        lastCatalogBackup = rec.extraJson;
        currentTxRecords.clear();
        txCommitted = false;
        totalRecords++;
      } else if (rec.type == 2 || rec.type == 4) {
        if (!rec.crcValid) {
          print('⚠️ WAL CRC32 mismatch on ${rec.filePath} page ${rec.pageId}');
          break;
        }
        currentTxRecords.add(rec);
        totalRecords++;
      } else if (rec.type == 3) {
        txCommitted = true;
        totalRecords++;
      } else if (rec.type == 5) {
        currentTxRecords.clear();
        txCommitted = true;
        totalRecords++;
      } else if (rec.type == 6 || rec.type == 7) {
        // Encrypted WAL frames (with per-write 16B IVs); replayed by PageCache.recoverSync
        break;
      }
    }

    if (txCommitted) {
      print(
        '✅ Replaying ${currentTxRecords.length} committed page writes from WAL...',
      );
      for (final rec in currentTxRecords) {
        if (rec.afterData != null) {
          final pager = pageCache.getOrCreatePager(rec.filePath);
          pager.writePageSync(rec.pageId, rec.afterData!);
        }
      }
      if (lastCatalogBackup != null) {
        try {
          final Map<String, dynamic> jsonMap = json.decode(lastCatalogBackup);
          catalog.restoreBackupState(jsonMap);
          catalog.save();
        } catch (e) {
          print('Error restoring catalog state during WAL recovery: $e');
        }
      }
      committedTransactions++;
    } else {
      print(
        '⚠️ Transaction was not committed. Reverting ${currentTxRecords.length} page writes to before-image state...',
      );
      for (final rec in currentTxRecords.reversed) {
        if (rec.beforeData != null) {
          final pager = pageCache.getOrCreatePager(rec.filePath);
          pager.writePageSync(rec.pageId, rec.beforeData!);
        }
      }
      if (lastCatalogBackup != null) {
        try {
          final Map<String, dynamic> jsonMap = json.decode(lastCatalogBackup);
          catalog.restoreBackupState(jsonMap);
          catalog.save();
        } catch (e) {
          print('Error restoring catalog state during WAL recovery: $e');
        }
      }
      rolledBackTransactions++;
    }

    try {
      walFile.deleteSync();
    } catch (_) {}

    pageCache.flushAllSync();

    // Clear WAL file after clean recovery
    try {
      walFile.deleteSync();
      print('✅ Recovery finished successfully. WAL log truncated.');
    } catch (e) {
      print('Failed to truncate WAL log: $e');
    }

    return {
      'status': 'success',
      'total_records_processed': totalRecords,
      'committed_transactions': committedTransactions,
      'rolled_back_transactions': rolledBackTransactions,
    };
  }

  /// Forces a full checkpoint: flushes all dirty pages to disk, syncs file handles, and truncates WAL.
  static void checkpoint({
    required String dbDirectory,
    required PageCache pageCache,
  }) {
    if (dbDirectory == ':memory:' ||
        dbDirectory.startsWith(':memory:') ||
        identical(0, 0.0)) {
      return;
    }
    print('🔄 [CHECKPOINT] Flushing dirty pages and truncating WAL...');
    pageCache.flushAllSync();

    final walFile = File('$dbDirectory/wal.log');
    if (walFile.existsSync()) {
      try {
        walFile.writeAsBytesSync([]);
        print('✅ Checkpoint complete. WAL log truncated.');
      } catch (e) {
        print('Checkpoint WAL truncation error: $e');
      }
    }
  }
}
