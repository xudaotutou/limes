///|
/// Schema versions of `console.db`, its connection configuration and versioned migration.
///
/// `user_version` is the schema version:
///   - 0 = a pristine file (no schema yet);
///   - 1 = Phase 1 schema (artifacts `from` in outputs|pinned, no `human_files`);
///   - 2 = P1a schema (`artifacts.from` also allows `declared`; `human_files` table);
///   - 3 = P1b schema (`sources` git columns `url`/`ref`/`commit`; `file_sessions.mode`
///         also admits `repo`; `projects` table).
///
/// `migrate_schema` applies every step from the file's version up to `schema_version` in
/// order inside one `BEGIN IMMEDIATE` transaction: a fresh DB runs v1 → v2 → v3, a v1 DB
/// runs v2 then v3, a v2 DB runs only the v2→v3 step, and a DB written by a newer console
/// is refused instead of guessed at. The v1 script is idempotent
/// (`CREATE ... IF NOT EXISTS`), so a version-0 file with tables already present (a raw
/// test fixture) is still brought to the current version.

///|
let schema_version : Int64 = 3

///|
/// Schema v1, exactly the Phase 1 contract's tables, indexes and append-only triggers.
///
/// `launches` and `console_audit` are evidence: UPDATE and DELETE are refused by triggers,
/// and every writer appends. `sources`, `artifacts` and `file_sessions` are mutable host
/// facts (replace on snapshot/pin/rollback), so they have no such triggers.
///
/// Kept verbatim as the history step: v2 rebuilds `artifacts` rather than editing this
/// script, so a v0/v1 file always walks the same path an older console did.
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
/// Migration v1→v2 (P1a): rebuild `artifacts` so `from` also admits `declared`, preserve
/// every existing row, recreate its index, and add the `human_files` table + index.
///
/// SQLite cannot alter a CHECK constraint in place, so the table is renamed aside, the new
/// shape is created, rows are copied, and the old table is dropped. `migrate_schema` runs
/// this inside the migration transaction, so a failure rolls the whole step back and leaves
/// `user_version` at 1. `sources`, `file_sessions`, `launches`, `console_audit` and snapshot
/// blobs are untouched; the legacy importer still never imports `declared` rows.
let schema_v2_sql : String =
  #|DROP INDEX IF EXISTS artifacts_session;
  #|ALTER TABLE artifacts RENAME TO artifacts_v1_old;
  #|CREATE TABLE artifacts (
  #|  id TEXT PRIMARY KEY,
  #|  session TEXT NOT NULL,
  #|  title TEXT NOT NULL,
  #|  path TEXT NOT NULL,
  #|  bytes INTEGER NOT NULL,
  #|  sha256 TEXT NOT NULL,
  #|  "from" TEXT NOT NULL CHECK ("from" IN ('outputs','pinned','declared')),
  #|  created_at INTEGER NOT NULL
  #|);
  #|INSERT INTO artifacts(id, session, title, path, bytes, sha256, "from", created_at)
  #|  SELECT id, session, title, path, bytes, sha256, "from", created_at FROM artifacts_v1_old;
  #|DROP TABLE artifacts_v1_old;
  #|CREATE INDEX IF NOT EXISTS artifacts_session ON artifacts(session);
  #|CREATE TABLE IF NOT EXISTS human_files (
  #|  id TEXT PRIMARY KEY,
  #|  session TEXT NOT NULL,
  #|  name TEXT NOT NULL,
  #|  bytes INTEGER NOT NULL,
  #|  sha256 TEXT NOT NULL,
  #|  created_at INTEGER NOT NULL,
  #|  UNIQUE(session, name)
  #|);
  #|CREATE INDEX IF NOT EXISTS human_files_session ON human_files(session);

///|
/// Migration v2→v3 (P1b): add the Git source columns to `sources`, rebuild `file_sessions`
/// so its mode CHECK also admits `repo`, and add the `projects` table.
///
/// SQLite cannot widen a CHECK in place, so `file_sessions` is renamed aside, recreated
/// with the new CHECK, copied, and the old table dropped — the same pattern as the v1→v2
/// `artifacts` rebuild. Existing `sources` rows get NULL `url`/`ref`/`commit` (upload and
/// legacy rows keep their meaning); existing `file_sessions` rows are `files`/`empty` and
/// copy through unchanged. `projects` starts empty; the legacy importer is unchanged and
/// never writes git columns.
let schema_v3_sql : String =
  #|ALTER TABLE sources ADD COLUMN url TEXT;
  #|ALTER TABLE sources ADD COLUMN ref TEXT;
  #|ALTER TABLE sources ADD COLUMN "commit" TEXT;
  #|ALTER TABLE file_sessions RENAME TO file_sessions_v2_old;
  #|CREATE TABLE file_sessions (
  #|  session TEXT PRIMARY KEY,
  #|  mode TEXT NOT NULL CHECK (mode IN ('files','empty','repo'))
  #|);
  #|INSERT INTO file_sessions(session, mode) SELECT session, mode FROM file_sessions_v2_old;
  #|DROP TABLE file_sessions_v2_old;
  #|CREATE TABLE IF NOT EXISTS projects (
  #|  id TEXT PRIMARY KEY,
  #|  name TEXT NOT NULL,
  #|  repo_url TEXT NOT NULL,
  #|  ref TEXT,
  #|  instructions TEXT NOT NULL,
  #|  created_at INTEGER NOT NULL,
  #|  updated_at INTEGER NOT NULL
  #|);

///|
/// The connection settings every `open_control_db` applies. WAL is verified, never assumed:
/// on a filesystem that refuses it (NFS/RWX, a Windows DrvFs bind mount) `journal_mode`
/// stays `delete` and this fails with a clear error instead of silently running rollback.
fn configure_connection(handle : @sqlite3.Connection) -> Result[Unit, String] {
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
fn read_user_version(handle : @sqlite3.Connection) -> Result[Int64, String] {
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
/// processes opening a fresh home serialize and only one runs the migration. Every step is
/// applied in order: v0 → v1 → v2 → v3. The final version is recorded only together with
/// the whole migration, so a crash or error leaves the previous version and schema intact.
fn migrate_schema(handle : @sqlite3.Connection) -> Result[Unit, String] {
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
  // version < schema_version: apply each migration in order.
  if version < 1 {
    match exec_sql(handle, schema_v1_sql) {
      Err(error) => {
        let _ = exec_sql(handle, "ROLLBACK")
        return Err("could not create the schema: " + error)
      }
      Ok(_) => ()
    }
  }
  if version < 2 {
    match exec_sql(handle, schema_v2_sql) {
      Err(error) => {
        let _ = exec_sql(handle, "ROLLBACK")
        return Err("could not migrate the schema from v1 to v2: " + error)
      }
      Ok(_) => ()
    }
  }
  if version < 3 {
    match exec_sql(handle, schema_v3_sql) {
      Err(error) => {
        let _ = exec_sql(handle, "ROLLBACK")
        return Err("could not migrate the schema from v2 to v3: " + error)
      }
      Ok(_) => ()
    }
  }
  match
    exec_sql(handle, "PRAGMA user_version = " + schema_version.to_string()) {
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
