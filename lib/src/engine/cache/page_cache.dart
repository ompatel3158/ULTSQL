import 'crc32.dart';
import 'package:crypto/crypto.dart';
import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';
import 'dart:async';
import 'page.dart';
import '../storage/catalog.dart';
import 'aes_crypt.dart';
import 'crypto_security.dart';
import 'engine_config.dart';

export 'crypto_security.dart';

final Uint8List _sharedFlushBuffer = Uint8List(256 * 4096);
Uint8List _sharedWalCommitBuffer = Uint8List(256 * 4200);
ByteData _sharedWalCommitBd = ByteData.sublistView(_sharedWalCommitBuffer);

class PageKey {
  String filePath;
  int pageId;

  PageKey(this.filePath, this.pageId);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PageKey &&
          filePath == other.filePath &&
          pageId == other.pageId;

  @override
  int get hashCode => filePath.hashCode ^ (pageId * 397);

  @override
  String toString() => 'PageKey($filePath, $pageId)';
}

class Pager {
  final String filePath;
  RandomAccessFile? _file;
  RandomAccessFile? _authFile;
  RandomAccessFile? _ivFile;
  final int pageSize;
  int _virtualPageCount = -1;
  Uint8List? encryptionKey;
  Uint8List? authKey;
  Uint8List? _fileEncKey;
  Uint8List? _fileAuthKey;
  Uint8List? _lastMasterEncRef;
  AesCtr? _fileAesCtr;
  Hmac? _fileHmac;
  late final String _fileDomain;
  AuthEnvelopeMode authEnvelopeMode = AuthEnvelopeMode.inPage;
  late final bool _isMemoryMode;
  bool get isMemoryMode => _isMemoryMode;
  final Map<int, Uint8List> _memoryPages = {};
  final Map<int, Uint8List> _memoryAuthTags = {};
  final Map<int, Uint8List> _memoryIvs = {};
  final Map<int, Page> cachedPages = {};
  final List<Page?> pageTable = List<Page?>.filled(1024, null, growable: true);
  Page? lastPage;

  @pragma('vm:prefer-inline')
  Page? getCachedPage(int pageId) {
    return (pageId >= 0 && pageId < pageTable.length) ? pageTable[pageId] : null;
  }

  void setCachedPage(int pageId, Page? page) {
    if (page == null) {
      cachedPages.remove(pageId);
      if (lastPage?.pageId == pageId) {
        lastPage = null;
      }
      if (pageId >= 0 && pageId < pageTable.length) {
        pageTable[pageId] = null;
      }
    } else {
      cachedPages[pageId] = page;
      if (pageId >= pageTable.length) {
        int newLen = pageTable.length * 2;
        while (newLen <= pageId) newLen *= 2;
        final oldLen = pageTable.length;
        pageTable.length = newLen;
        pageTable.fillRange(oldLen, newLen, null);
      }
      pageTable[pageId] = page;
    }
  }

  void clearCachedPages() {
    cachedPages.clear();
    pageTable.fillRange(0, pageTable.length, null);
    lastPage = null;
  }

  bool get hasOpenFile => _file != null || _authFile != null || _ivFile != null;

