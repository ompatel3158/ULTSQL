import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../cache/crypto_security.dart';

class TrigramPosting {
  final int pageId;
  final int slotId;

  const TrigramPosting(this.pageId, this.slotId);

  Map<String, dynamic> toJson() => {'p': pageId, 's': slotId};

  factory TrigramPosting.fromJson(Map<String, dynamic> json) =>
      TrigramPosting(json['p'] as int, json['s'] as int);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TrigramPosting &&
          runtimeType == other.runtimeType &&
          pageId == other.pageId &&
          slotId == other.slotId;

  @override
  int get hashCode => pageId.hashCode ^ slotId.hashCode;
}

/// Inverted Trigram (3-gram) Index for Substring and Wildcard Matching (LIKE '%query%')
class TrigramIndex {
  final String indexPath;
  final bool autoSave;
  final Uint8List? encryptionKey;
  final Uint8List? authKey;
  final Map<String, List<TrigramPosting>> index = {};
  static final Map<String, Map<String, List<TrigramPosting>>> _memoryRegistry =
      {};

  TrigramIndex({
    required this.indexPath,
    this.autoSave = true,
    this.encryptionKey,
    this.authKey,
  });

  /// Extracts all 3-character n-grams from the given text
  static Set<String> extractTrigrams(String text) {
    if (text.isEmpty) return {};
    final lower = text.toLowerCase();
    // Standard trigram padding: two spaces prefix, one space suffix
    final runes = [32, 32, ...lower.runes, 32];
    final trigrams = <String>{};
    for (int i = 0; i <= runes.length - 3; i++) {
      trigrams.add(String.fromCharCodes(runes.sublist(i, i + 3)));
    }
    return trigrams;
  }

  /// Extracts trigrams for query patterns without wildcards (%)
  static Set<String> extractQueryTrigrams(String pattern) {
    final lower = pattern.toLowerCase();
    // Split by wildcards to find contiguous literal substrings
    final segments = lower.split(RegExp(r'[%_]'));
    final trigrams = <String>{};
    for (final seg in segments) {
      final runes = seg.runes.toList();
      for (int i = 0; i <= runes.length - 3; i++) {
        trigrams.add(String.fromCharCodes(runes.sublist(i, i + 3)));
      }
    }
    return trigrams;
  }

  static const List<int> _binMagic = [
    0x55, 0x4c, 0x54, 0x54, 0x52, 0x49, 0x31, 0x00, // 'ULTTRI1\0'
  ];

  static bool _hasMagic(Uint8List bytes) {
    if (bytes.length < 8) return false;
    for (int i = 0; i < 8; i++) {
      if (bytes[i] != _binMagic[i]) return false;
    }
    return true;
  }

  Uint8List _encodeBinary() {
    final bb = BytesBuilder(copy: false)..add(_binMagic);
    final hdr = ByteData(4)..setUint32(0, index.length, Endian.little);
    bb.add(hdr.buffer.asUint8List());
    index.forEach((tri, postings) {
      final tBytes = utf8.encode(tri);
      final meta = ByteData(6)
        ..setUint16(0, tBytes.length, Endian.little)
        ..setUint32(2, postings.length, Endian.little);
      bb.add(meta.buffer.asUint8List());
      bb.add(tBytes);
      final pBuf = Uint8List(postings.length * 6);
      final pBd = ByteData.sublistView(pBuf);
      for (int i = 0; i < postings.length; i++) {
        pBd.setUint32(i * 6, postings[i].pageId, Endian.little);
        pBd.setUint16(i * 6 + 4, postings[i].slotId, Endian.little);
      }
      bb.add(pBuf);
    });
    return bb.takeBytes();
  }

