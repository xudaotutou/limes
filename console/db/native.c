// SQLite FFI for the console's control-plane store (`console.db`).
//
// This is the one native translation unit of `console/db`: it builds the vendored SQLite
// 3.55.0 amalgamation (public domain, see LICENSE.sqlite) with the options below and exposes
// a small, generic statement API to MoonBit. All SQL, schema, migrations and the legacy
// importer live in MoonBit; there is no policy here beyond opening a file, binding values
// and moving rows. The only file-system operations in this file are the ones the MoonBit
// side cannot do through `moonbitlang/x/fs`: create/chmod the DB file, and the atomic
// rename used by the legacy importer (x/fs 0.5.9 has no rename).
//
// Build options:
//   - SQLITE_THREADSAFE=1: serialized access. The console is single-threaded today; the
//     serialized build keeps tests and future callers from having to reason about it.
//   - SQLITE_OMIT_LOAD_EXTENSION=1: extensions cannot be loaded (nothing in the control
//     plane needs them; the static binary ships no dlopen surface).
//   - SQLITE_DQS=0: double-quoted string literals are refused, so a double-quoted token in
//     a statement is always an identifier (the schema quotes "from").
//
// Error style: fallible operations return either an empty MoonBit `Bytes` (success) or the
// UTF-8 error text (failure); the prepare/step/open family returns a sentinel and keeps the
// last error for `limes_db_last_error`. MoonBit wraps the text with the caller's context.

#define SQLITE_THREADSAFE 1
#define SQLITE_OMIT_LOAD_EXTENSION 1
#define SQLITE_DQS 0

#include "sqlite3.c"

#include "moonbit.h"

#include <errno.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#ifdef _WIN32
#include <direct.h>
#include <io.h>
#include <windows.h>
#else
#include <fcntl.h>
#include <unistd.h>
#endif

// --- small helpers ---------------------------------------------------------------------

// The last error for the open/prepare/step family. MoonBit is single-threaded and the
// package keeps at most one error in flight; a `Bytes` copy is returned to the caller.
static char limes_db_error[2048];

static void limes_db_set_error(const char *message) {
  if (message == NULL) {
    message = "unknown SQLite error";
  }
  size_t length = strlen(message);
  if (length >= sizeof(limes_db_error)) {
    length = sizeof(limes_db_error) - 1;
  }
  memcpy(limes_db_error, message, length);
  limes_db_error[length] = '\0';
}

static void limes_db_set_errorf(const char *format, ...) {
  va_list args;
  va_start(args, format);
  vsnprintf(limes_db_error, sizeof(limes_db_error), format, args);
  va_end(args);
}

// `moonbit_bytes_t` is a length-prefixed buffer, not a C string. Copy it into a
// NUL-terminated heap string for SQLite and the file-system helpers.
static char *limes_db_cstring(moonbit_bytes_t bytes) {
  int32_t length = Moonbit_array_length(bytes);
  char *out = (char *)malloc((size_t)length + 1);
  if (out == NULL) {
    return NULL;
  }
  if (length > 0) {
    memcpy(out, (const void *)bytes, (size_t)length);
  }
  out[length] = '\0';
  return out;
}

static moonbit_bytes_t limes_db_bytes(const char *data, int32_t length) {
  moonbit_bytes_t out = moonbit_make_bytes(length, 0);
  if (length > 0 && data != NULL) {
    memcpy(out, data, (size_t)length);
  }
  return out;
}

static moonbit_bytes_t limes_db_error_bytes(void) {
  return limes_db_bytes(limes_db_error, (int32_t)strlen(limes_db_error));
}

static moonbit_bytes_t limes_db_ok_bytes(void) {
  return moonbit_make_bytes(0, 0);
}

// --- open / close ----------------------------------------------------------------------

