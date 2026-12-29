import 'dart:typed_data';
import 'dart:convert';
import '../cache/page.dart';
import '../cache/page_cache.dart';
import '../executor/value.dart';
import 'catalog.dart';
import 'btree_index.dart';
import 'toast_manager.dart';
import '../parser/ast.dart';

final Uint8List sharedTempBuffer = Uint8List(65536);
final ByteData sharedTempByteData = ByteData.sublistView(sharedTempBuffer);
final Uint8List _sharedTempBuffer = sharedTempBuffer;
final ByteData _sharedTempByteData = sharedTempByteData;

class RecordSerializer {
  static const int compactMagic = 0xFF;
  static const int maxCompactCols = 16;
  static const int maxCompactTextLen = 116; // serial codes 11..127

  // Serial type codes for compact v2 RowData:
  //   0 = NULL (0B)
  //   1 = INT 0 (0B)
  //   2 = INT 1 (0B)
  //   3 = INT8 (1B)
  //   4 = INT16 (2B)
  //   5 = INT24 (3B)
  //   6 = INT32 (4B)
  //   7 = INT64 (8B)
  //   8 = FLOAT64 (8B)
  //   9 = BOOL false (0B)
  //  10 = BOOL true (0B)
  //  11..127 = UTF-8 TEXT of length (code - 11)
  //  128 = FLOAT64 +0.0 (0B)
  //  129 = FLOAT64 exact int16 (2B)
  //  130 = FLOAT64 exact int16 / 10.0 (2B)
  //  131 = FLOAT64 exact int16 / 100.0 (2B)
  static final Uint8List compactSerialLen = _buildCompactSerialLen();

  static Uint8List _buildCompactSerialLen() {
    final t = Uint8List(256);
    t[3] = 1;
    t[4] = 2;
    t[5] = 3;
    t[6] = 4;
    t[7] = 8;
    t[8] = 8;
    for (int c = 11; c <= 127; c++) {
      t[c] = c - 11;
    }
    t[129] = 2;
    t[130] = 2;
    t[131] = 2;
    return t;
  }

  @pragma('vm:prefer-inline')
  static int _encodeCompactDouble(
    Uint8List dest,
    ByteData bd,
    int typeIdx,
    int cur,
    int maxLen,
    double d,
  ) {
    if (d == 0.0) {
      if (!d.isNegative) {
        dest[typeIdx] = 128;
        return cur;
      }
      if (cur + 8 > maxLen) return -1;
      dest[typeIdx] = 8;
      bd.setFloat64(cur, d);
      return cur + 8;
    }
    if (d >= -32768.0 && d <= 32767.0) {
      final s10 = d * 10.0;
      if (s10 >= -32768.0 && s10 <= 32767.0) {
        final i10 = s10.toInt();
        if (i10 / 10.0 == d) {
          if (cur + 2 > maxLen) return -1;
          dest[typeIdx] = 130;
          bd.setInt16(cur, i10);
          return cur + 2;
        }
      }
      final s100 = d * 100.0;
      if (s100 >= -32768.0 && s100 <= 32767.0) {
        final i100 = s100.toInt();
        if (i100 / 100.0 == d) {
          if (cur + 2 > maxLen) return -1;
          dest[typeIdx] = 131;
          bd.setInt16(cur, i100);
          return cur + 2;
        }
      }
      final i1 = d.toInt();
      if (i1.toDouble() == d) {
        if (cur + 2 > maxLen) return -1;
        dest[typeIdx] = 129;
        bd.setInt16(cur, i1);
        return cur + 2;
      }
    }
    if (cur + 8 > maxLen) return -1;
    dest[typeIdx] = 8;
    bd.setFloat64(cur, d);
    return cur + 8;
  }

  @pragma('vm:prefer-inline')
  static int readInt24(Uint8List bytes, int pos) {
    final v = (bytes[pos] << 16) | (bytes[pos + 1] << 8) | bytes[pos + 2];
    return v >= 0x800000 ? v - 0x1000000 : v;
  }

  @pragma('vm:prefer-inline')
  static int? readCompactInt(
    ByteData data,
    Uint8List bytes,
    int serial,
    int off,
  ) {
    switch (serial) {
      case 1:
        return 0;
      case 2:
        return 1;
      case 3:
        return data.getInt8(off);
      case 4:
        return data.getInt16(off);
      case 5:
        return readInt24(bytes, off);
      case 6:
        return data.getInt32(off);
      case 7:
        return data.getInt64(off);
      default:
        return null;
    }
  }

  @pragma('vm:prefer-inline')
  static double? readCompactNumeric(
    ByteData data,
    Uint8List bytes,
    int serial,
    int off,
  ) {
    switch (serial) {
      case 1:
        return 0.0;
      case 2:
        return 1.0;
      case 3:
        return data.getInt8(off).toDouble();
      case 4:
        return data.getInt16(off).toDouble();
      case 5:
        return readInt24(bytes, off).toDouble();
      case 6:
        return data.getInt32(off).toDouble();
      case 7:
        return data.getInt64(off).toDouble();
      case 8:
        return data.getFloat64(off);
      case 128:
        return 0.0;
      case 129:
        return data.getInt16(off).toDouble();
      case 130:
        return data.getInt16(off) / 10.0;
      case 131:
        return data.getInt16(off) / 100.0;
      default:
        return null;
    }
  }

  @pragma('vm:prefer-inline')
  static DbValue decodeCompactCell(
    ByteData data,
    Uint8List bytes,
    int serial,
    int off,
  ) {
    if (serial >= 11 && serial <= 127) {
      final len = serial - 11;
      if (len == 0) return DbText('');
      return DbText(utf8.decode(Uint8List.sublistView(bytes, off, off + len)));
    }
    switch (serial) {
      case 0:
        return const DbNull();
      case 1:
        return DbInt(0);
      case 2:
        return DbInt(1);
      case 3:
        return DbInt(data.getInt8(off));
      case 4:
        return DbInt(data.getInt16(off));
      case 5:
        return DbInt(readInt24(bytes, off));
      case 6:
        return DbInt(data.getInt32(off));
      case 7:
        return DbInt(data.getInt64(off));
      case 8:
        return DbDouble(data.getFloat64(off));
      case 128:
        return DbDouble(0.0);
      case 129:
        return DbDouble(data.getInt16(off).toDouble());
      case 130:
        return DbDouble(data.getInt16(off) / 10.0);
      case 131:
        return DbDouble(data.getInt16(off) / 100.0);
      case 9:
        return const DbBool(false);
      case 10:
        return const DbBool(true);
      default:
        return const DbNull();
    }
  }

  static int _trySerializeCompactMvccDbValues(
    Uint8List dest,
    ByteData bd,
    List<DbValue> values,
  ) {
    final count = values.length;
    if (count == 0 || count > maxCompactCols || dest.length < 14 + count) {
      return -1;
    }
    dest[12] = compactMagic;
    dest[13] = count;
    int cur = 14 + count;
    final maxLen = dest.length;
    for (int i = 0; i < count; i++) {
      final val = values[i];
      if (val is DbNull) {
        dest[14 + i] = 0;
      } else if (val is DbInt) {
        final v = val.value;
        if (v == 0) {
          dest[14 + i] = 1;
        } else if (v == 1) {
          dest[14 + i] = 2;
        } else if (v >= -128 && v <= 127) {
          if (cur + 1 > maxLen) return -1;
          dest[14 + i] = 3;
          dest[cur] = v & 0xFF;
          cur += 1;
        } else if (v >= -32768 && v <= 32767) {
          if (cur + 2 > maxLen) return -1;
          dest[14 + i] = 4;
          bd.setInt16(cur, v);
          cur += 2;
        } else if (v >= -8388608 && v <= 8388607) {
          if (cur + 3 > maxLen) return -1;
          dest[14 + i] = 5;
          dest[cur] = (v >> 16) & 0xFF;
          dest[cur + 1] = (v >> 8) & 0xFF;
          dest[cur + 2] = v & 0xFF;
          cur += 3;
        } else if (v >= -2147483648 && v <= 2147483647) {
          if (cur + 4 > maxLen) return -1;
          dest[14 + i] = 6;
          bd.setInt32(cur, v);
          cur += 4;
        } else {
          if (cur + 8 > maxLen) return -1;
          dest[14 + i] = 7;
          bd.setInt64(cur, v);
          cur += 8;
        }
      } else if (val is DbDouble) {
        cur = _encodeCompactDouble(dest, bd, 14 + i, cur, maxLen, val.value);
        if (cur < 0) return -1;
      } else if (val is DbBool) {
        dest[14 + i] = val.value ? 10 : 9;
      } else if (val is DbText) {
        final str = val.value;
        final sLen = str.length;
        if (sLen > maxCompactTextLen || cur + sLen > maxLen) return -1;
        bool ascii = true;
        for (int k = 0; k < sLen; k++) {
          final cu = str.codeUnitAt(k);
          if (cu >= 0x80) {
            ascii = false;
            break;
          }
          dest[cur + k] = cu;
        }
        if (ascii) {
          dest[14 + i] = 11 + sLen;
          cur += sLen;
        } else {
          final bytes = utf8.encoder.convert(str);
          if (bytes.length > maxCompactTextLen || cur + bytes.length > maxLen) return -1;
          dest[14 + i] = 11 + bytes.length;
          dest.setRange(cur, cur + bytes.length, bytes);
          cur += bytes.length;
        }
      } else {
        return -1;
      }
    }
    return cur;
  }

