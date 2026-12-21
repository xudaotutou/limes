///|
/// Thin bindings to the SQLite FFI in `native.c`, plus a few helpers that keep the SQL
/// call sites free of repeated prepare/bind/step/finalize boilerplate.
///
/// Everything here is package-private: the public surface is in `db.mbt`, `schema.mbt` and
/// `import.mbt` is reached only through `open_control_db`.

///|
#borrow(path)
extern "C" fn raw_open_ffi(path : Bytes) -> Int64 = "limes_db_open"

///|
extern "C" fn raw_close_ffi(handle : Int64) -> Unit = "limes_db_close"

///|
extern "C" fn raw_last_error_ffi() -> Bytes = "limes_db_last_error"

///|
#borrow(sql)
extern "C" fn raw_exec_ffi(handle : Int64, sql : Bytes) -> Bytes = "limes_db_exec"

///|
#borrow(sql)
extern "C" fn raw_prepare_ffi(handle : Int64, sql : Bytes) -> Int64 = "limes_db_prepare"

///|
extern "C" fn raw_finalize_ffi(stmt : Int64) -> Unit = "limes_db_finalize"

///|
#borrow(text)
extern "C" fn raw_bind_text_ffi(
  stmt : Int64,
  index : Int32,
  text : Bytes,
) -> Int32 = "limes_db_bind_text"

///|
extern "C" fn raw_bind_int64_ffi(
  stmt : Int64,
  index : Int32,
  value : Int64,
) -> Int32 = "limes_db_bind_int64"

///|
extern "C" fn raw_bind_null_ffi(stmt : Int64, index : Int32) -> Int32 = "limes_db_bind_null"

///|
extern "C" fn raw_step_ffi(stmt : Int64) -> Int32 = "limes_db_step"

///|
extern "C" fn raw_column_int64_ffi(stmt : Int64, column : Int32) -> Int64 = "limes_db_column_int64"

///|
extern "C" fn raw_column_text_ffi(stmt : Int64, column : Int32) -> Bytes = "limes_db_column_text"

///|
extern "C" fn raw_column_is_null_ffi(stmt : Int64, column : Int32) -> Int32 = "limes_db_column_is_null"

///|
#borrow(from, to)
extern "C" fn raw_rename_ffi(from : Bytes, to : Bytes) -> Bytes = "limes_db_rename"

///|
/// A prepared statement. Finalized explicitly by `defer` in the caller.
priv struct Stmt {
  handle : Int64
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
/// The last error reported by an `open`/`prepare`/`bind`/`step` call.
fn last_error() -> String {
  @utf8.decode_lossy(raw_last_error_ffi())
}

///|
fn finalize_stmt(stmt : Stmt) -> Unit {
  raw_finalize_ffi(stmt.handle)
}

///|
fn bind_stmt(stmt : Stmt, binds : Array[Bind]) -> Result[Unit, String] {
  let mut index = 1
  for bind in binds {
    let rc = match bind {
      Bind::Text(text) =>
        raw_bind_text_ffi(stmt.handle, index, @utf8.encode(text))
      Bind::Int(value) => raw_bind_int64_ffi(stmt.handle, index, value)
      Bind::Null => raw_bind_null_ffi(stmt.handle, index)
    }
    if rc != 0 {
      return Err(last_error())
    }
    index += 1
  }
  Ok(())
}

///|
fn prepare_stmt(handle : Int64, sql : String) -> Result[Stmt, String] {
  let stmt = raw_prepare_ffi(handle, @utf8.encode(sql))
  if stmt == 0 {
    Err(last_error())
  } else {
    Ok({ handle: stmt, })
  }
}

///|
/// Advance a statement: `Ok(true)` a row is ready, `Ok(false)` done, `Err` failure.
fn step_stmt(stmt : Stmt) -> Result[Bool, String] {
  match raw_step_ffi(stmt.handle) {
    1 => Ok(true)
    0 => Ok(false)
    _ => Err(last_error())
  }
}

///|
fn column_text(stmt : Stmt, column : Int32) -> String {
  @utf8.decode_lossy(raw_column_text_ffi(stmt.handle, column))
}

///|
fn column_int64(stmt : Stmt, column : Int32) -> Int64 {
  raw_column_int64_ffi(stmt.handle, column)
}

///|
/// A nullable text column: SQL NULL is `None`, any non-NULL value (including "") is `Some`.
fn column_text_opt(stmt : Stmt, column : Int32) -> String? {
  if raw_column_is_null_ffi(stmt.handle, column) != 0 {
    None
  } else {
    Some(column_text(stmt, column))
  }
}

///|
/// Execute a (possibly multi-statement) SQL script. Empty error text means success.
fn exec_sql(handle : Int64, sql : String) -> Result[Unit, String] {
  let error = raw_exec_ffi(handle, @utf8.encode(sql))
  if error.length() == 0 {
    Ok(())
  } else {
    Err(@utf8.decode_lossy(error))
  }
}

///|
/// Run one prepared write statement with bound parameters and require it to produce no
/// rows. Returns the raw SQLite error text on failure.
fn run_write(
  handle : Int64,
  sql : String,
  binds : Array[Bind],
) -> Result[Unit, String] {
  let stmt = match prepare_stmt(handle, sql) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, binds) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  match raw_step_ffi(stmt.handle) {
    0 => Ok(())
    1 => Err("statement returned a row when none was expected")
    _ => Err(last_error())
  }
}

///|
/// Run a read query and collect the first column of every row as text.
fn query_text_column(
  handle : Int64,
  sql : String,
  binds : Array[Bind],
) -> Result[Array[String], String] {
  let stmt = match prepare_stmt(handle, sql) {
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
  handle : Int64,
  sql : String,
  binds : Array[Bind],
) -> Result[Array[Int64], String] {
  let stmt = match prepare_stmt(handle, sql) {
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
  handle : Int64,
  prefix : String,
  body : () -> Result[Unit, String],
) -> Result[Unit, String] {
  match exec_sql(handle, "BEGIN IMMEDIATE") {
    Err(error) => return Err(prefix + "could not start a transaction: " + error)
    Ok(_) => ()
  }
  match body() {
    Ok(_) =>
      match exec_sql(handle, "COMMIT") {
        Ok(_) => Ok(())
        Err(error) => {
          let _ = exec_sql(handle, "ROLLBACK")
          Err(prefix + "could not commit: " + error)
        }
      }
    Err(error) => {
      let _ = exec_sql(handle, "ROLLBACK")
      Err(error)
    }
  }
}
