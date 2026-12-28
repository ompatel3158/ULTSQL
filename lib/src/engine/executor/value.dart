import 'dart:convert';
import 'dart:typed_data';
import 'dart:math' as math;
import 'dart:collection';
import '../parser/ast.dart';

/// Base class representing strongly-typed column values in UltSQL.
abstract class DbValue implements Comparable<DbValue> {
  const DbValue();
  DataType get type;
  dynamic get value;

  Uint8List toBytes();

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! DbValue) return false;
    if (type != other.type) return false;
    if (this is DbNull && other is DbNull) return true;
    if (this is DbInt && other is DbInt) return value == other.value;
    if (this is DbDouble && other is DbDouble) return value == other.value;
    if (this is DbText && other is DbText) return value == other.value;
    if (this is DbVector && other is DbVector) {
      final v1 = value;
      final v2 = other.value;
      if (v1.length != v2.length) return false;
      for (int i = 0; i < v1.length; i++) {
        if (v1[i] != v2[i]) return false;
      }
      return true;
    }
    if (this is DbJson && other is DbJson) {
      return toString() == other.toString();
    }
    if (this is DbBool && other is DbBool) return value == other.value;
    if (this is DbUuid && other is DbUuid) return value == other.value;
    if (this is DbDateTime && other is DbDateTime) return value == other.value;
    if (this is DbBlob && other is DbBlob) return value == other.value;
    if (this is DbDecimal && other is DbDecimal) return value == other.value;
    return false;
  }

  @override
  int get hashCode {
    if (this is DbNull) return 0;
    if (this is DbInt) return value.hashCode;
    if (this is DbDouble) return value.hashCode;
    if (this is DbText) return value.hashCode;
    if (this is DbVector) {
      int hash = 17;
      for (final val in value) {
        hash = 37 * hash + val.hashCode;
      }
      return hash;
    }
    if (this is DbJson) {
      return toString().hashCode;
    }
    if (this is DbBool) return value.hashCode;
    if (this is DbUuid) return value.hashCode;
    if (this is DbDateTime) return value.hashCode;
    if (this is DbBlob) return value.hashCode;
    if (this is DbDecimal) return value.hashCode;
    return 0;
  }

  static DbValue fromBytes(ByteData data, int offset, int length) {
    if (length == 0) return const DbNull();
    final typeCode = data.getUint8(offset);
    final valOffset = offset + 1;
    final valLen = length - 1;

    switch (typeCode) {
      case 0:
        return const DbNull();
      case 1:
        switch (valLen) {
          case 8:
            return DbInt(data.getInt64(valOffset));
          case 4:
            return DbInt(data.getInt32(valOffset));
          case 2:
            return DbInt(data.getInt16(valOffset));
          case 1:
            return DbInt(data.getInt8(valOffset));
        }
        throw FormatException('Invalid DbInt length: $valLen');
      case 2:
        return DbDouble(data.getFloat64(valOffset));
      case 3:
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes + valOffset,
          valLen,
        );
        for (int i = 0; i < valLen; i++) {
          if (bytes[i] >= 0x80) {
            return DbText(utf8.decode(bytes));
          }
        }
        return DbText(String.fromCharCodes(bytes));
      case 4:
        final count = valLen ~/ 8;
        final list = List<double>.generate(
          count,
          (i) => data.getFloat64(valOffset + i * 8),
        );
        return DbVector(list);
      case 5:
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes + valOffset,
          valLen,
        );
        return DbJson.fromBytes(bytes);
      case 8:
        return DbBool(data.getUint8(valOffset) != 0);
      case 9:
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes + valOffset,
          valLen,
        );
        return DbUuid(utf8.decode(bytes));
      case 10:
        return DbDateTime(
          DateTime.fromMillisecondsSinceEpoch(data.getInt64(valOffset)),
        );
      case 11:
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes + valOffset,
          valLen,
        );
        return DbBlob(Uint8List.fromList(bytes));
      case 12:
        return DbDecimal(data.getFloat64(valOffset));
      default:
        return DbNull();
    }
  }

  static DbValue parseLiteral(dynamic val) {
    if (val == null) return DbNull();
    if (val is bool) return DbBool(val);
    if (val is DateTime) return DbDateTime(val);
    if (val is Uint8List) return DbBlob(val);
    if (val is int) {
      if (val >= -100 && val <= 1000) {
        return DbInt._smallIntCache[val + 100];
      }
      return DbInt(val);
    }
    if (val is double) return DbDouble(val);
    if (val is num) return DbDouble(val.toDouble());
    if (val is String) return DbText(val);
    if (val is List<double>) return DbVector(val);
    if (val is List) {
      // Could be vector elements parsed as dynamic list of nums
      if (val.every((e) => e is num)) {
        return DbVector(val.map((e) => (e as num).toDouble()).toList());
      }
      return DbJson(val);
    }
    if (val is Map) return DbJson(val);
    return DbText(val.toString());
  }

  // Operators
  DbValue operator +(DbValue other);
  DbValue operator -(DbValue other);
  DbValue operator *(DbValue other);
  DbValue operator /(DbValue other);
  DbValue concat(DbValue other);
}

