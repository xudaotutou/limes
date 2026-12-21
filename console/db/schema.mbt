///|
/// Schema v1 of `console.db`, its connection configuration and versioned migration.
///
/// `user_version` is the schema version (0 = a pristine file, 1 = this schema). A database
/// written by a newer console is refused instead of guessed at. Future migrations add a
/// branch for the next version; the v1 script is idempotent so a version-0 file with tables
/// already present (a raw test fixture) is still brought to v1.

///|
let schema_version : Int64 = 1

///|
/// Schema v1, exactly the contract's tables, indexes and append-only triggers.
///
/// `launches` and `console_audit` are evidence: UPDATE and DELETE are refused by triggers,
/// and every writer appends. `sources`, `artifacts` and `file_sessions` are mutable host
/// facts (replace on snapshot/pin/rollback), so they have no such triggers.
let schema_v1_sql : String =
  #|CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
  #|CREATE TABLE IF NOT EXISTS launches (
  #|  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  #|  ts INTEGER NOT NULL,
  #|  session TEXT NOT NULL,
  #|  request_id TEXT,
  #|  record_json TEXT NOT NULL
  #|);
  #|CREATE INDEX IF NOT EXISTS launches_session ON launches(session, seq);
  #|CREATE INDEX IF NOT EXISTS launches_request_id ON launches(request_id, seq) WHERE request_id IS NOT NULL;
  #|CREATE TABLE IF NOT EXISTS console_audit (
  #|  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  #|  ts INTEGER NOT NULL,
  #|  user TEXT NOT NULL,
  #|  action TEXT NOT NULL,
  #|  session TEXT NOT NULL,
  #|  ok INTEGER NOT NULL CHECK (ok IN (0,1))
  #|);
  #|CREATE TABLE IF NOT EXISTS file_sessions (
  #|  session TEXT PRIMARY KEY,
  #|  mode TEXT NOT NULL CHECK (mode IN ('files','empty'))
  #|);
  #|CREATE TABLE IF NOT EXISTS sources (
  #|  id TEXT PRIMARY KEY,
  #|  session TEXT NOT NULL,
  #|  kind TEXT NOT NULL,
  #|  title TEXT NOT NULL,
  #|  path TEXT NOT NULL,
  #|  bytes INTEGER NOT NULL,
  #|  sha256 TEXT NOT NULL,
  #|  original_name TEXT NOT NULL,
  #|  created_at INTEGER NOT NULL,
  #|  UNIQUE(session, path)
  #|);
  #|CREATE INDEX IF NOT EXISTS sources_session ON sources(session);
  #|CREATE TABLE IF NOT EXISTS artifacts (
  #|  id TEXT PRIMARY KEY,
  #|  session TEXT NOT NULL,
  #|  title TEXT NOT NULL,
  #|  path TEXT NOT NULL,
  #|  bytes INTEGER NOT NULL,
  #|  sha256 TEXT NOT NULL,
  #|  "from" TEXT NOT NULL CHECK ("from" IN ('outputs','pinned')),
  #|  created_at INTEGER NOT NULL
  #|);
  #|CREATE INDEX IF NOT EXISTS artifacts_session ON artifacts(session);
  #|CREATE TRIGGER IF NOT EXISTS launches_no_update BEFORE UPDATE ON launches
  #|BEGIN
  #|  SELECT RAISE(ABORT, 'launches is append-only');
  #|END;
  #|CREATE TRIGGER IF NOT EXISTS launches_no_delete BEFORE DELETE ON launches
  #|BEGIN
  #|  SELECT RAISE(ABORT, 'launches is append-only');
  #|END;
  #|CREATE TRIGGER IF NOT EXISTS console_audit_no_update BEFORE UPDATE ON console_audit
  #|BEGIN
  #|  SELECT RAISE(ABORT, 'console_audit is append-only');
  #|END;
  #|CREATE TRIGGER IF NOT EXISTS console_audit_no_delete BEFORE DELETE ON console_audit
  #|BEGIN
  #|  SELECT RAISE(ABORT, 'console_audit is append-only');
  #|END;

