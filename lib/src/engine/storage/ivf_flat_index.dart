import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:ultsql/src/engine/cache/crypto_security.dart';
import 'package:ultsql/src/engine/executor/value.dart';

extension DbVectorDimensions on DbVector {
  int get dimensions => value.length;
}

class IvfFlatNode {
  final DbVector vector;
  final int pageId;
  final int slotId;

  IvfFlatNode({
    required this.vector,
    required this.pageId,
    required this.slotId,
  });

  Map<String, dynamic> toJson() => {
    'vector': vector.value,
    'pageId': pageId,
    'slotId': slotId,
  };

  factory IvfFlatNode.fromJson(Map<String, dynamic> json) {
    final vecList = List<double>.from(json['vector'] as List);
    return IvfFlatNode(
      vector: DbVector(vecList),
      pageId: json['pageId'],
      slotId: json['slotId'],
    );
  }
}

class IvfFlatIndex {
  final String indexPath;
  bool autoSave;
  String metric;
  int numCentroids;
  int nprobe;

  final List<DbVector> centroids = [];
  final Map<int, List<IvfFlatNode>> buckets = {};
  final List<IvfFlatNode> _tempNodes = [];

  int? get expectedDimensions {
    if (centroids.isNotEmpty) return centroids.first.dimensions;
    if (_tempNodes.isNotEmpty) return _tempNodes.first.vector.dimensions;
    for (final b in buckets.values) {
      if (b.isNotEmpty) return b.first.vector.dimensions;
    }
    return null;
  }

  final Uint8List? encryptionKey;
  final Uint8List? authKey;

  IvfFlatIndex({
    required this.indexPath,
    this.numCentroids = 10,
    this.nprobe = 3,
    this.autoSave = true,
    this.metric = 'euclidean',
    this.encryptionKey,
    this.authKey,
  });

