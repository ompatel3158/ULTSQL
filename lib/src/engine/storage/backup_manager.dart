import 'dart:convert';
import 'dart:io';
import '../cache/crc32.dart';
import '../executor/interpreter.dart';

/// Database Point-in-Time Backup and Disaster Recovery Manager.
class DatabaseBackupManager {
  static String _normalizeSlash(String path) =>
      path.replaceAll('\\', '/');

  /// Validates that [relPath] stays strictly inside [rootDir] with no traversal.
  static File _resolveContainedFile(String rootDir, String relPath) {
    final cleanRel = _normalizeSlash(relPath).replaceFirst(RegExp(r'^/+'), '');
    if (cleanRel.isEmpty ||
        cleanRel.contains(':') ||
        cleanRel.split('/').any((seg) => seg == '..' || seg.isEmpty)) {
      throw FormatException('Invalid backup path entry: "$relPath".');
    }
    final rootAbs = _normalizeSlash(Directory(rootDir).absolute.path)
        .replaceFirst(RegExp(r'/+$'), '');
    final candidatePath = '$rootAbs/$cleanRel';
    final resolved = _normalizeSlash(File(candidatePath).absolute.path);
    final normRoot = rootAbs.toLowerCase();
    final normResolved = resolved.toLowerCase();
    if (normResolved != normRoot && !normResolved.startsWith('$normRoot/')) {
      throw FormatException(
        'Backup path "$relPath" escapes target directory "$rootDir".',
      );
    }
    return File(candidatePath);
  }