/// Represents a SQL NULL value.
class DbNull extends DbValue {
  const DbNull();

  @override
  DataType get type => DataType.text; // Default fallback
  @override
  Null get value => null;

  @override
  Uint8List toBytes() {
    final buffer = Uint8List(1);
    buffer[0] = 0;
    return buffer;
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbNull) return 0;
    return -1; // Nulls sort first
  }

  @override
  DbValue operator +(DbValue other) => DbNull();
  @override
  DbValue operator -(DbValue other) => DbNull();
  @override
  DbValue operator *(DbValue other) => DbNull();
  @override
  DbValue operator /(DbValue other) => DbNull();
  @override
  DbValue concat(DbValue other) => DbNull();

  @override
  String toString() => 'NULL';
}

/// Represents an 8-bit to 64-bit integer database value.
class DbInt extends DbValue {
  @override
  final int value;
  @override
  DataType get type => DataType.integer;

  const DbInt._(this.value);

  static final DbInt zero = DbInt._(0);
  static final DbInt one = DbInt._(1);
  static final List<DbInt> _smallIntCache = List.generate(
    1101,
    (i) => DbInt._(i - 100),
  );

  factory DbInt(int value) {
    if (value == 0) return zero;
    if (value == 1) return one;
    if (value >= -100 && value <= 1000) {
      return _smallIntCache[value + 100];
    }
    return DbInt._(value);
  }

  @override
  Uint8List toBytes() {
    if (value >= -128 && value <= 127) {
      final buffer = Uint8List(2);
      buffer[0] = 1;
      ByteData.sublistView(buffer).setInt8(1, value);
      return buffer;
    } else if (value >= -32768 && value <= 32767) {
      final buffer = Uint8List(3);
      final data = ByteData.sublistView(buffer);
      data.setUint8(0, 1);
      data.setInt16(1, value);
      return buffer;
    } else if (value >= -2147483648 && value <= 2147483647) {
      final buffer = Uint8List(5);
      final data = ByteData.sublistView(buffer);
      data.setUint8(0, 1);
      data.setInt32(1, value);
      return buffer;
    } else {
      final buffer = Uint8List(9);
      final data = ByteData.sublistView(buffer);
      data.setUint8(0, 1);
      data.setInt64(1, value);
      return buffer;
    }
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbNull) return 1;
    if (other is DbInt) return value.compareTo(other.value);
    if (other is DbDouble) return value.toDouble().compareTo(other.value);
    return toString().compareTo(other.toString());
  }

  @override
  DbValue operator +(DbValue other) {
    if (other is DbInt) return DbInt(value + other.value);
    if (other is DbDouble) return DbDouble(value + other.value);
    return DbNull();
  }

  @override
  DbValue operator -(DbValue other) {
    if (other is DbInt) return DbInt(value - other.value);
    if (other is DbDouble) return DbDouble(value - other.value);
    return DbNull();
  }

  @override
  DbValue operator *(DbValue other) {
    if (other is DbInt) return DbInt(value * other.value);
    if (other is DbDouble) return DbDouble(value * other.value);
    return DbNull();
  }

  @override
  DbValue operator /(DbValue other) {
    if (other is DbInt) return DbDouble(value / other.value);
    if (other is DbDouble) return DbDouble(value / other.value);
    return DbNull();
  }

  @override
  DbValue concat(DbValue other) => DbText(toString() + other.toString());

  @override
  String toString() => value.toString();
}

/// Represents a double precision floating-point database value.
class DbDouble extends DbValue {
  @override
  final double value;
  @override
  DataType get type => DataType.double;

  DbDouble(this.value);

  @override
  Uint8List toBytes() {
    final buffer = Uint8List(9);
    final data = ByteData.sublistView(buffer);
    data.setUint8(0, 2);
    data.setFloat64(1, value);
    return buffer;
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbNull) return 1;
    if (other is DbInt) return value.compareTo(other.value.toDouble());
    if (other is DbDouble) return value.compareTo(other.value);
    return toString().compareTo(other.toString());
  }

  @override
  DbValue operator +(DbValue other) {
    if (other is DbInt) return DbDouble(value + other.value);
    if (other is DbDouble) return DbDouble(value + other.value);
    return DbNull();
  }

  @override
  DbValue operator -(DbValue other) {
    if (other is DbInt) return DbDouble(value - other.value);
    if (other is DbDouble) return DbDouble(value - other.value);
    return DbNull();
  }

  @override
  DbValue operator *(DbValue other) {
    if (other is DbInt) return DbDouble(value * other.value);
    if (other is DbDouble) return DbDouble(value * other.value);
    return DbNull();
  }

  @override
  DbValue operator /(DbValue other) {
    if (other is DbInt) return DbDouble(value / other.value);
    if (other is DbDouble) return DbDouble(value / other.value);
    return DbNull();
  }

  @override
  DbValue concat(DbValue other) => DbText(toString() + other.toString());

  @override
  String toString() => value.toString();
}

