import 'dart:ffi';
import 'package:ffi/ffi.dart';
import '../executor/interpreter.dart';
import '../executor/value.dart';

/// Opaque marker structs for C FFI declarations.
final class UltSqlDbStruct extends Opaque {}

final class UltSqlResStruct extends Opaque {}

/// C ABI native function typedefs (synchronous, non-throwing boundary).
typedef UltSqlOpenNative = Int64 Function(
  Pointer<Utf8> pathPtr,
  Pointer<Utf8> passphrasePtr,
);
typedef UltSqlExecNative = Int64 Function(
  Int64 dbHandleId,
  Pointer<Utf8> sqlPtr,
);
typedef UltSqlStepNative = Int32 Function(Int64 resHandleId);
typedef UltSqlColumnCountNative = Int32 Function(Int64 resHandleId);
typedef UltSqlColumnTypeNative = Int32 Function(
  Int64 resHandleId,
  Int32 colIndex,
);
typedef UltSqlColumnTextNative = Pointer<Utf8> Function(
  Int64 resHandleId,
  Int32 colIndex,
);
typedef UltSqlColumnIntNative = Int64 Function(
  Int64 resHandleId,
  Int32 colIndex,
);
typedef UltSqlColumnDoubleNative = Double Function(
  Int64 resHandleId,
  Int32 colIndex,
);
typedef UltSqlLastErrorNative = Pointer<Utf8> Function(Int64 dbHandleId);
typedef UltSqlFreeStringNative = Void Function(Pointer<Utf8> strPtr);
typedef UltSqlFinalizeNative = Void Function(Int64 resHandleId);
typedef UltSqlCloseNative = Void Function(Int64 dbHandleId);

/// C FFI Session Handle wrapper.
class UltSqlDbHandle {
  final Database db;
  late final Interpreter interpreter;
  String lastError = '';

  UltSqlDbHandle(this.db) {
    interpreter = Interpreter(db);
  }
}

/// C FFI Result Handle wrapper.
class UltSqlResHandle {
  final QueryResult result;
  int currentRowIndex = -1;

  UltSqlResHandle(this.result);

  bool step() {
    if (currentRowIndex + 1 < result.rows.length) {
      currentRowIndex++;
      return true;
    }
    return false;
  }

  int get columnCount => result.columns.length;

  /// Type codes: 0=NULL, 1=INT, 2=DOUBLE, 3=TEXT, 4=BLOB, 5=BOOL, 6=OTHER
  int getColumnType(int colIndex) {
    if (currentRowIndex >= 0 && currentRowIndex < result.rows.length) {
      final row = result.rows[currentRowIndex];
      if (colIndex >= 0 && colIndex < row.length) {
        final val = row[colIndex];
        if (val is DbNull) return 0;
        if (val is DbInt) return 1;
        if (val is DbDouble || val is DbDecimal) return 2;
        if (val is DbText || val is DbUuid || val is DbDateTime) return 3;
        if (val is DbBlob) return 4;
        if (val is DbBool) return 5;
        return 6;
      }
    }
    return 0;
  }

  String getColumnText(int colIndex) {
    if (currentRowIndex >= 0 && currentRowIndex < result.rows.length) {
      final row = result.rows[currentRowIndex];
      if (colIndex >= 0 && colIndex < row.length) {
        final val = row[colIndex];
        if (val is DbNull) return '';
        return val.toString();
      }
    }
    return '';
  }

  int getColumnInt(int colIndex) {
    if (currentRowIndex >= 0 && currentRowIndex < result.rows.length) {
      final row = result.rows[currentRowIndex];
      if (colIndex >= 0 && colIndex < row.length) {
        final val = row[colIndex];
        if (val is DbInt) return val.value;
        if (val is DbBool) return val.value ? 1 : 0;
        return int.tryParse(val.value.toString()) ?? 0;
      }
    }
    return 0;
  }

  double getColumnDouble(int colIndex) {
    if (currentRowIndex >= 0 && currentRowIndex < result.rows.length) {
      final row = result.rows[currentRowIndex];
      if (colIndex >= 0 && colIndex < row.length) {
        final val = row[colIndex];
        if (val is DbDouble) return val.value;
        if (val is DbDecimal) return val.value;
        if (val is DbInt) return val.value.toDouble();
        return double.tryParse(val.value.toString()) ?? 0.0;
      }
    }
    return 0.0;
  }
}

/// Global registry mapping handles for synchronous C ABI export.
final Map<int, UltSqlDbHandle> _cDbHandles = {};
final Map<int, UltSqlResHandle> _cResHandles = {};
int _handleCounter = 1;
String _globalLastError = '';

