///|
/// Thin helper layer over `moonbit-community/sqlite3` for the console's control-plane
/// store, plus the two libc calls the community client does not expose: `chmod` (to keep
/// the database file at 0600 even when it already existed) and `rename` (the legacy
/// importer's atomic `.imported` markers).
///
/// There is no SQLite C source or hand-written SQLite binding in this repository: the
/// community package owns the native SQLite build (vendored SQLite 3.49.1, native+wasm).
/// The helpers keep the call sites in `db.mbt`/`schema.mbt`/`import.mbt` focused on SQL;
/// everything is package-private.
///
/// Error style: SQLite failures are reported as the diagnostic message (`SqliteError.msg`)
/// so callers keep their `Result[..., String]` shapes and the user-facing prefixes and
/// error text the console tests assert.

///|
#cfg(not(platform="windows"))
#borrow(path)
extern "C" fn libc_chmod_ffi(path : Bytes, mode : Int32) -> Int32 = "chmod"

///|
#borrow(from, to)
extern "C" fn libc_rename_ffi(from : Bytes, to : Bytes) -> Int32 = "rename"

///|
/// `path` as NUL-terminated UTF-8 bytes for the libc calls above.
fn libc_path(path : String) -> Bytes {
  @utf8.encode(path + "\u{0}")
}

///|
/// The SQLite diagnostic text of a raised error. This is the same text the removed C
/// wrapper produced (`sqlite3_errmsg`), so downstream messages and tests stay unchanged.
fn sqlite_error_text(error : @sqlite3.SqliteError) -> String {
  match error {
    @sqlite3.SqliteError(msg~, ..) => msg
  }
}

///|
/// Open/create the database file without truncating it, created at 0600, and tighten an
/// existing file to 0600 (`chmod`; a no-op on Windows, matching the old native stub).
fn prepare_database_file(path : String) -> Result[Unit, String] {
  match
    (try {
      let file = @fs.open(
        path,
        mode=@fs.ReadWrite,
        create_mode=@fs.OpenOrCreate,
        permission=0o600,
      )
      file.close()
      Ok(())
    } catch {
      @fs.IOError(message) => Err(message)
      error => Err(error.to_string())
    }) {
    Ok(_) => ()
    Err(message) => return Err("could not create the database file: " + message)
  }
  set_file_mode_0600(path)
}

///|
#cfg(not(platform="windows"))
fn set_file_mode_0600(path : String) -> Result[Unit, String] {
  if libc_chmod_ffi(libc_path(path), 0o600) == 0 {
    Ok(())
  } else {
    Err("could not set the database file mode to 0600")
  }
}

///|
#cfg(platform="windows")
fn set_file_mode_0600(path : String) -> Result[Unit, String] {
  let _ = path
  Ok(())
}

///|
/// Open `<path>` (creating it at 0600 if missing, tightening an existing file first) as a
/// serialized SQLite connection. Never truncates an existing database. The connection is
/// opened read-write with FULLMUTEX by the community client.
fn open_connection(path : String) -> Result[@sqlite3.Connection, String] {
  match prepare_database_file(path) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  match
    (Ok(@sqlite3.Connection::open(path)) catch {
      error => Err(sqlite_error_text(error))
    }) {
    Ok(conn) => Ok(conn)
    Err(error) => Err(error)
  }
}

///|
/// Close a connection; errors are swallowed (a close failure cannot be acted on, and the
/// old C wrapper's `sqlite3_close_v2` was equally best-effort).
fn close_connection(conn : @sqlite3.Connection) -> Unit {
  conn.close() catch {
    _ => ()
  }
}

///|
/// Atomic rename for the legacy importer's `.imported` markers. `x/fs` has no rename, so
/// this calls libc `rename` directly. Returns an error text on failure.
fn rename_path(from : String, to : String) -> Result[Unit, String] {
  if libc_rename_ffi(libc_path(from), libc_path(to)) == 0 {
    Ok(())
  } else {
    Err("could not rename the legacy file")
  }
}

