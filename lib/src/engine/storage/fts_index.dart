import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../cache/crypto_security.dart';

class PorterStemmer {
  static String stem(String word) {
    word = word.toLowerCase().trim();
    if (word.length < 3) return word;

    // Step 1a
    if (word.endsWith("sses")) {
      word = word.substring(0, word.length - 2);
    } else if (word.endsWith("ies")) {
      word = word.substring(0, word.length - 2) + "i";
    } else if (word.endsWith("ss")) {
      // Do nothing
    } else if (word.endsWith("s") &&
        !word.endsWith("us") &&
        !word.endsWith("is") &&
        !word.endsWith("as")) {
      word = word.substring(0, word.length - 1);
    }

    // Step 1b
    if (word.endsWith("eed")) {
      final stem = word.substring(0, word.length - 3);
      if (_measure(stem) > 0) {
        word = stem + "ee";
      }
    } else if (word.endsWith("ing")) {
      final stem = word.substring(0, word.length - 3);
      if (_containsVowel(stem)) {
        word = _cleanupStep1b(stem);
      }
    } else if (word.endsWith("ed")) {
      final stem = word.substring(0, word.length - 2);
      if (_containsVowel(stem)) {
        word = _cleanupStep1b(stem);
      }
    }

    // Step 1c (y to i)
    if (word.endsWith("y") &&
        _containsVowel(word.substring(0, word.length - 1))) {
      word = word.substring(0, word.length - 1) + "i";
    }

    // Step 2
    if (word.endsWith("ational")) {
      word = _replaceSuffix(word, "ational", "ate");
    } else if (word.endsWith("tional")) {
      word = _replaceSuffix(word, "tional", "tion");
    } else if (word.endsWith("izer")) {
      word = _replaceSuffix(word, "izer", "ize");
    } else if (word.endsWith("alli")) {
      word = _replaceSuffix(word, "alli", "al");
    } else if (word.endsWith("entli")) {
      word = _replaceSuffix(word, "entli", "ent");
    } else if (word.endsWith("eli")) {
      word = _replaceSuffix(word, "eli", "e");
    } else if (word.endsWith("ousli")) {
      word = _replaceSuffix(word, "ousli", "ous");
    } else if (word.endsWith("alism")) {
      word = _replaceSuffix(word, "alism", "al");
    } else if (word.endsWith("ation")) {
      word = _replaceSuffix(word, "ation", "ate");
    } else if (word.endsWith("aliti")) {
      word = _replaceSuffix(word, "aliti", "al");
    } else if (word.endsWith("iviti")) {
      word = _replaceSuffix(word, "iviti", "ive");
    } else if (word.endsWith("biliti")) {
      word = _replaceSuffix(word, "biliti", "ble");
    }

    // Step 3
    if (word.endsWith("icate")) {
      word = _replaceSuffix(word, "icate", "ic");
    } else if (word.endsWith("ative")) {
      word = _replaceSuffix(word, "ative", "");
    } else if (word.endsWith("alize")) {
      word = _replaceSuffix(word, "alize", "al");
    } else if (word.endsWith("iciti")) {
      word = _replaceSuffix(word, "iciti", "ic");
    } else if (word.endsWith("ical")) {
      word = _replaceSuffix(word, "ical", "ic");
    } else if (word.endsWith("ful")) {
      word = _replaceSuffix(word, "ful", "");
    } else if (word.endsWith("ness")) {
      word = _replaceSuffix(word, "ness", "");
    }

    // Step 4
    if (word.endsWith("al") ||
        word.endsWith("ance") ||
        word.endsWith("ence") ||
        word.endsWith("er") ||
        word.endsWith("ic") ||
        word.endsWith("able") ||
        word.endsWith("ible") ||
        word.endsWith("ant") ||
        word.endsWith("ement") ||
        word.endsWith("ment") ||
        word.endsWith("ent")) {
      final suffix = _findSuffix(word, [
        "al",
        "ance",
        "ence",
        "er",
        "ic",
        "able",
        "ible",
        "ant",
        "ement",
        "ment",
        "ent",
      ]);
      final stem = word.substring(0, word.length - suffix.length);
      if (_measure(stem) > 1) {
        word = stem;
      }
    } else if (word.endsWith("ion")) {
      final stem = word.substring(0, word.length - 3);
      if ((stem.endsWith("s") || stem.endsWith("t")) && _measure(stem) > 1) {
        word = stem;
      }
    }

    // Step 5a
    if (word.endsWith("e")) {
      final stem = word.substring(0, word.length - 1);
      final m = _measure(stem);
      if (m > 1 || (m == 1 && !_cvc(stem))) {
        word = stem;
      }
    }

    // Step 5b
    if (word.endsWith("l") && _doubleConsonant(word) && _measure(word) > 1) {
      word = word.substring(0, word.length - 1);
    }

    return word;
  }