/// C ABI Function: Synchronously open and initialize a database instance.
/// Returns a positive handle ID, or `0` on failure (check [ultsql_last_error_c]).
int ultsql_open_c(Pointer<Utf8> pathPtr, Pointer<Utf8> passphrasePtr) {
  try {
    if (pathPtr == nullptr) {
      _globalLastError = 'Database path pointer must not be null.';
      return 0;
    }
    final path = pathPtr.toDartString();
    final passphrase =
        passphrasePtr == nullptr ? null : passphrasePtr.toDartString();
    final db = Database(
      path,
      passphrase: (passphrase != null && passphrase.isNotEmpty)
          ? passphrase
          : null,
    );
    db.initSync();
    final handleId = _handleCounter++;
    _cDbHandles[handleId] = UltSqlDbHandle(db);
    _globalLastError = '';
    return handleId;
  } catch (e) {
    _globalLastError = e.toString();
    return 0;
  }
}

/// C ABI Function: Synchronously execute an SQL script.
/// Returns a positive result handle ID, or `0` on failure.
int ultsql_exec_c(int dbHandleId, Pointer<Utf8> sqlPtr) {
  final dbHandle = _cDbHandles[dbHandleId];
  if (dbHandle == null) {
    _globalLastError = 'Invalid database handle: $dbHandleId';
    return 0;
  }
  if (sqlPtr == nullptr) {
    dbHandle.lastError = 'SQL pointer must not be null.';
    return 0;
  }
  try {
    final sql = sqlPtr.toDartString();
    final res = dbHandle.interpreter.executeScriptSync(sql);
    final resHandleId = _handleCounter++;
    _cResHandles[resHandleId] = UltSqlResHandle(res);
    dbHandle.lastError = '';
    return resHandleId;
  } catch (e) {
    dbHandle.lastError = e.toString();
    return 0;
  }
}

/// C ABI Function: Advance to next row. Returns `1` if a row is available, else `0`.
int ultsql_step_c(int resHandleId) {
  final resHandle = _cResHandles[resHandleId];
  if (resHandle == null) return 0;
  return resHandle.step() ? 1 : 0;
}

/// C ABI Function: Number of columns in the result set.
int ultsql_column_count_c(int resHandleId) {
  final resHandle = _cResHandles[resHandleId];
  if (resHandle == null) return 0;
  return resHandle.columnCount;
}

/// C ABI Function: Type code for column at [colIndex] in current row.
int ultsql_column_type_c(int resHandleId, int colIndex) {
  final resHandle = _cResHandles[resHandleId];
  if (resHandle == null) return 0;
  return resHandle.getColumnType(colIndex);
}

/// C ABI Function: Get heap-allocated UTF-8 text for column at [colIndex].
/// Caller must free with [ultsql_free_string_c].
Pointer<Utf8> ultsql_column_text_c(int resHandleId, int colIndex) {
  final resHandle = _cResHandles[resHandleId];
  if (resHandle == null) return ''.toNativeUtf8();
  return resHandle.getColumnText(colIndex).toNativeUtf8();
}

/// C ABI Function: Get 64-bit integer value for column at [colIndex].
int ultsql_column_int_c(int resHandleId, int colIndex) {
  final resHandle = _cResHandles[resHandleId];
  if (resHandle == null) return 0;
  return resHandle.getColumnInt(colIndex);
}

/// C ABI Function: Get 64-bit floating-point value for column at [colIndex].
double ultsql_column_double_c(int resHandleId, int colIndex) {
  final resHandle = _cResHandles[resHandleId];
  if (resHandle == null) return 0.0;
  return resHandle.getColumnDouble(colIndex);
}

/// C ABI Function: Get heap-allocated last error string for [dbHandleId] (or global if 0).
/// Caller must free with [ultsql_free_string_c].
Pointer<Utf8> ultsql_last_error_c(int dbHandleId) {
  final dbHandle = _cDbHandles[dbHandleId];
  final msg = dbHandle != null ? dbHandle.lastError : _globalLastError;
  return msg.toNativeUtf8();
}

/// C ABI Function: Free a UTF-8 string previously returned by this library.
void ultsql_free_string_c(Pointer<Utf8> strPtr) {
  if (strPtr != nullptr) {
    malloc.free(strPtr);
  }
}

/// C ABI Function: Release a result handle created by [ultsql_exec_c].
void ultsql_finalize_c(int resHandleId) {
  _cResHandles.remove(resHandleId);
}

/// C ABI Function: Synchronously close a database instance and release its lock.
void ultsql_close_c(int dbHandleId) {
  final handle = _cDbHandles.remove(dbHandleId);
  try {
    handle?.db.closeSync();
  } catch (e) {
    _globalLastError = e.toString();
  }
}
