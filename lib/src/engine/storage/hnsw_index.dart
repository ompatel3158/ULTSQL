import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:ultsql/src/engine/cache/crypto_security.dart';
import 'package:ultsql/src/engine/executor/value.dart';

class HnswNode {
  final int id;
  final DbVector vector;
  final int pageId;
  final int slotId;
  // neighbors[level] contains lists of neighbor node IDs at that level
  final List<List<int>> neighbors;

  HnswNode({
    required this.id,
    required this.vector,
    required this.pageId,
    required this.slotId,
    required this.neighbors,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'vector': vector.value,
    'pageId': pageId,
    'slotId': slotId,
    'neighbors': neighbors,
  };

  factory HnswNode.fromJson(Map<String, dynamic> json) {
    final list = (json['neighbors'] as List)
        .map((l) => List<int>.from(l as List))
        .toList();
    final vecList = List<double>.from(json['vector'] as List);
    return HnswNode(
      id: json['id'],
      vector: DbVector(vecList),
      pageId: json['pageId'],
      slotId: json['slotId'],
      neighbors: list,
    );
  }
}

class HnswIndex {
  final String indexPath;
  final int M;
  final int M0;
  final int efConstruction;
  final int efSearch;
  final double mL;
  bool autoSave;
  String metric;

  final List<HnswNode> nodes = [];
  final Set<int> deletedIds = {};
  int? enterNodeId;
  int enterLevel = -1;
  final Uint8List? encryptionKey;
  final Uint8List? authKey;
  final Random _random = Random(42); // Seeded for deterministic testing

  static const int maxNodes = 10000000;
  static const int maxDim = 16384;
  static const int maxLevels = 64;
  static const int maxNeighborsPerLevel = 4096;

  HnswIndex({
    required this.indexPath,
    this.M = 16,
    this.M0 = 32,
    this.efConstruction = 64,
    this.efSearch = 32,
    this.autoSave = false,
    this.metric = 'euclidean',
    this.encryptionKey,
    this.authKey,
  }) : mL = 1.0 / log(16); // M is 16

  static const List<int> _binMagic = [
    0x55, 0x4c, 0x54, 0x48, 0x4e, 0x53, 0x57, 0x31, // 'ULTHNSW1'
  ];
  static const List<int> _binMagicV2 = [
    0x55, 0x4c, 0x54, 0x48, 0x4e, 0x53, 0x57, 0x32, // 'ULTHNSW2' (with tombstones)
  ];

  static bool _matchesMagic(Uint8List bytes, List<int> magic) {
    if (bytes.length < 8) return false;
    for (int i = 0; i < 8; i++) {
      if (bytes[i] != magic[i]) return false;
    }
    return true;
  }

  static int _metricToCode(String m) {
    switch (m.toLowerCase()) {
      case 'cosine':
        return 1;
      case 'dot':
        return 2;
      default:
        return 0;
    }
  }

  static String _codeToMetric(int code) {
    switch (code) {
      case 1:
        return 'cosine';
      case 2:
        return 'dot';
      default:
        return 'euclidean';
    }
  }

  static bool _hasMagic(Uint8List bytes) {
    if (bytes.length < 8) return false;
    for (int i = 0; i < 8; i++) {
      if (bytes[i] != _binMagic[i]) return false;
    }
    return true;
  }

