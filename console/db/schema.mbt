///|
/// Schema versions of `console.db`, its connection configuration and versioned migration.
///
/// `user_version` is the schema version:
///   - 0 = a pristine file (no schema yet);
///   - 1 = Phase 1 schema (artifacts `from` in outputs|pinned, no `human_files`);
///   - 2 = P1a schema (`artifacts.from` also allows `declared`; `human_files` table);
///   - 3 = P1b schema (`sources` git columns `url`/`ref`/`commit`; `file_sessions.mode`
///         also admits `repo`; `projects` table);
///   - 4 = Phase 1 tool sedimentation (`tools`, `tool_builds`, `capability_grants`,
///         `control_events`; append-only control events, unique live tool/grant indexes);
///   - 5 = ADR 0035 person-managed registries (`providers`, `provider_sessions`,
///         `mcp_servers`, `mcp_server_sessions`, `skills`, `secrets`, `toolhost`);
///   - 6 = audit target detail (`console_audit.detail TEXT NOT NULL DEFAULT ''`): registry
///         actions store a small JSON object identifying their target, never a secret
///         value; existing rows get `''` (the read API reports `{}`);
///   - 7 = ADR 0037 Phase 4 transactional outbox (`outbox` table + `(status, id)` index):
///         derived-projection work rows (MCP catalogs, tool active dirs) written in the same
///         transaction as the registry or tool fact they describe, consumed by the explicit
///         reconciler.
///
/// `migrate_schema` applies every step from the file's version up to `schema_version` in
/// order inside one `BEGIN IMMEDIATE` transaction: a fresh DB runs
/// v1 → v2 → v3 → v4 → v5 → v6 → v7, a v1 DB runs v2 then v3 then v4 then v5 then v6 then
/// v7, a v2 DB runs v3 then v4 then v5 then v6 then v7, a v3 DB runs v3→v4 then v5 then v6
/// then v7, a v4 DB runs v4→v5 then v6 then v7, a v5 DB runs v6 then v7, a v6 DB runs only
/// v7, and a DB written by a newer console is refused instead of guessed at. The v1 script
/// is idempotent (`CREATE ... IF NOT EXISTS`), so a version-0 file with tables already
/// present (a raw test fixture) is still brought to the current version.