///|
/// A prepared statement. Finalized explicitly by `defer` in the caller.
priv struct Stmt {
  stmt : @sqlite3.Statement
}

///|
/// One bound parameter, in positional order (SQLite's indexes are 1-based).
priv enum Bind {
  Text(String)
  Int(Int64)
  Null
}

///|
/// Bind a nullable string: `Some` as TEXT, `None` as SQL NULL.
fn bind_opt(value : String?) -> Bind {
  match value {
    Some(text) => Bind::Text(text)
    None => Bind::Null
  }
}

///|
/// Bind a nullable integer: `Some` as INTEGER, `None` as SQL NULL.
fn bind_opt_int(value : Int64?) -> Bind {
  match value {
    Some(number) => Bind::Int(number)
    None => Bind::Null
  }
}

///|
fn finalize_stmt(stmt : Stmt) -> Unit {
  // `Statement::finalize` re-reports the previous step's error when one is pending; that
  // error was already captured by the caller, so a failing finalize must not mask it.
  stmt.stmt.finalize() catch {
    _ => ()
  }
}

///|
fn bind_stmt(stmt : Stmt, binds : Array[Bind]) -> Result[Unit, String] {
  let mut index = 1
  for bind in binds {
    let outcome = try {
      match bind {
        Bind::Text(text) => stmt.stmt.bind(index~, text)
        Bind::Int(value) => stmt.stmt.bind(index~, value)
        Bind::Null => stmt.stmt.bind(index~, @sqlite3.Value::Null)
      }
      Ok(())
    } catch {
      error => Err(sqlite_error_text(error))
    }
    match outcome {
      Err(error) => return Err(error)
      Ok(_) => ()
    }
    index += 1
  }
  Ok(())
}

///|
fn prepare_stmt(
  conn : @sqlite3.Connection,
  sql : String,
) -> Result[Stmt, String] {
  match
    (Ok(conn.prepare(sql)) catch { error => Err(sqlite_error_text(error)) }) {
    Ok(stmt) => Ok({ stmt, })
    Err(error) => Err(error)
  }
}

///|
/// Advance a statement: `Ok(true)` a row is ready, `Ok(false)` done, `Err` failure.
fn step_stmt(stmt : Stmt) -> Result[Bool, String] {
  match
    (Ok(stmt.stmt.step()) catch { error => Err(sqlite_error_text(error)) }) {
    Ok(has_row) => Ok(has_row)
    Err(error) => Err(error)
  }
}

///|
fn column_text(stmt : Stmt, column : Int32) -> String {
  // Non-NULL TEXT columns only; a conversion failure reads as empty, like the old wrapper's
  // NULL/error path, rather than aborting a row read.
  stmt.stmt.column(index=column) catch {
    _ => ""
  }
}

///|
fn column_int64(stmt : Stmt, column : Int32) -> Int64 {
  stmt.stmt.column(index=column) catch {
    _ => 0L
  }
}

///|
/// A nullable text column: SQL NULL is `None`, any non-NULL value (including "") is `Some`.
/// Uses the dynamic `Value` column so NULL is never confused with an empty string.
fn column_text_opt(stmt : Stmt, column : Int32) -> String? {
  let value : @sqlite3.Value = stmt.stmt.column(index=column) catch {
    _ => @sqlite3.Value::Null
  }
  match value {
    @sqlite3.Value::Null => None
    @sqlite3.Value::Text(text) => Some(text)
    @sqlite3.Value::Integer(number) => Some(number.to_string())
    @sqlite3.Value::Real(number) => Some(number.to_string())
    @sqlite3.Value::Blob(_) => None
  }
}