  /// Creates a consistent staged snapshot of the target database.
  /// When [activeDb] is supplied, catalog and dirty pages are flushed and
  /// `wal.log` is checkpointed/truncated before copying.
  static Map<String, dynamic> createBackup({
    required String dbDirectory,
    required String backupDirectory,
    Database? activeDb,
  }) {
    if (dbDirectory == ':memory:' || identical(0, 0.0)) {
      throw Exception('Cannot backup in-memory database.');
    }
    final srcDir = Directory(dbDirectory);
    if (!srcDir.existsSync()) {
      throw Exception('Database directory $dbDirectory does not exist');
    }

    if (activeDb != null) {
      activeDb.catalog.save();
      activeDb.cache.checkpointWalSync();
      activeDb.auditLogger.flushSync();
    }

    final stagingDir = Directory('$backupDirectory.staging');
    if (stagingDir.existsSync()) {
      stagingDir.deleteSync(recursive: true);
    }
    stagingDir.createSync(recursive: true);

    int copiedFiles = 0;
    int totalBytes = 0;
    final Map<String, int> checksums = {};

    try {
      final entities = srcDir.listSync(recursive: true);
      for (final entity in entities) {
        if (entity is! File) continue;
        final lower = entity.path.toLowerCase();
        if (lower.endsWith('.lock') ||
            lower.endsWith('.tmp') ||
            lower.endsWith('.pgj')) {
          continue;
        }
        // Skip empty checkpointed wal.log
        if (lower.endsWith('wal.log') && entity.lengthSync() == 0) {
          continue;
        }
        final relPath = _normalizeSlash(
          entity.path.substring(srcDir.path.length),
        ).replaceFirst(RegExp(r'^/+'), '');
        final targetFile = _resolveContainedFile(stagingDir.path, relPath);

        if (!targetFile.parent.existsSync()) {
          targetFile.parent.createSync(recursive: true);
        }

        final bytes = entity.readAsBytesSync();
        targetFile.writeAsBytesSync(bytes, flush: true);

        final checksum = Crc32.compute(bytes);
        checksums[relPath] = checksum;

        copiedFiles++;
        totalBytes += bytes.length;
      }

      final manifest = {
        'formatVersion': 2,
        'source': dbDirectory,
        'files_copied': copiedFiles,
        'total_bytes': totalBytes,
        'checksums': checksums,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      };
      File('${stagingDir.path}/backup_manifest.json').writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(manifest),
        flush: true,
      );

      // Crash-safe swap: move old dir aside, promote staging, then delete old dir.
      final destDir = Directory(backupDirectory);
      final oldDir = Directory('$backupDirectory.old');
      if (oldDir.existsSync()) {
        oldDir.deleteSync(recursive: true);
      }
      bool movedOld = false;
      try {
        if (destDir.existsSync()) {
          destDir.renameSync(oldDir.path);
          movedOld = true;
        }
        stagingDir.renameSync(backupDirectory);
      } catch (_) {
        if (movedOld && !destDir.existsSync() && oldDir.existsSync()) {
          try {
            oldDir.renameSync(backupDirectory);
          } catch (_) {}
        }
        rethrow;
      }
      if (movedOld && oldDir.existsSync()) {
        try {
          oldDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    } catch (_) {
      try {
        if (stagingDir.existsSync()) stagingDir.deleteSync(recursive: true);
      } catch (_) {}
      rethrow;
    }

    return {
      'status': 'success',
      'source': dbDirectory,
      'destination': backupDirectory,
      'files_copied': copiedFiles,
      'total_bytes': totalBytes,
      'checksums': checksums,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    };
  }

  /// Verifies all file CRC32 checksums recorded in `backup_manifest.json`
  /// and enforces strict path containment inside [backupDirectory].
  static bool verifyBackup(String backupDirectory) {
    final manifestFile = File('$backupDirectory/backup_manifest.json');
    if (!manifestFile.existsSync()) return false;
    final manifest =
        jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
    final checksums =
        Map<String, dynamic>.from(manifest['checksums'] as Map? ?? const {});
    for (final entry in checksums.entries) {
      final File f;
      try {
        f = _resolveContainedFile(backupDirectory, entry.key);
      } on FormatException {
        return false;
      }
      if (!f.existsSync()) return false;
      final actual = Crc32.compute(f.readAsBytesSync());
      if (actual != (entry.value as num).toInt()) return false;
    }
    return true;
  }

  /// Restores a database from a backup directory and verifies checksums.
  /// Throws if `backup_manifest.json` is absent and [expectedChecksums] is null,
  /// unless [allowUnverified] is explicitly set to `true`.
  static Map<String, dynamic> restoreBackup({
    required String backupDirectory,
    required String targetDbDirectory,
    Map<String, int>? expectedChecksums,
    bool allowUnverified = false,
  }) {
    final srcDir = Directory(backupDirectory);
    if (!srcDir.existsSync()) {
      throw Exception('Backup directory $backupDirectory does not exist');
    }

    Map<String, int>? effectiveChecksums = expectedChecksums;
    if (effectiveChecksums == null) {
      final manifestFile = File('$backupDirectory/backup_manifest.json');
      if (manifestFile.existsSync()) {
        final manifest =
            jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
        final raw = manifest['checksums'] as Map?;
        if (raw != null) {
          effectiveChecksums =
              raw.map((k, v) => MapEntry(_normalizeSlash(k.toString()).replaceFirst(RegExp(r'^/+'), ''), (v as num).toInt()));
        }
      } else if (!allowUnverified) {
        throw const FormatException(
          'Missing backup_manifest.json (pass expectedChecksums or allowUnverified: true).',
        );
      }
    } else {
      effectiveChecksums = effectiveChecksums.map(
        (k, v) => MapEntry(_normalizeSlash(k).replaceFirst(RegExp(r'^/+'), ''), v),
      );
    }

    final destDir = Directory(targetDbDirectory);
    if (!destDir.existsSync()) {
      destDir.createSync(recursive: true);
    }

    int restoredFiles = 0;
    int verifiedFiles = 0;

    final entities = srcDir.listSync(recursive: true);
    for (final entity in entities) {
      if (entity is! File) continue;
      final relPath = _normalizeSlash(
        entity.path.substring(srcDir.path.length),
      ).replaceFirst(RegExp(r'^/+'), '');
      if (relPath == 'backup_manifest.json') continue;
      final targetFile = _resolveContainedFile(destDir.path, relPath);

      if (!targetFile.parent.existsSync()) {
        targetFile.parent.createSync(recursive: true);
      }

      final bytes = entity.readAsBytesSync();
      final checksum = Crc32.compute(bytes);

      if (effectiveChecksums != null &&
          effectiveChecksums.containsKey(relPath)) {
        if (effectiveChecksums[relPath] != checksum) {
          throw Exception(
            'Corrupted backup file detected: $relPath (checksum mismatch)',
          );
        }
        verifiedFiles++;
      }

      targetFile.writeAsBytesSync(bytes, flush: true);
      restoredFiles++;
    }

    return {
      'status': 'success',
      'files_restored': restoredFiles,
      'files_verified': verifiedFiles,
      'target': targetDbDirectory,
    };
  }
}