  Pager(this.filePath, {this.pageSize = 4096}) {
    _isMemoryMode = filePath.startsWith(':memory:') || identical(0, 0.0);
    final segments = filePath.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty);
    _fileDomain = (segments.isEmpty ? filePath : segments.last).toLowerCase();
  }

  void setKeys(Uint8List encKey, Uint8List macKey, AuthEnvelopeMode mode) {
    authEnvelopeMode = mode;
    encryptionKey = encKey;
    authKey = macKey;
    if (!identical(_lastMasterEncRef, encKey) || _fileAesCtr == null) {
      wipeKeys(clearMasterRefs: false);
      _lastMasterEncRef = encKey;
      _fileEncKey = CryptoSecurity.deriveSubkey(encKey, 'page_enc:$_fileDomain');
      _fileAuthKey = CryptoSecurity.deriveSubkey(macKey, 'page_auth:$_fileDomain');
      _fileAesCtr = AesCtr(_fileEncKey!);
      _fileHmac = Hmac(sha256, _fileAuthKey!);
      _recoverPendingPageJournalSync();
    }
  }

  static const List<int> _pgjMagic = [
    0x55, 0x4c, 0x54, 0x50, 0x47, 0x4a, 0x31, 0x00, // "ULTPGJ1\0"
  ];

  void _writeEncryptedBatchCrashSafeSync(
    int startPageId,
    Uint8List encryptedBuffer,
    List<Uint8List> ivs,
    List<Uint8List>? companionTags,
  ) {
    final pageCount = ivs.length;
    final hasCompanion = companionTags != null;
    final entrySize = 16 + pageSize + (hasCompanion ? 32 : 0);
    final jFile = File(_sidecarPath('.pgj'));
    try {
      final header = ByteData(16)
        ..setUint32(8, startPageId, Endian.big)
        ..setUint32(12, pageCount, Endian.big);
      final hBytes = header.buffer.asUint8List();
      hBytes.setRange(0, 8, _pgjMagic);
      final payload = Uint8List(16 + pageCount * entrySize);
      payload.setRange(0, 16, hBytes);
      int pos = 16;
      for (int i = 0; i < pageCount; i++) {
        payload.setRange(pos, pos + 16, ivs[i]);
        pos += 16;
        payload.setRange(
          pos,
          pos + pageSize,
          encryptedBuffer,
          i * pageSize,
        );
        pos += pageSize;
        if (hasCompanion) {
          payload.setRange(pos, pos + 32, companionTags[i]);
          pos += 32;
        }
      }
      final raf = jFile.openSync(mode: FileMode.write);
      try {
        raf.writeFromSync(payload);
        raf.flushSync();
      } finally {
        raf.closeSync();
      }
    } catch (_) {}

    if (hasCompanion) {
      _ensureAuthFileOpenSync();
      if (_authFile != null) {
        _authFile!.setPositionSync(startPageId * 32);
        for (int i = 0; i < pageCount; i++) {
          _authFile!.writeFromSync(companionTags[i]);
        }
        _authFile!.flushSync();
      }
    }
    _ensureIvFileOpenSync();
    if (_ivFile != null) {
      _ivFile!.setPositionSync(startPageId * 16);
      for (int i = 0; i < pageCount; i++) {
        _ivFile!.writeFromSync(ivs[i]);
      }
      _ivFile!.flushSync();
    }
    _file!.setPositionSync(startPageId * pageSize);
    _file!.writeFromSync(encryptedBuffer);
    _file!.flushSync();

    try {
      if (jFile.existsSync()) jFile.deleteSync();
    } catch (_) {}
  }

  void _recoverPendingPageJournalSync() {
    if (_isMemoryMode) return;
    final jFile = File(_sidecarPath('.pgj'));
    if (!jFile.existsSync()) return;
    try {
      final bytes = jFile.readAsBytesSync();
      if (bytes.length < 16) {
        jFile.deleteSync();
        return;
      }
      for (int i = 0; i < 8; i++) {
        if (bytes[i] != _pgjMagic[i]) {
          jFile.deleteSync();
          return;
        }
      }
      final bd = ByteData.sublistView(bytes);
      final startPageId = bd.getUint32(8, Endian.big);
      final pageCount = bd.getUint32(12, Endian.big);
      final hasCompanion = authEnvelopeMode == AuthEnvelopeMode.companion && authKey != null;
      final entrySize = 16 + pageSize + (hasCompanion ? 32 : 0);
      if (pageCount == 0 || bytes.length != 16 + pageCount * entrySize) {
        // Torn journal written before touching .iv/.db — discard safely.
        jFile.deleteSync();
        return;
      }
      _ensureOpenSync();
      _ensureIvFileOpenSync();
      if (hasCompanion) _ensureAuthFileOpenSync();
      int pos = 16;
      for (int i = 0; i < pageCount; i++) {
        final curPageId = startPageId + i;
        final iv = Uint8List.sublistView(bytes, pos, pos + 16);
        pos += 16;
        final pageBytes = Uint8List.sublistView(bytes, pos, pos + pageSize);
        pos += pageSize;
        if (hasCompanion && _authFile != null) {
          final tag = Uint8List.sublistView(bytes, pos, pos + 32);
          pos += 32;
          _authFile!.setPositionSync(curPageId * 32);
          _authFile!.writeFromSync(tag);
        } else if (hasCompanion) {
          pos += 32;
        }
        if (_ivFile != null) {
          _ivFile!.setPositionSync(curPageId * 16);
          _ivFile!.writeFromSync(iv);
        }
        if (_file != null) {
          _file!.setPositionSync(curPageId * pageSize);
          _file!.writeFromSync(pageBytes);
        }
      }
      _authFile?.flushSync();
      _ivFile?.flushSync();
      _file?.flushSync();
      jFile.deleteSync();
    } catch (_) {}
  }

  void _ensureKeysDerived() {
    if (encryptionKey == null) return;
    if (_fileAesCtr == null || !identical(_lastMasterEncRef, encryptionKey)) {
      final macMaster = authKey ?? encryptionKey!;
      setKeys(encryptionKey!, macMaster, authEnvelopeMode);
    }
  }

  void wipeKeys({bool clearMasterRefs = true}) {
    _fileAesCtr?.wipe();
    _fileAesCtr = null;
    _fileHmac = null;
    if (_fileEncKey != null) {
      CryptoSecurity.wipe(_fileEncKey!);
      _fileEncKey = null;
    }
    if (_fileAuthKey != null) {
      CryptoSecurity.wipe(_fileAuthKey!);
      _fileAuthKey = null;
    }
    _lastMasterEncRef = null;
    if (clearMasterRefs) {
      encryptionKey = null;
      authKey = null;
    }
  }

  String _sidecarPath(String ext) => filePath.endsWith('.db')
      ? '${filePath.substring(0, filePath.length - 3)}$ext'
      : '$filePath$ext';

  void _ensureAuthFileOpenSync() {
    if (_isMemoryMode || _authFile != null) return;
    try {
      final file = File(_sidecarPath('.auth'));
      if (!file.existsSync()) {
        file.createSync(recursive: true);
      }
      _authFile = file.openSync(mode: FileMode.append);
    } catch (_) {
      _authFile = null;
    }
  }

  void _ensureIvFileOpenSync() {
    if (_isMemoryMode || _ivFile != null) return;
    try {
      final file = File(_sidecarPath('.iv'));
      if (!file.existsSync()) {
        file.createSync(recursive: true);
      }
      _ivFile = file.openSync(mode: FileMode.append);
    } catch (_) {
      _ivFile = null;
    }
  }

  void _writeIvSync(int pageId, Uint8List iv) {
    if (_isMemoryMode) {
      _memoryIvs[pageId] = Uint8List.fromList(iv);
      return;
    }
    _ensureIvFileOpenSync();
    if (_ivFile != null) {
      _ivFile!.setPositionSync(pageId * 16);
      _ivFile!.writeFromSync(iv);
    }
  }

  Uint8List? _readIvSync(int pageId) {
    if (_isMemoryMode) {
      return _memoryIvs[pageId];
    }
    _ensureIvFileOpenSync();
    if (_ivFile != null && _ivFile!.lengthSync() >= (pageId + 1) * 16) {
      _ivFile!.setPositionSync(pageId * 16);
      final iv = Uint8List(16);
      final n = _ivFile!.readIntoSync(iv);
      if (n == 16) return iv;
    }
    return null;
  }

  void openSync() {
    if (_isMemoryMode || _file != null) return;
    try {
      final file = File(filePath);
      if (!file.existsSync()) {
        file.createSync(recursive: true);
      }
      _file = file.openSync(mode: FileMode.append);
    } catch (_) {
      _file = null;
    }
  }

  void _ensureOpenSync() {
    if (_isMemoryMode) return;
    if (_file == null) {
      try {
        final file = File(filePath);
        if (!file.existsSync()) {
          file.createSync(recursive: true);
        }
        _file = file.openSync(mode: FileMode.append);
      } catch (_) {
        _file = null;
      }
    }
  }

  int getPageCountSync() {
    if (_virtualPageCount != -1) return _virtualPageCount;
    if (_isMemoryMode) {
      _virtualPageCount = _memoryPages.isEmpty
          ? 0
          : (_memoryPages.keys.reduce((a, b) => a > b ? a : b) + 1);
      return _virtualPageCount;
    }
    if (_file == null) {
      final file = File(filePath);
      if (!file.existsSync()) {
        _virtualPageCount = 0;
        return 0;
      }
      try {
        _file = file.openSync(mode: FileMode.append);
      } catch (_) {
        _file = null;
      }
    }
    if (_file == null) return 0;
    final len = _file!.lengthSync();
    _virtualPageCount = len ~/ pageSize;
    return _virtualPageCount;
  }

  void readPageSync(int pageId, Uint8List buffer) {
    if (_isMemoryMode) {
      final page = _memoryPages[pageId];
      if (page != null) {
        buffer.setAll(0, page);
      } else {
        buffer.fillRange(0, buffer.length, 0);
      }
      if (encryptionKey != null) {
        bool isBlank = true;
        for (int i = 0; i < buffer.length; i++) {
          if (buffer[i] != 0) {
            isBlank = false;
            break;
          }
        }
        if (!isBlank) {
        if (authEnvelopeMode == AuthEnvelopeMode.inPage) {
          _ensureKeysDerived();
          final iv = _readIvSync(pageId);
          final payload =
              Uint8List.view(buffer.buffer, buffer.offsetInBytes, 4064);
          if (iv == null) {
            throw DatabaseIntegrityException(
              "Missing page IV sidecar entry",
              pageId: pageId,
              filePath: filePath,
            );
          }
          if (authKey != null) {
            final tag = Uint8List.sublistView(buffer, 4064, 4096);
            if (!CryptoSecurity.verifyPageHmacWithIv(
                _fileAuthKey!, pageId, iv, payload, tag, _fileHmac)) {
              throw DatabaseIntegrityException(
                "Cryptographic verification failed: page data has been tampered with or corrupted",
                pageId: pageId,
                filePath: filePath,
              );
            }
          }
          _fileAesCtr!.cryptWithIv(iv, payload);
          buffer.fillRange(4064, 4096, 0);
        } else {
          _ensureKeysDerived();
          final iv = _readIvSync(pageId);
          if (iv == null) {
            throw DatabaseIntegrityException(
              "Missing page IV sidecar entry",
              pageId: pageId,
              filePath: filePath,
            );
          }
          if (authKey != null) {
            final tag = _memoryAuthTags[pageId];
            if (tag == null ||
                !CryptoSecurity.verifyPageHmacWithIv(
                    _fileAuthKey!, pageId, iv, buffer, tag)) {
              throw DatabaseIntegrityException(
                "Cryptographic verification failed: page data has been tampered with or corrupted",
                pageId: pageId,
                filePath: filePath,
              );
            }
          }
          _fileAesCtr!.cryptWithIv(iv, buffer);
        }
        }
      }
      return;
    }
    if (pageId >= getPageCountSync()) {
      _virtualPageCount = pageId + 1;
      buffer.fillRange(0, buffer.length, 0);
      return;
    }
    _ensureOpenSync();
    if (_file == null) {
      buffer.fillRange(0, buffer.length, 0);
      return;
    }
    final offset = pageId * pageSize;
    _file!.setPositionSync(offset);
    _file!.readIntoSync(buffer);

    // Decrypt and verify in-place
    if (encryptionKey != null) {
      bool isBlank = true;
      for (int i = 0; i < buffer.length; i++) {
        if (buffer[i] != 0) {
          isBlank = false;
          break;
        }
      }
      if (!isBlank) {
        _ensureKeysDerived();
        final iv = _readIvSync(pageId);
        if (iv == null) {
          throw DatabaseIntegrityException(
            "Cryptographic verification failed: missing page IV sidecar",
            pageId: pageId,
            filePath: filePath,
          );
        }
        if (authEnvelopeMode == AuthEnvelopeMode.inPage) {
          final payload =
              Uint8List.view(buffer.buffer, buffer.offsetInBytes, 4064);
          if (authKey != null) {
            final tag = Uint8List.sublistView(buffer, 4064, 4096);
            if (!CryptoSecurity.verifyPageHmacWithIv(
                _fileAuthKey!, pageId, iv, payload, tag, _fileHmac)) {
              throw DatabaseIntegrityException(
                "Cryptographic verification failed: disk data has been tampered with or corrupted",
                pageId: pageId,
                filePath: filePath,
              );
            }
          }
          _fileAesCtr!.cryptWithIv(iv, payload);
          buffer.fillRange(4064, 4096, 0);
        } else {
          if (authKey != null) {
            _ensureAuthFileOpenSync();
            if (_authFile == null ||
                _authFile!.lengthSync() < (pageId + 1) * 32) {
              throw DatabaseIntegrityException(
                "Cryptographic verification failed: missing companion auth tag",
                pageId: pageId,
                filePath: filePath,
              );
            }
            _authFile!.setPositionSync(pageId * 32);
            final tag = Uint8List(32);
            _authFile!.readIntoSync(tag);
            if (!CryptoSecurity.verifyPageHmacWithIv(
                _fileAuthKey!, pageId, iv, buffer, tag)) {
              throw DatabaseIntegrityException(
                "Cryptographic verification failed: disk data has been tampered with or corrupted",
                pageId: pageId,
                filePath: filePath,
              );
            }
          }
          _fileAesCtr!.cryptWithIv(iv, buffer);
        }
      }
    }
  }

  void writePageSync(int pageId, Uint8List buffer) {
    if (pageId >= _virtualPageCount) {
      _virtualPageCount = pageId + 1;
    }
    if (_isMemoryMode) {
      if (encryptionKey != null) {
        _ensureKeysDerived();
        final iv = CryptoSecurity.generateIv(16);
        final encryptedBuffer = Uint8List.fromList(buffer);
        if (authEnvelopeMode == AuthEnvelopeMode.inPage) {
          final payload = Uint8List.view(
              encryptedBuffer.buffer, encryptedBuffer.offsetInBytes, 4064);
          _fileAesCtr!.cryptWithIv(iv, payload);
          if (authKey != null) {
            final tag = CryptoSecurity.computePageHmacWithIv(
                _fileAuthKey!, pageId, iv, payload);
            encryptedBuffer.setRange(4064, 4096, tag);
          }
        } else {
          _fileAesCtr!.cryptWithIv(iv, encryptedBuffer);
          if (authKey != null) {
            final tag = CryptoSecurity.computePageHmacWithIv(
                _fileAuthKey!, pageId, iv, encryptedBuffer);
            _memoryAuthTags[pageId] = tag;
          }
        }
        _writeIvSync(pageId, iv);
        _memoryPages[pageId] = encryptedBuffer;
      } else {
        _memoryPages[pageId] = Uint8List.fromList(buffer);
      }
      return;
    }
    _ensureOpenSync();
    if (_file == null) return;
    final offset = pageId * pageSize;
    _file!.setPositionSync(offset);

    // Encrypt a copy of buffer so cache remains clear text
    if (encryptionKey != null) {
      _ensureKeysDerived();
      final iv = CryptoSecurity.generateIv(16);
      final encryptedBuffer = Uint8List.fromList(buffer);
      List<Uint8List>? companionTags;
      if (authEnvelopeMode == AuthEnvelopeMode.inPage) {
        final payload = Uint8List.view(
            encryptedBuffer.buffer, encryptedBuffer.offsetInBytes, 4064);
        _fileAesCtr!.cryptWithIv(iv, payload);
        if (authKey != null) {
          final tag = CryptoSecurity.computePageHmacWithIv(
              _fileAuthKey!, pageId, iv, payload, _fileHmac);
          encryptedBuffer.setRange(4064, 4096, tag);
        }
      } else {
        _fileAesCtr!.cryptWithIv(iv, encryptedBuffer);
        if (authKey != null) {
          companionTags = [
            CryptoSecurity.computePageHmacWithIv(
                _fileAuthKey!, pageId, iv, encryptedBuffer, _fileHmac),
          ];
        }
      }
      _writeEncryptedBatchCrashSafeSync(
        pageId,
        encryptedBuffer,
        [iv],
        companionTags,
      );
    } else {
      _file!.writeFromSync(buffer);
    }
  }

  /// Reads up to [maxPages] contiguous unencrypted disk pages starting at
  /// [startPageId] into [buffer] in a single seek+read syscall.
  /// Returns the number of full pages read, or 0 for encrypted/memory pagers.
  int readPagesContiguousSync(int startPageId, int maxPages, Uint8List buffer) {
    if (_isMemoryMode || encryptionKey != null || maxPages <= 0) return 0;
    final totalPages = getPageCountSync();
    if (startPageId >= totalPages) return 0;
    final avail = totalPages - startPageId;
    final toRead = maxPages < avail ? maxPages : avail;
    final byteCount = toRead * pageSize;
    if (byteCount > buffer.length) return 0;
    _ensureOpenSync();
    if (_file == null) return 0;
    _file!.setPositionSync(startPageId * pageSize);
    final bytesRead = _file!.readIntoSync(buffer, 0, byteCount);
    return bytesRead ~/ pageSize;
  }

  void writePagesContiguousSync(int startPageId, Uint8List combinedBuffer) {
    final pageCount = combinedBuffer.length ~/ pageSize;
    final endPageId = startPageId + pageCount;
    if (endPageId >= _virtualPageCount) {
      _virtualPageCount = endPageId;
    }
    if (_isMemoryMode) {
      for (int i = 0; i < pageCount; i++) {
        final pageData = combinedBuffer.sublist(
          i * pageSize,
          (i + 1) * pageSize,
        );
        writePageSync(startPageId + i, pageData);
      }
      return;
    }
    _ensureOpenSync();
    if (_file == null) return;
    final offset = startPageId * pageSize;
    _file!.setPositionSync(offset);

    if (encryptionKey != null) {
      _ensureKeysDerived();
      final encryptedBuffer = Uint8List.fromList(combinedBuffer);
      final ivs = <Uint8List>[];
      final companionTags =
          (authEnvelopeMode == AuthEnvelopeMode.companion && authKey != null)
              ? <Uint8List>[]
              : null;
      for (int i = 0; i < pageCount; i++) {
        final curPageId = startPageId + i;
        final iv = CryptoSecurity.generateIv(16);
        ivs.add(iv);
        if (authEnvelopeMode == AuthEnvelopeMode.inPage) {
          final payload = Uint8List.view(
            encryptedBuffer.buffer,
            encryptedBuffer.offsetInBytes + i * pageSize,
            4064,
          );
          _fileAesCtr!.cryptWithIv(iv, payload);
          if (authKey != null) {
            final tag = CryptoSecurity.computePageHmacWithIv(
                _fileAuthKey!, curPageId, iv, payload, _fileHmac);
            encryptedBuffer.setRange(
              i * pageSize + 4064,
              (i + 1) * pageSize,
              tag,
            );
          }
        } else {
          final pageView = Uint8List.view(
            encryptedBuffer.buffer,
            encryptedBuffer.offsetInBytes + i * pageSize,
            pageSize,
          );
          _fileAesCtr!.cryptWithIv(iv, pageView);
          if (companionTags != null) {
            companionTags.add(
              CryptoSecurity.computePageHmacWithIv(
                  _fileAuthKey!, curPageId, iv, pageView, _fileHmac),
            );
          }
        }
      }
      _writeEncryptedBatchCrashSafeSync(
        startPageId,
        encryptedBuffer,
        ivs,
        companionTags,
      );
    } else {
      _file!.writeFromSync(combinedBuffer);
    }
  }

  void flushSync() {
    if (_isMemoryMode) return;
    _file?.flushSync();
    _authFile?.flushSync();
    _ivFile?.flushSync();
  }

  void closeSync({bool flush = true}) {
    clearCachedPages();
    if (_isMemoryMode) {
      _memoryPages.clear();
      _memoryAuthTags.clear();
      _memoryIvs.clear();
      _virtualPageCount = -1;
      return;
    }
    if (_file != null) {
      try {
        if (flush) {
          _file!.flushSync();
        }
        _file!.closeSync();
      } catch (_) {}
      _file = null;
    }
    if (_authFile != null) {
      try {
        if (flush) {
          _authFile!.flushSync();
        }
        _authFile!.closeSync();
      } catch (_) {}
      _authFile = null;
    }
    if (_ivFile != null) {
      try {
        if (flush) {
          _ivFile!.flushSync();
        }
        _ivFile!.closeSync();
      } catch (_) {}
      _ivFile = null;
    }
    _virtualPageCount = -1;
  }

  void truncateToPagesSync(int pageCount) {
    _virtualPageCount = pageCount;
    if (lastPage != null && lastPage!.pageId >= pageCount) {
      lastPage = null;
    }
    if (_isMemoryMode) {
      _memoryPages.removeWhere((k, _) => k >= pageCount);
      return;
    }
    _ensureOpenSync();
    if (_file == null) return;
    final length = pageCount * pageSize;
    _file!.truncateSync(length);
  }

  void updatePageCountAfterBulkBuildSync(int pageCount) {
    if (lastPage != null && lastPage!.pageId >= pageCount) {
      lastPage = null;
    }
    if (_isMemoryMode) {
      _memoryPages.removeWhere((k, _) => k >= pageCount);
      _virtualPageCount = pageCount;
      return;
    }
    if (_file != null && _virtualPageCount > pageCount) {
      _file!.truncateSync(pageCount * pageSize);
    }
    _virtualPageCount = pageCount;
  }
}