  static int _measure(String stem) {
    int count = 0;
    bool vowel = false;
    for (int i = 0; i < stem.length; i++) {
      final isV = _isVowel(stem, i);
      if (isV && !vowel) {
        vowel = true;
      } else if (!isV && vowel) {
        vowel = false;
        count++;
      }
    }
    return count;
  }

  static bool _containsVowel(String stem) {
    for (int i = 0; i < stem.length; i++) {
      if (_isVowel(stem, i)) return true;
    }
    return false;
  }

  static bool _isVowel(String word, int index) {
    final char = word[index];
    if ("aeiou".contains(char)) return true;
    if (char == 'y' && index > 0 && !_isVowel(word, index - 1)) return true;
    return false;
  }

  static String _cleanupStep1b(String stem) {
    if (stem.endsWith("at") || stem.endsWith("bl") || stem.endsWith("iz")) {
      return stem + "e";
    }
    if (_doubleConsonant(stem) &&
        !stem.endsWith("l") &&
        !stem.endsWith("s") &&
        !stem.endsWith("z")) {
      return stem.substring(0, stem.length - 1);
    }
    if (_measure(stem) == 1 && _cvc(stem)) {
      return stem + "e";
    }
    return stem;
  }

  static bool _doubleConsonant(String word) {
    if (word.length < 2) return false;
    final c1 = word[word.length - 1];
    final c2 = word[word.length - 2];
    return c1 == c2 && !"aeiou".contains(c1);
  }

  static bool _cvc(String word) {
    if (word.length < 3) return false;
    final c1 = word[word.length - 1];
    return !_isVowel(word, word.length - 1) &&
        _isVowel(word, word.length - 2) &&
        !_isVowel(word, word.length - 3) &&
        c1 != 'w' &&
        c1 != 'x' &&
        c1 != 'y';
  }

  static String _replaceSuffix(String word, String suffix, String replacement) {
    final stem = word.substring(0, word.length - suffix.length);
    if (_measure(stem) > 0) {
      return stem + replacement;
    }
    return word;
  }

  static String _findSuffix(String word, List<String> suffixes) {
    for (final s in suffixes) {
      if (word.endsWith(s)) return s;
    }
    return "";
  }
}

const Set<String> stopWords = {
  "a",
  "about",
  "above",
  "after",
  "again",
  "against",
  "all",
  "am",
  "an",
  "and",
  "any",
  "are",
  "aren't",
  "as",
  "at",
  "be",
  "because",
  "been",
  "before",
  "being",
  "below",
  "between",
  "both",
  "but",
  "by",
  "can't",
  "cannot",
  "could",
  "couldn't",
  "did",
  "didn't",
  "do",
  "does",
  "doesn't",
  "doing",
  "don't",
  "down",
  "during",
  "each",
  "few",
  "for",
  "from",
  "further",
  "had",
  "hadn't",
  "has",
  "hasn't",
  "have",
  "haven't",
  "having",
  "he",
  "he'd",
  "he'll",
  "he's",
  "her",
  "here",
  "here's",
  "hers",
  "herself",
  "him",
  "himself",
  "his",
  "how",
  "how's",
  "i",
  "i'd",
  "i'll",
  "i'm",
  "i've",
  "if",
  "in",
  "into",
  "is",
  "isn't",
  "it",
  "it's",
  "its",
  "itself",
  "let's",
  "me",
  "more",
  "most",
  "mustn't",
  "my",
  "myself",
  "no",
  "nor",
  "not",
  "of",
  "off",
  "on",
  "once",
  "only",
  "or",
  "other",
  "ought",
  "our",
  "ours",
  "ourselves",
  "out",
  "over",
  "own",
  "same",
  "shan't",
  "she",
  "she'd",
  "she'll",
  "she's",
  "should",
  "shouldn't",
  "so",
  "some",
  "such",
  "than",
  "that",
  "that's",
  "the",
  "their",
  "theirs",
  "them",
  "themselves",
  "then",
  "there",
  "there's",
  "these",
  "they",
  "they'd",
  "they'll",
  "they're",
  "they've",
  "this",
  "those",
  "through",
  "to",
  "too",
  "under",
  "until",
  "up",
  "very",
  "was",
  "wasn't",
  "we",
  "we'd",
  "we'll",
  "we're",
  "we've",
  "were",
  "weren't",
  "what",
  "what's",
  "when",
  "when's",
  "where",
  "where's",
  "which",
  "while",
  "who",
  "who's",
  "whom",
  "why",
  "why's",
  "with",
  "won't",
  "would",
  "wouldn't",
  "you",
  "you'd",
  "you'll",
  "you're",
  "you've",
  "your",
  "yours",
  "yourself",
  "yourselves",
};