  static int _trySerializeCompactMvccRaw(
    Uint8List dest,
    ByteData bd,
    List<dynamic> values,
    List<DataType> colTypes,
  ) {
    final count = values.length;
    if (count == 0 || count > maxCompactCols || dest.length < 14 + count) {
      return -1;
    }
    dest[12] = compactMagic;
    dest[13] = count;
    int cur = 14 + count;
    final maxLen = dest.length;
    for (int i = 0; i < count; i++) {
      final val = values[i];
      if (val == null) {
        dest[14 + i] = 0;
      } else if (val is int) {
        final expectedType = i < colTypes.length ? colTypes[i] : DataType.integer;
        if (expectedType == DataType.double || expectedType == DataType.decimal) {
          cur = _encodeCompactDouble(dest, bd, 14 + i, cur, maxLen, val.toDouble());
          if (cur < 0) return -1;
        } else if (expectedType == DataType.boolean) {
          dest[14 + i] = val != 0 ? 10 : 9;
        } else if (val == 0) {
          dest[14 + i] = 1;
        } else if (val == 1) {
          dest[14 + i] = 2;
        } else if (val >= -128 && val <= 127) {
          if (cur + 1 > maxLen) return -1;
          dest[14 + i] = 3;
          dest[cur] = val & 0xFF;
          cur += 1;
        } else if (val >= -32768 && val <= 32767) {
          if (cur + 2 > maxLen) return -1;
          dest[14 + i] = 4;
          bd.setInt16(cur, val);
          cur += 2;
        } else if (val >= -8388608 && val <= 8388607) {
          if (cur + 3 > maxLen) return -1;
          dest[14 + i] = 5;
          dest[cur] = (val >> 16) & 0xFF;
          dest[cur + 1] = (val >> 8) & 0xFF;
          dest[cur + 2] = val & 0xFF;
          cur += 3;
        } else if (val >= -2147483648 && val <= 2147483647) {
          if (cur + 4 > maxLen) return -1;
          dest[14 + i] = 6;
          bd.setInt32(cur, val);
          cur += 4;
        } else {
          if (cur + 8 > maxLen) return -1;
          dest[14 + i] = 7;
          bd.setInt64(cur, vToInt(val));
          cur += 8;
        }
      } else if (val is double) {
        cur = _encodeCompactDouble(dest, bd, 14 + i, cur, maxLen, val);
        if (cur < 0) return -1;
      } else if (val is bool) {
        dest[14 + i] = val ? 10 : 9;
      } else if (val is String) {
        final sLen = val.length;
        if (sLen > maxCompactTextLen || cur + sLen > maxLen) return -1;
        bool ascii = true;
        for (int k = 0; k < sLen; k++) {
          final cu = val.codeUnitAt(k);
          if (cu >= 0x80) {
            ascii = false;
            break;
          }
          dest[cur + k] = cu;
        }
        if (ascii) {
          dest[14 + i] = 11 + sLen;
          cur += sLen;
        } else {
          final bytes = utf8.encoder.convert(val);
          if (bytes.length > maxCompactTextLen || cur + bytes.length > maxLen) return -1;
          dest[14 + i] = 11 + bytes.length;
          dest.setRange(cur, cur + bytes.length, bytes);
          cur += bytes.length;
        }
      } else {
        return -1;
      }
    }
    return cur;
  }

  static int vToInt(int v) => v;

  static int serializeMvccRowDirect(
    Uint8List dest,
    List<DbValue> values,
    int xmin,
    int xmax,
    int rollPtr, [
    ToastManager? toastManager,
  ]) {
    final bd = identical(dest, sharedTempBuffer)
        ? sharedTempByteData
        : ByteData.sublistView(dest);
    // Write MVCC header
    bd.setUint32(0, xmin);
    bd.setUint32(4, xmax);
    bd.setUint32(8, rollPtr);

    final compactLen = _trySerializeCompactMvccDbValues(dest, bd, values);
    if (compactLen >= 0) return compactLen;

    // RowData starts at byte 12 (legacy v1 with offset table)
    final count = values.length;
    bd.setUint16(12, count);

    int currentOffset = 14 + count * 2;
    for (int i = 0; i < count; i++) {
      // Write offset relative to rowData start (which is at byte 12)
      bd.setUint16(14 + i * 2, currentOffset - 12);

      final val = values[i];
      if (val is DbNull) {
        dest[currentOffset] = 0;
        currentOffset += 1;
      } else if (val is DbInt) {
        dest[currentOffset] = 1;
        final v = val.value;
        if (v >= -128 && v <= 127) {
          bd.setInt8(currentOffset + 1, v);
          currentOffset += 2;
        } else if (v >= -32768 && v <= 32767) {
          bd.setInt16(currentOffset + 1, v);
          currentOffset += 3;
        } else if (v >= -2147483648 && v <= 2147483647) {
          bd.setInt32(currentOffset + 1, v);
          currentOffset += 5;
        } else {
          bd.setInt64(currentOffset + 1, v);
          currentOffset += 9;
        }
      } else if (val is DbDouble) {
        dest[currentOffset] = 2;
        bd.setFloat64(currentOffset + 1, val.value);
        currentOffset += 9;
      } else if (val is DbText) {
        final str = val.value;
        final bytes = utf8.encoder.convert(str);
        if (toastManager != null && bytes.length > 1024) {
          int startPage = toastManager.writeDataSync(bytes);
          dest[currentOffset] = 6;
          bd.setUint32(currentOffset + 1, startPage);
          bd.setUint32(currentOffset + 5, bytes.length);
          currentOffset += 9;
        } else {
          dest[currentOffset] = 3;
          dest.setRange(
            currentOffset + 1,
            currentOffset + 1 + bytes.length,
            bytes,
          );
          currentOffset += 1 + bytes.length;
        }
      } else if (val is DbVector) {
        dest[currentOffset] = 4;
        final vLen = val.value.length;
        for (int j = 0; j < vLen; j++) {
          bd.setFloat64(currentOffset + 1 + j * 8, val.value[j]);
        }
        currentOffset += 1 + vLen * 8;
      } else if (val is DbJson) {
        final jsonStr = json.encode(val.value);
        final bytes = utf8.encoder.convert(jsonStr);
        if (toastManager != null && bytes.length > 1024) {
          int startPage = toastManager.writeDataSync(bytes);
          dest[currentOffset] = 7; // TOAST Json
          bd.setUint32(currentOffset + 1, startPage);
          bd.setUint32(currentOffset + 5, bytes.length);
          currentOffset += 9;
        } else {
          dest[currentOffset] = 5;
          dest.setRange(
            currentOffset + 1,
            currentOffset + 1 + bytes.length,
            bytes,
          );
          currentOffset += 1 + bytes.length;
        }
      } else if (val is DbBool) {
        dest[currentOffset] = 8;
        dest[currentOffset + 1] = val.value ? 1 : 0;
        currentOffset += 2;
      } else if (val is DbUuid) {
        dest[currentOffset] = 9;
        final bytes = utf8.encode(val.value);
        dest.setRange(
          currentOffset + 1,
          currentOffset + 1 + bytes.length,
          bytes,
        );
        currentOffset += 1 + bytes.length;
      } else if (val is DbDateTime) {
        dest[currentOffset] = 10;
        bd.setInt64(currentOffset + 1, val.value.millisecondsSinceEpoch);
        currentOffset += 9;
      } else if (val is DbBlob) {
        if (toastManager != null && val.value.length > 1024) {
          final startPage = toastManager.writeDataSync(val.value);
          dest[currentOffset] = 13; // TOAST Blob
          bd.setUint32(currentOffset + 1, startPage);
          bd.setUint32(currentOffset + 5, val.value.length);
          currentOffset += 9;
        } else {
          dest[currentOffset] = 11;
          dest.setRange(
            currentOffset + 1,
            currentOffset + 1 + val.value.length,
            val.value,
          );
          currentOffset += 1 + val.value.length;
        }
      } else if (val is DbDecimal) {
        dest[currentOffset] = 12;
        bd.setFloat64(currentOffset + 1, val.value);
        currentOffset += 9;
      } else {
        final bytes = val.toBytes();
        dest.setRange(currentOffset, currentOffset + bytes.length, bytes);
        currentOffset += bytes.length;
      }
    }
    return currentOffset;
  }

