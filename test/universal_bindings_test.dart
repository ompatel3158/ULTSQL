import 'dart:ffi';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:ffi/ffi.dart';
import 'package:ultsql/src/engine/ffi/c_api.dart';

void expectVal(dynamic actual, dynamic expected, String message) {
  final actualStr = actual.toString();
  final expectedStr = expected.toString();
  if (actualStr != expectedStr) {
    throw Exception("FAIL [$message]: Expected '$expectedStr', but got '$actualStr'");
  }
}

void main() {
  test('Universal C FFI Bindings API test', () async {
    final tempDir = await Directory.systemTemp.createTemp('ultsql_c_ffi_test_');
    final pathPtr = tempDir.path.toNativeUtf8();
    final sqlCreate =
        "CREATE TABLE ffi_users (id INT PRIMARY KEY, name TEXT, score DOUBLE)"
            .toNativeUtf8();
    final sqlInsert =
        "INSERT INTO ffi_users VALUES (10, 'Universal', 99.5)".toNativeUtf8();
    final sqlSelect =
        "SELECT id, name, score FROM ffi_users WHERE id = 10".toNativeUtf8();

    try {
      final dbHandle = ultsql_open_c(pathPtr, nullptr);
      expectVal(dbHandle > 0, true, "Database handle opened successfully");

      final resCreate = ultsql_exec_c(dbHandle, sqlCreate);
      expectVal(resCreate > 0, true, "Exec CREATE TABLE handle");
      ultsql_finalize_c(resCreate);

      final resInsert = ultsql_exec_c(dbHandle, sqlInsert);
      expectVal(resInsert > 0, true, "Exec INSERT handle");
      ultsql_finalize_c(resInsert);

      final resSelect = ultsql_exec_c(dbHandle, sqlSelect);
      expectVal(resSelect > 0, true, "Exec SELECT handle");
      expectVal(ultsql_column_count_c(resSelect), 3, "Column count");

      final hasRow = ultsql_step_c(resSelect);
      expectVal(hasRow, 1, "step() returned row");
      expectVal(ultsql_column_type_c(resSelect, 0), 1, "Column 0 int type");
      expectVal(ultsql_column_int_c(resSelect, 0), 10, "Column 0 int value");
      expectVal(ultsql_column_type_c(resSelect, 1), 3, "Column 1 text type");

      final colTextPtr = ultsql_column_text_c(resSelect, 1);
      final colText = colTextPtr.toDartString();
      ultsql_free_string_c(colTextPtr);
      expectVal(colText, 'Universal', "Column 1 text value");

      expectVal(ultsql_column_double_c(resSelect, 2), 99.5, "Column 2 double value");
      ultsql_finalize_c(resSelect);

      ultsql_close_c(dbHandle);
      print("UNIVERSAL C FFI BINDINGS TEST PASSED CLEANLY!");
    } finally {
      malloc.free(pathPtr);
      malloc.free(sqlCreate);
      malloc.free(sqlInsert);
      malloc.free(sqlSelect);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    }
  });
}
