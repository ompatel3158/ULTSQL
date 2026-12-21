import 'dart:typed_data';
import '../cache/page_cache.dart';

class ToastManager {
  final PageCache cache;
  final String dbDirectory;
  final String tableName;

  static const int _maxToastSize = 256 * 1024 * 1024; // 256 MB safety cap

  ToastManager({
    required this.cache,
    required this.dbDirectory,
    required this.tableName,
  });

  String get filePath => '$dbDirectory/${tableName}_toast.db';

  int writeDataSync(Uint8List data) {
    final pager = cache.getOrCreatePager(filePath);
    int pageCount = pager.getPageCountSync();
    final maxPayload = cache.maxPagePayloadSize;
    final capacity = maxPayload - 6;
    if (capacity <= 0) {
      throw DatabaseIntegrityException(
        'Invalid TOAST page payload capacity ($maxPayload).',
        filePath: filePath,
      );
    }

    int startPageId = pageCount;
    int remaining = data.length;
    int offset = 0;

    while (remaining > 0) {
      final page = cache.pinPageSync(filePath, pageCount);
      cache.logPageBeforeModifySync(filePath, pageCount);
      final bd = page.byteData;

      int chunkLen = remaining > capacity ? capacity : remaining;

      // Next page ID (4 bytes). 0xFFFFFFFF if last page.
      int nextPageId = (remaining > capacity) ? (pageCount + 1) : 0xFFFFFFFF;
      bd.setUint32(0, nextPageId);

      // Chunk length (2 bytes)
      bd.setUint16(4, chunkLen);

      // Payload
      page.data.setRange(6, 6 + chunkLen, data, offset);

      cache.unpinPageSync(filePath, pageCount, isDirty: true);

      offset += chunkLen;
      remaining -= chunkLen;
      pageCount++;
    }

    return startPageId;
  }

  Uint8List readDataSync(int startPageId, int totalSize) {
    if (totalSize < 0 || totalSize > _maxToastSize) {
      throw DatabaseIntegrityException(
        'Invalid TOAST totalSize ($totalSize).',
        pageId: startPageId,
        filePath: filePath,
      );
    }
    if (totalSize == 0) return Uint8List(0);

    final result = Uint8List(totalSize);
    final maxPayload = cache.maxPagePayloadSize;
    final maxChunkLen = maxPayload - 6;
    final visited = <int>{};
    int currentPageId = startPageId;
    int offset = 0;

    while (currentPageId != 0xFFFFFFFF && offset < totalSize) {
      if (!visited.add(currentPageId)) {
        throw DatabaseIntegrityException(
          'Cycle detected in TOAST overflow chain at page $currentPageId.',
          pageId: currentPageId,
          filePath: filePath,
        );
      }
      final pinnedPageId = currentPageId;
      final page = cache.pinPageSync(filePath, pinnedPageId);
      try {
        final bd = page.byteData;
        final nextPageId = bd.getUint32(0);
        final chunkLen = bd.getUint16(4);

        if (chunkLen <= 0 || chunkLen > maxChunkLen || 6 + chunkLen > page.data.length) {
          throw DatabaseIntegrityException(
            'Corrupted TOAST chunk length ($chunkLen, max $maxChunkLen).',
            pageId: pinnedPageId,
            filePath: filePath,
          );
        }
        if (offset + chunkLen > totalSize) {
          throw DatabaseIntegrityException(
            'TOAST overflow exceeds declared totalSize ($totalSize).',
            pageId: pinnedPageId,
            filePath: filePath,
          );
        }

        result.setRange(offset, offset + chunkLen, page.data, 6);
        offset += chunkLen;
        currentPageId = nextPageId;
      } finally {
        cache.unpinPageSync(filePath, pinnedPageId, isDirty: false);
      }
    }

    if (offset != totalSize) {
      throw DatabaseIntegrityException(
        'Truncated TOAST chain: expected $totalSize bytes, read $offset bytes.',
        pageId: startPageId,
        filePath: filePath,
      );
    }

    return result;
  }
}