///|
/// A nullable integer column: SQL NULL is `None`, an integer value is `Some` (a REAL
/// coerces to its integer value; any other storage class reads as `None`).
fn column_int64_opt(stmt : Stmt, column : Int32) -> Int64? {
  let value : @sqlite3.Value = stmt.stmt.column(index=column) catch {
    _ => @sqlite3.Value::Null
  }
  match value {
    @sqlite3.Value::Integer(number) => Some(number)
    @sqlite3.Value::Real(number) => Some(number.to_int64())
    _ => None
  }
}

///|
/// Execute a (possibly multi-statement) SQL script, ignoring any rows it returns (PRAGMAs
/// and DDL). Statements are split by SQLite itself via `prepare_next`, so semicolons inside
/// trigger bodies are handled. Empty error text means success.
fn exec_sql(conn : @sqlite3.Connection, sql : String) -> Result[Unit, String] {
  let mut rest : StringView = sql[:]
  while true {
    let next = conn.prepare_next(rest) catch {
      error => return Err(sqlite_error_text(error))
    }
    match next {
      None => break
      Some((stmt, remaining)) => {
        let body = try {
          while true {
            if !stmt.step() {
              break
            }
          }
          Ok(())
        } catch {
          error => Err(sqlite_error_text(error))
        }
        let finalized = try {
          stmt.finalize()
          Ok(())
        } catch {
          error => Err(sqlite_error_text(error))
        }
        match body {
          Err(error) => return Err(error)
          Ok(_) =>
            match finalized {
              Err(error) => return Err(error)
              Ok(_) => ()
            }
        }
        rest = remaining
      }
    }
  }
  Ok(())
}

///|
/// Run one prepared write statement with bound parameters and require it to produce no
/// rows. Returns the SQLite diagnostic text on failure.
fn run_write(
  conn : @sqlite3.Connection,
  sql : String,
  binds : Array[Bind],
) -> Result[Unit, String] {
  let stmt = match prepare_stmt(conn, sql) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, binds) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  match step_stmt(stmt) {
    Ok(false) => Ok(())
    Ok(true) => Err("statement returned a row when none was expected")
    Err(error) => Err(error)
  }
}

///|
/// Run a read query and collect the first column of every row as text.
fn query_text_column(
  conn : @sqlite3.Connection,
  sql : String,
  binds : Array[Bind],
) -> Result[Array[String], String] {
  let stmt = match prepare_stmt(conn, sql) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, binds) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let rows : Array[String] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => rows.push(column_text(stmt, 0))
      Ok(false) => break
      Err(error) => return Err(error)
    }
  }
  Ok(rows)
}

///|
/// Run a read query and collect the first column of every row as an integer.
fn query_int_column(
  conn : @sqlite3.Connection,
  sql : String,
  binds : Array[Bind],
) -> Result[Array[Int64], String] {
  let stmt = match prepare_stmt(conn, sql) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, binds) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let rows : Array[Int64] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => rows.push(column_int64(stmt, 0))
      Ok(false) => break
      Err(error) => return Err(error)
    }
  }
  Ok(rows)
}

///|
/// Run a transaction around `body`. A body error rolls back and is returned unchanged;
/// BEGIN/COMMIT failures are prefixed with `prefix`. `body` is expected to add its own
/// operation prefix to errors, as the public methods do.
fn in_transaction(
  conn : @sqlite3.Connection,
  prefix : String,
  body : () -> Result[Unit, String],
) -> Result[Unit, String] {
  match exec_sql(conn, "BEGIN IMMEDIATE") {
    Err(error) => return Err(prefix + "could not start a transaction: " + error)
    Ok(_) => ()
  }
  match body() {
    Ok(_) =>
      match exec_sql(conn, "COMMIT") {
        Ok(_) => Ok(())
        Err(error) => {
          let _ = exec_sql(conn, "ROLLBACK")
          Err(prefix + "could not commit: " + error)
        }
      }
    Err(error) => {
      let _ = exec_sql(conn, "ROLLBACK")
      Err(error)
    }
  }
}