class DbText extends DbValue {
  @override
  final String value;
  @override
  DataType get type => DataType.text;

  DbText(this.value);

  @override
  Uint8List toBytes() {
    final utf8Bytes = utf8.encode(value);
    final buffer = Uint8List(1 + utf8Bytes.length);
    buffer[0] = 3;
    buffer.setAll(1, utf8Bytes);
    return buffer;
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbNull) return 1;
    return value.compareTo(other.toString());
  }

  @override
  DbValue operator +(DbValue other) => DbText(value + other.toString());
  @override
  DbValue operator -(DbValue other) => DbNull();
  @override
  DbValue operator *(DbValue other) => DbNull();
  @override
  DbValue operator /(DbValue other) => DbNull();

  @override
  DbValue concat(DbValue other) => DbText(value + other.toString());

  @override
  String toString() => value;
}

class DbVector extends DbValue {
  @override
  final List<double> value;
  @override
  DataType get type => DataType.vector;

  Float32List? _f32Cache;
  Float32x4List? _simdCache;
  double? _normCache;

  DbVector(this.value);

  DbVector.fromFloat32(Float32List f32)
      : value = f32,
        _f32Cache = f32;

  Float32List get f32 {
    if (_f32Cache != null) return _f32Cache!;
    if (value is Float32List) {
      return _f32Cache = value as Float32List;
    }
    return _f32Cache = Float32List.fromList(value);
  }

  Float32x4List get simd {
    if (_simdCache != null) return _simdCache!;
    final floatList = f32;
    final count = floatList.length ~/ 4;
    final simdList = Float32x4List(count);
    final fView = simdList.buffer.asFloat32List();
    final totalSimdFloats = count * 4;
    for (int i = 0; i < totalSimdFloats; i++) {
      fView[i] = floatList[i];
    }
    return _simdCache = simdList;
  }

  double get norm {
    if (_normCache != null) return _normCache!;
    final s = simd;
    final sLen = s.length;
    var normAcc = Float32x4.zero();
    for (int i = 0; i < sLen; i++) {
      final a = s[i];
      normAcc += a * a;
    }
    double nSum = (normAcc.x + normAcc.y + normAcc.z + normAcc.w).toDouble();
    final remStart = sLen * 4;
    final v = value;
    for (int i = remStart; i < v.length; i++) {
      final a = v[i];
      nSum += a * a;
    }
    return _normCache = math.sqrt(nSum);
  }