  void _decodePayload(Uint8List plain) {
    if (_hasMagic(plain)) {
      if (plain.length < 12) {
        throw const FormatException('Corrupted Trigram binary header.');
      }
      final bd = ByteData.sublistView(plain);
      final triCount = bd.getUint32(8, Endian.little);
      int pos = 12;
      index.clear();
      for (int i = 0; i < triCount; i++) {
        if (pos + 6 > plain.length) break;
        final tLen = bd.getUint16(pos, Endian.little);
        final pCount = bd.getUint32(pos + 2, Endian.little);
        pos += 6;
        if (pos + tLen + pCount * 6 > plain.length) break;
        final tri = utf8.decode(plain.sublist(pos, pos + tLen));
        pos += tLen;
        final list = <TrigramPosting>[];
        for (int j = 0; j < pCount; j++) {
          list.add(
            TrigramPosting(
              bd.getUint32(pos, Endian.little),
              bd.getUint16(pos + 4, Endian.little),
            ),
          );
          pos += 6;
        }
        index[tri] = list;
      }
      return;
    }
    final data = json.decode(utf8.decode(plain)) as Map<String, dynamic>;
    index.clear();
    data.forEach((tri, postingsList) {
      index[tri] = (postingsList as List)
          .map((p) => TrigramPosting.fromJson(p as Map<String, dynamic>))
          .toList();
    });
  }

  void initSync() {
    if (indexPath.startsWith(':memory:')) {
      final cached = _memoryRegistry[indexPath];
      if (cached != null) {
        index.clear();
        cached.forEach((tri, postings) {
          index[tri] = List.of(postings);
        });
      }
      return;
    }
    if (identical(0, 0.0)) return;
    final file = File(indexPath);
    if (file.existsSync()) {
      final rawBytes = file.readAsBytesSync();
      if (encryptionKey != null && authKey != null) {
        final plain = CryptoSecurity.decryptEnvelopeBytes(
          rawBytes,
          encryptionKey!,
          authKey!,
          'aux:trigram',
          filePath: indexPath,
        );
        _decodePayload(plain);
        return;
      }
      try {
        _decodePayload(rawBytes);
      } catch (_) {}
    }
  }

  void saveSync() {
    if (indexPath.startsWith(':memory:')) {
      final copy = <String, List<TrigramPosting>>{};
      index.forEach((tri, postings) {
        copy[tri] = List.of(postings);
      });
      _memoryRegistry[indexPath] = copy;
      return;
    }
    if (identical(0, 0.0)) return;
    final file = File(indexPath);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    final payload = _encodeBinary();
    final tmpFile = File('$indexPath.tmp');
    if (encryptionKey != null && authKey != null) {
      tmpFile.writeAsBytesSync(
        CryptoSecurity.encryptEnvelopeBytes(
          payload,
          encryptionKey!,
          authKey!,
          'aux:trigram',
        ),
        flush: true,
      );
    } else {
      tmpFile.writeAsBytesSync(payload, flush: true);
    }
    try {
      if (file.existsSync()) file.deleteSync();
      tmpFile.renameSync(indexPath);
    } catch (_) {
      file.writeAsBytesSync(tmpFile.readAsBytesSync(), flush: true);
      try {
        if (tmpFile.existsSync()) tmpFile.deleteSync();
      } catch (_) {}
    }
  }

  void addDocumentSync(String text, int pageId, int slotId) {
    final trigrams = extractTrigrams(text);
    final posting = TrigramPosting(pageId, slotId);
    for (final tri in trigrams) {
      final list = index.putIfAbsent(tri, () => []);
      if (!list.contains(posting)) {
        list.add(posting);
      }
    }
    if (autoSave) saveSync();
  }

  void removeDocumentSync(int pageId, int slotId) {
    final posting = TrigramPosting(pageId, slotId);
    bool changed = false;
    for (final list in index.values) {
      if (list.remove(posting)) {
        changed = true;
      }
    }
    if (changed && autoSave) saveSync();
  }

  /// Searches for candidate postings matching the query pattern.
  /// If no 3-character substring is present in the pattern, returns null (cannot filter with trigrams).
  List<TrigramPosting>? searchSync(String pattern) {
    final queryTrigrams = extractQueryTrigrams(pattern);
    if (queryTrigrams.isEmpty) return null;

    List<TrigramPosting>? candidates;
    for (final tri in queryTrigrams) {
      final postings = index[tri];
      if (postings == null || postings.isEmpty) {
        return []; // Trigram not found anywhere in index => 0 matches
      }
      if (candidates == null) {
        candidates = List<TrigramPosting>.from(postings);
      } else {
        final postingSet = postings.toSet();
        candidates = candidates.where((c) => postingSet.contains(c)).toList();
        if (candidates.isEmpty) return [];
      }
    }
    return candidates ?? [];
  }
}