class PageUndoInfo {
  final Uint8List originalData;
  PageUndoInfo(Uint8List data) : originalData = Uint8List.fromList(data);
}

class SavepointState {
  final String name;
  final Map<String, dynamic> catalogBackup;
  final Map<String, int> pageCounts;
  final Map<PageKey, Uint8List> pageData;

  SavepointState({
    required this.name,
    required this.catalogBackup,
    required this.pageCounts,
    required this.pageData,
  });
}

class TransactionState {
  final Map<String, int> originalPageCounts = {};
  final Map<PageKey, PageUndoInfo> originalPages = {};
  final Set<PageKey> modifiedPages = {};
  final Set<PageKey> loggedPages = {};
  Map<String, dynamic>? catalogBackup;
  final Map<String, SavepointState> savepoints = {};
  bool startLogged = false;
}

class SessionTxContext {
  MvccTransaction? currentMvccTx;
  TransactionState? txState;
  RandomAccessFile? walFile;
}

class PageCache {
  final int maxCapacity;
  final int pageSize;
  final String? dbDirectory;
  final Map<PageKey, Page> _cache = {};
  final Set<PageKey> _dirtyPages = <PageKey>{};
  Uint8List? encryptionKey;
  Uint8List? authKey;
  AuthEnvelopeMode authEnvelopeMode = AuthEnvelopeMode.inPage;

  int get maxPagePayloadSize =>
      (encryptionKey != null && authEnvelopeMode == AuthEnvelopeMode.inPage)
          ? (pageSize - 32)
          : pageSize;

  Uint8List? _walEncKey;
  AesCtr? _walAesCtr;

  void setCryptoKeys(
    Uint8List encKey,
    Uint8List macKey, {
    AuthEnvelopeMode mode = AuthEnvelopeMode.inPage,
  }) {
    encryptionKey = encKey;
    authKey = macKey;
    authEnvelopeMode = mode;
    _walAesCtr?.wipe();
    if (_walEncKey != null) CryptoSecurity.wipe(_walEncKey!);
    _walEncKey = CryptoSecurity.deriveSubkey(encKey, 'wal_enc');
    _walAesCtr = AesCtr(_walEncKey!);
    for (final pager in _pagers.values) {
      pager.setKeys(encKey, macKey, mode);
    }
  }

  void wipeCryptoKeys() {
    _walAesCtr?.wipe();
    _walAesCtr = null;
    if (_walEncKey != null) {
      CryptoSecurity.wipe(_walEncKey!);
      _walEncKey = null;
    }
    if (encryptionKey != null) {
      CryptoSecurity.wipe(encryptionKey!);
      encryptionKey = null;
    }
    if (authKey != null) {
      CryptoSecurity.wipe(authKey!);
      authKey = null;
    }
    for (final pager in _pagers.values) {
      pager.wipeKeys();
    }
  }

  // Track active pagers to write pages back on eviction/flush
  final Map<String, Pager> _pagers = {};
  final Map<String, Uint8List> _encodedPathsCache = {};

  int _timeCounter = 0;

  bool _isClosed = false;
  bool get isClosed => _isClosed;

  final List<SessionTxContext> _allContexts = [];
  final SessionTxContext _globalContext = SessionTxContext();

  // Cached active transaction state to bypass Zone lookups in hot paths
  TransactionState? _directTxState;

  SessionTxContext createSessionContext() {
    final ctx = SessionTxContext();
    _allContexts.add(ctx);
    return ctx;
  }

  void removeSessionContext(SessionTxContext ctx) {
    _allContexts.remove(ctx);
    try {
      ctx.walFile?.closeSync();
    } catch (_) {}
    ctx.walFile = null;
    if (identical(activeDirectContext, ctx)) {
      activeDirectContext = null;
    }
  }

  SessionTxContext? activeDirectContext;