final RegExp _nonWordRegex = RegExp(r'[^\p{L}\p{N}\p{M}\s]', unicode: true);
final RegExp _wsRegex = RegExp(r'\s+');
final Map<String, String> _stemCache = {};
const int _maxStemCacheEntries = 16384;

List<String> _tokenizeAndStemUnicode(String text) {
  final cleanText = text.replaceAll(_nonWordRegex, ' ').toLowerCase();
  final tokens = cleanText.split(_wsRegex);
  final List<String> stemmed = [];
  for (int i = 0; i < tokens.length; i++) {
    final t = tokens[i];
    if (t.isEmpty) continue;
    if (stopWords.contains(t)) continue;
    var stemmedWord = _stemCache[t];
    if (stemmedWord == null) {
      stemmedWord = PorterStemmer.stem(t);
      if (_stemCache.length >= _maxStemCacheEntries) {
        _stemCache.clear();
      }
      _stemCache[t] = stemmedWord;
    }
    if (stemmedWord.isNotEmpty) {
      stemmed.add(stemmedWord);
    }
  }
  return stemmed;
}

void _tokenizeAndStemForEach(String text, void Function(String term) onTerm) {
  final len = text.length;
  int start = -1;
  bool hasUpper = false;
  for (int i = 0; i <= len; i++) {
    if (i < len) {
      final c = text.codeUnitAt(i);
      if (c > 127) {
        final list = _tokenizeAndStemUnicode(text);
        for (int k = 0; k < list.length; k++) {
          onTerm(list[k]);
        }
        return;
      }
      final isLower = c >= 97 && c <= 122;
      final isUpper = c >= 65 && c <= 90;
      final isDigit = c >= 48 && c <= 57;
      if (isLower || isUpper || isDigit) {
        if (start == -1) {
          start = i;
          hasUpper = isUpper;
        } else if (isUpper) {
          hasUpper = true;
        }
        continue;
      }
    }
    if (start != -1) {
      final raw = text.substring(start, i);
      final t = hasUpper ? raw.toLowerCase() : raw;
      start = -1;
      hasUpper = false;
      if (!stopWords.contains(t)) {
        var stemmedWord = _stemCache[t];
        if (stemmedWord == null) {
          stemmedWord = PorterStemmer.stem(t);
          if (_stemCache.length >= _maxStemCacheEntries) {
            _stemCache.clear();
          }
          _stemCache[t] = stemmedWord;
        }
        if (stemmedWord.isNotEmpty) {
          onTerm(stemmedWord);
        }
      }
    }
  }
}

List<String> tokenizeAndStem(String text) {
  final List<String> stemmed = [];
  _tokenizeAndStemForEach(text, stemmed.add);
  return stemmed;
}

class FtsPosting {
  final int pageId;
  final int slotId;
  FtsPosting(this.pageId, this.slotId);

  Map<String, dynamic> toJson() => {'p': pageId, 's': slotId};
  factory FtsPosting.fromJson(Map<String, dynamic> json) =>
      FtsPosting(json['p'], json['s']);
}

class FtsIndex {
  final String indexPath;
  final bool autoSave;
  final Uint8List? encryptionKey;
  final Uint8List? authKey;
  final Map<String, List<FtsPosting>> index = {};
  final Map<String, Set<int>> _postingKeys = {};
  final Map<String, int> _postingLastKey = {};
  final Map<String, bool> _postingSorted = {};
  final Map<String, int> _termDocEpoch = {};
  int _docEpoch = 0;

  FtsIndex({
    required this.indexPath,
    this.autoSave = false,
    this.encryptionKey,
    this.authKey,
  });

  static int _packPostingKey(int pageId, int slotId) =>
      (pageId << 16) | (slotId & 0xFFFF);

  Set<int> _keysForTerm(String term, List<FtsPosting> postings) {
    final existing = _postingKeys[term];
    if (existing != null && existing.length == postings.length) {
      return existing;
    }
    final keys = <int>{};
    for (int i = 0; i < postings.length; i++) {
      final p = postings[i];
      keys.add(_packPostingKey(p.pageId, p.slotId));
    }
    _postingKeys[term] = keys;
    return keys;
  }