  @override
  Uint8List toBytes() {
    final buffer = Uint8List(1 + value.length * 8);
    final data = ByteData.sublistView(buffer);
    data.setUint8(0, 4);
    for (int i = 0; i < value.length; i++) {
      data.setFloat64(1 + i * 8, value[i]);
    }
    return buffer;
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbNull) return 1;
    return toString().compareTo(other.toString());
  }

  @override
  DbValue operator +(DbValue other) => DbNull();
  @override
  DbValue operator -(DbValue other) => DbNull();
  @override
  DbValue operator *(DbValue other) => DbNull();
  @override
  DbValue operator /(DbValue other) => DbNull();
  @override
  DbValue concat(DbValue other) => DbNull();

  @override
  String toString() => '[${value.join(", ")}]';

  DbVector normalized() {
    final n = norm;
    if (n == 0.0) return this;
    final inv = 1.0 / n;
    final src = f32;
    final out = Float32List(src.length);
    for (int i = 0; i < src.length; i++) {
      out[i] = src[i] * inv;
    }
    final v = DbVector.fromFloat32(out);
    v._normCache = 1.0;
    return v;
  }

  double distanceSqTo(DbVector other) {
    final v1 = value;
    final v2 = other.value;
    final len = v1.length;
    if (len != v2.length) {
      throw ArgumentError('Vector dimension mismatch: $len != ${v2.length}');
    }
    if (len == 0) return 0.0;

    final s1 = simd;
    final s2 = other.simd;
    final simdLen = s1.length;

    var acc0 = Float32x4.zero();
    var acc1 = Float32x4.zero();
    int i = 0;
    for (; i + 1 < simdLen; i += 2) {
      final d0 = s1[i] - s2[i];
      final d1 = s1[i + 1] - s2[i + 1];
      acc0 += d0 * d0;
      acc1 += d1 * d1;
    }
    if (i < simdLen) {
      final diff = s1[i] - s2[i];
      acc0 += diff * diff;
    }
    acc0 += acc1;
    double sum = (acc0.x + acc0.y + acc0.z + acc0.w).toDouble();

    final remainderStart = simdLen * 4;
    for (int r = remainderStart; r < len; r++) {
      final diff = v1[r] - v2[r];
      sum += diff * diff;
    }
    return sum;
  }

  double distanceTo(DbVector other) => math.sqrt(distanceSqTo(other));

  double cosineDistanceTo(DbVector other) {
    final v1 = value;
    final v2 = other.value;
    final len = v1.length;
    if (len != v2.length) {
      throw ArgumentError('Vector dimension mismatch: $len != ${v2.length}');
    }
    if (len == 0) return 1.0;

    final nA = norm;
    final nB = other.norm;
    if (nA == 0.0 || nB == 0.0) return 1.0;
    final denominator = nA * nB;
    if (denominator == 0.0) return 1.0;

    final s1 = simd;
    final s2 = other.simd;
    final simdLen = s1.length;

    var dotAcc = Float32x4.zero();
    for (int i = 0; i < simdLen; i++) {
      dotAcc += s1[i] * s2[i];
    }
    double dotProd = (dotAcc.x + dotAcc.y + dotAcc.z + dotAcc.w).toDouble();

    final remainderStart = simdLen * 4;
    for (int i = remainderStart; i < len; i++) {
      dotProd += v1[i] * v2[i];
    }

    final cosDist = 1.0 - (dotProd / denominator);
    return cosDist < 0.0 ? 0.0 : cosDist;
  }

  double dotProductTo(DbVector other) {
    final v1 = value;
    final v2 = other.value;
    final len = v1.length;
    if (len != v2.length) {
      throw ArgumentError('Vector dimension mismatch: $len != ${v2.length}');
    }
    if (len == 0) return 0.0;

    final s1 = simd;
    final s2 = other.simd;
    final simdLen = s1.length;

    var dotAcc = Float32x4.zero();
    for (int i = 0; i < simdLen; i++) {
      dotAcc += s1[i] * s2[i];
    }
    double dotProd = (dotAcc.x + dotAcc.y + dotAcc.z + dotAcc.w).toDouble();

    final remainderStart = simdLen * 4;
    for (int i = remainderStart; i < len; i++) {
      dotProd += v1[i] * v2[i];
    }
    return dotProd;
  }
}

DbValue extractJsonPathRaw(String jsonStr, List<String> path) {
  if (path.isEmpty) return DbJson(json.decode(jsonStr));

  int segmentIdx = 0;
  int pos = 0;
  final len = jsonStr.length;

  while (segmentIdx < path.length) {
    final targetKey = path[segmentIdx];
    int braceDepth = 0;
    int bracketDepth = 0;
    bool inString = false;
    bool escaped = false;

    int keyStart = -1;
    int keyEnd = -1;

    while (pos < len) {
      final c = jsonStr.codeUnitAt(pos);
      if (escaped) {
        escaped = false;
        pos++;
        continue;
      }
      if (c == 92) {
        // \
        escaped = true;
        pos++;
        continue;
      }
      if (c == 34) {
        // "
        inString = !inString;
        if (inString) {
          keyStart = pos + 1;
        } else {
          keyEnd = pos;
        }
        pos++;
        continue;
      }

      if (!inString) {
        if (c == 123) {
          // {
          braceDepth++;
        } else if (c == 125) {
          // }
          braceDepth--;
        } else if (c == 91) {
          // [
          bracketDepth++;
        } else if (c == 93) {
          // ]
          bracketDepth--;
        } else if (c == 58 && braceDepth == 1 && bracketDepth == 0) {
          // :
          if (keyStart != -1 && keyEnd != -1) {
            final key = jsonStr.substring(keyStart, keyEnd);
            if (key == targetKey) {
              pos++; // skip ':'
              while (pos < len) {
                final sc = jsonStr.codeUnitAt(pos);
                if (sc == 32 || sc == 9 || sc == 10 || sc == 13) {
                  pos++;
                } else {
                  break;
                }
              }

              if (segmentIdx == path.length - 1) {
                if (pos < len) {
                  final vc = jsonStr.codeUnitAt(pos);
                  if ((vc >= 48 && vc <= 57) || vc == 45) {
                    // number
                    int end = pos + 1;
                    while (end < len) {
                      final ec = jsonStr.codeUnitAt(end);
                      if ((ec >= 48 && ec <= 57) ||
                          ec == 46 ||
                          ec == 101 ||
                          ec == 69 ||
                          ec == 45 ||
                          ec == 43) {
                        end++;
                      } else {
                        break;
                      }
                    }
                    final numStr = jsonStr.substring(pos, end);
                    final val = num.tryParse(numStr);
                    if (val != null) return DbValue.parseLiteral(val);
                  } else if (vc == 34) {
                    // string
                    int end = pos + 1;
                    bool valEscaped = false;
                    while (end < len) {
                      final ec = jsonStr.codeUnitAt(end);
                      if (valEscaped) {
                        valEscaped = false;
                      } else if (ec == 92) {
                        valEscaped = true;
                      } else if (ec == 34) {
                        break;
                      }
                      end++;
                    }
                    if (end < len) {
                      return DbText(jsonStr.substring(pos + 1, end));
                    }
                  } else if (jsonStr.startsWith('true', pos)) {
                    return DbInt(1);
                  } else if (jsonStr.startsWith('false', pos)) {
                    return DbInt(0);
                  } else if (jsonStr.startsWith('null', pos)) {
                    return DbNull();
                  } else if (vc == 123 || vc == 91) {
                    break;
                  }
                }
                break;
              } else {
                if (pos < len && jsonStr.codeUnitAt(pos) == 123) {
                  segmentIdx++;
                  pos++;
                  break;
                } else {
                  return DbNull();
                }
              }
            }
          }
        }
      }
      pos++;
    }

    if (pos >= len) {
      break;
    }
  }

  // Fallback to full decode
  return DbJson(json.decode(jsonStr))._extractPathSlow(path);
}