  SessionTxContext get activeContext {
    final ctx = Zone.current[#sessionTxContext] as SessionTxContext?;
    return ctx ?? activeDirectContext ?? _globalContext;
  }

  TransactionState? get _txState {
    if (_directTxState != null) return _directTxState;
    final zoneCtx = Zone.current[#sessionTxContext] as SessionTxContext?;
    if (zoneCtx != null) return zoneCtx.txState;
    if (activeDirectContext != null && activeDirectContext!.txState != null) {
      return activeDirectContext!.txState;
    }
    for (final ctx in _allContexts) {
      if (ctx.txState != null) return ctx.txState;
    }
    return _globalContext.txState;
  }

  set _txState(TransactionState? val) {
    _directTxState = val;
    final zoneCtx = Zone.current[#sessionTxContext] as SessionTxContext?;
    if (zoneCtx != null) {
      zoneCtx.txState = val;
    } else if (activeDirectContext != null) {
      activeDirectContext!.txState = val;
    } else {
      for (final ctx in _allContexts) {
        if (ctx.txState != null) {
          ctx.txState = val;
          return;
        }
      }
      _globalContext.txState = val;
    }
  }

  RandomAccessFile? get _walFile {
    final zoneCtx = Zone.current[#sessionTxContext] as SessionTxContext?;
    if (zoneCtx != null) return zoneCtx.walFile;
    if (activeDirectContext != null && activeDirectContext!.walFile != null) {
      return activeDirectContext!.walFile;
    }
    for (final ctx in _allContexts) {
      if (ctx.walFile != null) return ctx.walFile;
    }
    return _globalContext.walFile;
  }

  set _walFile(RandomAccessFile? val) {
    final zoneCtx = Zone.current[#sessionTxContext] as SessionTxContext?;
    if (zoneCtx != null) {
      zoneCtx.walFile = val;
    } else if (activeDirectContext != null) {
      activeDirectContext!.walFile = val;
    } else {
      for (final ctx in _allContexts) {
        if (ctx.walFile != null) {
          ctx.walFile = val;
          return;
        }
      }
      _globalContext.walFile = val;
    }
  }

  MvccTransaction? get currentMvccTx {
    final zoneCtx = Zone.current[#sessionTxContext] as SessionTxContext?;
    if (zoneCtx != null) return zoneCtx.currentMvccTx;
    if (activeDirectContext != null) return activeDirectContext!.currentMvccTx;
    return _globalContext.currentMvccTx;
  }

  set currentMvccTx(MvccTransaction? val) {
    final zoneCtx = Zone.current[#sessionTxContext] as SessionTxContext?;
    if (zoneCtx != null) {
      zoneCtx.currentMvccTx = val;
    } else if (activeDirectContext != null) {
      activeDirectContext!.currentMvccTx = val;
    } else {
      _globalContext.currentMvccTx = val;
    }
  }

  final MvccTransactionManager mvccTxManager = MvccTransactionManager();

  bool get isTransactionActive => _txState != null;
  int rollbackGeneration = 0;

  bool useWal;
  late EngineConfig config;
  PageCache({
    this.maxCapacity = 4000,
    this.pageSize = 4096,
    this.dbDirectory,
    this.useWal = true,
  }) {
    config = EngineConfig.defaultConfig();
  }

  void _cryptPageData(int pageId, Uint8List data) {
    if (encryptionKey == null) return;
    if (_walAesCtr == null) {
      _walEncKey = CryptoSecurity.deriveSubkey(encryptionKey!, 'wal_enc');
      _walAesCtr = AesCtr(_walEncKey!);
    }
    _walAesCtr!.cryptPage(pageId, data);
  }

  void _cryptPageDataWithIv(Uint8List iv, Uint8List data) {
    if (encryptionKey == null) return;
    if (_walAesCtr == null) {
      _walEncKey = CryptoSecurity.deriveSubkey(encryptionKey!, 'wal_enc');
      _walAesCtr = AesCtr(_walEncKey!);
    }
    _walAesCtr!.cryptWithIv(iv, data);
  }

  void _appendEncryptedWalRecordSync(
    int type, {
    required String filePath,
    required int pageId,
    Uint8List? ivBefore,
    Uint8List? before,
    required Uint8List ivAfter,
    required Uint8List after,
  }) {
    _ensureWalOpenSync();
    if (_walFile == null) return;
    final builder = BytesBuilder();
    builder.addByte(type);
    final pathBytes = _encodedPathsCache.putIfAbsent(
      filePath,
      () => Uint8List.fromList(utf8.encode(filePath)),
    );
    final header = ByteData(8)
      ..setUint32(0, pathBytes.length, Endian.big)
      ..setUint32(4, pageId, Endian.big);
    builder.add(header.buffer.asUint8List());
    builder.add(pathBytes);
    if (type == 6) {
      builder.add(ivBefore!);
      builder.add(before!);
    }
    builder.add(ivAfter);
    builder.add(after);
    final crcInput = BytesBuilder(copy: false);
    if (type == 6) crcInput.add(ivBefore!);
    crcInput.add(ivAfter);
    crcInput.add(after);
    final crc = Crc32.compute(crcInput.takeBytes());
    final crcBytes = ByteData(4)..setUint32(0, crc, Endian.big);
    builder.add(crcBytes.buffer.asUint8List());
    final walBytes = builder.takeBytes();
    _walFile!.writeFromSync(walBytes);
    _walBytesSinceCheckpoint += walBytes.length;
  }

  int _walBytesSinceCheckpoint = 0;
  static const int _walAutoCheckpointBytes = 256 * 1024; // 256 KB

  /// Flushes all dirty pages to disk and truncates `wal.log` when no transaction is active.
  void checkpointWalSync() {
    if (_txState != null) return;
    flushAllSync();
    _walBytesSinceCheckpoint = 0;
    if (_walFile != null) {
      try {
        _walFile!.setPositionSync(0);
        _walFile!.truncateSync(0);
        _walFile!.flushSync();
      } catch (_) {}
    } else if (useWal &&
        dbDirectory != null &&
        dbDirectory != ':memory:' &&
        !identical(0, 0.0)) {
      final walFile = File('$dbDirectory/wal.log');
      if (walFile.existsSync() && walFile.lengthSync() > 0) {
        try {
          final raf = walFile.openSync(mode: FileMode.write);
          raf.truncateSync(0);
          raf.flushSync();
          raf.closeSync();
        } catch (_) {}
      }
    }
  }

  void _ensureWalOpenSync() {
    if (_walFile != null) return;
    if (dbDirectory == null || dbDirectory == ':memory:' || identical(0, 0.0))
      return;
    final file = File('$dbDirectory/wal.log');
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    _walFile = file.openSync(mode: FileMode.append);
  }

  void _appendWalRecordSync(
    int type, {
    String filePath = '',
    int pageId = 0,
    dynamic before,
    Uint8List? after,
  }) {
    _ensureWalOpenSync();
    if (_walFile == null) return;

    final builder = BytesBuilder();
    builder.addByte(type);

    if (type == 1) {
      // START_TX (catalog backup)
      final catalogJson = before as Map<String, dynamic>;
      final jsonBytes = utf8.encode(json.encode(catalogJson));
      final header = ByteData(4)..setUint32(0, jsonBytes.length, Endian.big);
      builder.add(header.buffer.asUint8List());
      builder.add(jsonBytes);
      final crc = Crc32.compute(jsonBytes);
      final crcBytes = ByteData(4)..setUint32(0, crc, Endian.big);
      builder.add(crcBytes.buffer.asUint8List());
    } else if (type == 2) {
      // PAGE_RECORD
      final pathBytes = _encodedPathsCache.putIfAbsent(
        filePath,
        () => Uint8List.fromList(utf8.encode(filePath)),
      );
      final header = ByteData(8)
        ..setUint32(0, pathBytes.length, Endian.big)
        ..setUint32(4, pageId, Endian.big);
      builder.add(header.buffer.asUint8List());
      builder.add(pathBytes);
      builder.add(before as Uint8List);
      final afterData = after!;
      builder.add(afterData);
      final crc = Crc32.compute(afterData);
      final crcBytes = ByteData(4)..setUint32(0, crc, Endian.big);
      builder.add(crcBytes.buffer.asUint8List());
    } else if (type == 3) {
      // COMMIT_TX
      // No extra payload
    }

    final walBytes = builder.takeBytes();
    _walFile!.writeFromSync(walBytes);
    _walBytesSinceCheckpoint += walBytes.length;
  }

  void _writePageToWalBeforeWriteSync(PageKey key, Uint8List afterData) {
    if (!useWal) return;
    final state = _txState;
    if (state == null || dbDirectory == null) return;

    if (!state.startLogged && state.catalogBackup != null) {
      _appendWalRecordSync(1, before: state.catalogBackup);
      state.startLogged = true;
    }

    if (state.loggedPages.contains(key)) return;

    final beforeData =
        state.originalPages[key]?.originalData ?? Uint8List(pageSize);

    final Uint8List encBefore;
    final Uint8List encAfter;
    if (encryptionKey != null) {
      encBefore = Uint8List.fromList(beforeData);
      encAfter = Uint8List.fromList(afterData);
      final ivBefore = CryptoSecurity.generateIv(16);
      final ivAfter = CryptoSecurity.generateIv(16);
      _cryptPageDataWithIv(ivBefore, encBefore);
      _cryptPageDataWithIv(ivAfter, encAfter);
      _appendEncryptedWalRecordSync(
        6,
        filePath: key.filePath,
        pageId: key.pageId,
        ivBefore: ivBefore,
        before: encBefore,
        ivAfter: ivAfter,
        after: encAfter,
      );
      state.loggedPages.add(key);
      return;
    } else {
      encBefore = beforeData;
      encAfter = afterData;
    }

    _appendWalRecordSync(
      2,
      filePath: key.filePath,
      pageId: key.pageId,
      before: encBefore,
      after: encAfter,
    );
    state.loggedPages.add(key);
  }

  void recoverSync(Catalog catalog) {
    if (dbDirectory == null || dbDirectory == ':memory:' || identical(0, 0.0))
      return;
    try {
      final walFile = File('$dbDirectory/wal.log');
      if (!walFile.existsSync() || walFile.lengthSync() == 0) return;

      print('WAL file found. Starting recovery...');
      final bytes = walFile.readAsBytesSync();
      int offset = 0;
      bool hasCorruptedRecords = false;

      final List<_RecoverTx> txList = [];
      _RecoverTx? currentTx;

      try {
        while (offset < bytes.length) {
          final type = bytes[offset];
          offset += 1;

          if (type == 1) {
            // START_TX
            if (offset + 4 > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final jsonLen = ByteData.sublistView(
              bytes,
              offset,
              offset + 4,
            ).getUint32(0, Endian.big);
            offset += 4;
            if (jsonLen < 0 || offset + jsonLen > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final jsonBytes = bytes.sublist(offset, offset + jsonLen);
            offset += jsonLen;
            if (offset + 4 > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final expectedCrc = ByteData.sublistView(
              bytes,
              offset,
              offset + 4,
            ).getUint32(0, Endian.big);
            final actualCrc = Crc32.compute(jsonBytes);
            if (expectedCrc != actualCrc) {
              hasCorruptedRecords = true;
              break;
            }
            offset += 4;
            final catalogBackupJson = utf8.decode(jsonBytes);
            currentTx = _RecoverTx(catalogBackupJson: catalogBackupJson);
            txList.add(currentTx);
          } else if (type == 2) {
            // PAGE_RECORD
            if (offset + 8 > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final pathLen = ByteData.sublistView(
              bytes,
              offset,
              offset + 4,
            ).getUint32(0, Endian.big);
            offset += 4;
            final pageId = ByteData.sublistView(
              bytes,
              offset,
              offset + 4,
            ).getUint32(0, Endian.big);
            offset += 4;
            if (pathLen < 0 || offset + pathLen + pageSize * 2 > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final pathBytes = bytes.sublist(offset, offset + pathLen);
            offset += pathLen;
            final filePath = utf8.decode(pathBytes);

            final beforeBytes = bytes.sublist(offset, offset + pageSize);
            offset += pageSize;

            final afterBytes = bytes.sublist(offset, offset + pageSize);
            offset += pageSize;

            if (offset + 4 > bytes.length) {
              hasCorruptedRecords = true;
              if (currentTx != null) currentTx.isCorrupted = true;
              break;
            }
            final expectedCrc = ByteData.sublistView(
              bytes,
              offset,
              offset + 4,
            ).getUint32(0, Endian.big);
            final actualCrc = Crc32.compute(afterBytes);
            if (expectedCrc != actualCrc) {
              hasCorruptedRecords = true;
              if (currentTx != null) currentTx.isCorrupted = true;
            }
            offset += 4;

            // Decrypt if encryption key is present
            if (encryptionKey != null) {
              _cryptPageData(pageId, beforeBytes);
              _cryptPageData(pageId, afterBytes);
            }

            if (currentTx == null) {
              currentTx = _RecoverTx();
              txList.add(currentTx);
            }
            currentTx.pageRecords.add(
              _WalPageRecord(filePath, pageId, beforeBytes, afterBytes),
            );
          } else if (type == 4) {
            // REDO_PAGE_RECORD (committed frame, after bytes only)
            if (offset + 8 > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final pathLen = ByteData.sublistView(
              bytes,
              offset,
              offset + 4,
            ).getUint32(0, Endian.big);
            offset += 4;
            final pageId = ByteData.sublistView(
              bytes,
              offset,
              offset + 4,
            ).getUint32(0, Endian.big);
            offset += 4;
            if (pathLen < 0 || offset + pathLen + pageSize > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final pathBytes = bytes.sublist(offset, offset + pathLen);
            offset += pathLen;
            final filePath = utf8.decode(pathBytes);

            final afterBytes = bytes.sublist(offset, offset + pageSize);
            offset += pageSize;

            if (offset + 4 > bytes.length) {
              hasCorruptedRecords = true;
              if (currentTx != null) currentTx.isCorrupted = true;
              break;
            }
            final expectedCrc = ByteData.sublistView(
              bytes,
              offset,
              offset + 4,
            ).getUint32(0, Endian.big);
            final actualCrc = Crc32.compute(afterBytes);
            if (expectedCrc != actualCrc) {
              hasCorruptedRecords = true;
              if (currentTx != null) currentTx.isCorrupted = true;
            }
            offset += 4;

            if (encryptionKey != null) {
              _cryptPageData(pageId, afterBytes);
            }

            if (currentTx == null) {
              currentTx = _RecoverTx();
              txList.add(currentTx);
            }
            currentTx.pageRecords.add(
              _WalPageRecord(filePath, pageId, Uint8List(0), afterBytes),
            );
          } else if (type == 6) {
            // ENCRYPTED_PAGE_RECORD (per-write 16B IVs for before & after images)
            if (offset + 8 > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final pathLen = ByteData.sublistView(bytes, offset, offset + 4)
                .getUint32(0, Endian.big);
            offset += 4;
            final pageId = ByteData.sublistView(bytes, offset, offset + 4)
                .getUint32(0, Endian.big);
            offset += 4;
            if (pathLen < 0 ||
                offset + pathLen + (pageSize + 16) * 2 + 4 > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final filePath =
                utf8.decode(bytes.sublist(offset, offset + pathLen));
            offset += pathLen;
            final ivBefore = bytes.sublist(offset, offset + 16);
            offset += 16;
            final beforeBytes = bytes.sublist(offset, offset + pageSize);
            offset += pageSize;
            final ivAfter = bytes.sublist(offset, offset + 16);
            offset += 16;
            final afterBytes = bytes.sublist(offset, offset + pageSize);
            offset += pageSize;
            final expectedCrc = ByteData.sublistView(bytes, offset, offset + 4)
                .getUint32(0, Endian.big);
            offset += 4;
            final crcBuf = BytesBuilder(copy: false)
              ..add(ivBefore)
              ..add(ivAfter)
              ..add(afterBytes);
            if (expectedCrc != Crc32.compute(crcBuf.takeBytes())) {
              hasCorruptedRecords = true;
              if (currentTx != null) currentTx.isCorrupted = true;
            }
            if (encryptionKey != null) {
              _cryptPageDataWithIv(ivBefore, beforeBytes);
              _cryptPageDataWithIv(ivAfter, afterBytes);
            }
            if (currentTx == null) {
              currentTx = _RecoverTx();
              txList.add(currentTx);
            }
            currentTx.pageRecords.add(
              _WalPageRecord(filePath, pageId, beforeBytes, afterBytes),
            );
          } else if (type == 7) {
            // ENCRYPTED_REDO_PAGE_RECORD (per-write 16B IV for after image)
            if (offset + 8 > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final pathLen = ByteData.sublistView(bytes, offset, offset + 4)
                .getUint32(0, Endian.big);
            offset += 4;
            final pageId = ByteData.sublistView(bytes, offset, offset + 4)
                .getUint32(0, Endian.big);
            offset += 4;
            if (pathLen < 0 ||
                offset + pathLen + 16 + pageSize + 4 > bytes.length) {
              hasCorruptedRecords = true;
              break;
            }
            final filePath =
                utf8.decode(bytes.sublist(offset, offset + pathLen));
            offset += pathLen;
            final ivAfter = bytes.sublist(offset, offset + 16);
            offset += 16;
            final afterBytes = bytes.sublist(offset, offset + pageSize);
            offset += pageSize;
            final expectedCrc = ByteData.sublistView(bytes, offset, offset + 4)
                .getUint32(0, Endian.big);
            offset += 4;
            final crcBuf = BytesBuilder(copy: false)
              ..add(ivAfter)
              ..add(afterBytes);
            if (expectedCrc != Crc32.compute(crcBuf.takeBytes())) {
              hasCorruptedRecords = true;
              if (currentTx != null) currentTx.isCorrupted = true;
            }
            if (encryptionKey != null) {
              _cryptPageDataWithIv(ivAfter, afterBytes);
            }
            if (currentTx == null) {
              currentTx = _RecoverTx();
              txList.add(currentTx);
            }
            currentTx.pageRecords.add(
              _WalPageRecord(filePath, pageId, Uint8List(0), afterBytes),
            );
          } else if (type == 3) {
            // COMMIT_TX
            if (currentTx != null) {
              currentTx.isCommitted = true;
              currentTx = null;
            }
          }
        }
      } catch (e) {
        hasCorruptedRecords = true;
        print('WAL parsing ended or failed: $e');
      }

      for (final tx in txList) {
        if (tx.isCommitted && !tx.isCorrupted) {
          print('Transaction committed. Replaying modifications...');
          for (final rec in tx.pageRecords) {
            final pager = getOrCreatePager(rec.filePath);
            pager.writePageSync(rec.pageId, rec.afterBytes);
          }
        } else if (!tx.isCommitted && !tx.isCorrupted) {
          print('Transaction was not committed. Reverting modifications...');
          for (final rec in tx.pageRecords.reversed) {
            if (rec.beforeBytes.isNotEmpty) {
              final pager = getOrCreatePager(rec.filePath);
              pager.writePageSync(rec.pageId, rec.beforeBytes);
            }
          }
          if (tx.catalogBackupJson != null) {
            try {
              final Map<String, dynamic> jsonMap = json.decode(tx.catalogBackupJson!);
              catalog.restoreBackupState(jsonMap);
              catalog.save();
            } catch (_) {}
          }
        }
      }

      for (final pager in _pagers.values) {
        pager.flushSync();
      }

      try {
        _walFile?.closeSync();
        _walFile = null;
        if (!hasCorruptedRecords) {
          walFile.deleteSync();
          print('WAL recovery completed successfully. WAL file deleted.');
        } else {
          print('WAL recovery encountered corrupted records. Preserving wal.log.');
        }
      } catch (e) {
        try {
          if (!hasCorruptedRecords) {
            walFile.writeAsBytesSync([]);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  void startTransaction(Catalog catalog) {
    currentMvccTx = mvccTxManager.startTransaction();
    final catalogBackup = catalog.getBackupState();
    _txState = TransactionState()..catalogBackup = catalogBackup;
  }

  /// Starts a lightweight WAL-only transaction for single-statement auto-commit DML
  /// without deep-cloning the catalog JSON.
  void startDmlAutoCommitWal() {
    _txState = TransactionState();
  }

  void commitTransaction() {
    if (currentMvccTx != null) {
      mvccTxManager.commitTransaction(currentMvccTx!.txId);
      currentMvccTx = null;
    }
    if (_txState != null) {
      if (useWal &&
          dbDirectory != null &&
          dbDirectory != ':memory:' &&
          !identical(0, 0.0)) {
        if (_txState!.modifiedPages.isNotEmpty) {
          if (encryptionKey == null) {
            final estBytes = 1024 + _txState!.modifiedPages.length * (pageSize + 128);
            if (_sharedWalCommitBuffer.length < estBytes) {
              int nextLen = _sharedWalCommitBuffer.length;
              while (nextLen < estBytes) {
                nextLen <<= 1;
              }
              _sharedWalCommitBuffer = Uint8List(nextLen);
              _sharedWalCommitBd = ByteData.sublistView(_sharedWalCommitBuffer);
            }
            var walBuf = _sharedWalCommitBuffer;
            var walBd = _sharedWalCommitBd;
            int pos = 0;
            void ensureCap(int extra) {
              if (pos + extra > walBuf.length) {
                int nextLen = walBuf.length;
                while (nextLen < pos + extra) {
                  nextLen <<= 1;
                }
                final grown = Uint8List(nextLen)..setRange(0, pos, walBuf);
                _sharedWalCommitBuffer = grown;
                _sharedWalCommitBd = ByteData.sublistView(grown);
                walBuf = grown;
                walBd = _sharedWalCommitBd;
              }
            }
            if (_txState!.catalogBackup != null && !_txState!.startLogged) {
              final catalogJson = _txState!.catalogBackup as Map<String, dynamic>;
              final jsonBytes = utf8.encode(json.encode(catalogJson));
              ensureCap(1 + 4 + jsonBytes.length + 4);
              walBuf[pos++] = 1; // START_TX (catalog backup)
              walBd.setUint32(pos, jsonBytes.length, Endian.big);
              pos += 4;
              walBuf.setRange(pos, pos + jsonBytes.length, jsonBytes);
              pos += jsonBytes.length;
              final crc = Crc32.compute(jsonBytes);
              walBd.setUint32(pos, crc, Endian.big);
              pos += 4;
              _txState!.startLogged = true;
            }
            // Write remaining dirty pages directly into a single reusable buffer (REDO-only frame)
            for (final key in _txState!.modifiedPages) {
              final page = _cache[key];
              if (page != null && page.isDirty && !_txState!.loggedPages.contains(key)) {
                final afterData = page.data;
                final pathBytes = _encodedPathsCache.putIfAbsent(
                  key.filePath,
                  () => Uint8List.fromList(utf8.encode(key.filePath)),
                );
                ensureCap(1 + 8 + pathBytes.length + afterData.length + 4);
                walBuf[pos++] = 4; // REDO_PAGE_RECORD
                walBd.setUint32(pos, pathBytes.length, Endian.big);
                walBd.setUint32(pos + 4, key.pageId, Endian.big);
                pos += 8;
                walBuf.setRange(pos, pos + pathBytes.length, pathBytes);
                pos += pathBytes.length;
                walBuf.setRange(pos, pos + afterData.length, afterData);
                pos += afterData.length;
                final crc = Crc32.compute(afterData);
                walBd.setUint32(pos, crc, Endian.big);
                pos += 4;
                _txState!.loggedPages.add(key);
              }
            }
            ensureCap(1);
            walBuf[pos++] = 3; // COMMIT_TX
            _ensureWalOpenSync();
            if (_walFile != null) {
              _walFile!.writeFromSync(Uint8List.sublistView(walBuf, 0, pos));
              _walFile!.flushSync();
              _walBytesSinceCheckpoint += pos;
            }
          } else {
            final estBytes = 1024 + _txState!.modifiedPages.length * (pageSize + 160);
            if (_sharedWalCommitBuffer.length < estBytes) {
              int nextLen = _sharedWalCommitBuffer.length;
              while (nextLen < estBytes) {
                nextLen <<= 1;
              }
              _sharedWalCommitBuffer = Uint8List(nextLen);
              _sharedWalCommitBd = ByteData.sublistView(_sharedWalCommitBuffer);
            }
            var walBuf = _sharedWalCommitBuffer;
            var walBd = _sharedWalCommitBd;
            int pos = 0;
            void ensureCap(int extra) {
              if (pos + extra > walBuf.length) {
                int nextLen = walBuf.length;
                while (nextLen < pos + extra) {
                  nextLen <<= 1;
                }
                final grown = Uint8List(nextLen)..setRange(0, pos, walBuf);
                _sharedWalCommitBuffer = grown;
                _sharedWalCommitBd = ByteData.sublistView(grown);
                walBuf = grown;
                walBd = _sharedWalCommitBd;
              }
            }
            if (_txState!.catalogBackup != null && !_txState!.startLogged) {
              final catalogJson = _txState!.catalogBackup as Map<String, dynamic>;
              final jsonBytes = utf8.encode(json.encode(catalogJson));
              ensureCap(1 + 4 + jsonBytes.length + 4);
              walBuf[pos++] = 1; // START_TX (catalog backup)
              walBd.setUint32(pos, jsonBytes.length, Endian.big);
              pos += 4;
              walBuf.setRange(pos, pos + jsonBytes.length, jsonBytes);
              pos += jsonBytes.length;
              walBd.setUint32(pos, Crc32.compute(jsonBytes), Endian.big);
              pos += 4;
              _txState!.startLogged = true;
            }
            for (final key in _txState!.modifiedPages) {
              final page = _cache[key];
              if (page != null && page.isDirty && !_txState!.loggedPages.contains(key)) {
                final afterData = page.data;
                final pathBytes = _encodedPathsCache.putIfAbsent(
                  key.filePath,
                  () => Uint8List.fromList(utf8.encode(key.filePath)),
                );
                final ivAfter = CryptoSecurity.generateIv(16);
                ensureCap(1 + 8 + pathBytes.length + ivAfter.length + afterData.length + 4);
                walBuf[pos++] = 7; // ENCRYPTED_REDO_PAGE_RECORD
                walBd.setUint32(pos, pathBytes.length, Endian.big);
                walBd.setUint32(pos + 4, key.pageId, Endian.big);
                pos += 8;
                walBuf.setRange(pos, pos + pathBytes.length, pathBytes);
                pos += pathBytes.length;
                final crcStart = pos;
                walBuf.setRange(pos, pos + ivAfter.length, ivAfter);
                pos += ivAfter.length;
                walBuf.setRange(pos, pos + afterData.length, afterData);
                _cryptPageDataWithIv(
                  ivAfter,
                  Uint8List.sublistView(walBuf, pos, pos + afterData.length),
                );
                pos += afterData.length;
                final crc = Crc32.compute(walBuf, crcStart, ivAfter.length + afterData.length);
                walBd.setUint32(pos, crc, Endian.big);
                pos += 4;
                _txState!.loggedPages.add(key);
              }
            }
            ensureCap(1);
            walBuf[pos++] = 3; // COMMIT_TX
            _ensureWalOpenSync();
            if (_walFile != null) {
              _walFile!.writeFromSync(Uint8List.sublistView(walBuf, 0, pos));
              _walFile!.flushSync();
              _walBytesSinceCheckpoint += pos;
            }
          }
        }
      }
    }
    _txState = null;

    if (!useWal || dbDirectory == null || dbDirectory == ':memory:' || identical(0, 0.0)) {
      flushAllSync();
    } else if (_dirtyPages.length >= 1000 ||
        _walBytesSinceCheckpoint >= _walAutoCheckpointBytes) {
      checkpointWalSync();
    }
  }

  void rollbackTransactionSync(Catalog catalog) {
    if (currentMvccTx != null) {
      mvccTxManager.rollbackTransaction(currentMvccTx!.txId);
      currentMvccTx = null;
    }
    final state = _txState;
    if (state == null) return;

    // 1. Restore original page data for modified pages
    for (final entry in state.originalPages.entries) {
      final key = entry.key;
      final undoInfo = entry.value;
      if (_cache.containsKey(key)) {
        final page = _cache[key]!;
        page.data.setAll(0, undoInfo.originalData);
        page.rowCount = null;
        page.freeSpaceOffset = null;
        page.isDirty = true;
      } else {
        final pager = getOrCreatePager(key.filePath);
        pager.writePageSync(key.pageId, undoInfo.originalData);
      }
    }

    // 2. Truncate files that grew
    for (final entry in state.originalPageCounts.entries) {
      final filePath = entry.key;
      final originalCount = entry.value;
      final pager = getOrCreatePager(filePath);
      final currentCount = getActualPageCountSync(filePath);
      if (currentCount > originalCount) {
        final keysToRemove = <PageKey>[];
        for (final k in _cache.keys) {
          if (k.filePath == filePath && k.pageId >= originalCount) {
            keysToRemove.add(k);
          }
        }
        for (final k in keysToRemove) {
          final p = _cache.remove(k);
          if (p != null) p.pinCount = 0;
          pager.setCachedPage(k.pageId, null);
        }
        pager.truncateToPagesSync(originalCount);
      }
    }

    // 3. Restore catalog schemas
    if (state.catalogBackup != null) {
      catalog.restoreBackupState(state.catalogBackup!);
      catalog.save();
    }

    flushAllSync();
    rollbackGeneration++;
    _txState = null;
    _walBytesSinceCheckpoint = 0;

    if (_walFile != null) {
      try {
        _walFile!.setPositionSync(0);
        _walFile!.truncateSync(0);
        _walFile!.flushSync();
        _walFile!.closeSync();
      } catch (_) {}
      _walFile = null;
    }

    if (useWal &&
        dbDirectory != null &&
        dbDirectory != ':memory:' &&
        !identical(0, 0.0)) {
      final walFile = File('$dbDirectory/wal.log');
      if (walFile.existsSync()) {
        try {
          final raf = walFile.openSync(mode: FileMode.write);
          raf.truncateSync(0);
          raf.closeSync();
        } catch (_) {}
      }
    }
  }

  void createSavepoint(String name, Catalog catalog) {
    final state = _txState;
    if (state == null) {
      throw Exception("No active transaction for savepoint.");
    }

    final pageCounts = <String, int>{};
    final pageData = <PageKey, Uint8List>{};

    for (final pager in _pagers.values) {
      final diskCount = pager.getPageCountSync();
      final count = getActualPageCountSync(pager.filePath);
      pageCounts[pager.filePath] = count;
      for (int p = 0; p < count; p++) {
        final key = PageKey(pager.filePath, p);
        if (_cache.containsKey(key)) {
          pageData[key] = Uint8List.fromList(_cache[key]!.data);
        } else if (p < diskCount) {
          final data = Uint8List(pageSize);
          pager.readPageSync(p, data);
          pageData[key] = data;
        }
      }
    }

    for (final entry in state.originalPageCounts.entries) {
      pageCounts.putIfAbsent(entry.key, () => entry.value);
    }

    state.savepoints[name.toLowerCase()] = SavepointState(
      name: name,
      catalogBackup: catalog.getBackupState(),
      pageCounts: pageCounts,
      pageData: pageData,
    );
  }

  void rollbackToSavepoint(String name, Catalog catalog) {
    final state = _txState;
    if (state == null) {
      throw Exception("No active transaction for savepoint.");
    }
    final sv = state.savepoints[name.toLowerCase()];
    if (sv == null) {
      throw Exception("Savepoint '$name' not found.");
    }

    // 1. Restore all saved page data
    sv.pageData.forEach((key, savedData) {
      if (_cache.containsKey(key)) {
        final page = _cache[key]!;
        page.data.setAll(0, savedData);
        page.rowCount = null;
        page.freeSpaceOffset = null;
        page.isDirty = true;
      } else {
        final pager = getOrCreatePager(key.filePath);
        pager.writePageSync(key.pageId, savedData);
      }
    });

    // 2. Truncate files that grew since savepoint
    sv.pageCounts.forEach((filePath, originalCount) {
      final pager = getOrCreatePager(filePath);
      final currentCount = getActualPageCountSync(filePath);
      if (currentCount > originalCount) {
        final keysToRemove = <PageKey>[];
        _cache.forEach((key, _) {
          if (key.filePath == filePath && key.pageId >= originalCount) {
            keysToRemove.add(key);
          }
        });
        for (final k in keysToRemove) {
          final p = _cache.remove(k);
          if (p != null) p.pinCount = 0;
          pager.setCachedPage(k.pageId, null);
        }
        pager.truncateToPagesSync(originalCount);
      }
    });

    // 3. Restore catalog schemas
    catalog.restoreBackupState(sv.catalogBackup);
    catalog.save();

    // 4. Discard savepoints created AFTER this one
    final keys = state.savepoints.keys.toList();
    final idx = keys.indexOf(name.toLowerCase());
    if (idx != -1) {
      for (int i = idx + 1; i < keys.length; i++) {
        state.savepoints.remove(keys[i]);
      }
    }
    flushAllSync();
    rollbackGeneration++;
  }

  void releaseSavepoint(String name) {
    final state = _txState;
    if (state == null) {
      throw Exception("No active transaction for savepoint.");
    }
    if (!state.savepoints.containsKey(name.toLowerCase())) {
      throw Exception("Savepoint '$name' not found.");
    }
    final keys = state.savepoints.keys.toList();
    final idx = keys.indexOf(name.toLowerCase());
    if (idx != -1) {
      for (int i = idx; i < keys.length; i++) {
        state.savepoints.remove(keys[i]);
      }
    }
  }

  void _ensureFileTrackedSync(String filePath) {
    final state = _txState;
    if (state == null) return;
    if (!state.originalPageCounts.containsKey(filePath)) {
      state.originalPageCounts[filePath] = getActualPageCountSync(filePath);
    }
  }

  final Map<String, int> _columnRowCounts = {};

  int? getCachedColumnRowCount(String colFilePath) =>
      _columnRowCounts[colFilePath];

  void setCachedColumnRowCount(String colFilePath, int count) {
    _columnRowCounts[colFilePath] = count;
  }

  void clearCachedPagesForFile(String filePath) {
    _columnRowCounts.remove(filePath);
    final pager = _pagers[filePath];
    if (pager != null) {
      evictPagerPages(pager);
      pager.updatePageCountAfterBulkBuildSync(0);
    } else {
      final keysToRemove = <PageKey>[];
      for (final k in _cache.keys) {
        if (k.filePath == filePath) {
          keysToRemove.add(k);
        }
      }
      for (final k in keysToRemove) {
        final p = _cache.remove(k);
        if (p != null) p.pinCount = 0;
        _dirtyPages.remove(k);
      }
    }
  }

  static final List<Page> _freePagePool = [];
  final List<(Pager?, String, bool)> _deferredDrops = [];
  Timer? _deferredDropTimer;

  static void prewarmPagePool(int targetCount) {
    while (_freePagePool.length < targetCount) {
      _freePagePool.add(Page(0, pageSize: 4096));
    }
  }

  void ensureDeferredDropTimer() {
    _deferredDropTimer ??= Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _flushDeferredDrops(),
    );
  }

  void deferDropPager(Pager? pager, String filePath, {required bool checkDisk}) {
    if (filePath.startsWith(':memory:')) {
      if (pager != null) {
        evictPagerPages(pager);
      }
      return;
    }
    final shouldDelete = checkDisk || (pager != null && pager.hasOpenFile);
    if (pager != null || shouldDelete) {
      _deferredDrops.add((pager, filePath, shouldDelete));
      ensureDeferredDropTimer();
    }
  }

  void flushDeferredDropsSync() => _flushDeferredDrops();

  void _flushDeferredDrops() {
    if (_deferredDrops.isEmpty) return;
    for (int i = 0; i < _deferredDrops.length; i++) {
      final item = _deferredDrops[i];
      final pager = item.$1;
      final path = item.$2;
      final deleteFile = item.$3;
      try {
        if (pager != null) {
          evictPagerPages(pager);
          if (pager.hasOpenFile) {
            pager.closeSync(flush: false);
          }
        }
        if (deleteFile) {
          final f = File(path);
          if (f.existsSync()) f.deleteSync();
        }
      } catch (_) {}
    }
    _deferredDrops.clear();
  }

  Page _allocPage(int pageId, {bool zeroData = true}) {
    if (pageSize == 4096 && _freePagePool.isEmpty && _deferredDrops.isNotEmpty) {
      _flushDeferredDrops();
    }
    if (pageSize == 4096 && _freePagePool.isNotEmpty) {
      final p = _freePagePool.removeLast();
      p.pageId = pageId;
      p.isDirty = false;
      p.pinCount = 0;
      p.lastLoggedTxId = -1;
      p.rowCount = null;
      p.freeSpaceOffset = null;
      if (zeroData) {
        p.data.fillRange(0, pageSize, 0);
      }
      return p;
    }
    return Page(pageId, pageSize: pageSize);
  }

  void evictPagerPages(Pager pager) {
    for (final page in pager.cachedPages.values) {
      final k = page.key;
      if (k is PageKey) {
        _cache.remove(k);
        if (page.isDirty) _dirtyPages.remove(k);
      }
      page.pinCount = 0;
      page.isDirty = false;
      page.key = null;
      if (pageSize == 4096 && _freePagePool.length < 1024) {
        _freePagePool.add(page);
      }
    }
    pager.clearCachedPages();
  }

  Pager? evictFile(String filePath, {bool flush = true, bool closeFile = true}) {
    final pager = _pagers.remove(filePath);
    if (pager != null) {
      if (!flush && !closeFile && _txState == null) {
        return pager;
      }
      evictPagerPages(pager);
      if (closeFile) {
        try {
          pager.closeSync(flush: flush);
        } catch (_) {}
      }
      return pager;
    } else {
      if (!flush && !closeFile && _txState == null) {
        return null;
      }
      final keysToRemove = <PageKey>[];
      for (final k in _cache.keys) {
        if (k.filePath == filePath) {
          keysToRemove.add(k);
        }
      }
      for (final k in keysToRemove) {
        final p = _cache.remove(k);
        if (p != null) p.pinCount = 0;
        _dirtyPages.remove(k);
      }
      return null;
    }
  }

  void logPageBeforeModifySync(String filePath, int pageId) {
    if (_txState != null) {
      final pager = _pagers[filePath];
      final cached = pager?.getCachedPage(pageId);
      if (cached != null) {
        _logPageOriginalData(cached.key as PageKey, cached);
      } else {
        final page = pinPageSync(filePath, pageId);
        _logPageOriginalData(page.key as PageKey, page);
        unpinPageSync(filePath, pageId, isDirty: false);
      }
    }
  }

  int getActualPageCountSync(String filePath) {
    final pager = getOrCreatePager(filePath);
    int count = pager.getPageCountSync();
    for (final pageId in pager.cachedPages.keys) {
      if (pageId + 1 > count) {
        count = pageId + 1;
      }
    }
    return count;
  }

  void _logPageOriginalData(PageKey key, Page page) {
    final state = _txState;
    if (state == null) return;
    final txId = currentMvccTx?.txId ?? 0;
    if (page.lastLoggedTxId == txId) return;

    _ensureFileTrackedSync(key.filePath);

    if (!state.originalPages.containsKey(key)) {
      state.originalPageCounts.putIfAbsent(
        key.filePath,
        () => getActualPageCountSync(key.filePath),
      );
      final originalCount = state.originalPageCounts[key.filePath]!;
      if (key.pageId < originalCount) {
        state.originalPages[key] = PageUndoInfo(Uint8List.fromList(page.data));
      }
    }
    page.lastLoggedTxId = txId;
    state.modifiedPages.add(key);
  }

  Page? peekPageSync(String filePath, int pageId) {
    return _pagers[filePath]?.getCachedPage(pageId);
  }

  Pager getOrCreatePager(String filePath) {
    if (_deferredDrops.isNotEmpty) {
      for (int i = 0; i < _deferredDrops.length; i++) {
        if (_deferredDrops[i].$2 == filePath) {
          _flushDeferredDrops();
          break;
        }
      }
    }
    final pager = _pagers.putIfAbsent(
      filePath,
      () => Pager(filePath, pageSize: pageSize),
    );
    if (encryptionKey != null) {
      pager.setKeys(encryptionKey!, authKey ?? encryptionKey!, authEnvelopeMode);
    } else {
      pager.authEnvelopeMode = authEnvelopeMode;
    }
    return pager;
  }

  Page pinPagerPageSync(Pager pager, int pageId) {
    Page? cachedPage = pager.lastPage?.pageId == pageId
        ? pager.lastPage
        : pager.getCachedPage(pageId);
    if (cachedPage != null) {
      if (_txState != null) {
        _logPageOriginalData(cachedPage.key as PageKey, cachedPage);
      }
      cachedPage.pinCount++;
      cachedPage.lastAccessTime = ++_timeCounter;
      pager.lastPage = cachedPage;
      return cachedPage;
    }

    // Cache miss, read from disk
    final key = PageKey(pager.filePath, pageId);
    final prevPageCount = getActualPageCountSync(pager.filePath);
    final isNewPage = pageId >= pager.getPageCountSync();
    final page = _allocPage(pageId, zeroData: isNewPage);
    page.key = key;
    if (!isNewPage) {
      pager.readPageSync(pageId, page.data);
    }

    if (_txState != null) {
      _txState!.originalPageCounts.putIfAbsent(pager.filePath, () => prevPageCount);
      _logPageOriginalData(key, page);
    }
    if (isNewPage) {
      pager.updatePageCountAfterBulkBuildSync(pageId + 1);
    }

    // Evict if cache is full
    if (_cache.length >= maxCapacity) {
      _evictOnePageSync();
    }

    page.pinCount = 1;
    page.lastAccessTime = ++_timeCounter;
    _cache[key] = page;
    pager.setCachedPage(pageId, page);
    pager.lastPage = page;
    return page;
  }

  void populateCachedPageSync(
    String filePath,
    int pageId,
    Uint8List source, [
    int sourceOffset = 0,
    bool isDirty = false,
  ]) {
    final pager = getOrCreatePager(filePath);
    final key = PageKey(filePath, pageId);
    var page = pager.getCachedPage(pageId);
    if (page == null) {
      if (_cache.length >= maxCapacity) {
        _evictOnePageSync();
      }
      page = _allocPage(pageId, zeroData: false);
      page.key = key;
      _cache[key] = page;
      pager.setCachedPage(pageId, page);
    }
    page.data.setRange(0, pageSize, source, sourceOffset);
    page.isDirty = isDirty;
    if (isDirty) {
      _dirtyPages.add(key);
    }
    page.lastAccessTime = ++_timeCounter;
    pager.lastPage = page;
  }

  Page getOrCreateBlankPageSync(Pager pager, int pageId) {
    final key = PageKey(pager.filePath, pageId);
    var page = pager.getCachedPage(pageId);
    if (page == null) {
      if (_cache.length >= maxCapacity) {
        _evictOnePageSync();
      }
      page = _allocPage(pageId, zeroData: true);
      page.key = key;
      _cache[key] = page;
      pager.setCachedPage(pageId, page);
    } else {
      page.data.fillRange(0, pageSize, 0);
    }
    page.isDirty = true;
    _dirtyPages.add(key);
    page.lastAccessTime = ++_timeCounter;
    pager.lastPage = page;
    return page;
  }

  Page pinPageSync(String filePath, int pageId) {
    final pager = getOrCreatePager(filePath);
    return pinPagerPageSync(pager, pageId);
  }

  void unpinPage(Page page, {required bool isDirty}) {
    if (isDirty) {
      page.isDirty = true;
      if (page.key is PageKey) {
        _dirtyPages.add(page.key as PageKey);
      }
    }
    if (page.pinCount > 0) {
      page.pinCount--;
    }
  }

  void unpinPageSync(String filePath, int pageId, {required bool isDirty}) {
    final pager = _pagers[filePath];
    final page = pager?.getCachedPage(pageId);
    if (page != null) {
      unpinPage(page, isDirty: isDirty);
    }
  }

  void logPageToWalSync(String filePath, int pageId) {
    if (!useWal) return;
    final page = _pagers[filePath]?.getCachedPage(pageId);
    if (page != null && page.isDirty) {
      _writePageToWalBeforeWriteSync(page.key as PageKey, page.data);
    }
  }

  void flushWalSync() {
    _walFile?.flushSync();
  }

  void logAllDirtyPagesToWalSync() {
    if (!useWal) return;
    final state = _txState;
    if (state != null && !state.startLogged && state.catalogBackup != null) {
      _appendWalRecordSync(1, before: state.catalogBackup);
      state.startLogged = true;
    }
    for (final entry in _cache.entries) {
      final key = entry.key;
      final page = entry.value;
      if (page.isDirty) {
        _writePageToWalBeforeWriteSync(key, page.data);
      }
    }
    _walFile?.flushSync();
  }

  void _evictOnePageSync() {
    PageKey? candidateKey;
    Page? candidatePage;
    for (final entry in _cache.entries) {
      if (entry.value.pinCount == 0) {
        candidateKey = entry.key;
        candidatePage = entry.value;
        break;
      }
    }
    if (candidateKey == null || candidatePage == null) return;
    _cache.remove(candidateKey);
    final pager = _pagers[candidateKey.filePath];
    if (pager != null) {
      pager.setCachedPage(candidateKey.pageId, null);
      if (pager.lastPage?.pageId == candidateKey.pageId) {
        pager.lastPage = null;
      }
      if (candidatePage.isDirty) {
        _writePageToWalBeforeWriteSync(candidateKey, candidatePage.data);
        pager.writePageSync(candidatePage.pageId, candidatePage.data);
      }
    }
  }

  void flushAllSync() {
    if (_dirtyPages.isEmpty) return;
    final dirtyPages = <PageKey, Page>{};
    for (final key in _dirtyPages) {
      final page = _cache[key];
      if (page != null && page.isDirty) {
        dirtyPages[key] = page;
      }
    }
    _dirtyPages.clear();
    if (dirtyPages.isEmpty) return;

    final sortedKeys = dirtyPages.keys.toList()
      ..sort((a, b) {
        final cmp = a.filePath.compareTo(b.filePath);
        if (cmp != 0) return cmp;
        return a.pageId.compareTo(b.pageId);
      });

    final flushedPagers = <Pager>{};

    // Group sorted keys by filePath
    final pagesByFile = <String, List<PageKey>>{};
    for (final key in sortedKeys) {
      pagesByFile.putIfAbsent(key.filePath, () => []).add(key);
    }

    for (final entry in pagesByFile.entries) {
      final filePath = entry.key;
      final keys = entry.value;
      final pager = _pagers[filePath];
      if (pager == null) continue;
      flushedPagers.add(pager);

      int idx = 0;
      while (idx < keys.length) {
        int runStart = idx;
        int runEnd = idx;

        while (runEnd + 1 < keys.length &&
            keys[runEnd + 1].pageId == keys[runEnd].pageId + 1) {
          runEnd++;
        }

        final runLength = runEnd - runStart + 1;
        if (runLength > 1) {
          int chunkStart = runStart;
          while (chunkStart <= runEnd) {
            final chunkEnd = (chunkStart + 255 < runEnd)
                ? chunkStart + 255
                : runEnd;
            final chunkLen = chunkEnd - chunkStart + 1;
            final combined = (chunkLen == 256)
                ? _sharedFlushBuffer
                : Uint8List.view(
                    _sharedFlushBuffer.buffer,
                    0,
                    chunkLen * pageSize,
                  );
            for (int r = 0; r < chunkLen; r++) {
              final key = keys[chunkStart + r];
              final page = dirtyPages[key]!;
              _writePageToWalBeforeWriteSync(key, page.data);
              combined.setAll(r * pageSize, page.data);
              page.isDirty = false;
            }
            pager.writePagesContiguousSync(keys[chunkStart].pageId, combined);
            chunkStart = chunkEnd + 1;
          }
        } else {
          final key = keys[runStart];
          final page = dirtyPages[key]!;
          _writePageToWalBeforeWriteSync(key, page.data);
          pager.writePageSync(key.pageId, page.data);
          page.isDirty = false;
        }

        idx = runEnd + 1;
      }
    }

    for (final pager in flushedPagers) {
      pager.flushSync();
    }
  }

  void evictTableSync(String filePath) {
    flushAllSync();
    final pager = _pagers.remove(filePath);
    if (pager != null) {
      for (final pageId in pager.cachedPages.keys) {
        final k = PageKey(filePath, pageId);
        _cache.remove(k);
        _dirtyPages.remove(k);
      }
      pager.closeSync();
    } else {
      final keysToRemove = _cache.keys
          .where((k) => k.filePath == filePath)
          .toList();
      for (final k in keysToRemove) {
        _cache.remove(k);
        _dirtyPages.remove(k);
      }
    }
  }

  void closeAllSync() {
    _isClosed = true;
    _deferredDropTimer?.cancel();
    _deferredDropTimer = null;
    _flushDeferredDrops();
    flushAllSync();
    for (final pager in _pagers.values) {
      evictPagerPages(pager);
      pager.closeSync();
    }
    _cache.clear();
    _dirtyPages.clear();
    _pagers.clear();
    final bool canCleanWal = !isTransactionActive;
    for (final ctx in _allContexts) {
      if (ctx.walFile != null) {
        try {
          if (canCleanWal) {
            ctx.walFile!.setPositionSync(0);
            ctx.walFile!.truncateSync(0);
          }
          ctx.walFile!.closeSync();
        } catch (_) {}
        ctx.walFile = null;
      }
    }
    _allContexts.clear();
    if (_globalContext.walFile != null) {
      try {
        if (canCleanWal) {
          _globalContext.walFile!.setPositionSync(0);
          _globalContext.walFile!.truncateSync(0);
        }
        _globalContext.walFile!.closeSync();
      } catch (_) {}
      _globalContext.walFile = null;
    }
  }
}

class _WalPageRecord {
  final String filePath;
  final int pageId;
  final Uint8List beforeBytes;
  final Uint8List afterBytes;
  _WalPageRecord(this.filePath, this.pageId, this.beforeBytes, this.afterBytes);
}

enum TxStatus { active, committed, aborted }

class MvccTransaction {
  final int txId;
  final Set<int> activeTxIds;
  MvccTransaction(this.txId, this.activeTxIds);
}

class MvccTransactionManager {
  int _nextTxId = 1;
  final Map<int, TxStatus> txStatusMap = {0: TxStatus.committed};
  final Set<int> _activeTxIds = {};
  int _abortedTxCount = 0;

  int get nextTxId => _nextTxId;
  Set<int> get activeTxIds => Set.unmodifiable(_activeTxIds);
  bool get hasActiveTx => _activeTxIds.isNotEmpty;
  bool get hasAbortedTx => _abortedTxCount > 0;

  MvccTransaction startTransaction() {
    final txId = _nextTxId++;
    txStatusMap[txId] = TxStatus.active;
    final activeSnapshot = Set<int>.from(_activeTxIds);
    _activeTxIds.add(txId);
    return MvccTransaction(txId, activeSnapshot);
  }

  int allocateCommittedTxId() {
    final txId = _nextTxId++;
    txStatusMap[txId] = TxStatus.committed;
    return txId;
  }

  void commitTransaction(int txId) {
    txStatusMap[txId] = TxStatus.committed;
    _activeTxIds.remove(txId);
  }

  void rollbackTransaction(int txId) {
    txStatusMap[txId] = TxStatus.aborted;
    _activeTxIds.remove(txId);
    _abortedTxCount++;
  }

  bool isVisible(int xmin, int xmax, int currentTxId, Set<int> activeTxIds) {
    if (xmin != 0) {
      final xminStatus = txStatusMap[xmin] ?? TxStatus.committed;
      if (xminStatus == TxStatus.aborted) {
        return false;
      }
      if (xminStatus == TxStatus.active) {
        if (xmin == currentTxId) {
          // Visible to our own transaction
        } else {
          return false;
        }
      }
      if (xminStatus == TxStatus.committed) {
        if (activeTxIds.contains(xmin)) {
          return false;
        }
      }
    }

    if (xmax == 0) {
      return true;
    }

    final xmaxStatus = txStatusMap[xmax] ?? TxStatus.committed;
    if (xmaxStatus == TxStatus.aborted) {
      return true;
    }
    if (xmaxStatus == TxStatus.active) {
      if (xmax == currentTxId) {
        return false;
      } else {
        return true;
      }
    }
    if (xmaxStatus == TxStatus.committed) {
      if (activeTxIds.contains(xmax)) {
        return true;
      }
      return false;
    }

    return true;
  }
}

class MvccRecord {
  final int xmin;
  final int xmax;
  final int rollPtr;
  final Uint8List rowData;

  MvccRecord({
    required this.xmin,
    required this.xmax,
    required this.rollPtr,
    required this.rowData,
  });

  Uint8List toBytes() {
    final bytes = Uint8List(12 + rowData.length);
    final bd = ByteData.sublistView(bytes);
    bd.setUint32(0, xmin);
    bd.setUint32(4, xmax);
    bd.setUint32(8, rollPtr);
    bytes.setAll(12, rowData);
    return bytes;
  }

  static MvccRecord fromBytes(Uint8List bytes) {
    final bd = ByteData.sublistView(bytes);
    final xmin = bd.getUint32(0);
    final xmax = bd.getUint32(4);
    final rollPtr = bd.getUint32(8);
    final rowData = Uint8List.view(
      bytes.buffer,
      bytes.offsetInBytes + 12,
      bytes.length - 12,
    );
    return MvccRecord(
      xmin: xmin,
      xmax: xmax,
      rollPtr: rollPtr,
      rowData: rowData,
    );
  }
}

class _RecoverTx {
  final String? catalogBackupJson;
  final List<_WalPageRecord> pageRecords = [];
  bool isCommitted = false;
  bool isCorrupted = false;
  _RecoverTx({this.catalogBackupJson});
}