  static int serializeRawMvccRowDirect(
    Uint8List dest,
    List<dynamic> values,
    List<DataType> colTypes,
    int xmin,
    int xmax,
    int rollPtr, [
    ToastManager? toastManager,
  ]) {
    final bd = identical(dest, _sharedTempBuffer)
        ? _sharedTempByteData
        : ByteData.sublistView(dest);
    // Write MVCC header
    bd.setUint32(0, xmin);
    bd.setUint32(4, xmax);
    bd.setUint32(8, rollPtr);

    final compactLen = _trySerializeCompactMvccRaw(dest, bd, values, colTypes);
    if (compactLen >= 0) return compactLen;

    // RowData starts at byte 12 (legacy v1 with offset table)
    final count = values.length;
    bd.setUint16(12, count);

    int currentOffset = 14 + count * 2;
    for (int i = 0; i < count; i++) {
      bd.setUint16(14 + i * 2, currentOffset - 12);

      final val = values[i];
      if (val == null) {
        dest[currentOffset] = 0;
        currentOffset += 1;
      } else if (val is int) {
        final expectedType = i < colTypes.length ? colTypes[i] : DataType.integer;
        if (expectedType == DataType.double || expectedType == DataType.decimal) {
          dest[currentOffset] = 2;
          bd.setFloat64(currentOffset + 1, val.toDouble());
          currentOffset += 9;
        } else if (expectedType == DataType.boolean) {
          dest[currentOffset] = 8;
          dest[currentOffset + 1] = val != 0 ? 1 : 0;
          currentOffset += 2;
        } else {
          dest[currentOffset] = 1;
          if (val >= -128 && val <= 127) {
            bd.setInt8(currentOffset + 1, val);
            currentOffset += 2;
          } else if (val >= -32768 && val <= 32767) {
            bd.setInt16(currentOffset + 1, val);
            currentOffset += 3;
          } else if (val >= -2147483648 && val <= 2147483647) {
            bd.setInt32(currentOffset + 1, val);
            currentOffset += 5;
          } else {
            bd.setInt64(currentOffset + 1, val);
            currentOffset += 9;
          }
        }
      } else if (val is double) {
        dest[currentOffset] = 2;
        bd.setFloat64(currentOffset + 1, val);
        currentOffset += 9;
      } else if (val is String) {
        final bytes = utf8.encoder.convert(val);
        if (toastManager != null && bytes.length > 1024) {
          int startPage = toastManager.writeDataSync(bytes);
          dest[currentOffset] = 6;
          bd.setUint32(currentOffset + 1, startPage);
          bd.setUint32(currentOffset + 5, bytes.length);
          currentOffset += 9;
        } else {
          dest[currentOffset] = 3;
          dest.setRange(
            currentOffset + 1,
            currentOffset + 1 + bytes.length,
            bytes,
          );
          currentOffset += 1 + bytes.length;
        }
      } else if (val is bool) {
        dest[currentOffset] = 8;
        dest[currentOffset + 1] = val ? 1 : 0;
        currentOffset += 2;
      } else if (val is List<double>) {
        dest[currentOffset] = 4;
        final vLen = val.length;
        for (int j = 0; j < vLen; j++) {
          bd.setFloat64(currentOffset + 1 + j * 8, val[j]);
        }
        currentOffset += 1 + vLen * 8;
      } else if (val is Uint8List) {
        if (toastManager != null && val.length > 1024) {
          final startPage = toastManager.writeDataSync(val);
          dest[currentOffset] = 13; // TOAST Blob
          bd.setUint32(currentOffset + 1, startPage);
          bd.setUint32(currentOffset + 5, val.length);
          currentOffset += 9;
        } else {
          dest[currentOffset] = 11;
          dest.setRange(
            currentOffset + 1,
            currentOffset + 1 + val.length,
            val,
          );
          currentOffset += 1 + val.length;
        }
      } else if (val is Map || (val is List && val is! List<double>)) {
        dest[currentOffset] = 5;
        final jsonStr = json.encode(val);
        final bytes = utf8.encoder.convert(jsonStr);
        if (toastManager != null && bytes.length > 1024) {
          int startPage = toastManager.writeDataSync(bytes);
          dest[currentOffset] = 7;
          bd.setUint32(currentOffset + 1, startPage);
          bd.setUint32(currentOffset + 5, bytes.length);
          currentOffset += 9;
        } else {
          dest.setRange(
            currentOffset + 1,
            currentOffset + 1 + bytes.length,
            bytes,
          );
          currentOffset += 1 + bytes.length;
        }
      } else if (val is DbValue) {
        if (val is DbNull) {
          dest[currentOffset] = 0;
          currentOffset += 1;
        } else if (val is DbInt) {
          dest[currentOffset] = 1;
          final v = val.value;
          if (v >= -128 && v <= 127) {
            bd.setInt8(currentOffset + 1, v);
            currentOffset += 2;
          } else if (v >= -32768 && v <= 32767) {
            bd.setInt16(currentOffset + 1, v);
            currentOffset += 3;
          } else if (v >= -2147483648 && v <= 2147483647) {
            bd.setInt32(currentOffset + 1, v);
            currentOffset += 5;
          } else {
            bd.setInt64(currentOffset + 1, v);
            currentOffset += 9;
          }
        } else if (val is DbDouble) {
          dest[currentOffset] = 2;
          bd.setFloat64(currentOffset + 1, val.value);
          currentOffset += 9;
        } else if (val is DbText) {
          final str = val.value;
          final bytes = utf8.encoder.convert(str);
          if (toastManager != null && bytes.length > 1024) {
            int startPage = toastManager.writeDataSync(bytes);
            dest[currentOffset] = 6;
            bd.setUint32(currentOffset + 1, startPage);
            bd.setUint32(currentOffset + 5, bytes.length);
            currentOffset += 9;
          } else {
            dest[currentOffset] = 3;
            dest.setRange(currentOffset + 1, currentOffset + 1 + bytes.length, bytes);
            currentOffset += 1 + bytes.length;
          }
        } else if (val is DbBlob) {
          if (toastManager != null && val.value.length > 1024) {
            final startPage = toastManager.writeDataSync(val.value);
            dest[currentOffset] = 13; // TOAST Blob
            bd.setUint32(currentOffset + 1, startPage);
            bd.setUint32(currentOffset + 5, val.value.length);
            currentOffset += 9;
          } else {
            dest[currentOffset] = 11;
            dest.setRange(
              currentOffset + 1,
              currentOffset + 1 + val.value.length,
              val.value,
            );
            currentOffset += 1 + val.value.length;
          }
        } else {
          final bytes = val.toBytes();
          dest.setRange(currentOffset, currentOffset + bytes.length, bytes);
          currentOffset += bytes.length;
        }
      } else {
        final str = val.toString();
        final bytes = utf8.encode(str);
        dest[currentOffset] = 3;
        dest.setRange(currentOffset + 1, currentOffset + 1 + bytes.length, bytes);
        currentOffset += 1 + bytes.length;
      }
    }
    return currentOffset;
  }

  static Uint8List serializeCell(DbValue val) {
    if (val is DbNull) return Uint8List.fromList([0]);
    if (val is DbInt) {
      final v = val.value;
      if (v >= -128 && v <= 127) {
        final b = Uint8List(2);
        b[0] = 1;
        ByteData.sublistView(b).setInt8(1, v);
        return b;
      } else if (v >= -32768 && v <= 32767) {
        final b = Uint8List(3);
        b[0] = 1;
        ByteData.sublistView(b).setInt16(1, v);
        return b;
      } else if (v >= -2147483648 && v <= 2147483647) {
        final b = Uint8List(5);
        b[0] = 1;
        ByteData.sublistView(b).setInt32(1, v);
        return b;
      } else {
        final b = Uint8List(9);
        b[0] = 1;
        ByteData.sublistView(b).setInt64(1, v);
        return b;
      }
    } else if (val is DbDouble) {
      final b = Uint8List(9);
      b[0] = 2;
      ByteData.sublistView(b).setFloat64(1, val.value);
      return b;
    } else if (val is DbText) {
      final str = val.value;
      final bytes = utf8.encode(str);
      final b = Uint8List(1 + bytes.length);
      b[0] = 3;
      b.setRange(1, 1 + bytes.length, bytes);
      return b;
    } else if (val is DbBool) {
      return Uint8List.fromList([8, val.value ? 1 : 0]);
    } else {
      return val.toBytes();
    }
  }

  static int patchMvccRowDirect({
    required Uint8List dest,
    required ByteData srcData,
    Uint8List? srcBytes,
    required int srcOffset,
    required int srcLen,
    required int colIndex,
    required Uint8List newColBytes,
  }) {
    final bytes = srcBytes ??
        srcData.buffer.asUint8List(srcData.offsetInBytes, srcData.lengthInBytes);
    if (bytes[srcOffset + 12] == compactMagic) {
      final count = bytes[srcOffset + 13];
      if (colIndex >= count || newColBytes.isEmpty) return -1;
      final newTag = newColBytes[0];
      int newSerial;
      int newPayloadStart = 1;
      int newPayloadLen = newColBytes.length - 1;
      int? intVal;
      if (newTag == 0) {
        newSerial = 0;
        newPayloadLen = 0;
      } else if (newTag == 1) {
        if (newPayloadLen != 1 &&
            newPayloadLen != 2 &&
            newPayloadLen != 4 &&
            newPayloadLen != 8) {
          return -1;
        }
        final vbd = ByteData.sublistView(newColBytes);
        final v = newPayloadLen == 1
            ? vbd.getInt8(1)
            : newPayloadLen == 2
                ? vbd.getInt16(1)
                : newPayloadLen == 4
                    ? vbd.getInt32(1)
                    : vbd.getInt64(1);
        intVal = v;
        if (v == 0) {
          newSerial = 1;
          newPayloadLen = 0;
        } else if (v == 1) {
          newSerial = 2;
          newPayloadLen = 0;
        } else if (v >= -128 && v <= 127) {
          newSerial = 3;
          newPayloadLen = 1;
        } else if (v >= -32768 && v <= 32767) {
          newSerial = 4;
          newPayloadLen = 2;
        } else if (v >= -8388608 && v <= 8388607) {
          newSerial = 5;
          newPayloadLen = 3;
        } else if (v >= -2147483648 && v <= 2147483647) {
          newSerial = 6;
          newPayloadLen = 4;
        } else {
          newSerial = 7;
          newPayloadLen = 8;
        }
      } else if (newTag == 2 && newPayloadLen == 8) {
        newSerial = 8;
      } else if (newTag == 8 && newPayloadLen == 1) {
        newSerial = newColBytes[1] != 0 ? 10 : 9;
        newPayloadLen = 0;
      } else if (newTag == 3 && newPayloadLen <= maxCompactTextLen) {
        newSerial = 11 + newPayloadLen;
      } else {
        return -1;
      }
      final typesStart = srcOffset + 14;
      final oldSerial = bytes[typesStart + colIndex];
      final oldPayloadLen = compactSerialLen[oldSerial];
      final destBd = identical(dest, sharedTempBuffer)
          ? sharedTempByteData
          : ByteData.sublistView(dest);
      int curPayload = typesStart + count;
      for (int i = 0; i < colIndex; i++) {
        curPayload += compactSerialLen[bytes[typesStart + i]];
      }
      void writeNewPayload(int destPos) {
        if (newTag == 1 && intVal != null) {
          if (newSerial == 3) {
            dest[destPos] = intVal & 0xFF;
          } else if (newSerial == 4) {
            destBd.setInt16(destPos, intVal);
          } else if (newSerial == 5) {
            dest[destPos] = (intVal >> 16) & 0xFF;
            dest[destPos + 1] = (intVal >> 8) & 0xFF;
            dest[destPos + 2] = intVal & 0xFF;
          } else if (newSerial == 6) {
            destBd.setInt32(destPos, intVal);
          } else if (newSerial == 7) {
            destBd.setInt64(destPos, intVal);
          }
        } else if (newPayloadLen > 0) {
          dest.setRange(destPos, destPos + newPayloadLen, newColBytes, newPayloadStart);
        }
      }
      if (newPayloadLen == oldPayloadLen) {
        dest.setRange(0, srcLen, bytes, srcOffset);
        dest[14 + colIndex] = newSerial;
        writeNewPayload(curPayload - srcOffset);
        return srcLen;
      }
      dest.setRange(0, 14 + count, bytes, srcOffset);
      dest[14 + colIndex] = newSerial;
      final prefixLen = curPayload - (srcOffset + 14 + count);
      final destPayloadStart = 14 + count;
      if (prefixLen > 0) {
        dest.setRange(destPayloadStart, destPayloadStart + prefixLen, bytes, srcOffset + 14 + count);
      }
      int curDest = destPayloadStart + prefixLen;
      writeNewPayload(curDest);
      curDest += newPayloadLen;
      final suffixStart = curPayload + oldPayloadLen;
      final suffixLen = (srcOffset + srcLen) - suffixStart;
      if (suffixLen > 0) {
        dest.setRange(curDest, curDest + suffixLen, bytes, suffixStart);
        curDest += suffixLen;
      }
      return curDest;
    }
    final count = srcData.getUint16(srcOffset + 12);
    if (colIndex >= count) return -1;

    final relOffset = srcData.getUint16(srcOffset + 14 + colIndex * 2);
    final absOffset = srcOffset + 12 + relOffset;
    final nextRelOffset = (colIndex + 1 < count)
        ? srcData.getUint16(srcOffset + 14 + (colIndex + 1) * 2)
        : (srcLen - 12);
    final oldCellLen = (srcOffset + 12 + nextRelOffset) - absOffset;

    if (newColBytes.length == oldCellLen) {
      dest.setRange(0, srcLen, bytes, srcOffset);
      final destCellOffset = 12 + relOffset;
      dest.setRange(destCellOffset, destCellOffset + oldCellLen, newColBytes);
      return srcLen;
    }

    final destBd = identical(dest, sharedTempBuffer)
        ? sharedTempByteData
        : ByteData.sublistView(dest);
    dest.setRange(0, 12, bytes, srcOffset);
    destBd.setUint16(12, count);

    int curDestOffset = 14 + count * 2;
    for (int i = 0; i < count; i++) {
      destBd.setUint16(14 + i * 2, curDestOffset - 12);
      if (i == colIndex) {
        dest.setRange(curDestOffset, curDestOffset + newColBytes.length, newColBytes);
        curDestOffset += newColBytes.length;
      } else {
        final cRel = srcData.getUint16(srcOffset + 14 + i * 2);
        final cAbs = srcOffset + 12 + cRel;
        final cNextRel = (i + 1 < count)
            ? srcData.getUint16(srcOffset + 14 + (i + 1) * 2)
            : (srcLen - 12);
        final cLen = (srcOffset + 12 + cNextRel) - cAbs;
        if (cLen > 0) {
          dest.setRange(curDestOffset, curDestOffset + cLen, bytes, cAbs);
          curDestOffset += cLen;
        }
      }
    }
    return curDestOffset;
  }

