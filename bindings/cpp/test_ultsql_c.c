#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ultsql.h"

int main(int argc, char** argv) {
    if (argc < 3) {
        fprintf(stderr, "Usage: %s <plain_db_dir> <enc_db_dir>\n", argv[0]);
        return 2;
    }
    const char* plain_dir = argv[1];
    const char* enc_dir = argv[2];

    /* 1. Plaintext DB lifecycle + all column types */
    ultsql_db_t db = ultsql_open_c(plain_dir, NULL);
    if (db <= 0) {
        char* err = ultsql_last_error_c(0);
        fprintf(stderr, "open failed: %s\n", err);
        ultsql_free_string_c(err);
        return 1;
    }

    ultsql_res_t r = ultsql_exec_c(db, "CREATE TABLE t (id INT PRIMARY KEY, name TEXT, score DOUBLE, active BOOLEAN, notes TEXT);");
    assert(r > 0);
    ultsql_finalize_c(r);

    r = ultsql_exec_c(db, "INSERT INTO t VALUES (42, 'Hello \"C\"', 98.75, true, NULL);");
    assert(r > 0);
    ultsql_finalize_c(r);

    r = ultsql_exec_c(db, "SELECT id, name, score, active, notes FROM t WHERE id = 42;");
    assert(r > 0);
    assert(ultsql_column_count_c(r) == 5);
    assert(ultsql_step_c(r) == 1);
    assert(ultsql_column_type_c(r, 0) == ULTSQL_TYPE_INT);
    assert(ultsql_column_int_c(r, 0) == 42);
    assert(ultsql_column_type_c(r, 1) == ULTSQL_TYPE_TEXT);
    char* name = ultsql_column_text_c(r, 1);
    assert(strcmp(name, "Hello \"C\"") == 0);
    ultsql_free_string_c(name);
    assert(ultsql_column_type_c(r, 2) == ULTSQL_TYPE_DOUBLE);
    assert(fabs(ultsql_column_double_c(r, 2) - 98.75) < 1e-9);
    assert(ultsql_column_type_c(r, 3) == ULTSQL_TYPE_BOOL);
    assert(ultsql_column_int_c(r, 3) == 1);
    assert(ultsql_column_type_c(r, 4) == ULTSQL_TYPE_NULL);
    assert(ultsql_step_c(r) == 0);
    ultsql_finalize_c(r);

    /* 2. Error reporting */
    r = ultsql_exec_c(db, "SELECT * FROM no_such_table;");
    assert(r == 0);
    char* err = ultsql_last_error_c(db);
    assert(strstr(err, "does not exist") != NULL);
    ultsql_free_string_c(err);
    ultsql_close_c(db);

    /* 3. Encrypted DB + wrong passphrase rejection */
    ultsql_db_t edb = ultsql_open_c(enc_dir, "NativeCSecret#1");
    assert(edb > 0);
    r = ultsql_exec_c(edb, "CREATE TABLE sec (id INT PRIMARY KEY, v TEXT);");
    assert(r > 0); ultsql_finalize_c(r);
    r = ultsql_exec_c(edb, "INSERT INTO sec VALUES (1, 'secret');");
    assert(r > 0); ultsql_finalize_c(r);
    ultsql_close_c(edb);

    ultsql_db_t bad = ultsql_open_c(enc_dir, "WRONG_KEY");
    assert(bad == 0);
    char* berr = ultsql_last_error_c(0);
    assert(berr && berr[0] != '\0');
    ultsql_free_string_c(berr);

    printf("ALL C SHARED LIBRARY ABI TESTS PASSED!\n");
    return 0;
}