  Uint8List _encodeBinary() {
    final dim = nodes.isEmpty ? 0 : nodes.first.vector.value.length;
    int totalNeighbors = 0;
    int totalLevels = 0;
    for (final n in nodes) {
      totalLevels += n.neighbors.length;
      for (final lvl in n.neighbors) {
        totalNeighbors += lvl.length;
      }
    }
    final hasTombstones = deletedIds.isNotEmpty;
    final tombstoneBytes = hasTombstones ? (4 + deletedIds.length * 4) : 0;
    // Header: 8 magic + 4 enterNodeId + 4 enterLevel + 1 metric + 4 nodeCount + 4 dim = 25B
    // Per node: 4 id + 4 pageId + 2 slotId + dim*4 float32 + 2 levelCount + levels*2 + neighbors*4
    final byteLen = 25 +
        nodes.length * (12 + dim * 4) +
        totalLevels * 2 +
        totalNeighbors * 4 +
        tombstoneBytes;
    final out = Uint8List(byteLen);
    out.setRange(0, 8, hasTombstones ? _binMagicV2 : _binMagic);
    final bd = ByteData.sublistView(out);
    bd.setInt32(8, enterNodeId ?? -1, Endian.little);
    bd.setInt32(12, enterLevel, Endian.little);
    bd.setUint8(16, _metricToCode(metric));
    bd.setUint32(17, nodes.length, Endian.little);
    bd.setUint32(21, dim, Endian.little);
    int pos = 25;
    for (final n in nodes) {
      bd.setUint32(pos, n.id, Endian.little);
      pos += 4;
      bd.setUint32(pos, n.pageId, Endian.little);
      pos += 4;
      bd.setUint16(pos, n.slotId, Endian.little);
      pos += 2;
      final vec = n.vector.value;
      for (int d = 0; d < dim; d++) {
        bd.setFloat32(pos, d < vec.length ? vec[d] : 0.0, Endian.little);
        pos += 4;
      }
      bd.setUint16(pos, n.neighbors.length, Endian.little);
      pos += 2;
      for (final lvl in n.neighbors) {
        bd.setUint16(pos, lvl.length, Endian.little);
        pos += 2;
        for (final nb in lvl) {
          bd.setUint32(pos, nb, Endian.little);
          pos += 4;
        }
      }
    }
    if (hasTombstones) {
      bd.setUint32(pos, deletedIds.length, Endian.little);
      pos += 4;
      for (final id in deletedIds) {
        bd.setUint32(pos, id, Endian.little);
        pos += 4;
      }
    }
    return out;
  }

  void _decodePayload(Uint8List plain) {
    final isV1 = _hasMagic(plain);
    final isV2 = _matchesMagic(plain, _binMagicV2);
    if (isV1 || isV2) {
      if (plain.length < 25) {
        throw const FormatException('Corrupted HNSW binary header.');
      }
      final bd = ByteData.sublistView(plain);
      final en = bd.getInt32(8, Endian.little);
      enterNodeId = en == -1 ? null : en;
      enterLevel = bd.getInt32(12, Endian.little);
      final decodedMetric = _codeToMetric(bd.getUint8(16));
      if (metric == 'euclidean' && decodedMetric != 'euclidean') {
        metric = decodedMetric;
      }
      final nodeCount = bd.getUint32(17, Endian.little);
      final dim = bd.getUint32(21, Endian.little);
      if (nodeCount > maxNodes) {
        throw FormatException('HNSW nodeCount ($nodeCount) exceeds limit ($maxNodes).');
      }
      if (dim > maxDim) {
        throw FormatException('HNSW dimension ($dim) exceeds limit ($maxDim).');
      }
      final minPayloadBytes = 25 + nodeCount * (12 + dim * 4);
      if (minPayloadBytes < 25 || minPayloadBytes > plain.length) {
        throw const FormatException('HNSW binary header length exceeds file size.');
      }
      int pos = 25;
      nodes.clear();
      deletedIds.clear();
      for (int i = 0; i < nodeCount; i++) {
        if (pos + 12 + dim * 4 > plain.length) {
          throw const FormatException('Truncated HNSW binary node.');
        }
        final id = bd.getUint32(pos, Endian.little);
        pos += 4;
        final pageId = bd.getUint32(pos, Endian.little);
        pos += 4;
        final slotId = bd.getUint16(pos, Endian.little);
        pos += 2;
        final vec = List<double>.generate(dim, (_) {
          final v = bd.getFloat32(pos, Endian.little);
          pos += 4;
          return v;
        }, growable: false);
        final lvlCount = bd.getUint16(pos, Endian.little);
        pos += 2;
        if (lvlCount > maxLevels) {
          throw FormatException('HNSW lvlCount ($lvlCount) exceeds limit ($maxLevels).');
        }
        final neighbors = List<List<int>>.generate(lvlCount, (_) {
          if (pos + 2 > plain.length) {
            throw const FormatException('Truncated HNSW binary level.');
          }
          final nCount = bd.getUint16(pos, Endian.little);
          pos += 2;
          if (nCount > maxNeighborsPerLevel) {
            throw FormatException('HNSW nCount ($nCount) exceeds limit ($maxNeighborsPerLevel).');
          }
          if (pos + nCount * 4 > plain.length) {
            throw const FormatException('Truncated HNSW binary neighbors.');
          }
          return List<int>.generate(nCount, (_) {
            final nb = bd.getUint32(pos, Endian.little);
            pos += 4;
            return nb;
          });
        });
        nodes.add(
          HnswNode(
            id: id,
            vector: DbVector(vec),
            pageId: pageId,
            slotId: slotId,
            neighbors: neighbors,
          ),
        );
      }
      if (isV2 && pos + 4 <= plain.length) {
        final delCount = bd.getUint32(pos, Endian.little);
        pos += 4;
        if (delCount > nodeCount || pos + delCount * 4 > plain.length) {
          throw const FormatException('Corrupted HNSW tombstone section.');
        }
        for (int i = 0; i < delCount; i++) {
          deletedIds.add(bd.getUint32(pos, Endian.little));
          pos += 4;
        }
      }
      return;
    }
    // Backward compatibility with legacy JSON files
    final data = json.decode(utf8.decode(plain));
    nodes.clear();
    for (final item in data['nodes']) {
      nodes.add(HnswNode.fromJson(item));
    }
    enterNodeId = data['enterNodeId'];
    enterLevel = data['enterLevel'];
    if (metric == 'euclidean' && data['metric'] != null) {
      metric = data['metric'];
    }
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
          'aux:hnsw',
          filePath: indexPath,
        );
        _decodePayload(plain);
        return;
      }
      if (rawBytes.isEmpty) return;
      try {
        _decodePayload(rawBytes);
      } on FormatException {
        rethrow;
      } catch (_) {
        // Fallback if legacy file is unreadable
      }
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
          'aux:hnsw',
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