  static Uint8List serializeRow(List<DbValue> values) {
    final count = values.length;
    final headerSize = 2 + count * 2;

    final valueBytesList = values.map((v) => v.toBytes()).toList();
    final valuesSize = valueBytesList.fold<int>(
      0,
      (sum, bytes) => sum + bytes.length,
    );

    final buffer = Uint8List(headerSize + valuesSize);
    final data = ByteData.sublistView(buffer);

    data.setUint16(0, count);
    int currentOffset = headerSize;
    for (int i = 0; i < count; i++) {
      data.setUint16(2 + i * 2, currentOffset);
      buffer.setAll(currentOffset, valueBytesList[i]);
      currentOffset += valueBytesList[i].length;
    }
    return buffer;
  }

  static List<DbValue> deserializeRow(
    Uint8List recordBytes, [
    int? expectedColumnCount,
    ToastManager? toastManager,
  ]) {
    final data = ByteData.sublistView(recordBytes);
    return deserializeRowFromView(data, 0, recordBytes.length, expectedColumnCount, toastManager);
  }

  static List<DbValue> deserializeRowFromView(
    ByteData data,
    int startOffsetInBytes,
    int recordLengthInBytes, [
    int? expectedColumnCount,
    ToastManager? toastManager,
  ]) {
    if (recordLengthInBytes >= 2 && data.getUint8(startOffsetInBytes) == compactMagic) {
      final bytes = data.buffer.asUint8List(data.offsetInBytes);
      final count = bytes[startOffsetInBytes + 1];
      final totalCols = expectedColumnCount != null && expectedColumnCount > count
          ? expectedColumnCount
          : count;
      final list = List<DbValue>.filled(totalCols, const DbNull());
      final typesStart = startOffsetInBytes + 2;
      int off = typesStart + count;
      for (int i = 0; i < count; i++) {
        final serial = bytes[typesStart + i];
        list[i] = decodeCompactCell(data, bytes, serial, off);
        off += compactSerialLen[serial];
      }
      return list;
    }
    final count = data.getUint16(startOffsetInBytes);
    final totalCols = expectedColumnCount != null && expectedColumnCount > count
        ? expectedColumnCount
        : count;
    final list = List<DbValue>.filled(totalCols, const DbNull());
    for (int i = 0; i < count; i++) {
      final startOffset = data.getUint16(startOffsetInBytes + 2 + i * 2);
      final endOffset = (i + 1 < count)
          ? data.getUint16(startOffsetInBytes + 2 + (i + 1) * 2)
          : recordLengthInBytes;
      final len = endOffset - startOffset;
      if (len > 0) {
        final absOffset = startOffsetInBytes + startOffset;
        final typeCode = data.getUint8(absOffset);
        if (typeCode == 1) {
          final valLen = len - 1;
          if (valLen == 4) {
            list[i] = DbInt(data.getInt32(absOffset + 1));
          } else if (valLen == 1) {
            list[i] = DbInt(data.getInt8(absOffset + 1));
          } else if (valLen == 2) {
            list[i] = DbInt(data.getInt16(absOffset + 1));
          } else if (valLen == 8) {
            list[i] = DbInt(data.getInt64(absOffset + 1));
          }
        } else if (typeCode == 2) {
          list[i] = DbDouble(data.getFloat64(absOffset + 1));
        } else if (typeCode == 6) {
          if (toastManager != null) {
            final startPage = data.getUint32(absOffset + 1);
            final totalSize = data.getUint32(absOffset + 5);
            final bytes = toastManager.readDataSync(startPage, totalSize);
            list[i] = DbText(utf8.decode(bytes));
          }
        } else if (typeCode == 7) {
          if (toastManager != null) {
            final startPage = data.getUint32(absOffset + 1);
            final totalSize = data.getUint32(absOffset + 5);
            final bytes = toastManager.readDataSync(startPage, totalSize);
            list[i] = DbJson.fromBytes(bytes);
          }
        } else if (typeCode == 13) {
          if (toastManager != null) {
            final startPage = data.getUint32(absOffset + 1);
            final totalSize = data.getUint32(absOffset + 5);
            final bytes = toastManager.readDataSync(startPage, totalSize);
            list[i] = DbBlob(bytes);
          }
        } else {
          list[i] = DbValue.fromBytes(data, absOffset, len);
        }
      }
    }
    return list;
  }

  static DbValue deserializeCell(
    Uint8List recordBytes,
    int colIndex, [
    ToastManager? toastManager,
  ]) {
    if (recordBytes.length < 2) return DbNull();
    final data = ByteData.sublistView(recordBytes);
    return deserializeCellFromView(
      data,
      0,
      recordBytes.length,
      colIndex,
      toastManager,
    );
  }

  static DbValue deserializeCellFromView(
    ByteData data,
    int startOffsetInBytes,
    int recordLengthInBytes,
    int colIndex, [
    ToastManager? toastManager,
  ]) {
    if (recordLengthInBytes < 2) return DbNull();
    if (data.getUint8(startOffsetInBytes) == compactMagic) {
      final bytes = data.buffer.asUint8List(data.offsetInBytes);
      final count = bytes[startOffsetInBytes + 1];
      if (colIndex >= count) return DbNull();
      final typesStart = startOffsetInBytes + 2;
      int off = typesStart + count;
      for (int i = 0; i < colIndex; i++) {
        off += compactSerialLen[bytes[typesStart + i]];
      }
      return decodeCompactCell(data, bytes, bytes[typesStart + colIndex], off);
    }
    final count = data.getUint16(startOffsetInBytes);
    if (colIndex >= count) return DbNull();

    final startOffset = data.getUint16(startOffsetInBytes + 2 + colIndex * 2);
    final endOffset = (colIndex + 1 < count)
        ? data.getUint16(startOffsetInBytes + 2 + (colIndex + 1) * 2)
        : recordLengthInBytes;

    final len = endOffset - startOffset;
    if (len <= 0 || startOffset + len > recordLengthInBytes) return DbNull();
    final absOffset = startOffsetInBytes + startOffset;
    final typeCode = data.getUint8(absOffset);
    if (typeCode == 6) {
      if (toastManager != null) {
        final startPage = data.getUint32(absOffset + 1);
        final totalSize = data.getUint32(absOffset + 5);
        final bytes = toastManager.readDataSync(startPage, totalSize);
        return DbText(utf8.decode(bytes));
      }
      return DbNull();
    } else if (typeCode == 7) {
      if (toastManager != null) {
        final startPage = data.getUint32(absOffset + 1);
        final totalSize = data.getUint32(absOffset + 5);
        final bytes = toastManager.readDataSync(startPage, totalSize);
        return DbJson.fromBytes(bytes);
      }
      return DbNull();
    } else if (typeCode == 13) {
      if (toastManager != null) {
        final startPage = data.getUint32(absOffset + 1);
        final totalSize = data.getUint32(absOffset + 5);
        final bytes = toastManager.readDataSync(startPage, totalSize);
        return DbBlob(bytes);
      }
      return DbNull();
    }
    return DbValue.fromBytes(data, absOffset, len);
  }
}

class SlottedPageHelper {
  // Page Layout:
  // Offset 0: pageType (1 byte, 1 = Row Data Page)
  // Offset 1: rowCount (2 bytes)
  // Offset 3: freeSpaceOffset (2 bytes, starts at 4096)
  // Slot array starts at 5: list of 4-byte slots (2 bytes offset, 2 bytes length)

  static const int headerSize = 5;

  static void initPage(Page page, [int? maxPayloadSize]) {
    final data = page.byteData;
    data.setUint8(0, 1); // Page Type = 1
    data.setUint16(1, 0); // rowCount = 0
    final freeSpace = maxPayloadSize ?? page.data.length;
    data.setUint16(3, freeSpace); // freeSpaceOffset
    page.rowCount = 0;
    page.freeSpaceOffset = freeSpace;
    page.markDirty();
  }

  static int getRowCount(Page page) {
    if (page.data.length < headerSize) return 0;
    if (page.byteData.getUint8(0) != 1) return 0; // Not a valid row data page
    final count = page.rowCount ??= page.byteData.getUint16(1);
    final maxSlots = (page.data.length - headerSize) ~/ 4;
    if (count > maxSlots) {
      throw DatabaseIntegrityException(
        'Corrupted slotted page: rowCount $count exceeds maxSlots $maxSlots',
      );
    }
    return count;
  }

  static int getFreeSpaceOffset(Page page) {
    final offset = page.freeSpaceOffset ??= page.byteData.getUint16(3);
    if (offset < headerSize || offset > page.data.length) {
      throw DatabaseIntegrityException(
        'Corrupted slotted page: freeSpaceOffset $offset is out of bounds (headerSize=$headerSize, pageSize=${page.data.length})',
      );
    }
    return offset;
  }