MOONBIT_FFI_EXPORT int64_t limes_db_open(moonbit_bytes_t path_bytes) {
  limes_db_error[0] = '\0';
  char *path = limes_db_cstring(path_bytes);
  if (path == NULL) {
    limes_db_set_error("out of memory");
    return 0;
  }
#ifndef _WIN32
  // Create the file with 0600 before SQLite touches it so there is no window in which the
  // database (which may hold launch and audit evidence) is world-readable. Existing files
  // are tightened too.
  int fd = open(path, O_RDWR | O_CREAT, 0600);
  if (fd < 0) {
    limes_db_set_errorf("could not create the database file: %s", strerror(errno));
    free(path);
    return 0;
  }
  close(fd);
  if (chmod(path, 0600) != 0) {
    limes_db_set_errorf("could not set the database file mode to 0600: %s",
                        strerror(errno));
    free(path);
    return 0;
  }
#endif
  sqlite3 *db = NULL;
  int rc = sqlite3_open_v2(
      path, &db,
      SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, NULL);
  if (rc != SQLITE_OK) {
    const char *message =
        db != NULL ? sqlite3_errmsg(db) : "could not allocate the SQLite connection";
    limes_db_set_error(message);
    if (db != NULL) {
      sqlite3_close(db);
    }
    free(path);
    return 0;
  }
#ifndef _WIN32
  if (chmod(path, 0600) != 0) {
    limes_db_set_errorf("could not set the database file mode to 0600: %s",
                        strerror(errno));
    sqlite3_close(db);
    free(path);
    return 0;
  }
#endif
  free(path);
  return (int64_t)(intptr_t)db;
}

MOONBIT_FFI_EXPORT void limes_db_close(int64_t handle) {
  sqlite3 *db = (sqlite3 *)(intptr_t)handle;
  if (db != NULL) {
    // close_v2 never leaks the connection: if a statement were still live it would free
    // the connection when that statement finalizes.
    sqlite3_close_v2(db);
  }
}

MOONBIT_FFI_EXPORT moonbit_bytes_t limes_db_last_error(void) {
  return limes_db_error_bytes();
}

// --- statements ------------------------------------------------------------------------

MOONBIT_FFI_EXPORT moonbit_bytes_t limes_db_exec(int64_t handle,
                                                 moonbit_bytes_t sql_bytes) {
  limes_db_error[0] = '\0';
  sqlite3 *db = (sqlite3 *)(intptr_t)handle;
  if (db == NULL) {
    limes_db_set_error("database handle is closed");
    return limes_db_error_bytes();
  }
  char *sql = limes_db_cstring(sql_bytes);
  if (sql == NULL) {
    limes_db_set_error("out of memory");
    return limes_db_error_bytes();
  }
  char *errmsg = NULL;
  int rc = sqlite3_exec(db, sql, NULL, NULL, &errmsg);
  free(sql);
  if (rc != SQLITE_OK) {
    limes_db_set_error(errmsg != NULL ? errmsg : sqlite3_errmsg(db));
    if (errmsg != NULL) {
      sqlite3_free(errmsg);
    }
    return limes_db_error_bytes();
  }
  if (errmsg != NULL) {
    sqlite3_free(errmsg);
  }
  return limes_db_ok_bytes();
}

MOONBIT_FFI_EXPORT int64_t limes_db_prepare(int64_t handle,
                                            moonbit_bytes_t sql_bytes) {
  limes_db_error[0] = '\0';
  sqlite3 *db = (sqlite3 *)(intptr_t)handle;
  if (db == NULL) {
    limes_db_set_error("database handle is closed");
    return 0;
  }
  char *sql = limes_db_cstring(sql_bytes);
  if (sql == NULL) {
    limes_db_set_error("out of memory");
    return 0;
  }
  sqlite3_stmt *stmt = NULL;
  int rc = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
  free(sql);
  if (rc != SQLITE_OK) {
    limes_db_set_error(sqlite3_errmsg(db));
    if (stmt != NULL) {
      sqlite3_finalize(stmt);
    }
    return 0;
  }
  if (stmt == NULL) {
    limes_db_set_error("SQL statement is empty");
    return 0;
  }
  return (int64_t)(intptr_t)stmt;
}