  double _calculateDistance(DbVector a, DbVector b) {
    switch (metric.toLowerCase()) {
      case 'cosine':
        return a.cosineDistanceTo(b);
      case 'dot':
        return -a.dotProductTo(b);
      case 'euclidean':
      default:
        return a.distanceTo(b);
    }
  }

  void insertSync(DbVector vector, int pageId, int slotId) {
    for (final coord in vector.value) {
      if (!coord.isFinite) {
        throw ArgumentError('Vector coordinate must be finite (got $coord)');
      }
    }
    if (nodes.isNotEmpty && vector.value.length != nodes.first.vector.value.length) {
      throw ArgumentError(
        'Vector dimension mismatch: expected ${nodes.first.vector.value.length}, got ${vector.value.length}',
      );
    }
    final effectiveVector = (metric.toLowerCase() == 'cosine') ? vector.normalized() : vector;
    final newNodeId = nodes.length;
    final int level = _getRandomLevel();

    final neighbors = List<List<int>>.generate(level + 1, (_) => []);
    final newNode = HnswNode(
      id: newNodeId,
      vector: effectiveVector,
      pageId: pageId,
      slotId: slotId,
      neighbors: neighbors,
    );
    nodes.add(newNode);

    if (enterNodeId == null) {
      enterNodeId = newNodeId;
      enterLevel = level;
      if (autoSave) {
        saveSync();
      }
      return;
    }

    int currEnterNode = enterNodeId!;
    int currEnterLevel = enterLevel;

    // Phase 1: Search top-down to find closest node at the new node's level
    for (int l = currEnterLevel; l > level; l--) {
      currEnterNode = _searchLayerGreedy(effectiveVector, currEnterNode, l);
    }

    // Phase 2: Insert into levels from min(level, enterLevel) down to 0
    int startLevel = level < currEnterLevel ? level : currEnterLevel;
    List<int> enterNodes = [currEnterNode];

    for (int l = startLevel; l >= 0; l--) {
      final candidates = _searchLayer(effectiveVector, enterNodes, efConstruction, l);
      final selectedNeighbors = _selectNeighbors(
        effectiveVector,
        candidates,
        l == 0 ? M0 : M,
      );
      for (final neighborId in selectedNeighbors) {
        final neighborNode = nodes[neighborId];
        newNode.neighbors[l].add(neighborId);
        neighborNode.neighbors[l].add(newNodeId);
      }
      enterNodes = candidates;
    }

    if (level > enterLevel) {
      enterNodeId = newNodeId;
      enterLevel = level;
    }

    if (autoSave) {
      saveSync();
    }
  }

