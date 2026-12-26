/*
 * UltSQL C/C++ FFI Header File
 * Synchronous C ABI Interface matching lib/src/engine/ffi/c_api.dart
 */
#ifndef ULTSQL_H
#define ULTSQL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int64_t ultsql_db_t;
typedef int64_t ultsql_res_t;

/* Column type codes returned by ultsql_column_type_c */
#define ULTSQL_TYPE_NULL   0
#define ULTSQL_TYPE_INT    1
#define ULTSQL_TYPE_DOUBLE 2
#define ULTSQL_TYPE_TEXT   3
#define ULTSQL_TYPE_BLOB   4
#define ULTSQL_TYPE_BOOL   5
#define ULTSQL_TYPE_OTHER  6

/* Open database synchronously. Pass NULL or "" for unencrypted databases.
 * Returns a positive handle ID, or 0 on failure (inspect ultsql_last_error_c(0)). */
ultsql_db_t ultsql_open_c(const char* db_path, const char* passphrase);

/* Execute SQL script synchronously.
 * Returns a positive result handle ID, or 0 on failure (inspect ultsql_last_error_c(db)). */
ultsql_res_t ultsql_exec_c(ultsql_db_t db, const char* sql);

/* Advance to the next result row. Returns 1 if a row is available, else 0. */
int32_t ultsql_step_c(ultsql_res_t res);

/* Number of columns in the result set. */
int32_t ultsql_column_count_c(ultsql_res_t res);

/* Type code (ULTSQL_TYPE_*) for column at col_index in the current row. */
int32_t ultsql_column_type_c(ultsql_res_t res, int32_t col_index);

/* Return a heap-allocated UTF-8 string for column at col_index.
 * Caller MUST free the returned pointer with ultsql_free_string_c(). */
char* ultsql_column_text_c(ultsql_res_t res, int32_t col_index);

/* Return a 64-bit integer value for column at col_index. */
int64_t ultsql_column_int_c(ultsql_res_t res, int32_t col_index);

/* Return a 64-bit double value for column at col_index. */
double ultsql_column_double_c(ultsql_res_t res, int32_t col_index);

/* Return a heap-allocated UTF-8 error message for db (or global error if db == 0).
 * Caller MUST free the returned pointer with ultsql_free_string_c(). */
char* ultsql_last_error_c(ultsql_db_t db);

/* Free a UTF-8 string allocated by ultsql_column_text_c or ultsql_last_error_c. */
void ultsql_free_string_c(char* str);

/* Release a result handle returned by ultsql_exec_c. */
void ultsql_finalize_c(ultsql_res_t res);

/* Synchronously close the database instance and release its file lock. */
void ultsql_close_c(ultsql_db_t db);

#ifdef __cplusplus
}
#endif

#endif // ULTSQL_H