///|
let schema_version : Int64 = 7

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
/// Migration v3→v4 (Phase 1 tool sedimentation, ADR 0033): add `tools`, `tool_builds`,
/// `capability_grants` and `control_events` with their constraints, unique indexes and
/// append-only triggers. Existing tables are untouched; all four start empty. The v4
/// script is idempotent (`IF NOT EXISTS`) so a version-0 fixture that already carries these
/// tables still migrates cleanly.
///
/// Invariants enforced by the schema:
///   - one row per `(name, version)` forever (`tools_name_version`);
///   - at most one live (pending|active) row per `name` (`tools_one_live_name`, partial);
///   - `session_id` is non-null iff `scope='session'`;
///   - at most one unrevoked grant per tool (`capability_grants_one_live`, partial);
///   - `control_events` is append-only (BEFORE UPDATE/DELETE triggers).
let schema_v4_sql : String =
  #|CREATE TABLE IF NOT EXISTS tools (
  #|  id TEXT PRIMARY KEY,
  #|  name TEXT NOT NULL,
  #|  version TEXT NOT NULL,
  #|  description TEXT NOT NULL,
  #|  manifest_json TEXT NOT NULL,
  #|  manifest_sha256 TEXT NOT NULL,
  #|  wasm_sha256 TEXT NOT NULL,
  #|  entry TEXT NOT NULL,
  #|  requested_permissions TEXT NOT NULL,
  #|  status TEXT NOT NULL CHECK (status IN ('pending','active','rejected','revoked')),
  #|  scope TEXT NOT NULL CHECK (scope IN ('session','shared')),
  #|  session_id TEXT,
  #|  created_by TEXT NOT NULL,
  #|  created_at INTEGER NOT NULL,
  #|  activated_at INTEGER,
  #|  revoked_at INTEGER,
  #|  CHECK ((scope='session' AND session_id IS NOT NULL) OR (scope='shared' AND session_id IS NULL))
  #|);
  #|CREATE UNIQUE INDEX IF NOT EXISTS tools_name_version ON tools(name, version);
  #|CREATE UNIQUE INDEX IF NOT EXISTS tools_one_live_name ON tools(name) WHERE status IN ('pending','active');
  #|CREATE TABLE IF NOT EXISTS tool_builds (
  #|  id TEXT PRIMARY KEY,
  #|  tool_id TEXT NOT NULL REFERENCES tools(id),
  #|  session_id TEXT,
  #|  source_sha256 TEXT NOT NULL,
  #|  wasm_sha256 TEXT NOT NULL,
  #|  artifact_dir TEXT NOT NULL,
  #|  validation_json TEXT NOT NULL,
  #|  validation_status TEXT NOT NULL CHECK (validation_status IN ('valid','invalid')),
  #|  created_at INTEGER NOT NULL
  #|);
  #|CREATE TABLE IF NOT EXISTS capability_grants (
  #|  id TEXT PRIMARY KEY,
  #|  tool_id TEXT NOT NULL REFERENCES tools(id),
  #|  capabilities_json TEXT NOT NULL,
  #|  granted_by TEXT NOT NULL,
  #|  grant_kind TEXT NOT NULL CHECK (grant_kind IN ('auto','person')),
  #|  scope TEXT NOT NULL CHECK (scope IN ('session','shared')),
  #|  granted_at INTEGER NOT NULL,
  #|  revoked_at INTEGER
  #|);
  #|CREATE UNIQUE INDEX IF NOT EXISTS capability_grants_one_live ON capability_grants(tool_id) WHERE revoked_at IS NULL;
  #|CREATE TABLE IF NOT EXISTS control_events (
  #|  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  #|  ts INTEGER NOT NULL,
  #|  actor TEXT NOT NULL,
  #|  action TEXT NOT NULL,
  #|  tool_id TEXT,
  #|  session_id TEXT,
  #|  detail_json TEXT NOT NULL
  #|);
  #|CREATE TRIGGER IF NOT EXISTS control_events_no_update BEFORE UPDATE ON control_events
  #|BEGIN
  #|  SELECT RAISE(ABORT, 'control_events is append-only');
  #|END;
  #|CREATE TRIGGER IF NOT EXISTS control_events_no_delete BEFORE DELETE ON control_events
  #|BEGIN
  #|  SELECT RAISE(ABORT, 'control_events is append-only');
  #|END;