  int _getRandomLevel() {
    double r = _random.nextDouble();
    if (r == 0) r = 0.0000001;
    return (-log(r) * mL).floor();
  }

  int _searchLayerGreedy(DbVector query, int enterNodeId, int level) {
    int currNodeId = enterNodeId;
    double currDist = _calculateDistance(nodes[currNodeId].vector, query);
    bool changed = true;

    while (changed) {
      changed = false;
      final node = nodes[currNodeId];
      if (level < node.neighbors.length) {
        for (final neighborId in node.neighbors[level]) {
          final dist = _calculateDistance(nodes[neighborId].vector, query);
          if (dist < currDist) {
            currDist = dist;
            currNodeId = neighborId;
            changed = true;
          }
        }
      }
    }
    return currNodeId;
  }

  List<int> _searchLayer(
    DbVector query,
    List<int> enterNodes,
    int ef,
    int level, {
    bool Function(int pageId, int slotId)? filter,
  }) {
    final visited = <int>{...enterNodes};
    // Min-heap of unexplored candidates (closest at index 0)
    final candidates = <_HnswDistance>[];
    // Max-heap of best filtered results (furthest at index 0, bounded to ef)
    final results = <_HnswDistance>[];

    for (final id in enterNodes) {
      final entry = _HnswDistance(
        id,
        _calculateDistance(nodes[id].vector, query),
      );
      _heapPushMin(candidates, entry);
      final node = nodes[id];
      if (filter == null || filter(node.pageId, node.slotId)) {
        _heapPushMax(results, entry);
        if (results.length > ef) {
          _heapPopMax(results);
        }
      }
    }

    while (candidates.isNotEmpty) {
      final curr = _heapPopMin(candidates);

      if (results.length >= ef && curr.distance > results[0].distance) {
        break;
      }

      final node = nodes[curr.id];
      if (level < node.neighbors.length) {
        for (final neighborId in node.neighbors[level]) {
          if (visited.add(neighborId)) {
            final dist = _calculateDistance(nodes[neighborId].vector, query);

            if (results.isEmpty ||
                dist < results[0].distance ||
                results.length < ef) {
              final newDist = _HnswDistance(neighborId, dist);
              _heapPushMin(candidates, newDist);

              final neighborNode = nodes[neighborId];
              if (filter == null ||
                  filter(neighborNode.pageId, neighborNode.slotId)) {
                _heapPushMax(results, newDist);
                if (results.length > ef) {
                  _heapPopMax(results);
                }
              }
            }
          }
        }
      }
    }

    results.sort((a, b) => a.distance.compareTo(b.distance));
    return results.map((r) => r.id).toList();
  }

  static void _heapPushMin(List<_HnswDistance> heap, _HnswDistance item) {
    heap.add(item);
    int i = heap.length - 1;
    while (i > 0) {
      final p = (i - 1) >> 1;
      if (heap[p].distance <= heap[i].distance) break;
      final tmp = heap[p];
      heap[p] = heap[i];
      heap[i] = tmp;
      i = p;
    }
  }

  static _HnswDistance _heapPopMin(List<_HnswDistance> heap) {
    final top = heap[0];
    final last = heap.removeLast();
    if (heap.isNotEmpty) {
      heap[0] = last;
      int i = 0;
      final n = heap.length;
      while (true) {
        final l = (i << 1) + 1;
        final r = l + 1;
        int smallest = i;
        if (l < n && heap[l].distance < heap[smallest].distance) smallest = l;
        if (r < n && heap[r].distance < heap[smallest].distance) smallest = r;
        if (smallest == i) break;
        final tmp = heap[i];
        heap[i] = heap[smallest];
        heap[smallest] = tmp;
        i = smallest;
      }
    }
    return top;
  }

  static void _heapPushMax(List<_HnswDistance> heap, _HnswDistance item) {
    heap.add(item);
    int i = heap.length - 1;
    while (i > 0) {
      final p = (i - 1) >> 1;
      if (heap[p].distance >= heap[i].distance) break;
      final tmp = heap[p];
      heap[p] = heap[i];
      heap[i] = tmp;
      i = p;
    }
  }