class DbJson extends DbValue {
  @override
  DataType get type => DataType.json;

  dynamic _parsedValue;
  String? _jsonStr;
  Uint8List? _jsonBytes;

  DbJson(this._parsedValue) : _jsonStr = null, _jsonBytes = null;
  DbJson.fromStr(this._jsonStr) : _parsedValue = null, _jsonBytes = null;
  DbJson.fromBytes(this._jsonBytes) : _parsedValue = null, _jsonStr = null;

  String get jsonStr {
    if (_jsonStr == null) {
      if (_jsonBytes != null) {
        _jsonStr = utf8.decode(_jsonBytes!);
      } else {
        _jsonStr = json.encode(_parsedValue);
      }
    }
    return _jsonStr!;
  }

  @override
  dynamic get value {
    if (_parsedValue == null) {
      _parsedValue = json.decode(jsonStr);
    }
    return _parsedValue;
  }

  @override
  Uint8List toBytes() {
    if (_jsonBytes != null) {
      final buffer = Uint8List(1 + _jsonBytes!.length);
      buffer[0] = 5;
      buffer.setAll(1, _jsonBytes!);
      return buffer;
    }
    final utf8Bytes = utf8.encode(jsonStr);
    final buffer = Uint8List(1 + utf8Bytes.length);
    buffer[0] = 5;
    buffer.setAll(1, utf8Bytes);
    return buffer;
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbNull) return 1;
    return toString().compareTo(other.toString());
  }

  DbValue extractPath(List<String> pathSegments) {
    if (_parsedValue == null) {
      return extractJsonPathRaw(jsonStr, pathSegments);
    }
    return _extractPathSlow(pathSegments);
  }

  DbValue _extractPathSlow(List<String> pathSegments) {
    dynamic current = value;
    for (final seg in pathSegments) {
      if (current is Map && current.containsKey(seg)) {
        current = current[seg];
      } else if (current is List) {
        final index = int.tryParse(seg);
        if (index != null && index >= 0 && index < current.length) {
          current = current[index];
        } else {
          return DbNull();
        }
      } else {
        return DbNull();
      }
    }
    return DbValue.parseLiteral(current);
  }

  @override
  DbValue operator +(DbValue other) => DbNull();
  @override
  DbValue operator -(DbValue other) => DbNull();
  @override
  DbValue operator *(DbValue other) => DbNull();
  @override
  DbValue operator /(DbValue other) => DbNull();
  @override
  DbValue concat(DbValue other) => DbNull();

  @override
  String toString() => jsonStr;
}

class RowMap extends MapBase<String, DbValue> {
  List<DbValue> values;
  final Map<String, int> keyToIndex;

  RowMap(this.values, this.keyToIndex);

  @override
  DbValue? operator [](Object? key) {
    if (key is String) {
      final idx = keyToIndex[key];
      if (idx != null && idx < values.length) {
        return values[idx];
      }
    }
    return null;
  }

  @override
  void operator []=(String key, DbValue value) {
    final idx = keyToIndex[key];
    if (idx != null && idx < values.length) {
      values[idx] = value;
    }
  }

