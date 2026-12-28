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
  String _metric;
  int _metricCode;

  String get metric => _metric;
  set metric(String value) {
    _metric = value;
    _metricCode = _metricToCode(value);
  }

  final List<HnswNode> nodes = [];
  final Set<int> deletedIds = {};
  int? enterNodeId;
  int enterLevel = -1;
  final Uint8List? encryptionKey;
  final Uint8List? authKey;
  final Random _random = Random(42); // Seeded for deterministic testing
  Uint32List _visitedEpoch = Uint32List(0);
  int _epoch = 0;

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
    String metric = 'euclidean',
    this.encryptionKey,
    this.authKey,
  }) : _metric = metric,
       _metricCode = _metricToCode(metric),
       mL = 1.0 / log(M <= 1 ? 2 : M);

  int _nextEpoch(int nodeCount) {
    if (_visitedEpoch.length < nodeCount) {
      int cap = _visitedEpoch.isEmpty ? 256 : _visitedEpoch.length;
      while (cap < nodeCount) {
        cap <<= 1;
      }
      _visitedEpoch = Uint32List(cap);
      _epoch = 0;
    }
    _epoch++;
    if (_epoch == 0xFFFFFFFF) {
      _visitedEpoch.fillRange(0, _visitedEpoch.length, 0);
      _epoch = 1;
    }
    return _epoch;
  }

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
      final vec = n.vector.f32;
      if (dim > 0) {
        if (Endian.host == Endian.little && vec.length == dim) {
          out.setRange(pos, pos + dim * 4, vec.buffer.asUint8List(vec.offsetInBytes, dim * 4));
          pos += dim * 4;
        } else {
          for (int d = 0; d < dim; d++) {
            bd.setFloat32(pos, d < vec.length ? vec[d] : 0.0, Endian.little);
            pos += 4;
          }
        }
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
        final vec = Float32List(dim);
        if (dim > 0) {
          if (Endian.host == Endian.little) {
            vec.buffer.asUint8List().setRange(0, dim * 4, plain, pos);
            pos += dim * 4;
          } else {
            for (int d = 0; d < dim; d++) {
              vec[d] = bd.getFloat32(pos, Endian.little);
              pos += 4;
            }
          }
        }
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
            vector: DbVector.fromFloat32(vec),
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

  static double _distSqSimd(Float32x4List a, Float32x4List b) {
    final n = a.length;
    var acc0 = Float32x4.zero();
    var acc1 = Float32x4.zero();
    int i = 0;
    for (; i + 1 < n; i += 2) {
      final d0 = a[i] - b[i];
      final d1 = a[i + 1] - b[i + 1];
      acc0 += d0 * d0;
      acc1 += d1 * d1;
    }
    if (i < n) {
      final d = a[i] - b[i];
      acc0 += d * d;
    }
    acc0 += acc1;
    return acc0.x + acc0.y + acc0.z + acc0.w;
  }

  static double _dotSimd(Float32x4List a, Float32x4List b) {
    final n = a.length;
    var acc0 = Float32x4.zero();
    var acc1 = Float32x4.zero();
    int i = 0;
    for (; i + 1 < n; i += 2) {
      acc0 += a[i] * b[i];
      acc1 += a[i + 1] * b[i + 1];
    }
    if (i < n) {
      acc0 += a[i] * b[i];
    }
    acc0 += acc1;
    return acc0.x + acc0.y + acc0.z + acc0.w;
  }

  /// Fast squared distance for euclidean, (1 - dot) for pre-normalized cosine,
  /// and -dot for dot product; avoids sqrt and redundant bounds checks.
  double _calculateDistance(DbVector a, DbVector b) {
    final v1 = a.value;
    if ((v1.length & 3) == 0) {
      final s1 = a.simd;
      final s2 = b.simd;
      switch (_metricCode) {
        case 1:
          final c = 1.0 - _dotSimd(s1, s2);
          return c < 0.0 ? 0.0 : c;
        case 2:
          return -_dotSimd(s1, s2);
        default:
          return _distSqSimd(s1, s2);
      }
    }
    switch (_metricCode) {
      case 1:
        final c = 1.0 - a.dotProductTo(b);
        return c < 0.0 ? 0.0 : c;
      case 2:
        return -a.dotProductTo(b);
      default:
        return a.distanceSqTo(b);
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
    final effectiveVector = _metricCode == 1
        ? vector.normalized()
        : (vector.value is Float32List
            ? vector
            : DbVector.fromFloat32(Float32List.fromList(vector.value)));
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
      final maxM = l == 0 ? M0 : M;
      final candidates = _searchLayer(effectiveVector, enterNodes, efConstruction, l);
      final selectedNeighbors = _selectNeighborsSimple(
        effectiveVector,
        candidates,
        maxM,
      );
      final newNbList = newNode.neighbors[l];
      for (int i = 0; i < selectedNeighbors.length; i++) {
        final neighborId = selectedNeighbors[i];
        final neighborNode = nodes[neighborId];
        newNbList.add(neighborId);
        while (neighborNode.neighbors.length <= l) {
          neighborNode.neighbors.add(<int>[]);
        }
        final nbList = neighborNode.neighbors[l];
        nbList.add(newNodeId);
        // Lazy bounded pruning keeps hubs from growing unboundedly while
        // preserving long-range recall on high-dimensional graphs.
        final hardCap = maxM << 2;
        if (nbList.length > hardCap) {
          neighborNode.neighbors[l] = _selectNeighborsSimple(
            neighborNode.vector,
            nbList,
            maxM << 1,
          );
        }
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
        final nbList = node.neighbors[level];
        for (int i = 0; i < nbList.length; i++) {
          final neighborId = nbList[i];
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
    final epoch = _nextEpoch(nodes.length);
    final visited = _visitedEpoch;
    final candidates = _IntDistHeap(isMax: false, initialCap: ef < 32 ? 32 : ef);
    final results = _IntDistHeap(isMax: true, initialCap: ef + 2);

    for (int i = 0; i < enterNodes.length; i++) {
      final id = enterNodes[i];
      if (visited[id] == epoch) continue;
      visited[id] = epoch;
      final node = nodes[id];
      final dist = _calculateDistance(node.vector, query);
      candidates.push(id, dist);
      if (filter == null || filter(node.pageId, node.slotId)) {
        results.push(id, dist);
        if (results.length > ef) {
          results.pop();
        }
      }
    }

    while (candidates.length > 0) {
      final currId = candidates.peekId();
      final currDist = candidates.peekDist();
      candidates.pop();

      if (results.length >= ef && currDist > results.peekDist()) {
        break;
      }

      final node = nodes[currId];
      if (level < node.neighbors.length) {
        final nbList = node.neighbors[level];
        for (int i = 0; i < nbList.length; i++) {
          final neighborId = nbList[i];
          if (visited[neighborId] == epoch) continue;
          visited[neighborId] = epoch;
          final neighborNode = nodes[neighborId];
          final dist = _calculateDistance(neighborNode.vector, query);

          if (results.length < ef || dist < results.peekDist()) {
            candidates.push(neighborId, dist);
            if (filter == null ||
                filter(neighborNode.pageId, neighborNode.slotId)) {
              results.push(neighborId, dist);
              if (results.length > ef) {
                results.pop();
              }
            }
          }
        }
      }
    }

    final count = results.length;
    final out = List<int>.filled(count, 0);
    for (int i = count - 1; i >= 0; i--) {
      out[i] = results.peekId();
      results.pop();
    }
    return out;
  }

  List<int> _selectNeighborsSimple(
    DbVector target,
    List<int> candidates,
    int maxM,
  ) {
    final len = candidates.length;
    if (len <= maxM) return List<int>.from(candidates);

    final scored = List<_HnswDistance>.generate(
      len,
      (i) {
        final id = candidates[i];
        return _HnswDistance(id, _calculateDistance(nodes[id].vector, target));
      },
      growable: false,
    );
    scored.sort((a, b) => a.distance.compareTo(b.distance));
    return List<int>.generate(maxM, (i) => scored[i].id);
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
    final effectiveQuery = _metricCode == 1
        ? query.normalized()
        : (query.value is Float32List
            ? query
            : DbVector.fromFloat32(Float32List.fromList(query.value)));

    int currEnterNode = enterNodeId!;
    int currEnterLevel = enterLevel;

    for (int l = currEnterLevel; l > 0; l--) {
      currEnterNode = _searchLayerGreedy(effectiveQuery, currEnterNode, l);
    }

    bool Function(int pageId, int slotId)? liveFilter;
    if (deletedIds.isEmpty) {
      liveFilter = filter;
    } else {
      final deletedKeys = <int>{};
      for (final id in deletedIds) {
        if (id < nodes.length) {
          final n = nodes[id];
          deletedKeys.add((n.pageId << 16) | (n.slotId & 0xFFFF));
        }
      }
      liveFilter = (int pageId, int slotId) {
        if (deletedKeys.contains((pageId << 16) | (slotId & 0xFFFF))) {
          return false;
        }
        return filter == null || filter(pageId, slotId);
      };
    }

    final candidates = _searchLayer(
      effectiveQuery,
      [currEnterNode],
      efSearch > k ? efSearch : k,
      0,
      filter: liveFilter,
    );

    final out = <HnswNode>[];
    for (int i = 0; i < candidates.length && out.length < k; i++) {
      final id = candidates[i];
      if (!deletedIds.contains(id)) {
        out.add(nodes[id]);
      }
    }
    return out;
  }
}

class _IntDistHeap {
  final bool isMax;
  Int32List _ids;
  Float64List _dists;
  int length = 0;

  _IntDistHeap({required this.isMax, int initialCap = 32})
    : _ids = Int32List(initialCap),
      _dists = Float64List(initialCap);

  int peekId() => _ids[0];
  double peekDist() => _dists[0];

  void _grow() {
    final nextCap = _ids.length << 1;
    final nextIds = Int32List(nextCap)..setRange(0, length, _ids);
    final nextDists = Float64List(nextCap)..setRange(0, length, _dists);
    _ids = nextIds;
    _dists = nextDists;
  }

  void push(int id, double dist) {
    if (length == _ids.length) _grow();
    int i = length++;
    _ids[i] = id;
    _dists[i] = dist;
    while (i > 0) {
      final p = (i - 1) >> 1;
      final pd = _dists[p];
      if (isMax ? pd >= dist : pd <= dist) break;
      _ids[i] = _ids[p];
      _dists[i] = pd;
      _ids[p] = id;
      _dists[p] = dist;
      i = p;
    }
  }

  void pop() {
    final last = --length;
    if (last <= 0) return;
    final lid = _ids[last];
    final ldist = _dists[last];
    _ids[0] = lid;
    _dists[0] = ldist;
    int i = 0;
    while (true) {
      final l = (i << 1) + 1;
      if (l >= last) break;
      final r = l + 1;
      int best = i;
      double bestDist = ldist;
      final ld = _dists[l];
      if (isMax ? ld > bestDist : ld < bestDist) {
        best = l;
        bestDist = ld;
      }
      if (r < last) {
        final rd = _dists[r];
        if (isMax ? rd > bestDist : rd < bestDist) {
          best = r;
          bestDist = rd;
        }
      }
      if (best == i) break;
      _ids[i] = _ids[best];
      _dists[i] = bestDist;
      _ids[best] = lid;
      _dists[best] = ldist;
      i = best;
    }
  }
}

class _HnswDistance {
  final int id;
  final double distance;
  _HnswDistance(this.id, this.distance);
}
