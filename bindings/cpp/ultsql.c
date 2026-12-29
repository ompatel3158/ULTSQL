/*
 * UltSQL C/C++ Shared Library Implementation (bindings/cpp/ultsql.c)
 *
 * Exports all 12 synchronous C ABI symbols declared in ultsql.h.
 * Because Dart 3.12 does not yet compile Dart directly into a C shared library,
 * this portable C11 shim spawns the AOT-compiled `ultsql_ffi_worker` binary
 * over private stdin/stdout pipes (no TCP ports, no secrets in argv).
 */
#if defined(_WIN32) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif
#if !defined(_WIN32) && !defined(_GNU_SOURCE)
  #define _GNU_SOURCE
#endif
#define ULTSQL_BUILD_SHARED 1
#include "ultsql.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
#else
  #include <dlfcn.h>
  #include <errno.h>
  #include <pthread.h>
  #include <signal.h>
  #include <sys/types.h>
  #include <sys/wait.h>
  #include <unistd.h>
#endif

/* ---------- Portable string & buffer helpers ---------- */

static char* u_strdup(const char* s) {
    if (!s) s = "";
    size_t n = strlen(s);
    char* out = (char*)malloc(n + 1);
    if (out) memcpy(out, s, n + 1);
    return out;
}

typedef struct {
    char* data;
    size_t len;
    size_t cap;
} u_buf_t;

static void u_buf_init(u_buf_t* b) {
    b->cap = 256;
    b->len = 0;
    b->data = (char*)malloc(b->cap);
    if (b->data) b->data[0] = '\0';
}