  static bool insertRecord(Page page, Uint8List recordBytes) {
    final data = page.byteData;
    final rowCount = getRowCount(page);
    final freeSpaceOffset = getFreeSpaceOffset(page);
    final recordLen = recordBytes.length;
    final allocLen = recordLen;

    final requiredSpace = allocLen + 4; // record + slot size (4 bytes)
    final currentSlotEnd = headerSize + rowCount * 4;

    if (freeSpaceOffset - currentSlotEnd < requiredSpace) {
      return false; // Page full
    }

    final newFreeSpaceOffset = freeSpaceOffset - allocLen;
    if (newFreeSpaceOffset < currentSlotEnd + 4 || newFreeSpaceOffset + recordLen > page.data.length) {
      throw DatabaseIntegrityException(
        'Slotted page bounds violation: newFreeSpaceOffset $newFreeSpaceOffset is invalid',
      );
    }
    page.data.setRange(newFreeSpaceOffset, newFreeSpaceOffset + recordLen, recordBytes);

    // Write slot info
    data.setUint16(currentSlotEnd, newFreeSpaceOffset);
    data.setUint16(currentSlotEnd + 2, recordLen);

    // Update headers
    final newRowCount = rowCount + 1;
    page.rowCount = newRowCount;
    page.freeSpaceOffset = newFreeSpaceOffset;
    data.setUint16(1, newRowCount);
    data.setUint16(3, newFreeSpaceOffset);
    page.markDirty();
    return true;
  }

  static bool insertRecordDirect(Page page, Uint8List src, int recordLen) {
    final data = page.byteData;
    final rowCount = getRowCount(page);
    final freeSpaceOffset = getFreeSpaceOffset(page);
    final allocLen = recordLen;

    final requiredSpace = allocLen + 4; // record + slot size (4 bytes)
    final currentSlotEnd = headerSize + rowCount * 4;

    if (freeSpaceOffset - currentSlotEnd < requiredSpace) {
      return false; // Page full
    }

    final newFreeSpaceOffset = freeSpaceOffset - allocLen;
    if (newFreeSpaceOffset < currentSlotEnd + 4 || newFreeSpaceOffset + recordLen > page.data.length) {
      throw DatabaseIntegrityException(
        'Slotted page bounds violation: newFreeSpaceOffset $newFreeSpaceOffset is invalid',
      );
    }
    page.data.setRange(
      newFreeSpaceOffset,
      newFreeSpaceOffset + recordLen,
      src,
      0,
    );

    // Write slot info
    data.setUint16(currentSlotEnd, newFreeSpaceOffset);
    data.setUint16(currentSlotEnd + 2, recordLen);

    // Update headers
    final newRowCount = rowCount + 1;
    page.rowCount = newRowCount;
    page.freeSpaceOffset = newFreeSpaceOffset;
    data.setUint16(1, newRowCount);
    data.setUint16(3, newFreeSpaceOffset);
    page.markDirty();
    return true;
  }

  static Uint8List? getRecord(Page page, int slotIndex) {
    if (page.data.length < headerSize) return null;
    final data = page.byteData;
    final rowCount = getRowCount(page);
    if (slotIndex >= rowCount) return null;

    final slotOffset = headerSize + slotIndex * 4;
    if (slotOffset + 4 > page.data.length) return null;
    final offset = data.getUint16(slotOffset);
    final len = data.getUint16(slotOffset + 2);

    if (len == 0 || offset < headerSize || offset >= page.data.length || offset + len > page.data.length) return null;
    return Uint8List.view(
      page.data.buffer,
      page.data.offsetInBytes + offset,
      len,
    );
  }
}

class RowTableFile {
  final PageCache cache;
  final String tableName;
  final String dbDirectory;
  late final ToastManager toastManager;

  RowTableFile({
    required this.cache,
    required this.tableName,
    required this.dbDirectory,
  }) {
    toastManager = ToastManager(
      cache: cache,
      dbDirectory: dbDirectory,
      tableName: tableName,
    );
  }

  String get filePath => '$dbDirectory/$tableName.db';

  Pager? _cachedPager;
  Pager get pager => _cachedPager ??= cache.getOrCreatePager(filePath);

  int? _cachedPageCount;
  int _observedRollbackGen = -1;
  int get maxPayloadSize => cache.maxPagePayloadSize;

  void _ensureSyncedWithRollback() {
    final gen = cache.rollbackGeneration;
    if (_observedRollbackGen != gen) {
      _observedRollbackGen = gen;
      // Rollback/savepoint already cleared pinCount on evicted pages and may have
      // truncated the file, so detach without unpinning a potentially stale object.
      _activeInsertPage = null;
      _activeInsertPageId = -1;
      _cachedPageCount = null;
    }
  }

  int getPageCount() {
    _ensureSyncedWithRollback();
    if (_cachedPageCount == null) {
      _cachedPageCount = cache.getActualPageCountSync(filePath);
    }
    return _cachedPageCount!;
  }

  Page? _activeInsertPage;
  int _activeInsertPageId = -1;

  void flushActivePageSync() {
    if (_activeInsertPage != null) {
      cache.unpinPageSync(filePath, _activeInsertPageId, isDirty: true);
      _activeInsertPage = null;
      _activeInsertPageId = -1;
    }
    _cachedPageCount = null;
  }

  void resetActivePageSync() {
    if (_activeInsertPage != null) {
      cache.unpinPageSync(filePath, _activeInsertPageId, isDirty: false);
      _activeInsertPage = null;
      _activeInsertPageId = -1;
    }
    _cachedPageCount = null;
  }

  void insertRawRecordSync(Uint8List recordBytes) {
    _ensureSyncedWithRollback();
    if (_activeInsertPage != null) {
      cache.logPageBeforeModifySync(filePath, _activeInsertPageId);
      final success = SlottedPageHelper.insertRecordDirect(
        _activeInsertPage!,
        recordBytes,
        recordBytes.length,
      );
      if (success) {
        _activeInsertPage!.isDirty = true;
        return;
      }
      flushActivePageSync();
    }

    int pageCount = getPageCount();

    if (pageCount == 0) {
      final page = cache.pinPageSync(filePath, 0);
      cache.logPageBeforeModifySync(filePath, 0);
      SlottedPageHelper.initPage(page, maxPayloadSize);
      final ok = SlottedPageHelper.insertRecordDirect(
        page,
        recordBytes,
        recordBytes.length,
      );
      if (!ok) {
        cache.unpinPageSync(filePath, 0, isDirty: false);
        final maxCapacity = maxPayloadSize - SlottedPageHelper.headerSize - 4;
        throw DatabaseIntegrityException(
          'Record size (${recordBytes.length} bytes) exceeds maximum slotted page capacity ($maxCapacity bytes).',
        );
      }
      page.isDirty = true;
      _activeInsertPage = page;
      _activeInsertPageId = 0;
      _cachedPageCount = 1;
      return;
    }

    final lastPageId = pageCount - 1;
    final lastPage = cache.pinPageSync(filePath, lastPageId);
    cache.logPageBeforeModifySync(filePath, lastPageId);
    final success = SlottedPageHelper.insertRecordDirect(
      lastPage,
      recordBytes,
      recordBytes.length,
    );

    if (success) {
      lastPage.isDirty = true;
      _activeInsertPage = lastPage;
      _activeInsertPageId = lastPageId;
    } else {
      cache.unpinPageSync(filePath, lastPageId, isDirty: false);
      final newPageId = pageCount;
      final newPage = cache.pinPageSync(filePath, newPageId);
      cache.logPageBeforeModifySync(filePath, newPageId);
      SlottedPageHelper.initPage(newPage, maxPayloadSize);
      final ok = SlottedPageHelper.insertRecordDirect(
        newPage,
        recordBytes,
        recordBytes.length,
      );
      if (!ok) {
        cache.unpinPageSync(filePath, newPageId, isDirty: false);
        final maxCapacity = maxPayloadSize - SlottedPageHelper.headerSize - 4;
        throw DatabaseIntegrityException(
          'Record size (${recordBytes.length} bytes) exceeds maximum slotted page capacity ($maxCapacity bytes).',
        );
      }
      newPage.isDirty = true;
      _activeInsertPage = newPage;
      _activeInsertPageId = newPageId;
      _cachedPageCount = newPageId + 1;
    }
  }

  BTreePointer insertSync(List<DbValue> row, {int xmin = 0, int rollPtr = 0}) {
    _ensureSyncedWithRollback();
    final recordLen = RecordSerializer.serializeMvccRowDirect(
      _sharedTempBuffer,
      row,
      xmin,
      0,
      rollPtr,
      toastManager,
    );

    if (_activeInsertPage != null) {
      cache.logPageBeforeModifySync(filePath, _activeInsertPageId);
      final success = SlottedPageHelper.insertRecordDirect(
        _activeInsertPage!,
        _sharedTempBuffer,
        recordLen,
      );
      if (success) {
        _activeInsertPage!.isDirty = true;
        final slotId = SlottedPageHelper.getRowCount(_activeInsertPage!) - 1;
        return BTreePointer(_activeInsertPageId, slotId);
      }
      flushActivePageSync();
    }

    int pageCount = getPageCount();

    if (pageCount == 0) {
      final page = cache.pinPageSync(filePath, 0);
      cache.logPageBeforeModifySync(filePath, 0);
      SlottedPageHelper.initPage(page, maxPayloadSize);
      final ok = SlottedPageHelper.insertRecordDirect(page, _sharedTempBuffer, recordLen);
      if (!ok) {
        cache.unpinPageSync(filePath, 0, isDirty: false);
        final maxCapacity = maxPayloadSize - SlottedPageHelper.headerSize - 4;
        throw DatabaseIntegrityException(
          'Record size ($recordLen bytes) exceeds maximum slotted page capacity ($maxCapacity bytes).',
        );
      }
      page.isDirty = true;
      _activeInsertPage = page;
      _activeInsertPageId = 0;
      _cachedPageCount = 1;
      return BTreePointer(0, 0);
    }

    final lastPageId = pageCount - 1;
    final page = cache.pinPageSync(filePath, lastPageId);
    cache.logPageBeforeModifySync(filePath, lastPageId);
    final success = SlottedPageHelper.insertRecordDirect(
      page,
      _sharedTempBuffer,
      recordLen,
    );

    if (success) {
      page.isDirty = true;
      final slotId = SlottedPageHelper.getRowCount(page) - 1;
      _activeInsertPage = page;
      _activeInsertPageId = lastPageId;
      return BTreePointer(lastPageId, slotId);
    } else {
      cache.unpinPageSync(filePath, lastPageId, isDirty: false);
      final newPageId = pageCount;
      final newPage = cache.pinPageSync(filePath, newPageId);
      cache.logPageBeforeModifySync(filePath, newPageId);
      SlottedPageHelper.initPage(newPage, maxPayloadSize);
      final ok = SlottedPageHelper.insertRecordDirect(
        newPage,
        _sharedTempBuffer,
        recordLen,
      );
      if (!ok) {
        cache.unpinPageSync(filePath, newPageId, isDirty: false);
        final maxCapacity = maxPayloadSize - SlottedPageHelper.headerSize - 4;
        throw DatabaseIntegrityException(
          'Record size ($recordLen bytes) exceeds maximum slotted page capacity ($maxCapacity bytes).',
        );
      }
      newPage.isDirty = true;
      final newSlotId = SlottedPageHelper.getRowCount(newPage) - 1;
      _activeInsertPage = newPage;
      _activeInsertPageId = newPageId;
      _cachedPageCount = newPageId + 1;
      return BTreePointer(newPageId, newSlotId);
    }
  }