  @override
  void clear() {}

  @override
  Iterable<String> get keys => keyToIndex.keys;

  @override
  DbValue? remove(Object? key) => null;
}

List<String> parseJsonPath(String pathStr) {
  if (pathStr.startsWith('\$.')) {
    pathStr = pathStr.substring(2);
  } else if (pathStr.startsWith('\$')) {
    pathStr = pathStr.substring(1);
  }
  if (pathStr.isEmpty) return [];
  return pathStr.split('.');
}

dynamic deepCopyJson(dynamic val) {
  if (val is Map || val is List) {
    return json.decode(json.encode(val));
  }
  return val;
}

dynamic setJsonValue(
  dynamic current,
  List<String> segments,
  dynamic valueToSet,
) {
  if (segments.isEmpty) {
    return valueToSet;
  }
  final key = segments.first;
  if (segments.length == 1) {
    if (current is Map) {
      final copy = Map<String, dynamic>.from(current);
      copy[key] = valueToSet;
      return copy;
    } else if (current is List) {
      final idx = int.tryParse(key);
      if (idx != null && idx >= 0) {
        final copy = List<dynamic>.from(current);
        while (copy.length <= idx) {
          copy.add(null);
        }
        copy[idx] = valueToSet;
        return copy;
      }
    } else {
      final idx = int.tryParse(key);
      if (idx != null && idx >= 0) {
        final copy = <dynamic>[];
        while (copy.length <= idx) {
          copy.add(null);
        }
        copy[idx] = valueToSet;
        return copy;
      } else {
        return {key: valueToSet};
      }
    }
  } else {
    if (current is Map) {
      final copy = Map<String, dynamic>.from(current);
      final nextVal = copy[key];
      copy[key] = setJsonValue(nextVal, segments.sublist(1), valueToSet);
      return copy;
    } else if (current is List) {
      final idx = int.tryParse(key);
      if (idx != null && idx >= 0) {
        final copy = List<dynamic>.from(current);
        while (copy.length <= idx) {
          copy.add(null);
        }
        final nextVal = copy[idx];
        copy[idx] = setJsonValue(nextVal, segments.sublist(1), valueToSet);
        return copy;
      }
    } else {
      final idx = int.tryParse(key);
      if (idx != null && idx >= 0) {
        final copy = <dynamic>[];
        while (copy.length <= idx) {
          copy.add(null);
        }
        copy[idx] = setJsonValue(null, segments.sublist(1), valueToSet);
        return copy;
      } else {
        return {key: setJsonValue(null, segments.sublist(1), valueToSet)};
      }
    }
  }
  return current;
}

dynamic removeJsonValue(dynamic current, List<String> segments) {
  if (segments.isEmpty) {
    return current;
  }
  final key = segments.first;
  if (segments.length == 1) {
    if (current is Map) {
      final copy = Map<String, dynamic>.from(current);
      copy.remove(key);
      return copy;
    } else if (current is List) {
      final idx = int.tryParse(key);
      if (idx != null && idx >= 0 && idx < current.length) {
        final copy = List<dynamic>.from(current);
        copy.removeAt(idx);
        return copy;
      }
    }
  } else {
    if (current is Map) {
      if (current.containsKey(key)) {
        final copy = Map<String, dynamic>.from(current);
        copy[key] = removeJsonValue(copy[key], segments.sublist(1));
        return copy;
      }
    } else if (current is List) {
      final idx = int.tryParse(key);
      if (idx != null && idx >= 0 && idx < current.length) {
        final copy = List<dynamic>.from(current);
        copy[idx] = removeJsonValue(copy[idx], segments.sublist(1));
        return copy;
      }
    }
  }
  return current;
}

dynamic rawValueForJson(DbValue dbVal) {
  if (dbVal is DbNull) return null;
  if (dbVal is DbInt) return dbVal.value;
  if (dbVal is DbDouble) return dbVal.value;
  if (dbVal is DbText) return dbVal.value;
  if (dbVal is DbJson) return dbVal.value;
  if (dbVal is DbVector) return dbVal.value;
  return dbVal.value;
}

DbValue evalJsonSet(DbValue jsonVal, DbValue pathVal, DbValue valueVal) {
  if (pathVal is DbNull) return DbNull();
  final pathStr = pathVal.toString();
  final pathSegments = parseJsonPath(pathStr);

  dynamic jsonParsed;
  if (jsonVal is DbJson) {
    jsonParsed = deepCopyJson(jsonVal.value);
  } else if (jsonVal is DbText) {
    try {
      jsonParsed = json.decode(jsonVal.value);
    } catch (_) {
      jsonParsed = jsonVal.value;
    }
  } else if (jsonVal is DbNull) {
    jsonParsed = null;
  } else {
    jsonParsed = jsonVal.value;
  }

  final rawVal = rawValueForJson(valueVal);
  final updated = setJsonValue(jsonParsed, pathSegments, rawVal);
  return DbJson(updated);
}

