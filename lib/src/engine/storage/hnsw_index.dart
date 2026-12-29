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
  /// Adjacency lists per level (`neighbors[level]`).
  /// Note: when owned by an [HnswIndex] with its flat SoA arena active,
  /// level-0 adjacency lives exclusively in the index arena and `neighbors[0]`
  /// is intentionally left empty. Use [HnswIndex.neighborsAt] or call
  /// [HnswIndex.syncArenaToNodes] before reading `neighbors[0]` directly.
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

  /// Nodes indexed by node ID. While the internal flat SoA arena is active,
  /// level-0 adjacency is stored in the arena (not `nodes[i].neighbors[0]`);
  /// call [neighborsAt] or [syncArenaToNodes] to inspect level-0 neighbors.
  final List<HnswNode> nodes = [];
  final Set<int> deletedIds = {};
  int? enterNodeId;
  int enterLevel = -1;
  final Uint8List? encryptionKey;
  final Uint8List? authKey;
  final Random _random = Random(42); // Seeded for deterministic testing
  Uint32List _visitedEpoch = Uint32List(0);
  int _epoch = 0;

  // Flat SoA arena for cache-local SIMD distance, L0 traversal, and 1-bit Hamming diversity
  bool _arenaActive = false;
  int _dim = 0;
  int _strideF = 0; // padded to multiple of 4 floats
  int _stride4 = 0; // _strideF >> 2
  int _arenaCap = 0;
  int _l0HardCap = 0;
  int _l0Stride = 0; // _l0HardCap + 1 ([off] = len)
  int _bitWords = 0;
  Float32List _vecData = Float32List(0);
  Float32x4List _vecSimd = Float32x4List(0);
  Float32List _normSq = Float32List(0);
  Int32List _l0 = Int32List(0);
  Uint32List _bits = Uint32List(0);
  final List<List<List<int>>> _upper = [];

  // Reusable scratch buffers for zero-churn pruning/search
  Float64List _scratchDists = Float64List(256);
  Int32List _scratchOrder = Int32List(256);
  Int32List _scratchTmpNb = Int32List(256);
  Float32List _scratchQF = Float32List(0);
  Float32x4List _scratchQ4 = Float32x4List(0);

  static const int maxNodes = 10000000;
  static const int maxDim = 16384;
  static const int maxLevels = 64;
  static const int maxNeighborsPerLevel = 4096;

  HnswIndex({
    required this.indexPath,
    this.M = 16,
    this.M0 = 32,
    this.efConstruction = 64,
    this.efSearch = 48,
    this.autoSave = false,
    String metric = 'euclidean',
    this.encryptionKey,
    this.authKey,
  }) : _metric = metric,
       _metricCode = _metricToCode(metric),
       mL = 1.0 / log(M <= 1 ? 2 : M);

  void _initArena(int dim, {int initialCap = 256}) {
    _dim = dim;
    _strideF = (dim + 3) & ~3;
    _stride4 = _strideF >> 2;
    _bitWords = (dim + 31) >> 5;
    _l0HardCap = M0 << 2;
    _l0Stride = _l0HardCap + 1;
    _arenaCap = initialCap < 64 ? 64 : initialCap;
    _vecData = Float32List(_arenaCap * _strideF);
    _vecSimd = Float32x4List.view(_vecData.buffer);
    _normSq = Float32List(_arenaCap);
    _l0 = Int32List(_arenaCap * _l0Stride);
    _bits = Uint32List(_arenaCap * _bitWords);
    _upper.clear();
    _scratchQF = Float32List(_strideF);
    _scratchQ4 = Float32x4List.view(_scratchQF.buffer);
    _arenaActive = true;
  }

  void _clearArena() {
    _arenaActive = false;
    _dim = 0;
    _strideF = 0;
    _stride4 = 0;
    _arenaCap = 0;
    _vecData = Float32List(0);
    _vecSimd = Float32x4List(0);
    _normSq = Float32List(0);
    _l0 = Int32List(0);
    _bits = Uint32List(0);
    _upper.clear();
  }

  void _ensureArenaCap(int needed) {
    if (needed <= _arenaCap) return;
    final used = nodes.length;
    int nextCap = _arenaCap < 64 ? 64 : _arenaCap;
    while (nextCap < needed) {
      nextCap <<= 1;
    }
    final nv = Float32List(nextCap * _strideF);
    if (used > 0 && _vecData.isNotEmpty) {
      final copyF = (used < _arenaCap ? used : _arenaCap) * _strideF;
      nv.setRange(0, copyF, _vecData);
    }
    _vecData = nv;
    _vecSimd = Float32x4List.view(_vecData.buffer);

    final nn = Float32List(nextCap);
    if (used > 0 && _normSq.isNotEmpty) {
      nn.setRange(0, used < _arenaCap ? used : _arenaCap, _normSq);
    }
    _normSq = nn;

    final nl0 = Int32List(nextCap * _l0Stride);
    if (used > 0 && _l0.isNotEmpty) {
      nl0.setRange(0, (used < _arenaCap ? used : _arenaCap) * _l0Stride, _l0);
    }
    _l0 = nl0;

    final nb = Uint32List(nextCap * _bitWords);
    if (used > 0 && _bits.isNotEmpty) {
      nb.setRange(0, (used < _arenaCap ? used : _arenaCap) * _bitWords, _bits);
    }
    _bits = nb;
    _arenaCap = nextCap;
  }

  void _rebuildArenaFromNodes() {
    if (nodes.isEmpty) {
      _clearArena();
      return;
    }
    // Check contiguous IDs 0..N-1 (always true for ULTHNSW1/2 files created by HnswIndex)
    for (int i = 0; i < nodes.length; i++) {
      if (nodes[i].id != i) {
        _clearArena();
        return;
      }
    }
    final dim = nodes.first.vector.value.length;
    if (dim == 0) {
      _clearArena();
      return;
    }
    // Check if any level-0 list exceeds _l0HardCap; expand cap if needed
    int maxL0 = M0 << 2;
    for (int i = 0; i < nodes.length; i++) {
      if (nodes[i].neighbors.isNotEmpty && nodes[i].neighbors[0].length > maxL0) {
        maxL0 = nodes[i].neighbors[0].length;
      }
    }
    _initArena(dim, initialCap: nodes.length < 64 ? 64 : nodes.length);
    if (maxL0 > _l0HardCap) {
      _l0HardCap = maxL0;
      _l0Stride = _l0HardCap + 1;
      _l0 = Int32List(_arenaCap * _l0Stride);
    }
    for (int id = 0; id < nodes.length; id++) {
      final n = nodes[id];
      final vec = n.vector.f32;
      final off = id * _strideF;
      double nsq = 0.0;
      final copyLen = vec.length < dim ? vec.length : dim;
      for (int d = 0; d < copyLen; d++) {
        final x = vec[d];
        _vecData[off + d] = x;
        nsq += x * x;
      }
      _normSq[id] = nsq;
      _encodeBits(id, _vecData, off);
      if (n.neighbors.isNotEmpty) {
        final l0List = n.neighbors[0];
        final base = id * _l0Stride;
        final len = l0List.length;
        _l0[base] = len;
        for (int j = 0; j < len; j++) {
          _l0[base + 1 + j] = l0List[j];
        }
        // Keep nodes[id].neighbors[0] consistently empty while arena owns L0
        l0List.clear();
        for (int l = 1; l < n.neighbors.length; l++) {
          while (_upper.length < l) {
            _upper.add([]);
          }
          final u = _upper[l - 1];
          while (u.length <= id) {
            u.add(<int>[]);
          }
          u[id] = n.neighbors[l];
        }
      }
    }
  }

  /// Returns a copy of the neighbor IDs for [nodeId] at [level], reading from
  /// the flat SoA arena when active for level 0.
  List<int> neighborsAt(int nodeId, int level) {
    if (level == 0 && _arenaActive && nodeId >= 0 && nodeId < nodes.length) {
      final base = nodeId * _l0Stride;
      final len = _l0[base];
      return List<int>.generate(len, (i) => _l0[base + 1 + i]);
    }
    final nb = nodes[nodeId].neighbors;
    if (level < 0 || level >= nb.length) return const [];
    return List<int>.from(nb[level]);
  }

  /// Materializes level-0 adjacency lists from the internal SoA arena into
  /// `nodes[i].neighbors[0]` (for inspection or [HnswNode.toJson]).
  void syncArenaToNodes() {
    if (!_arenaActive) return;
    final stride = _l0Stride;
    for (int i = 0; i < nodes.length; i++) {
      final n = nodes[i];
      if (n.neighbors.isEmpty) continue;
      final base = i * stride;
      final len = _l0[base];
      final l0List = n.neighbors[0];
      l0List.clear();
      for (int j = 0; j < len; j++) {
        l0List.add(_l0[base + 1 + j]);
      }
    }
  }

  void _encodeBits(int id, Float32List v, int off) {
    final w = _bitWords;
    final bo = id * w;
    final dim = _dim;
    for (int wi = 0; wi < w; wi++) {
      int word = 0;
      final base = wi << 5;
      final lim = base + 32 < dim ? base + 32 : dim;
      for (int j = base; j < lim; j++) {
        if (v[off + j] >= 0.0) {
          word |= (1 << (j - base));
        }
      }
      _bits[bo + wi] = word;
    }
  }

  @pragma('vm:prefer-inline')
  static int _popcnt32(int x) {
    x = x - ((x >>> 1) & 0x55555555);
    x = (x & 0x33333333) + ((x >>> 2) & 0x33333333);
    x = (x + (x >>> 4)) & 0x0f0f0f0f;
    return ((x * 0x01010101) >>> 24) & 0xff;
  }

  @pragma('vm:prefer-inline')
  int _hamming(int a, int b) {
    final w = _bitWords;
    final oa = a * w;
    final ob = b * w;
    final bits = _bits;
    int s = 0;
    for (int i = 0; i < w; i++) {
      s += _popcnt32(bits[oa + i] ^ bits[ob + i]);
    }
    return s;
  }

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
    final useArenaL0 = _arenaActive && nodes.isNotEmpty;
    for (int i = 0; i < nodes.length; i++) {
      final n = nodes[i];
      totalLevels += n.neighbors.length;
      if (useArenaL0 && n.neighbors.isNotEmpty) {
        totalNeighbors += _l0[i * _l0Stride];
        for (int l = 1; l < n.neighbors.length; l++) {
          totalNeighbors += n.neighbors[l].length;
        }
      } else {
        for (final lvl in n.neighbors) {
          totalNeighbors += lvl.length;
        }
      }
    }
    final hasTombstones = deletedIds.isNotEmpty;
    final tombstoneBytes = hasTombstones ? (4 + deletedIds.length * 4) : 0;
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
    for (int i = 0; i < nodes.length; i++) {
      final n = nodes[i];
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
      for (int l = 0; l < n.neighbors.length; l++) {
        if (l == 0 && useArenaL0) {
          final base = i * _l0Stride;
          final len = _l0[base];
          bd.setUint16(pos, len, Endian.little);
          pos += 2;
          for (int j = 0; j < len; j++) {
            bd.setUint32(pos, _l0[base + 1 + j], Endian.little);
            pos += 4;
          }
        } else {
          final lvl = n.neighbors[l];
          bd.setUint16(pos, lvl.length, Endian.little);
          pos += 2;
          for (final nb in lvl) {
            bd.setUint32(pos, nb, Endian.little);
            pos += 4;
          }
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
      _rebuildArenaFromNodes();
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
    _rebuildArenaFromNodes();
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

  @pragma('vm:prefer-inline')
  double _arenaDist(int a, int b) {
    final s4 = _stride4;
    final offA = a * s4;
    final offB = b * s4;
    final v4 = _vecSimd;
    var acc0 = Float32x4.zero();
    var acc1 = Float32x4.zero();
    var acc2 = Float32x4.zero();
    var acc3 = Float32x4.zero();
    int i = 0;
    for (; i + 3 < s4; i += 4) {
      acc0 += v4[offA + i] * v4[offB + i];
      acc1 += v4[offA + i + 1] * v4[offB + i + 1];
      acc2 += v4[offA + i + 2] * v4[offB + i + 2];
      acc3 += v4[offA + i + 3] * v4[offB + i + 3];
    }
    for (; i < s4; i++) {
      acc0 += v4[offA + i] * v4[offB + i];
    }
    acc0 = (acc0 + acc1) + (acc2 + acc3);
    final dot = acc0.x + acc0.y + acc0.z + acc0.w;
    if (_metricCode == 1) {
      final c = 1.0 - dot;
      return c < 0.0 ? 0.0 : c;
    }
    if (_metricCode == 2) {
      return -dot;
    }
    final sumNorm = _normSq[a] + _normSq[b];
    final d = sumNorm - 2.0 * dot;
    if (d > sumNorm * 0.01) return d;
    // Exact fallback near cancellation
    var d0 = Float32x4.zero();
    var d1 = Float32x4.zero();
    i = 0;
    for (; i + 1 < s4; i += 2) {
      final t0 = v4[offA + i] - v4[offB + i];
      final t1 = v4[offA + i + 1] - v4[offB + i + 1];
      d0 += t0 * t0;
      d1 += t1 * t1;
    }
    if (i < s4) {
      final t = v4[offA + i] - v4[offB + i];
      d0 += t * t;
    }
    d0 += d1;
    return d0.x + d0.y + d0.z + d0.w;
  }

  @pragma('vm:prefer-inline')
  double _arenaDistQuery(int a, Float32x4List q4, double qNorm) {
    final s4 = _stride4;
    final offA = a * s4;
    final v4 = _vecSimd;
    var acc0 = Float32x4.zero();
    var acc1 = Float32x4.zero();
    var acc2 = Float32x4.zero();
    var acc3 = Float32x4.zero();
    int i = 0;
    for (; i + 3 < s4; i += 4) {
      acc0 += v4[offA + i] * q4[i];
      acc1 += v4[offA + i + 1] * q4[i + 1];
      acc2 += v4[offA + i + 2] * q4[i + 2];
      acc3 += v4[offA + i + 3] * q4[i + 3];
    }
    for (; i < s4; i++) {
      acc0 += v4[offA + i] * q4[i];
    }
    acc0 = (acc0 + acc1) + (acc2 + acc3);
    final dot = acc0.x + acc0.y + acc0.z + acc0.w;
    if (_metricCode == 1) {
      final c = 1.0 - dot;
      return c < 0.0 ? 0.0 : c;
    }
    if (_metricCode == 2) {
      return -dot;
    }
    final sumNorm = _normSq[a] + qNorm;
    final d = sumNorm - 2.0 * dot;
    if (d > sumNorm * 0.01) return d;
    var d0 = Float32x4.zero();
    var d1 = Float32x4.zero();
    i = 0;
    for (; i + 1 < s4; i += 2) {
      final t0 = v4[offA + i] - q4[i];
      final t1 = v4[offA + i + 1] - q4[i + 1];
      d0 += t0 * t0;
      d1 += t1 * t1;
    }
    if (i < s4) {
      final t = v4[offA + i] - q4[i];
      d0 += t * t;
    }
    d0 += d1;
    return d0.x + d0.y + d0.z + d0.w;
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

    if (!_arenaActive && newNodeId == 0 && effectiveVector.value.isNotEmpty) {
      _initArena(effectiveVector.value.length);
    }

    if (_arenaActive) {
      _ensureArenaCap(newNodeId + 1);
      final vec = effectiveVector.f32;
      final off = newNodeId * _strideF;
      double nsq = 0.0;
      for (int d = 0; d < _dim; d++) {
        final x = vec[d];
        _vecData[off + d] = x;
        nsq += x * x;
      }
      _normSq[newNodeId] = nsq;
      _encodeBits(newNodeId, _vecData, off);
      _l0[newNodeId * _l0Stride] = 0;
      for (int l = 1; l <= level; l++) {
        while (_upper.length < l) {
          _upper.add([]);
        }
        final u = _upper[l - 1];
        while (u.length <= newNodeId) {
          u.add(<int>[]);
        }
        u[newNodeId] = neighbors[l];
      }
    }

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

    if (_arenaActive) {
      final q4 = Float32x4List.view(_vecData.buffer, newNodeId * _strideF * 4, _stride4);
      final qNorm = _normSq[newNodeId];
      for (int l = currEnterLevel; l > level; l--) {
        currEnterNode = _searchLayerGreedyArena(q4, qNorm, currEnterNode, l);
      }

      final startLevel = level < currEnterLevel ? level : currEnterLevel;
      final l0Stride = _l0Stride;
      final hardCap0 = _l0HardCap;
      for (int l = startLevel; l >= 0; l--) {
        final maxM = l == 0 ? M0 : M;
        final candidates = _searchLayerArena(q4, qNorm, currEnterNode, efConstruction, l, null);
        if (candidates.isNotEmpty) {
          currEnterNode = candidates[0];
        }
        final selectedNeighbors = _selectNeighborsBitHeuristic(
          newNodeId,
          candidates,
          candidates.length,
          maxM,
        );
        final sLen = selectedNeighbors.length;
        if (l == 0) {
          final base = newNodeId * l0Stride;
          for (int i = 0; i < sLen; i++) {
            _l0[base + 1 + i] = selectedNeighbors[i];
          }
          _l0[base] = sLen;
          final target = maxM << 1;
          for (int i = 0; i < sLen; i++) {
            final nbId = selectedNeighbors[i];
            final nbBase = nbId * l0Stride;
            final nbLen = _l0[nbBase];
            if (nbLen < hardCap0) {
              _l0[nbBase + 1 + nbLen] = newNodeId;
              _l0[nbBase] = nbLen + 1;
            } else {
              if (_scratchTmpNb.length < nbLen + 1) {
                _scratchTmpNb = Int32List(nbLen + 1);
              }
              for (int j = 0; j < nbLen; j++) {
                _scratchTmpNb[j] = _l0[nbBase + 1 + j];
              }
              _scratchTmpNb[nbLen] = newNodeId;
              final pruned = _selectNeighborsBitHeuristic(
                nbId,
                _scratchTmpNb,
                nbLen + 1,
                target,
              );
              final pLen = pruned.length;
              for (int j = 0; j < pLen; j++) {
                _l0[nbBase + 1 + j] = pruned[j];
              }
              _l0[nbBase] = pLen;
            }
          }
        } else {
          final u = _upper[l - 1];
          final newNbList = neighbors[l];
          final hardCap = maxM << 2;
          final target = maxM << 1;
          for (int i = 0; i < sLen; i++) {
            final nbId = selectedNeighbors[i];
            newNbList.add(nbId);
            final nbNode = nodes[nbId];
            while (nbNode.neighbors.length <= l) {
              nbNode.neighbors.add(<int>[]);
            }
            while (u.length <= nbId) {
              u.add(<int>[]);
            }
            final nbList = nbNode.neighbors[l];
            nbList.add(newNodeId);
            u[nbId] = nbList;
            if (nbList.length > hardCap) {
              final pruned = _selectNeighborsBitHeuristic(
                nbId,
                nbList,
                nbList.length,
                target,
              );
              nbNode.neighbors[l] = pruned;
              u[nbId] = pruned;
            }
          }
        }
      }
    } else {
      for (int l = currEnterLevel; l > level; l--) {
        currEnterNode = _searchLayerGreedy(effectiveVector, currEnterNode, l);
      }

      final startLevel = level < currEnterLevel ? level : currEnterLevel;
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

  int _searchLayerGreedyArena(Float32x4List q4, double qNorm, int enterId, int level) {
    int curr = enterId;
    double currDist = _arenaDistQuery(curr, q4, qNorm);
    bool changed = true;
    final l0Stride = _l0Stride;
    while (changed) {
      changed = false;
      if (level == 0) {
        final base = curr * l0Stride;
        final len = _l0[base];
        for (int i = 0; i < len; i++) {
          final nb = _l0[base + 1 + i];
          final d = _arenaDistQuery(nb, q4, qNorm);
          if (d < currDist) {
            currDist = d;
            curr = nb;
            changed = true;
          }
        }
      } else if (level - 1 < _upper.length) {
        final u = _upper[level - 1];
        if (curr < u.length) {
          final nbList = u[curr];
          for (int i = 0; i < nbList.length; i++) {
            final nb = nbList[i];
            final d = _arenaDistQuery(nb, q4, qNorm);
            if (d < currDist) {
              currDist = d;
              curr = nb;
              changed = true;
            }
          }
        }
      }
    }
    return curr;
  }

  List<int> _searchLayerArena(
    Float32x4List q4,
    double qNorm,
    int enterId,
    int ef,
    int level,
    bool Function(int pageId, int slotId)? filter,
  ) {
    final epoch = _nextEpoch(nodes.length);
    final visited = _visitedEpoch;
    final candidates = _IntDistHeap(isMax: false, initialCap: ef < 32 ? 32 : ef);
    final results = _IntDistHeap(isMax: true, initialCap: ef + 2);

    visited[enterId] = epoch;
    final eDist = _arenaDistQuery(enterId, q4, qNorm);
    candidates.push(enterId, eDist);
    final eNode = nodes[enterId];
    if (filter == null || filter(eNode.pageId, eNode.slotId)) {
      results.push(enterId, eDist);
    }

    final l0Stride = _l0Stride;
    while (candidates.length > 0) {
      final currId = candidates.peekId();
      final currDist = candidates.peekDist();
      candidates.pop();

      if (results.length >= ef && currDist > results.peekDist()) {
        break;
      }

      if (level == 0) {
        final base = currId * l0Stride;
        final len = _l0[base];
        for (int i = 0; i < len; i++) {
          final nbId = _l0[base + 1 + i];
          if (visited[nbId] == epoch) continue;
          visited[nbId] = epoch;
          final dist = _arenaDistQuery(nbId, q4, qNorm);
          if (results.length < ef || dist < results.peekDist()) {
            candidates.push(nbId, dist);
            if (filter == null || filter(nodes[nbId].pageId, nodes[nbId].slotId)) {
              results.push(nbId, dist);
              if (results.length > ef) results.pop();
            }
          }
        }
      } else if (level - 1 < _upper.length) {
        final u = _upper[level - 1];
        if (currId < u.length) {
          final nbList = u[currId];
          for (int i = 0; i < nbList.length; i++) {
            final nbId = nbList[i];
            if (visited[nbId] == epoch) continue;
            visited[nbId] = epoch;
            final dist = _arenaDistQuery(nbId, q4, qNorm);
            if (results.length < ef || dist < results.peekDist()) {
              candidates.push(nbId, dist);
              if (filter == null || filter(nodes[nbId].pageId, nodes[nbId].slotId)) {
                results.push(nbId, dist);
                if (results.length > ef) results.pop();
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

  /// Fast RNG diversity heuristic using packed 1-bit sign Hamming distances
  /// (32 dims per XOR + SWAR popcount32) with exact distance ordering and keepPrunedConnections.
  List<int> _selectNeighborsBitHeuristic(
    int targetId,
    List<int> candidates,
    int len,
    int maxM,
  ) {
    if (len <= maxM) {
      return List<int>.generate(len, (i) => candidates[i], growable: true);
    }
    if (_scratchDists.length < len) {
      int nc = _scratchDists.length;
      while (nc < len) nc <<= 1;
      _scratchDists = Float64List(nc);
      _scratchOrder = Int32List(nc);
    }
    final dists = _scratchDists;
    final order = _scratchOrder;
    for (int i = 0; i < len; i++) {
      dists[i] = _arenaDist(targetId, candidates[i]);
      order[i] = i;
    }
    // Insertion sort is faster for tiny arrays; quick sort fallback for larger lists
    _sortOrderByDist(order, dists, 0, len - 1);

    final limit = len < (maxM << 1) ? len : (maxM << 1);
    final selected = <int>[];
    final discarded = <int>[];
    for (int oi = 0; oi < limit && selected.length < maxM; oi++) {
      final e = candidates[order[oi]];
      final dTarget = _hamming(targetId, e);
      bool ok = true;
      for (int j = 0; j < selected.length; j++) {
        if (_hamming(e, selected[j]) < dTarget) {
          ok = false;
          break;
        }
      }
      if (ok) {
        selected.add(e);
      } else {
        discarded.add(e);
      }
    }
    for (int i = 0; i < discarded.length && selected.length < maxM; i++) {
      selected.add(discarded[i]);
    }
    return selected;
  }

  static void _sortOrderByDist(Int32List order, Float64List dists, int lo, int hi) {
    if (hi - lo < 16) {
      for (int i = lo + 1; i <= hi; i++) {
        final keyIdx = order[i];
        final keyD = dists[keyIdx];
        int j = i - 1;
        while (j >= lo && dists[order[j]] > keyD) {
          order[j + 1] = order[j];
          j--;
        }
        order[j + 1] = keyIdx;
      }
      return;
    }
    final mid = (lo + hi) >> 1;
    final pivotD = dists[order[mid]];
    int i = lo;
    int j = hi;
    while (i <= j) {
      while (dists[order[i]] < pivotD) i++;
      while (dists[order[j]] > pivotD) j--;
      if (i <= j) {
        final t = order[i];
        order[i] = order[j];
        order[j] = t;
        i++;
        j--;
      }
    }
    if (lo < j) _sortOrderByDist(order, dists, lo, j);
    if (i < hi) _sortOrderByDist(order, dists, i, hi);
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
    _clearArena();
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

    int currEnterNode = enterNodeId!;
    final int currEnterLevel = enterLevel;
    final List<int> candidates;

    if (_arenaActive) {
      final qf = effectiveQuery.f32;
      double qNorm = 0.0;
      for (int d = 0; d < _dim; d++) {
        final x = qf[d];
        _scratchQF[d] = x;
        qNorm += x * x;
      }
      final q4 = _scratchQ4;
      for (int l = currEnterLevel; l > 0; l--) {
        currEnterNode = _searchLayerGreedyArena(q4, qNorm, currEnterNode, l);
      }
      candidates = _searchLayerArena(
        q4,
        qNorm,
        currEnterNode,
        efSearch > k ? efSearch : k,
        0,
        liveFilter,
      );
    } else {
      for (int l = currEnterLevel; l > 0; l--) {
        currEnterNode = _searchLayerGreedy(effectiveQuery, currEnterNode, l);
      }
      candidates = _searchLayer(
        effectiveQuery,
        [currEnterNode],
        efSearch > k ? efSearch : k,
        0,
        filter: liveFilter,
      );
    }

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