static void u_buf_free(u_buf_t* b) {
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static int u_buf_reserve(u_buf_t* b, size_t extra) {
    if (b->len + extra + 1 <= b->cap) return 1;
    size_t ncap = b->cap ? b->cap : 256;
    while (ncap < b->len + extra + 1) ncap *= 2;
    char* nd = (char*)realloc(b->data, ncap);
    if (!nd) return 0;
    b->data = nd;
    b->cap = ncap;
    return 1;
}

static int u_buf_append_mem(u_buf_t* b, const char* s, size_t n) {
    if (!u_buf_reserve(b, n)) return 0;
    memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = '\0';
    return 1;
}

static int u_buf_append_str(u_buf_t* b, const char* s) {
    return u_buf_append_mem(b, s, strlen(s));
}

static int u_buf_append_char(u_buf_t* b, char c) {
    return u_buf_append_mem(b, &c, 1);
}

static int u_buf_append_json_str(u_buf_t* b, const char* s) {
    if (!u_buf_append_char(b, '"')) return 0;
    for (const unsigned char* p = (const unsigned char*)s; *p; p++) {
        switch (*p) {
            case '"':  if (!u_buf_append_str(b, "\\\"")) return 0; break;
            case '\\': if (!u_buf_append_str(b, "\\\\")) return 0; break;
            case '\b': if (!u_buf_append_str(b, "\\b"))  return 0; break;
            case '\f': if (!u_buf_append_str(b, "\\f"))  return 0; break;
            case '\n': if (!u_buf_append_str(b, "\\n"))  return 0; break;
            case '\r': if (!u_buf_append_str(b, "\\r"))  return 0; break;
            case '\t': if (!u_buf_append_str(b, "\\t"))  return 0; break;
            default:
                if (*p < 0x20) {
                    char esc[7];
                    snprintf(esc, sizeof(esc), "\\u%04x", *p);
                    if (!u_buf_append_str(b, esc)) return 0;
                } else {
                    if (!u_buf_append_char(b, (char)*p)) return 0;
                }
        }
    }
    return u_buf_append_char(b, '"');
}

/* ---------- Minimal JSON parser for worker responses ---------- */

static void u_skip_ws(const char** p) {
    while (**p == ' ' || **p == '\t' || **p == '\r' || **p == '\n') (*p)++;
}

static int u_hex_val(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int u_append_utf8(u_buf_t* b, unsigned int cp) {
    char tmp[4];
    size_t n = 0;
    if (cp <= 0x7F) {
        tmp[0] = (char)cp; n = 1;
    } else if (cp <= 0x7FF) {
        tmp[0] = (char)(0xC0 | (cp >> 6));
        tmp[1] = (char)(0x80 | (cp & 0x3F));
        n = 2;
    } else if (cp <= 0xFFFF) {
        tmp[0] = (char)(0xE0 | (cp >> 12));
        tmp[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        tmp[2] = (char)(0x80 | (cp & 0x3F));
        n = 3;
    } else {
        tmp[0] = (char)(0xF0 | (cp >> 18));
        tmp[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
        tmp[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
        tmp[3] = (char)(0x80 | (cp & 0x3F));
        n = 4;
    }
    return u_buf_append_mem(b, tmp, n);
}

static char* u_parse_json_str(const char** p) {
    u_skip_ws(p);
    if (**p != '"') return NULL;
    (*p)++;
    u_buf_t out;
    u_buf_init(&out);
    while (**p && **p != '"') {
        if (**p == '\\') {
            (*p)++;
            switch (**p) {
                case '"':  u_buf_append_char(&out, '"');  break;
                case '\\': u_buf_append_char(&out, '\\'); break;
                case '/':  u_buf_append_char(&out, '/');  break;
                case 'b':  u_buf_append_char(&out, '\b'); break;
                case 'f':  u_buf_append_char(&out, '\f'); break;
                case 'n':  u_buf_append_char(&out, '\n'); break;
                case 'r':  u_buf_append_char(&out, '\r'); break;
                case 't':  u_buf_append_char(&out, '\t'); break;
                case 'u': {
                    unsigned int cp = 0;
                    for (int i = 0; i < 4 && (*p)[1]; i++) {
                        int hv = u_hex_val((*p)[1]);
                        if (hv < 0) break;
                        cp = (cp << 4) | (unsigned int)hv;
                        (*p)++;
                    }
                    u_append_utf8(&out, cp);
                    break;
                }
                default: u_buf_append_char(&out, **p); break;
            }
            if (**p) (*p)++;
        } else {
            u_buf_append_char(&out, *(*p)++);
        }
    }
    if (**p == '"') (*p)++;
    return out.data;
}

static int64_t u_parse_json_int(const char** p) {
    u_skip_ws(p);
    char* end = NULL;
    long long v = strtoll(*p, &end, 10);
    *p = end;
    return (int64_t)v;
}

static double u_parse_json_double(const char** p) {
    u_skip_ws(p);
    char* end = NULL;
    double v = strtod(*p, &end);
    *p = end;
    return v;
}

static void u_skip_json_value(const char** p);
static void u_skip_json_value(const char** p) {
    u_skip_ws(p);
    if (**p == '"') {
        char* tmp = u_parse_json_str(p);
        free(tmp);
    } else if (**p == '[') {
        (*p)++;
        u_skip_ws(p);
        if (**p == ']') { (*p)++; return; }
        while (**p) {
            u_skip_json_value(p);
            u_skip_ws(p);
            if (**p == ',') { (*p)++; continue; }
            if (**p == ']') { (*p)++; break; }
            break;
        }
    } else if (**p == '{') {
        (*p)++;
        u_skip_ws(p);
        if (**p == '}') { (*p)++; return; }
        while (**p) {
            char* k = u_parse_json_str(p);
            free(k);
            u_skip_ws(p);
            if (**p == ':') (*p)++;
            u_skip_json_value(p);
            u_skip_ws(p);
            if (**p == ',') { (*p)++; continue; }
            if (**p == '}') { (*p)++; break; }
            break;
        }
    } else {
        while (**p && **p != ',' && **p != ']' && **p != '}' &&
               !isspace((unsigned char)**p)) {
            (*p)++;
        }
    }
}

/* ---------- Cross-platform mutex & worker process ---------- */

typedef struct {
    int32_t type;
    int64_t int_val;
    double dbl_val;
    char* text_val;
} u_cell_t;

typedef struct u_res_node {
    int64_t id;
    int32_t col_count;
    size_t row_count;
    int64_t cur_row;
    u_cell_t* cells; /* row_count * col_count */
    struct u_res_node* next;
} u_res_node_t;

typedef struct u_db_node {
    int64_t id;
    int64_t worker_db_id;
    char* last_error;
#if defined(_WIN32)
    HANDLE proc;
    HANDLE stdin_wr;
    HANDLE stdout_rd;
#else
    pid_t pid;
    int stdin_fd;
    int stdout_fd;
#endif
    struct u_db_node* next;
} u_db_node_t;

#if defined(_WIN32)
static INIT_ONCE g_lock_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_lock;
static BOOL CALLBACK u_init_lock_cb(PINIT_ONCE o, PVOID p, PVOID* c) {
    (void)o; (void)p; (void)c;
    InitializeCriticalSection(&g_lock);
    return TRUE;
}
static void u_lock(void) {
    InitOnceExecuteOnce(&g_lock_once, u_init_lock_cb, NULL, NULL);
    EnterCriticalSection(&g_lock);
}
static void u_unlock(void) { LeaveCriticalSection(&g_lock); }
#else
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static void u_lock(void) { pthread_mutex_lock(&g_lock); }
static void u_unlock(void) { pthread_mutex_unlock(&g_lock); }
#endif

static u_db_node_t* g_dbs = NULL;
static u_res_node_t* g_results = NULL;
static int64_t g_next_id = 1;
static char* g_global_err = NULL;

static void u_set_global_err(const char* msg) {
    free(g_global_err);
    g_global_err = u_strdup(msg ? msg : "");
}

static void u_set_db_err(u_db_node_t* db, const char* msg) {
    free(db->last_error);
    db->last_error = u_strdup(msg ? msg : "");
}

static u_db_node_t* u_find_db(int64_t id) {
    for (u_db_node_t* cur = g_dbs; cur; cur = cur->next) {
        if (cur->id == id) return cur;
    }
    return NULL;
}

static u_res_node_t* u_find_res(int64_t id) {
    for (u_res_node_t* cur = g_results; cur; cur = cur->next) {
        if (cur->id == id) return cur;
    }
    return NULL;
}

static void u_free_res_node(u_res_node_t* r) {
    if (!r) return;
    size_t total = r->row_count * (size_t)(r->col_count > 0 ? r->col_count : 0);
    for (size_t i = 0; i < total; i++) {
        free(r->cells[i].text_val);
    }
    free(r->cells);
    free(r);
}

static char* u_locate_worker(void) {
    const char* env_p = getenv("ULTSQL_WORKER_PATH");
    if (env_p && env_p[0]) return u_strdup(env_p);

#if defined(_WIN32)
    const char* exe = "ultsql_ffi_worker.exe";
    HMODULE hm = NULL;
    if (GetModuleHandleExA(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
            GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            (LPCSTR)&ultsql_open_c, &hm)) {
        char mod_path[MAX_PATH];
        DWORD len = GetModuleFileNameA(hm, mod_path, MAX_PATH);
        if (len > 0 && len < MAX_PATH) {
            char* slash = strrchr(mod_path, '\\');
            if (!slash) slash = strrchr(mod_path, '/');
            if (slash) {
                slash[1] = '\0';
                char cand[MAX_PATH + 32];
                int n = snprintf(cand, sizeof(cand), "%s%s", mod_path, exe);
                if (n > 0 && (size_t)n < sizeof(cand) &&
                    GetFileAttributesA(cand) != INVALID_FILE_ATTRIBUTES) {
                    return u_strdup(cand);
                }
            }
        }
    }
    return u_strdup(exe);
#else
    const char* exe = "ultsql_ffi_worker";
    Dl_info info;
    if (dladdr((void*)&ultsql_open_c, &info) && info.dli_fname) {
        char mod_path[4096];
        snprintf(mod_path, sizeof(mod_path), "%s", info.dli_fname);
        char* slash = strrchr(mod_path, '/');
        if (slash) {
            slash[1] = '\0';
            char cand[4128];
            int n = snprintf(cand, sizeof(cand), "%s%s", mod_path, exe);
            if (n > 0 && (size_t)n < sizeof(cand) && access(cand, X_OK) == 0) {
                return u_strdup(cand);
            }
        }
    }
    return u_strdup(exe);
#endif
}

static int u_spawn_worker(u_db_node_t* db) {
    char* worker = u_locate_worker();
    if (!worker) return 0;

#if defined(_WIN32)
    SECURITY_ATTRIBUTES sa;
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;
    sa.lpSecurityDescriptor = NULL;

    HANDLE child_in_rd = NULL, child_in_wr = NULL;
    HANDLE child_out_rd = NULL, child_out_wr = NULL;
    if (!CreatePipe(&child_in_rd, &child_in_wr, &sa, 0) ||
        !CreatePipe(&child_out_rd, &child_out_wr, &sa, 0)) {
        free(worker);
        return 0;
    }
    SetHandleInformation(child_in_wr, HANDLE_FLAG_INHERIT, 0);
    SetHandleInformation(child_out_rd, HANDLE_FLAG_INHERIT, 0);

    STARTUPINFOA si;
    PROCESS_INFORMATION pi;
    ZeroMemory(&si, sizeof(si));
    ZeroMemory(&pi, sizeof(pi));
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = child_in_rd;
    si.hStdOutput = child_out_wr;
    si.hStdError = GetStdHandle(STD_ERROR_HANDLE);

    char cmd[MAX_PATH + 4];
    snprintf(cmd, sizeof(cmd), "\"%s\"", worker);
    BOOL ok = CreateProcessA(NULL, cmd, NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi);
    CloseHandle(child_in_rd);
    CloseHandle(child_out_wr);
    free(worker);
    if (!ok) {
        CloseHandle(child_in_wr);
        CloseHandle(child_out_rd);
        return 0;
    }
    CloseHandle(pi.hThread);
    db->proc = pi.hProcess;
    db->stdin_wr = child_in_wr;
    db->stdout_rd = child_out_rd;
    return 1;
#else
    int in_pipe[2], out_pipe[2];
    if (pipe(in_pipe) != 0 || pipe(out_pipe) != 0) {
        free(worker);
        return 0;
    }
    pid_t pid = fork();
    if (pid < 0) {
        close(in_pipe[0]); close(in_pipe[1]);
        close(out_pipe[0]); close(out_pipe[1]);
        free(worker);
        return 0;
    }
    if (pid == 0) {
        dup2(in_pipe[0], STDIN_FILENO);
        dup2(out_pipe[1], STDOUT_FILENO);
        close(in_pipe[0]); close(in_pipe[1]);
        close(out_pipe[0]); close(out_pipe[1]);
        execlp(worker, worker, (char*)NULL);
        _exit(127);
    }
    close(in_pipe[0]);
    close(out_pipe[1]);
    free(worker);
    db->pid = pid;
    db->stdin_fd = in_pipe[1];
    db->stdout_fd = out_pipe[0];
    return 1;
#endif
}

static void u_kill_worker(u_db_node_t* db) {
#if defined(_WIN32)
    if (db->stdin_wr) { CloseHandle(db->stdin_wr); db->stdin_wr = NULL; }
    if (db->stdout_rd) { CloseHandle(db->stdout_rd); db->stdout_rd = NULL; }
    if (db->proc) {
        WaitForSingleObject(db->proc, 2000);
        TerminateProcess(db->proc, 0);
        CloseHandle(db->proc);
        db->proc = NULL;
    }
#else
    if (db->stdin_fd >= 0) { close(db->stdin_fd); db->stdin_fd = -1; }
    if (db->stdout_fd >= 0) { close(db->stdout_fd); db->stdout_fd = -1; }
    if (db->pid > 0) {
        int status = 0;
        waitpid(db->pid, &status, 0);
        db->pid = -1;
    }
#endif
}

static int u_write_all(u_db_node_t* db, const char* buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
#if defined(_WIN32)
        DWORD wr = 0;
        if (!WriteFile(db->stdin_wr, buf + sent, (DWORD)(len - sent), &wr, NULL) || wr == 0) {
            return 0;
        }
        sent += (size_t)wr;
#else
        ssize_t wr = write(db->stdin_fd, buf + sent, len - sent);
        if (wr < 0 && errno == EINTR) continue;
        if (wr <= 0) return 0;
        sent += (size_t)wr;
#endif
    }
    return 1;
}

static char* u_read_line(u_db_node_t* db) {
    u_buf_t line;
    u_buf_init(&line);
    char ch;
    for (;;) {
#if defined(_WIN32)
        DWORD rd = 0;
        if (!ReadFile(db->stdout_rd, &ch, 1, &rd, NULL) || rd == 0) {
            if (line.len == 0) { u_buf_free(&line); return NULL; }
            break;
        }
#else
        ssize_t rd = read(db->stdout_fd, &ch, 1);
        if (rd < 0 && errno == EINTR) continue;
        if (rd <= 0) {
            if (line.len == 0) { u_buf_free(&line); return NULL; }
            break;
        }
#endif
        if (ch == '\n') break;
        if (ch != '\r') {
            if (!u_buf_append_char(&line, ch)) { u_buf_free(&line); return NULL; }
        }
    }
    return line.data;
}

static char* u_rpc(u_db_node_t* db, const char* json_line) {
    if (!u_write_all(db, json_line, strlen(json_line))) return NULL;
    if (!u_write_all(db, "\n", 1)) return NULL;
    return u_read_line(db);
}

/* ---------- Public C ABI ---------- */

ULTSQL_API ultsql_db_t ultsql_open_c(const char* db_path, const char* passphrase) {
    u_lock();
    if (!db_path) {
        u_set_global_err("Database path pointer must not be null.");
        u_unlock();
        return 0;
    }

    u_db_node_t* db = (u_db_node_t*)calloc(1, sizeof(u_db_node_t));
    if (!db) {
        u_set_global_err("Out of memory.");
        u_unlock();
        return 0;
    }
#if !defined(_WIN32)
    db->stdin_fd = -1;
    db->stdout_fd = -1;
    db->pid = -1;
#endif
    if (!u_spawn_worker(db)) {
        free(db);
        u_set_global_err("Failed to spawn ultsql_ffi_worker binary. Set ULTSQL_WORKER_PATH or place it beside the shared library.");
        u_unlock();
        return 0;
    }

    u_buf_t req;
    u_buf_init(&req);
    u_buf_append_str(&req, "{\"op\":\"open\",\"path\":");
    u_buf_append_json_str(&req, db_path);
    if (passphrase && passphrase[0]) {
        u_buf_append_str(&req, ",\"passphrase\":");
        u_buf_append_json_str(&req, passphrase);
    }
    u_buf_append_char(&req, '}');

    char* resp = u_rpc(db, req.data);
    u_buf_free(&req);
    if (!resp) {
        u_kill_worker(db);
        free(db);
        u_set_global_err("Worker exited unexpectedly during ultsql_open_c.");
        u_unlock();
        return 0;
    }

    int ok = 0;
    int64_t worker_db = 0;
    char* err = NULL;
    const char* p = resp;
    u_skip_ws(&p);
    if (*p == '{') {
        p++;
        while (*p && *p != '}') {
            char* k = u_parse_json_str(&p);
            u_skip_ws(&p);
            if (*p == ':') p++;
            u_skip_ws(&p);
            if (k && strcmp(k, "ok") == 0) {
                ok = (strncmp(p, "true", 4) == 0);
                u_skip_json_value(&p);
            } else if (k && strcmp(k, "handle") == 0) {
                worker_db = u_parse_json_int(&p);
            } else if (k && strcmp(k, "error") == 0) {
                free(err);
                err = u_parse_json_str(&p);
            } else {
                u_skip_json_value(&p);
            }
            free(k);
            u_skip_ws(&p);
            if (*p == ',') p++;
        }
    }
    free(resp);

    if (!ok || worker_db <= 0) {
        u_set_global_err(err ? err : "Failed to open database.");
        free(err);
        u_kill_worker(db);
        free(db);
        u_unlock();
        return 0;
    }
    free(err);

    db->id = g_next_id++;
    db->worker_db_id = worker_db;
    db->last_error = u_strdup("");
    db->next = g_dbs;
    g_dbs = db;
    u_set_global_err("");
    int64_t out_id = db->id;
    u_unlock();
    return out_id;
}

static u_res_node_t* u_parse_exec_response(const char* resp, int* out_ok, char** out_err) {
    *out_ok = 0;
    *out_err = NULL;
    int32_t cols = 0;
    u_cell_t* cells = NULL;
    size_t row_count = 0;
    size_t row_cap = 0;

    const char* p = resp;
    u_skip_ws(&p);
    if (*p != '{') return NULL;
    p++;
    while (*p && *p != '}') {
        char* k = u_parse_json_str(&p);
        u_skip_ws(&p);
        if (*p == ':') p++;
        u_skip_ws(&p);
        if (k && strcmp(k, "ok") == 0) {
            *out_ok = (strncmp(p, "true", 4) == 0);
            u_skip_json_value(&p);
        } else if (k && strcmp(k, "cols") == 0) {
            cols = (int32_t)u_parse_json_int(&p);
        } else if (k && strcmp(k, "error") == 0) {
            free(*out_err);
            *out_err = u_parse_json_str(&p);
        } else if (k && strcmp(k, "rows") == 0 && *p == '[') {
            p++;
            u_skip_ws(&p);
            while (*p && *p != ']') {
                if (*p != '[') { u_skip_json_value(&p); }
                else {
                    p++;
                    if (row_count == row_cap) {
                        size_t ncap = row_cap ? row_cap * 2 : 16;
                        size_t stride = (size_t)(cols > 0 ? cols : 1);
                        u_cell_t* nc = (u_cell_t*)realloc(cells, ncap * stride * sizeof(u_cell_t));
                        if (!nc) { free(k); break; }
                        cells = nc;
                        row_cap = ncap;
                    }
                    int32_t ci = 0;
                    u_skip_ws(&p);
                    while (*p && *p != ']') {
                        if (*p == '[') {
                            p++;
                            int32_t t = (int32_t)u_parse_json_int(&p);
                            u_skip_ws(&p); if (*p == ',') p++;
                            int64_t iv = u_parse_json_int(&p);
                            u_skip_ws(&p); if (*p == ',') p++;
                            double dv = u_parse_json_double(&p);
                            u_skip_ws(&p); if (*p == ',') p++;
                            char* tv = u_parse_json_str(&p);
                            u_skip_ws(&p); if (*p == ']') p++;
                            if (ci < cols) {
                                u_cell_t* cell = &cells[row_count * (size_t)cols + (size_t)ci];
                                cell->type = t;
                                cell->int_val = iv;
                                cell->dbl_val = dv;
                                cell->text_val = tv ? tv : u_strdup("");
                            } else {
                                free(tv);
                            }
                            ci++;
                        } else {
                            u_skip_json_value(&p);
                        }
                        u_skip_ws(&p);
                        if (*p == ',') p++;
                    }
                    if (*p == ']') p++;
                    while (ci < cols) {
                        u_cell_t* cell = &cells[row_count * (size_t)cols + (size_t)ci];
                        cell->type = 0;
                        cell->int_val = 0;
                        cell->dbl_val = 0.0;
                        cell->text_val = u_strdup("");
                        ci++;
                    }
                    row_count++;
                }
                u_skip_ws(&p);
                if (*p == ',') p++;
            }
            if (*p == ']') p++;
        } else {
            u_skip_json_value(&p);
        }
        free(k);
        u_skip_ws(&p);
        if (*p == ',') p++;
    }

    if (!*out_ok) {
        size_t total = row_count * (size_t)(cols > 0 ? cols : 0);
        for (size_t i = 0; i < total; i++) free(cells[i].text_val);
        free(cells);
        return NULL;
    }

    u_res_node_t* res = (u_res_node_t*)calloc(1, sizeof(u_res_node_t));
    res->col_count = cols;
    res->row_count = row_count;
    res->cur_row = -1;
    res->cells = cells;
    return res;
}

ULTSQL_API ultsql_res_t ultsql_exec_c(ultsql_db_t db_id, const char* sql) {
    u_lock();
    u_db_node_t* db = u_find_db(db_id);
    if (!db) {
        u_set_global_err("Invalid database handle.");
        u_unlock();
        return 0;
    }
    if (!sql) {
        u_set_db_err(db, "SQL pointer must not be null.");
        u_unlock();
        return 0;
    }

    u_buf_t req;
    u_buf_init(&req);
    char hdr[64];
    snprintf(hdr, sizeof(hdr), "{\"op\":\"exec\",\"db\":%lld,\"sql\":", (long long)db->worker_db_id);
    u_buf_append_str(&req, hdr);
    u_buf_append_json_str(&req, sql);
    u_buf_append_char(&req, '}');

    char* resp = u_rpc(db, req.data);
    u_buf_free(&req);
    if (!resp) {
        u_set_db_err(db, "Worker communication failed during ultsql_exec_c.");
        u_unlock();
        return 0;
    }

    int ok = 0;
    char* err = NULL;
    u_res_node_t* res = u_parse_exec_response(resp, &ok, &err);
    free(resp);
    if (!ok || !res) {
        u_set_db_err(db, err ? err : "SQL execution failed.");
        free(err);
        u_unlock();
        return 0;
    }
    free(err);
    u_set_db_err(db, "");
    res->id = g_next_id++;
    res->next = g_results;
    g_results = res;
    int64_t out_id = res->id;
    u_unlock();
    return out_id;
}

ULTSQL_API int32_t ultsql_step_c(ultsql_res_t res_id) {
    u_lock();
    u_res_node_t* r = u_find_res(res_id);
    int32_t ok = 0;
    if (r && (size_t)(r->cur_row + 1) < r->row_count) {
        r->cur_row++;
        ok = 1;
    }
    u_unlock();
    return ok;
}

ULTSQL_API int32_t ultsql_column_count_c(ultsql_res_t res_id) {
    u_lock();
    u_res_node_t* r = u_find_res(res_id);
    int32_t c = r ? r->col_count : 0;
    u_unlock();
    return c;
}

static const u_cell_t* u_get_cell(ultsql_res_t res_id, int32_t col_index) {
    u_res_node_t* r = u_find_res(res_id);
    if (!r || r->cur_row < 0 || (size_t)r->cur_row >= r->row_count) return NULL;
    if (col_index < 0 || col_index >= r->col_count) return NULL;
    return &r->cells[(size_t)r->cur_row * (size_t)r->col_count + (size_t)col_index];
}

ULTSQL_API int32_t ultsql_column_type_c(ultsql_res_t res_id, int32_t col_index) {
    u_lock();
    const u_cell_t* c = u_get_cell(res_id, col_index);
    int32_t t = c ? c->type : ULTSQL_TYPE_NULL;
    u_unlock();
    return t;
}

ULTSQL_API char* ultsql_column_text_c(ultsql_res_t res_id, int32_t col_index) {
    u_lock();
    const u_cell_t* c = u_get_cell(res_id, col_index);
    char* out = u_strdup(c ? c->text_val : "");
    u_unlock();
    return out;
}

ULTSQL_API int64_t ultsql_column_int_c(ultsql_res_t res_id, int32_t col_index) {
    u_lock();
    const u_cell_t* c = u_get_cell(res_id, col_index);
    int64_t v = c ? c->int_val : 0;
    u_unlock();
    return v;
}

ULTSQL_API double ultsql_column_double_c(ultsql_res_t res_id, int32_t col_index) {
    u_lock();
    const u_cell_t* c = u_get_cell(res_id, col_index);
    double v = c ? c->dbl_val : 0.0;
    u_unlock();
    return v;
}

ULTSQL_API char* ultsql_last_error_c(ultsql_db_t db_id) {
    u_lock();
    u_db_node_t* db = u_find_db(db_id);
    char* out = u_strdup(db ? db->last_error : (g_global_err ? g_global_err : ""));
    u_unlock();
    return out;
}

ULTSQL_API void ultsql_free_string_c(char* str) {
    free(str);
}

ULTSQL_API void ultsql_finalize_c(ultsql_res_t res_id) {
    u_lock();
    u_res_node_t** prev = &g_results;
    while (*prev) {
        if ((*prev)->id == res_id) {
            u_res_node_t* dead = *prev;
            *prev = dead->next;
            u_free_res_node(dead);
            break;
        }
        prev = &(*prev)->next;
    }
    u_unlock();
}

ULTSQL_API void ultsql_close_c(ultsql_db_t db_id) {
    u_lock();
    u_db_node_t** prev = &g_dbs;
    while (*prev) {
        if ((*prev)->id == db_id) {
            u_db_node_t* dead = *prev;
            *prev = dead->next;
            char req[128];
            snprintf(req, sizeof(req), "{\"op\":\"close\",\"db\":%lld}", (long long)dead->worker_db_id);
            char* r1 = u_rpc(dead, req);
            free(r1);
            char* r2 = u_rpc(dead, "{\"op\":\"quit\"}");
            free(r2);
            u_kill_worker(dead);
            free(dead->last_error);
            free(dead);
            break;
        }
        prev = &(*prev)->next;
    }
    u_unlock();
}