  List<BTreePointer>? insertBatchSync(
    List<List<DbValue>> rows, {
    int xmin = 0,
    int rollPtr = 0,
    bool generatePointers = true,
    Int32List? outPageIds,
    Int32List? outSlotIds,
  }) {
    flushActivePageSync();
    final p = pager;
    int pageCount = cache.getActualPageCountSync(filePath);

    final pointers = (generatePointers && outPageIds == null) ? <BTreePointer>[] : null;
    if (rows.isEmpty) return pointers;

    int currentPageId = pageCount > 0 ? pageCount - 1 : 0;
    Page page;
    if (pageCount == 0 && !cache.isTransactionActive) {
      page = cache.getOrCreateBlankPageSync(p, 0);
      SlottedPageHelper.initPage(page, maxPayloadSize);
    } else {
      page = cache.pinPagerPageSync(p, currentPageId);
      if (pageCount == 0) {
        SlottedPageHelper.initPage(page, maxPayloadSize);
      }
    }

    ByteData data = page.byteData;
    int rowCount = data.getUint16(1);
    int freeSpaceOffset = data.getUint16(3);
    final maxSlots = (page.data.length - 5) ~/ 4;
    if (rowCount > maxSlots) {
      throw DatabaseIntegrityException('Corrupted slotted page: rowCount $rowCount exceeds maxSlots $maxSlots');
    }
    if (freeSpaceOffset < 5 || freeSpaceOffset > page.data.length) {
      throw DatabaseIntegrityException('Corrupted slotted page: freeSpaceOffset $freeSpaceOffset is out of bounds (min=5, max=${page.data.length})');
    }
    bool pageDirty = pageCount == 0;
    final isTx = cache.isTransactionActive;

    for (int r = 0; r < rows.length; r++) {
      final row = rows[r];
      final recordLen = RecordSerializer.serializeMvccRowDirect(
        _sharedTempBuffer,
        row,
        xmin,
        0,
        rollPtr,
        toastManager,
      );

      final allocLen = recordLen;
      final requiredSpace = allocLen + 4;
      final maxCapacity = maxPayloadSize - SlottedPageHelper.headerSize;
      if (requiredSpace > maxCapacity) {
        throw DatabaseIntegrityException(
          'Record size ($recordLen bytes) exceeds maximum slotted page capacity (${maxCapacity - 4} bytes).',
        );
      }
      final currentSlotEnd = 5 + rowCount * 4;

      if (freeSpaceOffset - currentSlotEnd < requiredSpace) {
        data.setUint16(1, rowCount);
        data.setUint16(3, freeSpaceOffset);
        page.rowCount = rowCount;
        page.freeSpaceOffset = freeSpaceOffset;
        cache.unpinPage(page, isDirty: pageDirty);

        currentPageId++;
        page = !isTx
            ? cache.getOrCreateBlankPageSync(p, currentPageId)
            : cache.pinPagerPageSync(p, currentPageId);
        SlottedPageHelper.initPage(page, maxPayloadSize);
        data = page.byteData;
        rowCount = 0;
        freeSpaceOffset = maxPayloadSize;
        pageDirty = true;
      }

      final newFreeSpaceOffset = freeSpaceOffset - allocLen;
      final pageBytes = page.data;
      pageBytes.setRange(
        newFreeSpaceOffset,
        newFreeSpaceOffset + recordLen,
        _sharedTempBuffer,
        0,
      );

      final slotOffset = 5 + rowCount * 4;
      data.setUint16(slotOffset, newFreeSpaceOffset);
      data.setUint16(slotOffset + 2, recordLen);

      if (outPageIds != null) {
        outPageIds[r] = currentPageId;
        outSlotIds![r] = rowCount;
      } else if (generatePointers) {
        pointers!.add(BTreePointer(currentPageId, rowCount));
      }

      rowCount++;
      freeSpaceOffset = newFreeSpaceOffset;
      pageDirty = true;
    }

    // Save final page headers
    data.setUint16(1, rowCount);
    data.setUint16(3, freeSpaceOffset);
    page.rowCount = rowCount;
    page.freeSpaceOffset = freeSpaceOffset;
    cache.unpinPage(page, isDirty: pageDirty);
    p.updatePageCountAfterBulkBuildSync(currentPageId + 1);
    return pointers;
  }

  List<BTreePointer>? turboInsertBatchSync(
    List<List<dynamic>> rows,
    List<DataType> colTypes, {
    int xmin = 0,
    int rollPtr = 0,
    bool generatePointers = true,
    Int32List? outPageIds,
    Int32List? outSlotIds,
  }) {
    flushActivePageSync();
    final p = pager;
    int pageCount = cache.getActualPageCountSync(filePath);

    final pointers = (generatePointers && outPageIds == null) ? <BTreePointer>[] : null;
    if (rows.isEmpty) return pointers;

    int currentPageId = pageCount > 0 ? pageCount - 1 : 0;
    final isTx = cache.isTransactionActive;
    Page page;
    if (pageCount == 0 && !isTx) {
      page = cache.getOrCreateBlankPageSync(p, 0);
      SlottedPageHelper.initPage(page, maxPayloadSize);
    } else {
      page = cache.pinPagerPageSync(p, currentPageId);
      if (pageCount == 0) {
        SlottedPageHelper.initPage(page, maxPayloadSize);
      }
    }

    ByteData data = page.byteData;
    int rowCount = data.getUint16(1);
    int freeSpaceOffset = data.getUint16(3);
    final maxSlots = (page.data.length - 5) ~/ 4;
    if (rowCount > maxSlots) {
      throw DatabaseIntegrityException('Corrupted slotted page: rowCount $rowCount exceeds maxSlots $maxSlots');
    }
    if (freeSpaceOffset < 5 || freeSpaceOffset > page.data.length) {
      throw DatabaseIntegrityException('Corrupted slotted page: freeSpaceOffset $freeSpaceOffset is out of bounds (min=5, max=${page.data.length})');
    }
    bool pageDirty = pageCount == 0;

    for (int r = 0; r < rows.length; r++) {
      final rawRow = rows[r];
      final recordLen = RecordSerializer.serializeRawMvccRowDirect(
        _sharedTempBuffer,
        rawRow,
        colTypes,
        xmin,
        0,
        rollPtr,
        toastManager,
      );

      final allocLen = recordLen;
      final requiredSpace = allocLen + 4;
      final maxCapacity = maxPayloadSize - SlottedPageHelper.headerSize;
      if (requiredSpace > maxCapacity) {
        throw DatabaseIntegrityException(
          'Record size ($recordLen bytes) exceeds maximum slotted page capacity (${maxCapacity - 4} bytes).',
        );
      }
      final currentSlotEnd = 5 + rowCount * 4;

      if (freeSpaceOffset - currentSlotEnd < requiredSpace) {
        data.setUint16(1, rowCount);
        data.setUint16(3, freeSpaceOffset);
        page.rowCount = rowCount;
        page.freeSpaceOffset = freeSpaceOffset;
        cache.unpinPage(page, isDirty: pageDirty);

        currentPageId++;
        page = !isTx
            ? cache.getOrCreateBlankPageSync(p, currentPageId)
            : cache.pinPagerPageSync(p, currentPageId);
        SlottedPageHelper.initPage(page, maxPayloadSize);
        data = page.byteData;
        rowCount = 0;
        freeSpaceOffset = maxPayloadSize;
        pageDirty = true;
      }

      final newFreeSpaceOffset = freeSpaceOffset - allocLen;
      final pageBytes = page.data;
      pageBytes.setRange(
        newFreeSpaceOffset,
        newFreeSpaceOffset + recordLen,
        _sharedTempBuffer,
        0,
      );

      final slotOffset = 5 + rowCount * 4;
      data.setUint16(slotOffset, newFreeSpaceOffset);
      data.setUint16(slotOffset + 2, recordLen);

      if (outPageIds != null) {
        outPageIds[r] = currentPageId;
        outSlotIds![r] = rowCount;
      } else if (generatePointers) {
        pointers!.add(BTreePointer(currentPageId, rowCount));
      }

      rowCount++;
      freeSpaceOffset = newFreeSpaceOffset;
      pageDirty = true;
    }

    // Save final page headers
    data.setUint16(1, rowCount);
    data.setUint16(3, freeSpaceOffset);
    page.rowCount = rowCount;
    page.freeSpaceOffset = freeSpaceOffset;
    cache.unpinPage(page, isDirty: pageDirty);
    p.updatePageCountAfterBulkBuildSync(currentPageId + 1);
    return pointers;
  }

  void deleteRecordSync(int pageId, int slotId, int currentTxId) {
    final page = cache.pinPageSync(filePath, pageId);
    final bd = page.byteData;
    final rowCount = bd.getUint16(1);
    if (slotId >= 0 && slotId < rowCount) {
      final slotOffset = SlottedPageHelper.headerSize + slotId * 4;
      final offset = bd.getUint16(slotOffset);
      final recLen = bd.getUint16(slotOffset + 2);
      if (recLen >= 12 && offset + recLen <= page.data.length) {
        cache.logPageBeforeModifySync(filePath, pageId);
        bd.setUint32(offset + 4, currentTxId);
        cache.unpinPageSync(filePath, pageId, isDirty: true);
        return;
      }
    }
    cache.unpinPageSync(filePath, pageId, isDirty: false);
  }