MOONBIT_FFI_EXPORT void limes_db_finalize(int64_t stmt_handle) {
  sqlite3_stmt *stmt = (sqlite3_stmt *)(intptr_t)stmt_handle;
  if (stmt != NULL) {
    sqlite3_finalize(stmt);
  }
}

MOONBIT_FFI_EXPORT int32_t limes_db_bind_text(int64_t stmt_handle, int32_t index,
                                              moonbit_bytes_t text) {
  limes_db_error[0] = '\0';
  sqlite3_stmt *stmt = (sqlite3_stmt *)(intptr_t)stmt_handle;
  if (stmt == NULL) {
    limes_db_set_error("statement handle is closed");
    return SQLITE_MISUSE;
  }
  int32_t length = Moonbit_array_length(text);
  int rc = sqlite3_bind_text(stmt, index, (const char *)text, length,
                             SQLITE_TRANSIENT);
  if (rc != SQLITE_OK) {
    limes_db_set_error(sqlite3_errmsg(sqlite3_db_handle(stmt)));
  }
  return rc;
}

MOONBIT_FFI_EXPORT int32_t limes_db_bind_int64(int64_t stmt_handle, int32_t index,
                                               int64_t value) {
  limes_db_error[0] = '\0';
  sqlite3_stmt *stmt = (sqlite3_stmt *)(intptr_t)stmt_handle;
  if (stmt == NULL) {
    limes_db_set_error("statement handle is closed");
    return SQLITE_MISUSE;
  }
  int rc = sqlite3_bind_int64(stmt, index, (sqlite3_int64)value);
  if (rc != SQLITE_OK) {
    limes_db_set_error(sqlite3_errmsg(sqlite3_db_handle(stmt)));
  }
  return rc;
}

MOONBIT_FFI_EXPORT int32_t limes_db_bind_null(int64_t stmt_handle, int32_t index) {
  limes_db_error[0] = '\0';
  sqlite3_stmt *stmt = (sqlite3_stmt *)(intptr_t)stmt_handle;
  if (stmt == NULL) {
    limes_db_set_error("statement handle is closed");
    return SQLITE_MISUSE;
  }
  int rc = sqlite3_bind_null(stmt, index);
  if (rc != SQLITE_OK) {
    limes_db_set_error(sqlite3_errmsg(sqlite3_db_handle(stmt)));
  }
  return rc;
}

// 1 = a row is ready, 0 = done, -1 = error (text in limes_db_last_error).
MOONBIT_FFI_EXPORT int32_t limes_db_step(int64_t stmt_handle) {
  limes_db_error[0] = '\0';
  sqlite3_stmt *stmt = (sqlite3_stmt *)(intptr_t)stmt_handle;
  if (stmt == NULL) {
    limes_db_set_error("statement handle is closed");
    return -1;
  }
  int rc = sqlite3_step(stmt);
  if (rc == SQLITE_ROW) {
    return 1;
  }
  if (rc == SQLITE_DONE) {
    return 0;
  }
  limes_db_set_error(sqlite3_errmsg(sqlite3_db_handle(stmt)));
  return -1;
}