DbValue evalJsonRemove(DbValue jsonVal, DbValue pathVal) {
  if (pathVal is DbNull) return DbNull();
  final pathStr = pathVal.toString();
  final pathSegments = parseJsonPath(pathStr);

  dynamic jsonParsed;
  if (jsonVal is DbJson) {
    jsonParsed = deepCopyJson(jsonVal.value);
  } else if (jsonVal is DbText) {
    try {
      jsonParsed = json.decode(jsonVal.value);
    } catch (_) {
      jsonParsed = jsonVal.value;
    }
  } else if (jsonVal is DbNull) {
    jsonParsed = null;
  } else {
    jsonParsed = jsonVal.value;
  }

  final updated = removeJsonValue(jsonParsed, pathSegments);
  return DbJson(updated);
}

DbValue evalJsonArray(List<DbValue> args) {
  final list = args.map(rawValueForJson).toList();
  return DbJson(list);
}

DbValue evalJsonObject(List<DbValue> args) {
  if (args.length % 2 != 0) {
    throw Exception('JSON_OBJECT requires an even number of arguments');
  }
  final map = <String, dynamic>{};
  for (int i = 0; i < args.length; i += 2) {
    final key = args[i].toString();
    final value = rawValueForJson(args[i + 1]);
    map[key] = value;
  }
  return DbJson(map);
}

class DbList extends DbValue {
  final List<DbValue> elements;
  const DbList(this.elements);

  @override
  DataType get type => DataType.json;

  @override
  dynamic get value => elements;

  @override
  Uint8List toBytes() => Uint8List(0);

  @override
  int compareTo(DbValue other) {
    if (other is DbList) {
      if (elements.length != other.elements.length) {
        return elements.length.compareTo(other.elements.length);
      }
      for (int i = 0; i < elements.length; i++) {
        final cmp = elements[i].compareTo(other.elements[i]);
        if (cmp != 0) return cmp;
      }
      return 0;
    }
    return -1;
  }

  @override
  DbValue operator +(DbValue other) => DbNull();
  @override
  DbValue operator -(DbValue other) => DbNull();
  @override
  DbValue operator *(DbValue other) => DbNull();
  @override
  DbValue operator /(DbValue other) => DbNull();
  @override
  DbValue concat(DbValue other) => DbNull();

  @override
  String toString() => '[${elements.map((e) => e.toString()).join(", ")}]';
}

class DbBool extends DbValue {
  @override
  final bool value;
  const DbBool(this.value);

  @override
  DataType get type => DataType.boolean;

  @override
  Uint8List toBytes() {
    final buffer = Uint8List(2);
    buffer[0] = 8;
    buffer[1] = value ? 1 : 0;
    return buffer;
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbBool) {
      if (value == other.value) return 0;
      return value ? 1 : -1;
    }
    if (other is DbInt) return (value ? 1 : 0).compareTo(other.value);
    return 1;
  }

  @override
  DbValue operator +(DbValue other) => DbNull();
  @override
  DbValue operator -(DbValue other) => DbNull();
  @override
  DbValue operator *(DbValue other) => DbNull();
  @override
  DbValue operator /(DbValue other) => DbNull();
  @override
  DbValue concat(DbValue other) => DbText(toString() + other.toString());

  @override
  String toString() => value ? 'true' : 'false';
}

class DbUuid extends DbValue {
  @override
  final String value;
  const DbUuid(this.value);

  @override
  DataType get type => DataType.uuid;

  @override
  Uint8List toBytes() {
    final strBytes = utf8.encode(value);
    final result = Uint8List(1 + strBytes.length);
    result[0] = 9;
    result.setAll(1, strBytes);
    return result;
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbUuid) return value.compareTo(other.value);
    return value.compareTo(other.toString());
  }

  @override
  DbValue operator +(DbValue other) => DbNull();
  @override
  DbValue operator -(DbValue other) => DbNull();
  @override
  DbValue operator *(DbValue other) => DbNull();
  @override
  DbValue operator /(DbValue other) => DbNull();
  @override
  DbValue concat(DbValue other) => DbText(value + other.toString());

  @override
  String toString() => value;
}

class DbDateTime extends DbValue {
  @override
  final DateTime value;
  const DbDateTime(this.value);

  @override
  DataType get type => DataType.datetime;