///|
/// The connection settings every `open_control_db` applies. WAL is verified, never assumed:
/// on a filesystem that refuses it (NFS/RWX, a Windows DrvFs bind mount) `journal_mode`
/// stays `delete` and this fails with a clear error instead of silently running rollback.
fn configure_connection(handle : Int64) -> Result[Unit, String] {
  match exec_sql(handle, "PRAGMA busy_timeout = 5000") {
    Err(error) => return Err("could not set busy_timeout: " + error)
    Ok(_) => ()
  }
  let modes = match query_text_column(handle, "PRAGMA journal_mode = WAL", []) {
    Ok(values) => values
    Err(error) => return Err("could not enable WAL mode: " + error)
  }
  let mode = if modes.length() == 0 { "" } else { modes[0] }
  if mode.to_lower() != "wal" {
    return Err(
      "could not enable WAL mode: PRAGMA journal_mode returned \"" +
      mode +
      "\" instead of \"wal\"; the state root must be on a local POSIX filesystem that supports SQLite WAL (ext4 in WSL/Kiri, not NFS/RWX or a Windows DrvFs bind mount)",
    )
  }
  match exec_sql(handle, "PRAGMA synchronous = FULL") {
    Err(error) => return Err("could not set synchronous=FULL: " + error)
    Ok(_) => ()
  }
  match exec_sql(handle, "PRAGMA foreign_keys = ON") {
    Err(error) => return Err("could not set foreign_keys=ON: " + error)
    Ok(_) => ()
  }
  match exec_sql(handle, "PRAGMA wal_autocheckpoint = 1000") {
    Err(error) => return Err("could not set wal_autocheckpoint: " + error)
    Ok(_) => ()
  }
  Ok(())
}

///|
/// The file's `PRAGMA user_version`.
fn read_user_version(handle : Int64) -> Result[Int64, String] {
  let versions = match query_int_column(handle, "PRAGMA user_version", []) {
    Ok(values) => values
    Err(error) => return Err("could not read user_version: " + error)
  }
  if versions.length() == 0 {
    return Err("could not read user_version: PRAGMA returned no row")
  }
  Ok(versions[0])
}

///|
/// Bring the database to `schema_version` inside one `BEGIN IMMEDIATE` transaction, so two
/// processes opening a fresh home serialize and only one creates the schema.
fn migrate_schema(handle : Int64) -> Result[Unit, String] {
  match exec_sql(handle, "BEGIN IMMEDIATE") {
    Err(error) =>
      return Err("could not start the migration transaction: " + error)
    Ok(_) => ()
  }
  let version = match read_user_version(handle) {
    Ok(value) => value
    Err(error) => {
      let _ = exec_sql(handle, "ROLLBACK")
      return Err(error)
    }
  }
  if version > schema_version {
    let _ = exec_sql(handle, "ROLLBACK")
    return Err(
      "the database schema version \{version} is newer than this console supports (v\{schema_version})",
    )
  }
  if version < 0 {
    let _ = exec_sql(handle, "ROLLBACK")
    return Err("the database schema version \{version} is invalid")
  }
  if version == schema_version {
    match exec_sql(handle, "COMMIT") {
      Ok(_) => return Ok(())
      Err(error) => {
        let _ = exec_sql(handle, "ROLLBACK")
        return Err("could not finish the migration transaction: " + error)
      }
    }
  }
  // version < schema_version: apply each migration in order. Only v1 exists today.
  match exec_sql(handle, schema_v1_sql) {
    Err(error) => {
      let _ = exec_sql(handle, "ROLLBACK")
      return Err("could not create the schema: " + error)
    }
    Ok(_) => ()
  }
  match exec_sql(handle, "PRAGMA user_version = 1") {
    Err(error) => {
      let _ = exec_sql(handle, "ROLLBACK")
      return Err("could not record the schema version: " + error)
    }
    Ok(_) => ()
  }
  match exec_sql(handle, "COMMIT") {
    Ok(_) => Ok(())
    Err(error) => {
      let _ = exec_sql(handle, "ROLLBACK")
      Err("could not commit the schema migration: " + error)
    }
  }
}