///|
/// Migration v4→v5 (ADR 0035, person-managed registries): add `providers`,
/// `provider_sessions`, `mcp_servers`, `mcp_server_sessions`, `skills`, `secrets` and
/// `toolhost`. Every table starts empty (there is no import from the removed operator
/// registry files) and existing tables, triggers and rows are untouched.
///
/// Invariants enforced by the schema:
///   - secret ids are primary keys; providers/MCP servers reference them through
///     `credential_ref` with `ON DELETE RESTRICT` so a referenced secret cannot vanish;
///   - at most one provider is the default (`providers_one_default`, partial unique index);
///   - per-session provider overrides and per-server allowlist rows are removed with their
///     provider/server (`ON DELETE CASCADE`); no allowlist row means every session;
///   - `mcp_server_sessions(server, session)` is unique, so an allowlist lists a session
///     at most once;
///   - `toolhost` is a singleton row (`id = 1`).
let schema_v5_sql : String =
  #|CREATE TABLE capability_grants_v5 (
  #|  id TEXT PRIMARY KEY,
  #|  tool_id TEXT NOT NULL REFERENCES tools(id),
  #|  capabilities_json TEXT NOT NULL,
  #|  granted_by TEXT NOT NULL,
  #|  grant_kind TEXT NOT NULL CHECK (grant_kind IN ('auto','person')),
  #|  scope TEXT NOT NULL CHECK (scope IN ('session','shared')),
  #|  granted_at INTEGER NOT NULL,
  #|  revoked_at INTEGER
  #|);
  #|INSERT INTO capability_grants_v5(id, tool_id, capabilities_json, granted_by, grant_kind, scope, granted_at, revoked_at)
  #|  SELECT id, tool_id, capabilities_json, granted_by,
  #|         CASE grant_kind WHEN 'operator' THEN 'person' ELSE grant_kind END,
  #|         scope, granted_at, revoked_at FROM capability_grants;
  #|DROP TABLE capability_grants;
  #|ALTER TABLE capability_grants_v5 RENAME TO capability_grants;
  #|CREATE UNIQUE INDEX IF NOT EXISTS capability_grants_one_live ON capability_grants(tool_id) WHERE revoked_at IS NULL;
  #|CREATE TABLE IF NOT EXISTS secrets (
  #|  id TEXT PRIMARY KEY,
  #|  kind TEXT NOT NULL,
  #|  label TEXT NOT NULL,
  #|  fingerprint TEXT NOT NULL,
  #|  created_at INTEGER NOT NULL,
  #|  updated_at INTEGER NOT NULL
  #|);
  #|CREATE TABLE IF NOT EXISTS providers (
  #|  name TEXT PRIMARY KEY,
  #|  base_url TEXT NOT NULL,
  #|  style TEXT NOT NULL,
  #|  api_tags_json TEXT NOT NULL,
  #|  anthropic_version TEXT,
  #|  credential_ref TEXT REFERENCES secrets(id) ON DELETE RESTRICT,
  #|  is_default INTEGER NOT NULL CHECK (is_default IN (0,1)),
  #|  enabled INTEGER NOT NULL CHECK (enabled IN (0,1)),
  #|  created_at INTEGER NOT NULL,
  #|  updated_at INTEGER NOT NULL
  #|);
  #|CREATE UNIQUE INDEX IF NOT EXISTS providers_one_default ON providers(is_default) WHERE is_default = 1;
  #|CREATE TABLE IF NOT EXISTS provider_sessions (
  #|  session TEXT PRIMARY KEY,
  #|  provider TEXT NOT NULL REFERENCES providers(name) ON DELETE CASCADE
  #|);
  #|CREATE TABLE IF NOT EXISTS mcp_servers (
  #|  name TEXT PRIMARY KEY,
  #|  url TEXT NOT NULL,
  #|  auth_header TEXT NOT NULL,
  #|  credential_ref TEXT REFERENCES secrets(id) ON DELETE RESTRICT,
  #|  tools_json TEXT NOT NULL,
  #|  artifact_json TEXT,
  #|  enabled INTEGER NOT NULL CHECK (enabled IN (0,1)),
  #|  created_at INTEGER NOT NULL,
  #|  updated_at INTEGER NOT NULL
  #|);
  #|CREATE TABLE IF NOT EXISTS mcp_server_sessions (
  #|  server TEXT NOT NULL REFERENCES mcp_servers(name) ON DELETE CASCADE,
  #|  session TEXT NOT NULL,
  #|  PRIMARY KEY (server, session)
  #|);
  #|CREATE INDEX IF NOT EXISTS mcp_server_sessions_session ON mcp_server_sessions(session);
  #|CREATE TABLE IF NOT EXISTS skills (
  #|  name TEXT PRIMARY KEY,
  #|  description TEXT NOT NULL,
  #|  source TEXT NOT NULL CHECK (source IN ('git')),
  #|  source_url TEXT NOT NULL,
  #|  source_ref TEXT,
  #|  "commit" TEXT NOT NULL,
  #|  manifest_sha256 TEXT NOT NULL,
  #|  enabled INTEGER NOT NULL CHECK (enabled IN (0,1)),
  #|  created_at INTEGER NOT NULL,
  #|  updated_at INTEGER NOT NULL
  #|);
  #|CREATE TABLE IF NOT EXISTS toolhost (
  #|  id INTEGER PRIMARY KEY CHECK (id = 1),
  #|  mode TEXT NOT NULL CHECK (mode IN ('managed','external')),
  #|  url TEXT NOT NULL,
  #|  image TEXT NOT NULL,
  #|  status TEXT NOT NULL,
  #|  detail TEXT NOT NULL,
  #|  updated_at INTEGER NOT NULL
  #|);

