import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:ultsql/src/engine/ffi/c_api.dart';

/// Line-oriented JSON-RPC stdio worker backing the native C/C++ shared library
/// (`bindings/cpp/ultsql.c` -> `ultsql.dll` / `libultsql.so` / `libultsql.dylib`).
///
/// Communicates exclusively over private stdin/stdout pipes so passphrases and
/// SQL never appear in process arguments or bind a network port.
void main() {
  String? line;
  while ((line = stdin.readLineSync(encoding: utf8)) != null) {
    final trimmed = line!.trim();
    if (trimmed.isEmpty) continue;
    Map<String, dynamic> req;
    try {
      req = jsonDecode(trimmed) as Map<String, dynamic>;
    } catch (e) {
      stdout.writeln(jsonEncode({'ok': false, 'error': 'Invalid JSON request: $e'}));
      continue;
    }

    final op = req['op'] as String? ?? '';
    switch (op) {
      case 'open':
        final path = req['path'] as String?;
        final pass = req['passphrase'] as String?;
        final pathPtr = path != null ? path.toNativeUtf8() : nullptr;
        final passPtr =
            (pass != null && pass.isNotEmpty) ? pass.toNativeUtf8() : nullptr;
        try {
          final handle = ultsql_open_c(pathPtr, passPtr);
          if (handle <= 0) {
            final errPtr = ultsql_last_error_c(0);
            final err = errPtr.toDartString();
            ultsql_free_string_c(errPtr);
            stdout.writeln(jsonEncode({'ok': false, 'handle': 0, 'error': err}));
          } else {
            stdout.writeln(jsonEncode({'ok': true, 'handle': handle}));
          }
        } finally {
          if (pathPtr != nullptr) malloc.free(pathPtr);
          if (passPtr != nullptr) malloc.free(passPtr);
        }
        break;

      case 'exec':
        final dbHandle = (req['db'] as num?)?.toInt() ?? 0;
        final sql = req['sql'] as String?;
        final sqlPtr = sql != null ? sql.toNativeUtf8() : nullptr;
        try {
          final resHandle = ultsql_exec_c(dbHandle, sqlPtr);
          if (resHandle <= 0) {
            final errPtr = ultsql_last_error_c(dbHandle);
            final err = errPtr.toDartString();
            ultsql_free_string_c(errPtr);
            stdout.writeln(jsonEncode({'ok': false, 'handle': 0, 'error': err}));
          } else {
            final colCount = ultsql_column_count_c(resHandle);
            final rows = <List<List<dynamic>>>[];
            while (ultsql_step_c(resHandle) == 1) {
              final row = <List<dynamic>>[];
              for (int c = 0; c < colCount; c++) {
                final t = ultsql_column_type_c(resHandle, c);
                final txtPtr = ultsql_column_text_c(resHandle, c);
                final txt = txtPtr.toDartString();
                ultsql_free_string_c(txtPtr);
                final iVal = (t == 1 || t == 5)
                    ? ultsql_column_int_c(resHandle, c)
                    : 0;
                final dVal = (t == 1 || t == 2)
                    ? ultsql_column_double_c(resHandle, c)
                    : 0.0;
                row.add([t, iVal, dVal, txt]);
              }
              rows.add(row);
            }
            ultsql_finalize_c(resHandle);
            stdout.writeln(jsonEncode({
              'ok': true,
              'cols': colCount,
              'rows': rows,
            }));
          }
        } finally {
          if (sqlPtr != nullptr) malloc.free(sqlPtr);
        }
        break;

      case 'close':
        final dbHandle = (req['db'] as num?)?.toInt() ?? 0;
        ultsql_close_c(dbHandle);
        stdout.writeln(jsonEncode({'ok': true}));
        break;

      case 'quit':
        stdout.writeln(jsonEncode({'ok': true}));
        return;

      default:
        stdout.writeln(jsonEncode({'ok': false, 'error': 'Unknown op: $op'}));
    }
  }
}
