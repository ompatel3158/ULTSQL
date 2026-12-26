import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:ultsql/src/engine/cache/crypto_security.dart';
import 'package:ultsql/src/engine/executor/interpreter.dart';
import 'package:ultsql/src/engine/storage/wal_recovery.dart';

String _computeReplHmac(String secret, Map<String, dynamic> fields) {
  final sortedKeys = fields.keys.toList()..sort();
  final canonical = jsonEncode({for (final k in sortedKeys) k: fields[k]});
  return Hmac(sha256, utf8.encode(secret))
      .convert(utf8.encode(canonical))
      .toString();
}

class WalReplicationRecord {
  final int type; // 1: START, 2: PAGE, 3: COMMIT, 4: REDO_PAGE, 6: ENC_PAGE, 7: ENC_REDO_PAGE
  final String filePath;
  final int pageId;
  final Uint8List? ivBefore;
  final Uint8List? beforeData;
  final Uint8List? ivAfter;
  final Uint8List? afterData;
  final String? catalogJson;
  final String? signature;

  WalReplicationRecord({
    required this.type,
    this.filePath = '',
    this.pageId = 0,
    this.ivBefore,
    this.beforeData,
    this.ivAfter,
    this.afterData,
    this.catalogJson,
    this.signature,
  });

  Map<String, dynamic> _unsignedJson() => {
    'type': type,
    'filePath': filePath,
    'pageId': pageId,
    'ivBefore': ivBefore != null ? base64.encode(ivBefore!) : null,
    'beforeData': beforeData != null ? base64.encode(beforeData!) : null,
    'ivAfter': ivAfter != null ? base64.encode(ivAfter!) : null,
    'afterData': afterData != null ? base64.encode(afterData!) : null,
    'catalogJson': catalogJson,
  };

  WalReplicationRecord signed(String secret) => WalReplicationRecord(
    type: type,
    filePath: filePath,
    pageId: pageId,
    ivBefore: ivBefore,
    beforeData: beforeData,
    ivAfter: ivAfter,
    afterData: afterData,
    catalogJson: catalogJson,
    signature: _computeReplHmac(secret, _unsignedJson()),
  );

  bool verifySignature(String secret) {
    if (signature == null || signature!.isEmpty) return false;
    final expected = _computeReplHmac(secret, _unsignedJson());
    return CryptoSecurity.constantTimeEquals(
      utf8.encode(expected),
      utf8.encode(signature!),
    );
  }

  Map<String, dynamic> toJson() => {
    ..._unsignedJson(),
    if (signature != null) 'signature': signature,
  };

  factory WalReplicationRecord.fromJson(Map<String, dynamic> json) =>
      WalReplicationRecord(
        type: json['type'],
        filePath: json['filePath'] ?? '',
        pageId: json['pageId'] ?? 0,
        ivBefore:
            json['ivBefore'] != null ? base64.decode(json['ivBefore']) : null,
        beforeData: json['beforeData'] != null
            ? base64.decode(json['beforeData'])
            : null,
        ivAfter:
            json['ivAfter'] != null ? base64.decode(json['ivAfter']) : null,
        afterData:
            json['afterData'] != null ? base64.decode(json['afterData']) : null,
        catalogJson: json['catalogJson'],
        signature: json['signature'] as String?,
      );
}

class ReplicationMaster {
  final Database db;
  final String? replicationSecret;
  final List<ReplicationReplica> _replicas = [];

  ReplicationMaster(this.db, {this.replicationSecret});

  void registerReplica(ReplicationReplica replica) {
    _replicas.add(replica);
  }