///|
/// Migration v5→v6 (audit target detail): add `console_audit.detail`, a JSON object string
/// identifying what a console audit row targeted (provider/MCP server/skill/secret/toolhost
/// name or id; never a secret value). `ALTER TABLE ... ADD COLUMN` preserves every existing
/// row, backfills the NOT NULL DEFAULT `''`, and leaves the append-only UPDATE/DELETE
/// triggers intact. No other table or row changes; the read API treats `''` as `{}`.
let schema_v6_sql : String =
  #|ALTER TABLE console_audit ADD COLUMN detail TEXT NOT NULL DEFAULT '';

///|
/// Migration v6→v7 (ADR 0037 Phase 4 transactional outbox): add the `outbox` table and its
/// `(status, id)` index. Existing tables, triggers and rows are untouched; the outbox starts
/// empty. A row records one derived-projection fact change (fact kind/id, action, target,
/// attempts, status, bounded last error and a small fixed JSON detail object; never a
/// secret, credential, value, argv or user content; `last_error` may name the failed
/// catalog/active/candidate path). Rows are written by the mutation's own
/// transaction in `registry.mbt`/`tools.mbt` and consumed by the explicit reconciler.
///
/// Invariants enforced by the schema:
///   - `status` is `pending`, `done` or `failed`;
///   - `id` is an AUTOINCREMENT sequence, so open rows come out oldest-first (id ASC) and
///     recent rows newest-first (id DESC);
///   - the `(status, id)` index serves both open-row scans and status-filtered lists.
let schema_v7_sql : String =
  #|CREATE TABLE IF NOT EXISTS outbox (
  #|  id INTEGER PRIMARY KEY AUTOINCREMENT,
  #|  created_at INTEGER NOT NULL,
  #|  fact_kind TEXT NOT NULL,
  #|  fact_id TEXT NOT NULL,
  #|  action TEXT NOT NULL,
  #|  target TEXT NOT NULL,
  #|  attempts INTEGER NOT NULL DEFAULT 0,
  #|  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','done','failed')),
  #|  last_error TEXT NOT NULL DEFAULT '',
  #|  detail_json TEXT NOT NULL DEFAULT '{}'
  #|);
  #|CREATE INDEX IF NOT EXISTS outbox_status_id ON outbox(status, id);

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
/// applied in order: v0 → v1 → v2 → v3 → v4 → v5 → v6 → v7. The final version is recorded
/// only together with the whole migration, so a crash or error leaves the previous version
/// and schema intact.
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
  if version < 4 {
    match exec_sql(handle, schema_v4_sql) {
      Err(error) => {
        let _ = exec_sql(handle, "ROLLBACK")
        return Err("could not migrate the schema from v3 to v4: " + error)
      }
      Ok(_) => ()
    }
  }
  if version < 5 {
    match exec_sql(handle, schema_v5_sql) {
      Err(error) => {
        let _ = exec_sql(handle, "ROLLBACK")
        return Err("could not migrate the schema from v4 to v5: " + error)
      }
      Ok(_) => ()
    }
  }
  if version < 6 {
    match exec_sql(handle, schema_v6_sql) {
      Err(error) => {
        let _ = exec_sql(handle, "ROLLBACK")
        return Err("could not migrate the schema from v5 to v6: " + error)
      }
      Ok(_) => ()
    }
  }
  if version < 7 {
    match exec_sql(handle, schema_v7_sql) {
      Err(error) => {
        let _ = exec_sql(handle, "ROLLBACK")
        return Err("could not migrate the schema from v6 to v7: " + error)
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