  @override
  Uint8List toBytes() {
    final bdata = ByteData(9);
    bdata.setUint8(0, 10);
    bdata.setInt64(1, value.millisecondsSinceEpoch);
    return bdata.buffer.asUint8List();
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbDateTime) return value.compareTo(other.value);
    if (other is DbText) {
      final parsed = DateTime.tryParse(other.value);
      if (parsed != null) return value.compareTo(parsed);
    }
    return toString().compareTo(other.toString());
  }

  @override
  DbValue operator +(DbValue other) => DbNull();
  @override
  DbValue operator -(DbValue other) => DbNull();
  @override
  DbValue operator *(DbValue other) => DbNull();
  @override
  DbValue operator /(DbValue other) => DbNull();
  @override
  DbValue concat(DbValue other) => DbText(toString() + other.toString());

  @override
  String toString() => value.toIso8601String();
}

class DbBlob extends DbValue {
  @override
  final Uint8List value;
  const DbBlob(this.value);

  @override
  DataType get type => DataType.blob;

  @override
  Uint8List toBytes() {
    final result = Uint8List(1 + value.length);
    result[0] = 11;
    result.setAll(1, value);
    return result;
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbBlob) {
      final l1 = value.length;
      final l2 = other.value.length;
      final minL = math.min(l1, l2);
      for (int i = 0; i < minL; i++) {
        final cmp = value[i].compareTo(other.value[i]);
        if (cmp != 0) return cmp;
      }
      return l1.compareTo(l2);
    }
    return -1;
  }

  @override
  DbValue operator +(DbValue other) => DbNull();
  @override
  DbValue operator -(DbValue other) => DbNull();
  @override
  DbValue operator *(DbValue other) => DbNull();
  @override
  DbValue operator /(DbValue other) => DbNull();
  @override
  DbValue concat(DbValue other) {
    if (other is DbBlob) {
      final combined = Uint8List(value.length + other.value.length);
      combined.setAll(0, value);
      combined.setAll(value.length, other.value);
      return DbBlob(combined);
    }
    return DbNull();
  }

  @override
  String toString() =>
      'X\'${value.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}\'';
}

class DbDecimal extends DbValue {
  @override
  final double value;
  const DbDecimal(this.value);

  @override
  DataType get type => DataType.decimal;

  @override
  Uint8List toBytes() {
    final bdata = ByteData(9);
    bdata.setUint8(0, 12);
    bdata.setFloat64(1, value);
    return bdata.buffer.asUint8List();
  }

  @override
  int compareTo(DbValue other) {
    if (other is DbDecimal) return value.compareTo(other.value);
    if (other is DbInt) return value.compareTo(other.value.toDouble());
    if (other is DbDouble) return value.compareTo(other.value);
    return value.compareTo(double.tryParse(other.toString()) ?? 0.0);
  }

  @override
  DbValue operator +(DbValue other) {
    if (other is DbDecimal) return DbDecimal(value + other.value);
    if (other is DbInt) return DbDecimal(value + other.value);
    if (other is DbDouble) return DbDecimal(value + other.value);
    return DbNull();
  }

  @override
  DbValue operator -(DbValue other) {
    if (other is DbDecimal) return DbDecimal(value - other.value);
    if (other is DbInt) return DbDecimal(value - other.value);
    if (other is DbDouble) return DbDecimal(value - other.value);
    return DbNull();
  }

  @override
  DbValue operator *(DbValue other) {
    if (other is DbDecimal) return DbDecimal(value * other.value);
    if (other is DbInt) return DbDecimal(value * other.value);
    if (other is DbDouble) return DbDecimal(value * other.value);
    return DbNull();
  }

  @override
  DbValue operator /(DbValue other) {
    if (other is DbDecimal) return DbDecimal(value / other.value);
    if (other is DbInt) return DbDecimal(value / other.value);
    if (other is DbDouble) return DbDecimal(value / other.value);
    return DbNull();
  }

  @override
  DbValue concat(DbValue other) => DbText(toString() + other.toString());

  @override
  String toString() => value.toString();
}

class SubqueryContext {
  static final List<Map<String, DbValue>> _contextStack = [];

  static void push(Map<String, DbValue> context) {
    _contextStack.add(context);
  }

  static void pop() {
    if (_contextStack.isNotEmpty) {
      _contextStack.removeLast();
    }
  }

  static bool get hasActiveContext => _contextStack.isNotEmpty;

  static DbValue? lookup(String name) {
    final lowerName = name.toLowerCase();
    for (int i = _contextStack.length - 1; i >= 0; i--) {
      final context = _contextStack[i];
      if (context.containsKey(name)) {
        return context[name];
      }
      for (final key in context.keys) {
        if (key.toLowerCase() == lowerName) {
          return context[key];
        }
      }
      for (final entry in context.entries) {
        if (entry.key.endsWith('.$name') || entry.key == name) {
          return entry.value;
        }
      }
    }
    return null;
  }
}