  /// Extracts CRC-validated replication records (types 1/2/3/4/6/7) from [walPath]
  /// using the shared [WalFrameReader].
  static List<WalReplicationRecord> extractRecordsFromWal(
    String walPath, {
    int pageSize = 4096,
    String? secret,
  }) {
    final file = File(walPath);
    if (!file.existsSync()) return const [];
    final bytes = file.readAsBytesSync();
    final parsed = WalFrameReader.readAll(bytes, pageSize: pageSize);
    final out = <WalReplicationRecord>[];
    for (final rec in parsed.records) {
      if (!rec.crcValid) continue;
      final r = WalReplicationRecord(
        type: rec.type,
        filePath: rec.filePath,
        pageId: rec.pageId,
        ivBefore: rec.ivBefore,
        beforeData: rec.beforeData,
        ivAfter: rec.ivAfter,
        afterData: rec.afterData,
        catalogJson: rec.extraJson,
      );
      out.add(
        (secret != null && secret.isNotEmpty) ? r.signed(secret) : r,
      );
    }
    return out;
  }

  Future<void> replicateSync(List<WalReplicationRecord> records) async {
    final futures = <Future>[];
    for (final r in records) {
      final outgoing = (replicationSecret != null &&
              replicationSecret!.isNotEmpty &&
              r.signature == null)
          ? r.signed(replicationSecret!)
          : r;
      for (final replica in _replicas) {
        futures.add(replica.applyRecord(outgoing));
      }
    }
    await Future.wait(futures);
  }
}

class ReplicationReplica {
  final Database db;
  final String? replicationSecret;

  ReplicationReplica(this.db, {this.replicationSecret});

  /// O(pageSize) random-offset write using `FileMode.append` (matches `Pager`
  /// in `page_cache.dart`, avoiding both whole-file rewrites and truncate-on-open).
  static void _writeAtOffsetSync(File file, int offset, Uint8List data) {
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    if (!file.existsSync()) {
      file.createSync(recursive: true);
    }
    final raf = file.openSync(mode: FileMode.append);
    try {
      raf.setPositionSync(offset);
      raf.writeFromSync(data);
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
  }

  Future<void> applyRecord(WalReplicationRecord record) async {
    if (replicationSecret != null && replicationSecret!.isNotEmpty) {
      if (!record.verifySignature(replicationSecret!)) {
        throw const FormatException(
          'Invalid or missing HMAC-SHA256 signature on replication frame.',
        );
      }
    }

    if (record.type == 1) {
      // START_TX: Apply catalog changes
      if (record.catalogJson != null) {
        final Map<String, dynamic> decoded = json.decode(record.catalogJson!);
        db.catalog.restoreBackupState(decoded);
        db.catalog.save();
      }
    } else if (record.type == 2 || record.type == 4) {
      // PAGE_RECORD / REDO_PAGE_RECORD: write plaintext after-image page
      if (record.afterData != null) {
        final fileName = record.filePath.split('/').last.split('\\').last;
        final localPath = '${db.directory}/$fileName';
        final page = db.cache.pinPageSync(localPath, record.pageId);
        final copyLen = record.afterData!.length <= page.data.length
            ? record.afterData!.length
            : page.data.length;
        page.data.setRange(0, copyLen, record.afterData!);
        db.cache.unpinPageSync(localPath, record.pageId, isDirty: true);
      }
    } else if (record.type == 6 || record.type == 7) {
      // ENC_PAGE_RECORD / ENC_REDO_PAGE_RECORD: apply raw ciphertext + per-page IV sidecar
      if (record.afterData != null) {
        final fileName = record.filePath.split('/').last.split('\\').last;
        final localPath = '${db.directory}/$fileName';
        _writeAtOffsetSync(
          File(localPath),
          record.pageId * record.afterData!.length,
          record.afterData!,
        );
        if (record.ivAfter != null && record.ivAfter!.length == 16) {
          _writeAtOffsetSync(
            File('$localPath.iv'),
            record.pageId * 16,
            record.ivAfter!,
          );
        }
      }
    } else if (record.type == 3) {
      // COMMIT_TX: Flush page cache
      db.cache.flushAllSync();
    }
  }
}