  static const List<int> _binMagic = [
    0x55, 0x4c, 0x54, 0x46, 0x54, 0x53, 0x31, 0x00, // 'ULTFTS1\0'
  ];

  static bool _hasMagic(Uint8List bytes) {
    if (bytes.length < 8) return false;
    for (int i = 0; i < 8; i++) {
      if (bytes[i] != _binMagic[i]) return false;
    }
    return true;
  }

  Uint8List _encodeBinary() {
    final encodedTerms = <List<int>>[];
    final postingLists = <List<FtsPosting>>[];
    int totalBytes = 12; // 8 magic + 4 termCount
    index.forEach((term, postings) {
      final tBytes = utf8.encode(term);
      encodedTerms.add(tBytes);
      postingLists.add(postings);
      totalBytes += 6 + tBytes.length + postings.length * 6;
    });
    final out = Uint8List(totalBytes);
    out.setRange(0, 8, _binMagic);
    final bd = ByteData.sublistView(out);
    bd.setUint32(8, encodedTerms.length, Endian.little);
    int pos = 12;
    for (int t = 0; t < encodedTerms.length; t++) {
      final tBytes = encodedTerms[t];
      final postings = postingLists[t];
      bd.setUint16(pos, tBytes.length, Endian.little);
      bd.setUint32(pos + 2, postings.length, Endian.little);
      pos += 6;
      out.setRange(pos, pos + tBytes.length, tBytes);
      pos += tBytes.length;
      for (int i = 0; i < postings.length; i++) {
        final p = postings[i];
        bd.setUint32(pos, p.pageId, Endian.little);
        bd.setUint16(pos + 4, p.slotId, Endian.little);
        pos += 6;
      }
    }
    return out;
  }

  void _decodePayload(Uint8List plain) {
    if (_hasMagic(plain)) {
      if (plain.length < 12) {
        throw const FormatException('Corrupted FTS binary header.');
      }
      final bd = ByteData.sublistView(plain);
      final termCount = bd.getUint32(8, Endian.little);
      int pos = 12;
      index.clear();
      _postingKeys.clear();
      _postingLastKey.clear();
      _postingSorted.clear();
      _termDocEpoch.clear();
      _docEpoch = 0;
      for (int i = 0; i < termCount; i++) {
        if (pos + 6 > plain.length) break;
        final tLen = bd.getUint16(pos, Endian.little);
        final pCount = bd.getUint32(pos + 2, Endian.little);
        pos += 6;
        if (pos + tLen + pCount * 6 > plain.length) break;
        final term = utf8.decode(Uint8List.sublistView(plain, pos, pos + tLen));
        pos += tLen;
        final list = <FtsPosting>[];
        bool sorted = true;
        int prevKey = -1;
        for (int j = 0; j < pCount; j++) {
          final pg = bd.getUint32(pos, Endian.little);
          final sl = bd.getUint16(pos + 4, Endian.little);
          pos += 6;
          final k = _packPostingKey(pg, sl);
          if (k <= prevKey) sorted = false;
          prevKey = k;
          list.add(FtsPosting(pg, sl));
        }
        index[term] = list;
        _postingLastKey[term] = prevKey;
        _postingSorted[term] = sorted;
      }
      return;
    }
    final data = json.decode(utf8.decode(plain)) as Map<String, dynamic>;
    index.clear();
    _postingKeys.clear();
    _postingLastKey.clear();
    _postingSorted.clear();
    _termDocEpoch.clear();
    _docEpoch = 0;
    data.forEach((term, postingsList) {
      final list =
          (postingsList as List).map((p) => FtsPosting.fromJson(p)).toList();
      bool sorted = true;
      int prevKey = -1;
      for (int i = 0; i < list.length; i++) {
        final k = _packPostingKey(list[i].pageId, list[i].slotId);
        if (k <= prevKey) sorted = false;
        prevKey = k;
      }
      index[term] = list;
      _postingLastKey[term] = prevKey;
      _postingSorted[term] = sorted;
    });
  }