  static _HnswDistance _heapPopMax(List<_HnswDistance> heap) {
    final top = heap[0];
    final last = heap.removeLast();
    if (heap.isNotEmpty) {
      heap[0] = last;
      int i = 0;
      final n = heap.length;
      while (true) {
        final l = (i << 1) + 1;
        final r = l + 1;
        int largest = i;
        if (l < n && heap[l].distance > heap[largest].distance) largest = l;
        if (r < n && heap[r].distance > heap[largest].distance) largest = r;
        if (largest == i) break;
        final tmp = heap[i];
        heap[i] = heap[largest];
        heap[largest] = tmp;
        i = largest;
      }
    }
    return top;
  }

  List<int> _selectNeighbors(DbVector query, List<int> candidates, int count) {
    if (candidates.length <= count) return candidates;
    final list = candidates
        .map(
          (id) =>
              _HnswDistance(id, _calculateDistance(nodes[id].vector, query)),
        )
        .toList();
    list.sort((a, b) => a.distance.compareTo(b.distance));
    return list.take(count).map((x) => x.id).toList();
  }

  /// Marks all nodes referencing ([pageId], [slotId]) as tombstoned.
  /// Returns the number of newly tombstoned nodes.
  int markDeleted(int pageId, int slotId) {
    int count = 0;
    for (final n in nodes) {
      if (n.pageId == pageId && n.slotId == slotId && deletedIds.add(n.id)) {
        count++;
      }
    }
    if (count > 0 && autoSave) saveSync();
    return count;
  }

  /// Rebuilds the HNSW graph without tombstoned nodes and persists if [autoSave] is true.
  int compact() {
    if (deletedIds.isEmpty) return 0;
    final live = <({DbVector vector, int pageId, int slotId})>[];
    for (final n in nodes) {
      if (!deletedIds.contains(n.id)) {
        live.add((vector: n.vector, pageId: n.pageId, slotId: n.slotId));
      }
    }
    final removed = deletedIds.length;
    final prevAutoSave = autoSave;
    autoSave = false;
    nodes.clear();
    deletedIds.clear();
    enterNodeId = null;
    enterLevel = -1;
    for (final entry in live) {
      insertSync(entry.vector, entry.pageId, entry.slotId);
    }
    autoSave = prevAutoSave;
    if (autoSave) saveSync();
    return removed;
  }

  List<HnswNode> search(
    DbVector query,
    int k, {
    bool Function(int pageId, int slotId)? filter,
  }) {
    for (final coord in query.value) {
      if (!coord.isFinite) {
        throw ArgumentError('Query vector coordinate must be finite (got $coord)');
      }
    }
    if (nodes.isEmpty || enterNodeId == null) return [];
    if (query.value.length != nodes.first.vector.value.length) {
      throw ArgumentError(
        'Vector dimension mismatch: expected ${nodes.first.vector.value.length}, got ${query.value.length}',
      );
    }
    final effectiveQuery = (metric.toLowerCase() == 'cosine') ? query.normalized() : query;

    int currEnterNode = enterNodeId!;
    int currEnterLevel = enterLevel;

    for (int l = currEnterLevel; l > 0; l--) {
      currEnterNode = _searchLayerGreedy(effectiveQuery, currEnterNode, l);
    }

    final liveFilter = deletedIds.isEmpty
        ? filter
        : (int pageId, int slotId) {
            if (deletedIds.any((id) =>
                id < nodes.length &&
                nodes[id].pageId == pageId &&
                nodes[id].slotId == slotId)) {
              return false;
            }
            return filter == null || filter(pageId, slotId);
          };

    final candidates = _searchLayer(
      effectiveQuery,
      [currEnterNode],
      efSearch > k ? efSearch : k,
      0,
      filter: liveFilter,
    );

    final results = candidates
        .where((id) => !deletedIds.contains(id))
        .map(
          (id) =>
              _HnswDistance(id, _calculateDistance(nodes[id].vector, query)),
        )
        .toList();
    results.sort((a, b) => a.distance.compareTo(b.distance));

    return results.take(k).map((r) => nodes[r.id]).toList();
  }
}

class _HnswDistance {
  final int id;
  final double distance;
  _HnswDistance(this.id, this.distance);
}