  RowCursor scanSync({
    int currentTxId = 0,
    Set<int>? activeTxIds,
    MvccTransactionManager? txManager,
    List<int>? projectedColIndexes,
    int? expectedColumnCount,
    int? asOfTxId,
  }) {
    flushActivePageSync();
    final pageCount = cache.getActualPageCountSync(filePath);
    final mgr = txManager ?? cache.mvccTxManager;
    final actIds = activeTxIds ?? const <int>{};
    return RowCursor(
      cache: cache,
      filePath: filePath,
      pageCount: pageCount,
      mgr: mgr,
      currentTxId: currentTxId,
      activeTxIds: actIds,
      projectedColIndexes: projectedColIndexes,
      tableFile: this,
      expectedColumnCount: expectedColumnCount,
      asOfTxId: asOfTxId,
    );
  }

  List<DbValue> deserializePartialRow(
    Uint8List recordBytes,
    List<int> colIndexes,
    List<DbValue>? reuseList, [
    int? expectedColumnCount,
  ]) =>
      _deserializePartialRow(
        recordBytes,
        colIndexes,
        reuseList,
        expectedColumnCount,
      );

  List<DbValue> deserializePartialRowFromView(
    ByteData data,
    int rowStart,
    int rowLength,
    List<int> colIndexes,
    List<DbValue>? reuseList, [
    int? expectedColumnCount,
  ]) {
    if (colIndexes.isEmpty) return const <DbValue>[];
    if (rowLength >= 2 && data.getUint8(rowStart) == RecordSerializer.compactMagic) {
      final bytes = data.buffer.asUint8List(data.offsetInBytes);
      final count = bytes[rowStart + 1];
      final targetCount = expectedColumnCount ?? count;
      final List<DbValue> list =
          (reuseList != null && reuseList.length == targetCount)
              ? reuseList
              : List<DbValue>.filled(targetCount, const DbNull());
      final typesStart = rowStart + 2;
      final payloadStart = typesStart + count;
      int prevCol = 0;
      int off = payloadStart;
      for (int i = 0; i < colIndexes.length; i++) {
        final colIdx = colIndexes[i];
        if (colIdx < count) {
          if (colIdx < prevCol) {
            prevCol = 0;
            off = payloadStart;
          }
          while (prevCol < colIdx) {
            off += RecordSerializer.compactSerialLen[bytes[typesStart + prevCol]];
            prevCol++;
          }
          list[colIdx] = RecordSerializer.decodeCompactCell(
            data,
            bytes,
            bytes[typesStart + colIdx],
            off,
          );
        } else if (colIdx < targetCount) {
          list[colIdx] = const DbNull();
        }
      }
      return list;
    }
    final count = data.getUint16(rowStart);
    final targetCount = expectedColumnCount ?? count;
    final List<DbValue> list;
    if (reuseList != null && reuseList.length == targetCount) {
      list = reuseList;
    } else {
      list = List<DbValue>.filled(targetCount, const DbNull());
    }
    for (int i = 0; i < colIndexes.length; i++) {
      final colIdx = colIndexes[i];
      if (colIdx < count) {
        final startOffset = data.getUint16(rowStart + 2 + colIdx * 2);
        final endOffset = (colIdx + 1 < count)
            ? data.getUint16(rowStart + 2 + (colIdx + 1) * 2)
            : rowLength;
        final len = endOffset - startOffset;
        if (len > 0) {
          final absOffset = rowStart + startOffset;
          final typeCode = data.getUint8(absOffset);
          if (typeCode == 1) {
            final valLen = len - 1;
            final valOffset = absOffset + 1;
            if (valLen == 1) {
              list[colIdx] = DbInt(data.getInt8(valOffset));
            } else if (valLen == 2) {
              list[colIdx] = DbInt(data.getInt16(valOffset));
            } else if (valLen == 4) {
              list[colIdx] = DbInt(data.getInt32(valOffset));
            } else if (valLen == 8) {
              list[colIdx] = DbInt(data.getInt64(valOffset));
            } else {
              list[colIdx] = const DbNull();
            }
          } else if (typeCode == 2) {
            list[colIdx] = DbDouble(data.getFloat64(absOffset + 1));
          } else if (typeCode == 6) {
            final startPage = data.getUint32(absOffset + 1);
            final totalSize = data.getUint32(absOffset + 5);
            final bytes = toastManager.readDataSync(startPage, totalSize);
            list[colIdx] = DbText(utf8.decode(bytes));
          } else if (typeCode == 7) {
            final startPage = data.getUint32(absOffset + 1);
            final totalSize = data.getUint32(absOffset + 5);
            final bytes = toastManager.readDataSync(startPage, totalSize);
            list[colIdx] = DbJson.fromBytes(bytes);
          } else if (typeCode == 13) {
            final startPage = data.getUint32(absOffset + 1);
            final totalSize = data.getUint32(absOffset + 5);
            final bytes = toastManager.readDataSync(startPage, totalSize);
            list[colIdx] = DbBlob(bytes);
          } else {
            list[colIdx] = DbValue.fromBytes(data, absOffset, len);
          }
        } else if (colIdx < targetCount) {
          list[colIdx] = const DbNull();
        }
      } else if (colIdx < targetCount) {
        list[colIdx] = const DbNull();
      }
    }
    return list;
  }

  List<DbValue> _deserializePartialRow(
    Uint8List recordBytes,
    List<int> colIndexes,
    List<DbValue>? reuseList, [
    int? expectedColumnCount,
  ]) {
    if (colIndexes.isEmpty) return const <DbValue>[];
    final data = ByteData.sublistView(recordBytes);
    if (recordBytes.length >= 2 && recordBytes[0] == RecordSerializer.compactMagic) {
      final count = recordBytes[1];
      final targetCount = expectedColumnCount ?? count;
      final List<DbValue> list;
      if (reuseList != null && reuseList.length == targetCount) {
        list = reuseList;
        list.fillRange(0, targetCount, const DbNull());
      } else {
        list = List<DbValue>.filled(targetCount, const DbNull());
      }
      final payloadStart = 2 + count;
      int prevCol = 0;
      int off = payloadStart;
      for (final colIdx in colIndexes) {
        if (colIdx < count) {
          if (colIdx < prevCol) {
            prevCol = 0;
            off = payloadStart;
          }
          while (prevCol < colIdx) {
            off += RecordSerializer.compactSerialLen[recordBytes[2 + prevCol]];
            prevCol++;
          }
          list[colIdx] = RecordSerializer.decodeCompactCell(
            data,
            recordBytes,
            recordBytes[2 + colIdx],
            off,
          );
        }
      }
      return list;
    }
    final count = data.getUint16(0);
    final targetCount = expectedColumnCount ?? count;
    List<DbValue> list;
    if (reuseList != null && reuseList.length == targetCount) {
      list = reuseList;
      list.fillRange(0, targetCount, DbNull());
    } else {
      list = List<DbValue>.filled(targetCount, DbNull());
    }
    for (final colIdx in colIndexes) {
      if (colIdx < count) {
        final startOffset = data.getUint16(2 + colIdx * 2);
        final endOffset = (colIdx + 1 < count)
            ? data.getUint16(2 + (colIdx + 1) * 2)
            : recordBytes.length;
        final len = endOffset - startOffset;
        if (len > 0) {
          final typeCode = data.getUint8(startOffset);
          if (typeCode == 6) {
            final startPage = data.getUint32(startOffset + 1);
            final totalSize = data.getUint32(startOffset + 5);
            final bytes = toastManager.readDataSync(startPage, totalSize);
            list[colIdx] = DbText(utf8.decode(bytes));
          } else if (typeCode == 7) {
            final startPage = data.getUint32(startOffset + 1);
            final totalSize = data.getUint32(startOffset + 5);
            final bytes = toastManager.readDataSync(startPage, totalSize);
            list[colIdx] = DbJson.fromBytes(bytes);
          } else if (typeCode == 13) {
            final startPage = data.getUint32(startOffset + 1);
            final totalSize = data.getUint32(startOffset + 5);
            final bytes = toastManager.readDataSync(startPage, totalSize);
            list[colIdx] = DbBlob(bytes);
          } else {
            list[colIdx] = DbValue.fromBytes(data, startOffset, len);
          }
        }
      } else if (colIdx < targetCount) {
        list[colIdx] = DbNull();
      }
    }
    return list;
  }
}