  void initSync() {
    if (indexPath.startsWith(':memory:') || identical(0, 0.0)) return;
    final file = File(indexPath);
    if (file.existsSync()) {
      final rawBytes = file.readAsBytesSync();
      if (encryptionKey != null && authKey != null) {
        final plain = CryptoSecurity.decryptEnvelopeBytes(
          rawBytes,
          encryptionKey!,
          authKey!,
          'aux:fts',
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
    if (indexPath.startsWith(':memory:') || identical(0, 0.0)) return;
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
          'aux:fts',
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
    final key = _packPostingKey(pageId, slotId);
    _docEpoch++;
    if (_docEpoch >= 0x7FFFFFFF) {
      _termDocEpoch.clear();
      _docEpoch = 1;
    }
    final epoch = _docEpoch;
    _tokenizeAndStemForEach(text, (term) {
      if (_termDocEpoch[term] == epoch) return;
      _termDocEpoch[term] = epoch;
      final list = index[term];
      if (list == null) {
        index[term] = [FtsPosting(pageId, slotId)];
        _postingLastKey[term] = key;
        _postingSorted[term] = true;
        return;
      }
      final lastKey = _postingLastKey[term] ?? -1;
      if (_postingSorted[term] == true && key > lastKey) {
        list.add(FtsPosting(pageId, slotId));
        _postingLastKey[term] = key;
        return;
      }
      if (key == lastKey) return;
      _postingSorted[term] = false;
      final keys = _keysForTerm(term, list);
      if (keys.add(key)) {
        list.add(FtsPosting(pageId, slotId));
        if (key > lastKey) _postingLastKey[term] = key;
      }
    });
    if (autoSave) saveSync();
  }

  /// Galloping (exponential + binary) search in a strictly ascending posting list.
  static int _findSortedPosting(List<FtsPosting> list, int lo, int targetKey) {
    final n = list.length;
    if (lo >= n) return -n - 1;
    final p0 = list[lo];
    final k0 = _packPostingKey(p0.pageId, p0.slotId);
    if (k0 == targetKey) return lo;
    if (k0 > targetKey) return -lo - 1;
    int step = 1;
    int hi = lo + step;
    while (hi < n) {
      final p = list[hi];
      final k = _packPostingKey(p.pageId, p.slotId);
      if (k == targetKey) return hi;
      if (k > targetKey) break;
      lo = hi;
      step <<= 1;
      hi = lo + step;
    }
    if (hi >= n) hi = n - 1;
    int l = lo + 1;
    int r = hi;
    while (l <= r) {
      final mid = (l + r) >> 1;
      final p = list[mid];
      final k = _packPostingKey(p.pageId, p.slotId);
      if (k == targetKey) return mid;
      if (k < targetKey) {
        l = mid + 1;
      } else {
        r = mid - 1;
      }
    }
    return -l - 1;
  }

  List<FtsPosting> searchSync(String query) {
    final terms = tokenizeAndStem(query).toSet();
    if (terms.isEmpty) return [];

    final entries = <(String, List<FtsPosting>)>[];
    bool allSorted = true;
    for (final term in terms) {
      final postings = index[term];
      if (postings == null || postings.isEmpty) {
        return [];
      }
      if (_postingSorted[term] != true) allSorted = false;
      entries.add((term, postings));
    }
    if (entries.length == 1) {
      return List<FtsPosting>.from(entries[0].$2);
    }
    // Intersect smallest (rarest) posting list first.
    entries.sort((a, b) => a.$2.length.compareTo(b.$2.length));
    final smallest = entries[0].$2;
    if (allSorted) {
      final otherLists = <List<FtsPosting>>[
        for (int i = 1; i < entries.length; i++) entries[i].$2,
      ];
      final cursors = List<int>.filled(otherLists.length, 0);
      final results = <FtsPosting>[];
      for (int i = 0; i < smallest.length; i++) {
        final p = smallest[i];
        final key = _packPostingKey(p.pageId, p.slotId);
        bool matchedAll = true;
        for (int s = 0; s < otherLists.length; s++) {
          final pos = _findSortedPosting(otherLists[s], cursors[s], key);
          if (pos >= 0) {
            cursors[s] = pos + 1;
          } else {
            final nextIdx = -pos - 1;
            if (nextIdx >= otherLists[s].length) {
              return results;
            }
            cursors[s] = nextIdx;
            matchedAll = false;
            break;
          }
        }
        if (matchedAll) results.add(p);
      }
      return results;
    }
    final otherSets = <Set<int>>[
      for (int i = 1; i < entries.length; i++)
        _keysForTerm(entries[i].$1, entries[i].$2),
    ];
    final results = <FtsPosting>[];
    for (int i = 0; i < smallest.length; i++) {
      final p = smallest[i];
      final key = _packPostingKey(p.pageId, p.slotId);
      bool matchedAll = true;
      for (int s = 0; s < otherSets.length; s++) {
        if (!otherSets[s].contains(key)) {
          matchedAll = false;
          break;
        }
      }
      if (matchedAll) results.add(p);
    }
    return results;
  }
}