MOONBIT_FFI_EXPORT int64_t limes_db_column_int64(int64_t stmt_handle,
                                                 int32_t column) {
  sqlite3_stmt *stmt = (sqlite3_stmt *)(intptr_t)stmt_handle;
  if (stmt == NULL) {
    return 0;
  }
  return (int64_t)sqlite3_column_int64(stmt, column);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t limes_db_column_text(int64_t stmt_handle,
                                                        int32_t column) {
  sqlite3_stmt *stmt = (sqlite3_stmt *)(intptr_t)stmt_handle;
  if (stmt == NULL) {
    return moonbit_make_bytes(0, 0);
  }
  const unsigned char *text = sqlite3_column_text(stmt, column);
  int length = sqlite3_column_bytes(stmt, column);
  if (text == NULL) {
    return moonbit_make_bytes(0, 0);
  }
  return limes_db_bytes((const char *)text, (int32_t)length);
}

// Is the column NULL? `moonbit_bytes_t` has no null value, so nullable TEXT columns need an
// explicit check next to `limes_db_column_text` (NULL and "" are different values here).
MOONBIT_FFI_EXPORT int32_t limes_db_column_is_null(int64_t stmt_handle,
                                                   int32_t column) {
  sqlite3_stmt *stmt = (sqlite3_stmt *)(intptr_t)stmt_handle;
  if (stmt == NULL) {
    return 1;
  }
  return sqlite3_column_type(stmt, column) == SQLITE_NULL ? 1 : 0;
}

// --- legacy importer support -----------------------------------------------------------

// Atomic rename for the legacy `.imported` markers. x/fs exposes no rename; this is the
// one filesystem write `console/db` performs outside SQLite. Missing or failing renames are
// reported as text so the importer can warn without failing the import.
MOONBIT_FFI_EXPORT moonbit_bytes_t limes_db_rename(moonbit_bytes_t from_bytes,
                                                   moonbit_bytes_t to_bytes) {
  limes_db_error[0] = '\0';
  char *from = limes_db_cstring(from_bytes);
  char *to = limes_db_cstring(to_bytes);
  if (from == NULL || to == NULL) {
    free(from);
    free(to);
    limes_db_set_error("out of memory");
    return limes_db_error_bytes();
  }
  int failed = 0;
  int code = 0;
#ifdef _WIN32
  if (!MoveFileExA(from, to, MOVEFILE_REPLACE_EXISTING)) {
    failed = 1;
    code = (int)GetLastError();
  }
#else
  if (rename(from, to) != 0) {
    failed = 1;
    code = errno;
  }
#endif
  free(from);
  free(to);
  if (failed) {
#ifdef _WIN32
    limes_db_set_errorf("could not rename the legacy file (Windows error %d)", code);
#else
    limes_db_set_errorf("could not rename the legacy file: %s", strerror(code));
#endif
    return limes_db_error_bytes();
  }
  return limes_db_ok_bytes();
}

// --- test-only helpers (reached from *_wbtest.mbt only) --------------------------------

// Open an existing database read-only, like an external inspector/backup tool would while
// the console is running. Returns 0 and sets the last error on failure. Never creates.
MOONBIT_FFI_EXPORT int64_t limes_db_test_open_readonly(moonbit_bytes_t path_bytes) {
  limes_db_error[0] = '\0';
  char *path = limes_db_cstring(path_bytes);
  if (path == NULL) {
    limes_db_set_error("out of memory");
    return 0;
  }
  sqlite3 *db = NULL;
  int rc = sqlite3_open_v2(
      path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, NULL);
  free(path);
  if (rc != SQLITE_OK) {
    limes_db_set_error(db != NULL ? sqlite3_errmsg(db) : "could not open read-only");
    if (db != NULL) {
      sqlite3_close(db);
    }
    return 0;
  }
  return (int64_t)(intptr_t)db;
}

// The permission bits of `path` (st_mode & 0777), or -1 when it cannot be stat'ed.
MOONBIT_FFI_EXPORT int32_t limes_db_test_file_mode(moonbit_bytes_t path_bytes) {
  char *path = limes_db_cstring(path_bytes);
  if (path == NULL) {
    return -1;
  }
  int32_t mode = -1;
#ifndef _WIN32
  struct stat info;
  if (stat(path, &info) == 0) {
    mode = (int32_t)(info.st_mode & 0777);
  }
#endif
  free(path);
  return mode;
}