class RowCursor extends Iterable<List<DbValue>>
    implements Iterator<List<DbValue>> {
  final PageCache cache;
  final String filePath;
  final int pageCount;
  final MvccTransactionManager mgr;
  final int currentTxId;
  final Set<int> activeTxIds;
  final List<int>? projectedColIndexes;
  final RowTableFile tableFile;
  final int? expectedColumnCount;

  final int? asOfTxId;

  int _currentPageId = 0;
  Page? _currentPage;
  int _currentRowCount = 0;
  int _currentSlot = 0;
  List<DbValue>? _current;
  List<DbValue>? _reusedRowList;

  RowCursor({
    required this.cache,
    required this.filePath,
    required this.pageCount,
    required this.mgr,
    required this.currentTxId,
    required this.activeTxIds,
    this.projectedColIndexes,
    required this.tableFile,
    this.expectedColumnCount,
    this.asOfTxId,
  });

  @override
  Iterator<List<DbValue>> get iterator => this;

  @override
  List<DbValue> get current => _current!;

  int get currentPageId => _currentPageId;
  int get currentSlotId => _currentSlot - 1;
  BTreePointer get currentPointer => BTreePointer(_currentPageId, _currentSlot - 1);

  @override
  bool moveNext() {
    while (_currentPageId < pageCount) {
      if (_currentPage == null) {
        _currentPage = cache.pinPageSync(filePath, _currentPageId);
        _currentRowCount = SlottedPageHelper.getRowCount(_currentPage!);
        _currentSlot = 0;
      }

      final page = _currentPage!;
      final data = page.byteData;
      while (_currentSlot < _currentRowCount) {
        final slotId = _currentSlot++;
        final slotOffset = SlottedPageHelper.headerSize + slotId * 4;
        if (slotOffset + 4 > page.data.length) continue;
        final recOffset = data.getUint16(slotOffset);
        final recLen = data.getUint16(slotOffset + 2);
        if (recLen == 0 || recOffset >= page.data.length || recOffset + recLen > page.data.length) continue;

        if (recLen >= 12) {
          final xmin = data.getUint32(recOffset);
          final xmax = data.getUint32(recOffset + 4);
          bool isVisible = false;
          if (asOfTxId != null) {
            isVisible = xmin <= asOfTxId! && (xmax == 0 || xmax > asOfTxId!);
          } else {
            isVisible = (currentTxId == 0 && activeTxIds.isEmpty && xmin != 0 && xmax == 0 && mgr.txStatusMap.isEmpty) ||
                mgr.isVisible(xmin, xmax, currentTxId, activeTxIds);
          }
          if (isVisible) {
            final rowStart = recOffset + 12;
            final rowLen = recLen - 12;
            try {
              if (projectedColIndexes != null) {
                _reusedRowList = tableFile.deserializePartialRowFromView(
                  data,
                  rowStart,
                  rowLen,
                  projectedColIndexes!,
                  _reusedRowList,
                  expectedColumnCount,
                );
                _current = _reusedRowList;
              } else {
                _current = RecordSerializer.deserializeRowFromView(
                  data,
                  rowStart,
                  rowLen,
                  expectedColumnCount,
                  tableFile.toastManager,
                );
              }
              return true;
            } catch (_) {
              continue;
            }
          }
        } else {
          try {
            if (projectedColIndexes != null) {
              _reusedRowList = tableFile.deserializePartialRowFromView(
                data,
                recOffset,
                recLen,
                projectedColIndexes!,
                _reusedRowList,
                expectedColumnCount,
              );
              _current = _reusedRowList;
            } else {
              _current = RecordSerializer.deserializeRowFromView(
                data,
                recOffset,
                recLen,
                expectedColumnCount,
                tableFile.toastManager,
              );
            }
            return true;
          } catch (_) {
            continue;
          }
        }
      }

      cache.unpinPageSync(filePath, _currentPageId, isDirty: false);
      _currentPage = null;
      _currentPageId++;
    }
    _current = null;
    return false;
  }
}

class ColumnTableFile {
  final PageCache cache;
  final String tableName;
  final String dbDirectory;
  final TableSchema schema;

  ColumnTableFile({
    required this.cache,
    required this.tableName,
    required this.dbDirectory,
    required this.schema,
  });

  String getColumnFilePath(int colIndex) =>
      '$dbDirectory/$tableName.col_$colIndex';

  int insertSync(List<DbValue> row) {
    final col0Path = schema.columnNames.isNotEmpty ? getColumnFilePath(0) : null;
    final logicalRowIndex =
        col0Path != null ? (cache.getCachedColumnRowCount(col0Path) ?? getRowCountSync()) : 0;
    final maxPayload = cache.maxPagePayloadSize;
    for (int i = 0; i < row.length; i++) {
      final val = row[i];
      final colFilePath = getColumnFilePath(i);
      final valBytes = val.toBytes();

      final pageCount = cache.getActualPageCountSync(colFilePath);

      if (pageCount == 0) {
        final page = cache.pinPageSync(colFilePath, 0);
        cache.logPageBeforeModifySync(colFilePath, 0);
        SlottedPageHelper.initPage(page, maxPayload);
        final ok = SlottedPageHelper.insertRecord(page, valBytes);
        cache.unpinPageSync(colFilePath, 0, isDirty: ok);
        if (!ok) {
          throw DatabaseIntegrityException(
            'Columnar value size (${valBytes.length} bytes) exceeds page capacity.',
          );
        }
        continue;
      }

      // Try inserting into last page first
      final lastPageId = pageCount - 1;
      final page = cache.pinPageSync(colFilePath, lastPageId);
      cache.logPageBeforeModifySync(colFilePath, lastPageId);
      final success = SlottedPageHelper.insertRecord(page, valBytes);
      cache.unpinPageSync(colFilePath, lastPageId, isDirty: success);

      if (!success) {
        // Create new page
        final newPage = cache.pinPageSync(colFilePath, pageCount);
        cache.logPageBeforeModifySync(colFilePath, pageCount);
        SlottedPageHelper.initPage(newPage, maxPayload);
        final ok = SlottedPageHelper.insertRecord(newPage, valBytes);
        cache.unpinPageSync(colFilePath, pageCount, isDirty: ok);
        if (!ok) {
          throw DatabaseIntegrityException(
            'Columnar value size (${valBytes.length} bytes) exceeds page capacity.',
          );
        }
      }
    }
    if (col0Path != null) {
      cache.setCachedColumnRowCount(col0Path, logicalRowIndex + 1);
    }
    return logicalRowIndex;
  }

  /// Inserts multiple rows into columnar storage and returns the starting logical row index.
  int insertBatchSync(List<List<DbValue>> rows) {
    final col0Path = schema.columnNames.isNotEmpty ? getColumnFilePath(0) : null;
    final startLogicalRow =
        col0Path != null ? (cache.getCachedColumnRowCount(col0Path) ?? getRowCountSync()) : 0;
    if (rows.isEmpty) return startLogicalRow;
    final numCols = schema.columnNames.length;
    final maxPayload = cache.maxPagePayloadSize;
    for (int colIdx = 0; colIdx < numCols; colIdx++) {
      final colFilePath = getColumnFilePath(colIdx);
      int pageCount = cache.getActualPageCountSync(colFilePath);
      int curPageId = pageCount == 0 ? 0 : pageCount - 1;
      Page curPage = cache.pinPageSync(colFilePath, curPageId);
      cache.logPageBeforeModifySync(colFilePath, curPageId);
      if (pageCount == 0) {
        SlottedPageHelper.initPage(curPage, maxPayload);
        pageCount = 1;
      }
      bool curDirty = false;
      for (int r = 0; r < rows.length; r++) {
        final val = colIdx < rows[r].length ? rows[r][colIdx] : const DbNull();
        final valBytes = val.toBytes();
        if (!SlottedPageHelper.insertRecord(curPage, valBytes)) {
          cache.unpinPageSync(colFilePath, curPageId, isDirty: curDirty);
          curPageId = pageCount;
          curPage = cache.pinPageSync(colFilePath, curPageId);
          cache.logPageBeforeModifySync(colFilePath, curPageId);
          SlottedPageHelper.initPage(curPage, maxPayload);
          pageCount++;
          curDirty = false;
          if (!SlottedPageHelper.insertRecord(curPage, valBytes)) {
            cache.unpinPageSync(colFilePath, curPageId, isDirty: false);
            throw DatabaseIntegrityException(
              'Columnar value size (${valBytes.length} bytes) exceeds page capacity.',
            );
          }
        }
        curDirty = true;
      }
      cache.unpinPageSync(colFilePath, curPageId, isDirty: curDirty);
    }
    if (col0Path != null) {
      cache.setCachedColumnRowCount(col0Path, startLogicalRow + rows.length);
    }
    return startLogicalRow;
  }

  /// Counts total rows stored in column 0 (all columns stay aligned by logical row index).
  int getRowCountSync() {
    if (schema.columnNames.isEmpty) return 0;
    final colFilePath = getColumnFilePath(0);
    final cached = cache.getCachedColumnRowCount(colFilePath);
    if (cached != null) return cached;
    final pageCount = cache.getActualPageCountSync(colFilePath);
    int total = 0;
    for (int p = 0; p < pageCount; p++) {
      final page = cache.pinPageSync(colFilePath, p);
      total += SlottedPageHelper.getRowCount(page);
      cache.unpinPageSync(colFilePath, p, isDirty: false);
    }
    cache.setCachedColumnRowCount(colFilePath, total);
    return total;
  }

  /// Computes cumulative row counts per page for a column file (for O(log P) random row access).
  List<int> buildPagePrefixCountsSync(int colIndex) {
    final colFilePath = getColumnFilePath(colIndex);
    final pageCount = cache.getActualPageCountSync(colFilePath);
    final prefix = List<int>.filled(pageCount, 0);
    int running = 0;
    for (int p = 0; p < pageCount; p++) {
      final page = cache.pinPageSync(colFilePath, p);
      running += SlottedPageHelper.getRowCount(page);
      prefix[p] = running;
      cache.unpinPageSync(colFilePath, p, isDirty: false);
    }
    return prefix;
  }

  /// Reads a single column value at the given 0-based logical row index using precomputed prefix counts.
  DbValue? readValueAtLogicalIndexSync(
    int colIndex,
    List<int> prefixCounts,
    int logicalRowIndex,
  ) {
    if (logicalRowIndex < 0 ||
        prefixCounts.isEmpty ||
        logicalRowIndex >= prefixCounts.last) {
      return null;
    }
    int lo = 0;
    int hi = prefixCounts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (prefixCounts[mid] <= logicalRowIndex) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    final pageId = lo;
    final prevTotal = pageId == 0 ? 0 : prefixCounts[pageId - 1];
    final slotId = logicalRowIndex - prevTotal;
    final colFilePath = getColumnFilePath(colIndex);
    final page = cache.pinPageSync(colFilePath, pageId);
    try {
      final recBytes = SlottedPageHelper.getRecord(page, slotId);
      if (recBytes == null) return null;
      final data = ByteData.sublistView(recBytes);
      return DbValue.fromBytes(data, 0, recBytes.length);
    } finally {
      cache.unpinPageSync(colFilePath, pageId, isDirty: false);
    }
  }

  Iterable<DbValue> scanColumnSync(int colIndex) sync* {
    final colFilePath = getColumnFilePath(colIndex);
    final pageCount = cache.getActualPageCountSync(colFilePath);

    for (int i = 0; i < pageCount; i++) {
      final page = cache.pinPageSync(colFilePath, i);
      final rowCount = SlottedPageHelper.getRowCount(page);

      for (int slot = 0; slot < rowCount; slot++) {
        final valBytes = SlottedPageHelper.getRecord(page, slot);
        if (valBytes != null) {
          final data = ByteData.sublistView(valBytes);
          yield DbValue.fromBytes(data, 0, valBytes.length);
        }
      }
      cache.unpinPageSync(colFilePath, i, isDirty: false);
    }
  }
}