  static const List<int> _binMagic = [
    0x55, 0x4c, 0x54, 0x49, 0x56, 0x46, 0x31, 0x00, // 'ULTIVF1\0'
  ];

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
    final dim = expectedDimensions ?? 0;
    int totalBucketNodes = 0;
    for (final list in buckets.values) {
      totalBucketNodes += list.length;
    }
    // Header: 8 magic + 1 metric + 4 numCentroids + 4 nprobe + 4 dim + 4 centCount + 4 bucketCount + 4 tempCount = 33B
    final size = 33 +
        centroids.length * dim * 4 +
        buckets.length * 8 +
        totalBucketNodes * (6 + dim * 4) +
        _tempNodes.length * (6 + dim * 4);
    final out = Uint8List(size);
    out.setRange(0, 8, _binMagic);
    final bd = ByteData.sublistView(out);
    bd.setUint8(8, _metricToCode(metric));
    bd.setUint32(9, numCentroids, Endian.little);
    bd.setUint32(13, nprobe, Endian.little);
    bd.setUint32(17, dim, Endian.little);
    bd.setUint32(21, centroids.length, Endian.little);
    bd.setUint32(25, buckets.length, Endian.little);
    bd.setUint32(29, _tempNodes.length, Endian.little);
    int pos = 33;
    void writeVec(DbVector v) {
      final list = v.value;
      for (int d = 0; d < dim; d++) {
        bd.setFloat32(pos, d < list.length ? list[d] : 0.0, Endian.little);
        pos += 4;
      }
    }
    for (final c in centroids) {
      writeVec(c);
    }
    buckets.forEach((bId, list) {
      bd.setUint32(pos, bId, Endian.little);
      pos += 4;
      bd.setUint32(pos, list.length, Endian.little);
      pos += 4;
      for (final n in list) {
        bd.setUint32(pos, n.pageId, Endian.little);
        pos += 4;
        bd.setUint16(pos, n.slotId, Endian.little);
        pos += 2;
        writeVec(n.vector);
      }
    });
    for (final n in _tempNodes) {
      bd.setUint32(pos, n.pageId, Endian.little);
      pos += 4;
      bd.setUint16(pos, n.slotId, Endian.little);
      pos += 2;
      writeVec(n.vector);
    }
    return out;
  }

  void _decodePayload(Uint8List plain) {
    if (_hasMagic(plain)) {
      if (plain.length < 33) {
        throw const FormatException('Corrupted IVF-Flat binary header.');
      }
      final bd = ByteData.sublistView(plain);
      metric = _codeToMetric(bd.getUint8(8));
      numCentroids = bd.getUint32(9, Endian.little);
      nprobe = bd.getUint32(13, Endian.little);
      final dim = bd.getUint32(17, Endian.little);
      final centCount = bd.getUint32(21, Endian.little);
      final bucketCount = bd.getUint32(25, Endian.little);
      final tempCount = bd.getUint32(29, Endian.little);
      int pos = 33;
      DbVector readVec() {
        final v = List<double>.generate(dim, (_) {
          final f = bd.getFloat32(pos, Endian.little);
          pos += 4;
          return f;
        }, growable: false);
        return DbVector(v);
      }
      centroids.clear();
      for (int i = 0; i < centCount; i++) {
        centroids.add(readVec());
      }
      buckets.clear();
      for (int b = 0; b < bucketCount; b++) {
        final bId = bd.getUint32(pos, Endian.little);
        pos += 4;
        final nCount = bd.getUint32(pos, Endian.little);
        pos += 4;
        final list = <IvfFlatNode>[];
        for (int j = 0; j < nCount; j++) {
          final pid = bd.getUint32(pos, Endian.little);
          pos += 4;
          final sid = bd.getUint16(pos, Endian.little);
          pos += 2;
          list.add(IvfFlatNode(vector: readVec(), pageId: pid, slotId: sid));
        }
        buckets[bId] = list;
      }
      _tempNodes.clear();
      for (int j = 0; j < tempCount; j++) {
        final pid = bd.getUint32(pos, Endian.little);
        pos += 4;
        final sid = bd.getUint16(pos, Endian.little);
        pos += 2;
        _tempNodes.add(IvfFlatNode(vector: readVec(), pageId: pid, slotId: sid));
      }
      return;
    }
    final data = json.decode(utf8.decode(plain));
    if (data['metric'] != null) metric = data['metric'];
    if (data['numCentroids'] != null) numCentroids = data['numCentroids'];
    if (data['nprobe'] != null) nprobe = data['nprobe'];
    centroids.clear();
    if (data['centroids'] != null) {
      for (final c in data['centroids']) {
        centroids.add(DbVector(List<double>.from(c)));
      }
    }
    buckets.clear();
    if (data['buckets'] != null) {
      final bMap = data['buckets'] as Map<String, dynamic>;
      bMap.forEach((key, val) {
        final idx = int.parse(key);
        buckets[idx] = (val as List).map((n) => IvfFlatNode.fromJson(n)).toList();
      });
    }
    _tempNodes.clear();
    if (data['tempNodes'] != null) {
      for (final n in data['tempNodes']) {
        _tempNodes.add(IvfFlatNode.fromJson(n));
      }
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
          'aux:ivf_flat',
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

  void trainAndPartition() {
    if (_tempNodes.isEmpty) return;

    int k = numCentroids;
    if (k > _tempNodes.length) {
      k = _tempNodes.length;
    }
    if (k < 1) k = 1;

    final random = Random(42);
    final tempNodesCopy = List<IvfFlatNode>.from(_tempNodes);
    tempNodesCopy.shuffle(random);

    centroids.clear();
    for (int i = 0; i < k; i++) {
      centroids.add(tempNodesCopy[i].vector);
    }

    // K-Means clustering (10 iterations)
    for (int iter = 0; iter < 10; iter++) {
      final groups = List<List<DbVector>>.generate(k, (_) => []);
      for (final node in _tempNodes) {
        int bestIdx = 0;
        double bestDist = double.infinity;
        for (int i = 0; i < k; i++) {
          final dist = _calculateDistance(node.vector, centroids[i]);
          if (dist < bestDist) {
            bestDist = dist;
            bestIdx = i;
          }
        }
        groups[bestIdx].add(node.vector);
      }

      for (int i = 0; i < k; i++) {
        if (groups[i].isNotEmpty) {
          final dim = groups[i].first.value.length;
          final meanVals = List<double>.filled(dim, 0.0);
          for (final vec in groups[i]) {
            for (int d = 0; d < dim && d < vec.value.length; d++) {
              meanVals[d] += vec.value[d];
            }
          }
          for (int d = 0; d < dim; d++) {
            meanVals[d] /= groups[i].length;
          }
          centroids[i] = DbVector(meanVals);
        } else {
          centroids[i] = _tempNodes[random.nextInt(_tempNodes.length)].vector;
        }
      }
    }

    buckets.clear();
    for (int i = 0; i < k; i++) {
      buckets[i] = [];
    }
    for (final node in _tempNodes) {
      int bestIdx = 0;
      double bestDist = double.infinity;
      for (int i = 0; i < k; i++) {
        final dist = _calculateDistance(node.vector, centroids[i]);
        if (dist < bestDist) {
          bestDist = dist;
          bestIdx = i;
        }
      }
      buckets[bestIdx]!.add(node);
    }

    _tempNodes.clear();
  }

  void saveSync() {
    if (_tempNodes.isNotEmpty) {
      trainAndPartition();
    }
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
          'aux:ivf_flat',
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
    final expDim = expectedDimensions;
    if (expDim != null && vector.dimensions != expDim) {
      throw ArgumentError(
        'Vector dimension mismatch: expected $expDim, got ${vector.dimensions}',
      );
    }
    final node = IvfFlatNode(vector: vector, pageId: pageId, slotId: slotId);
    if (centroids.isEmpty) {
      _tempNodes.add(node);
    } else {
      int bestIdx = 0;
      double bestDist = double.infinity;
      for (int i = 0; i < centroids.length; i++) {
        final dist = _calculateDistance(vector, centroids[i]);
        if (dist < bestDist) {
          bestDist = dist;
          bestIdx = i;
        }
      }
      buckets.putIfAbsent(bestIdx, () => []).add(node);
    }
    if (autoSave) {
      saveSync();
    }
  }

  List<IvfFlatNode> search(
    DbVector query,
    int limit, {
    bool Function(int pageId, int slotId)? filter,
  }) {
    for (final coord in query.value) {
      if (!coord.isFinite) {
        throw ArgumentError('Query vector coordinate must be finite (got $coord)');
      }
    }
    final expDim = expectedDimensions;
    if (expDim != null && query.dimensions != expDim) {
      throw ArgumentError(
        'Vector dimension mismatch: expected $expDim, got ${query.dimensions}',
      );
    }
    if (centroids.isEmpty) {
      final list = <_IvfFlatDistance>[];
      for (final node in _tempNodes) {
        if (filter == null || filter(node.pageId, node.slotId)) {
          list.add(
            _IvfFlatDistance(node, _calculateDistance(node.vector, query)),
          );
        }
      }
      list.sort((a, b) => a.distance.compareTo(b.distance));
      return list.take(limit).map((x) => x.node).toList();
    }

    final centroidDists = <_CentroidDistance>[];
    for (int i = 0; i < centroids.length; i++) {
      centroidDists.add(
        _CentroidDistance(i, _calculateDistance(centroids[i], query)),
      );
    }
    centroidDists.sort((a, b) => a.distance.compareTo(b.distance));

    final probeCentroids = centroidDists
        .take(nprobe)
        .map((x) => x.index)
        .toList();

    final candidates = <_IvfFlatDistance>[];
    for (final cIdx in probeCentroids) {
      final bucketNodes = buckets[cIdx];
      if (bucketNodes != null) {
        for (final node in bucketNodes) {
          if (filter == null || filter(node.pageId, node.slotId)) {
            candidates.add(
              _IvfFlatDistance(node, _calculateDistance(node.vector, query)),
            );
          }
        }
      }
    }

    candidates.sort((a, b) => a.distance.compareTo(b.distance));
    return candidates.take(limit).map((x) => x.node).toList();
  }
}

class _IvfFlatDistance {
  final IvfFlatNode node;
  final double distance;
  _IvfFlatDistance(this.node, this.distance);
}

class _CentroidDistance {
  final int index;
  final double distance;
  _CentroidDistance(this.index, this.distance);
}
