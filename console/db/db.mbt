///|
/// The console's SQLite control-plane store (`<home>/console.db`, schema v7).
///
/// Phase 1 moved the structured control-plane evidence out of loose JSON/JSONL files:
/// launch records (including stop-marked copies), the console audit trail, and the host
/// file facts (`file_sessions`, `sources`, `artifacts` metadata). P1a (schema v2) added
/// `human_files` (files a person attaches to a running session's human channel) and widened
/// `artifacts.from` to admit `declared` (model-declared `outputs/artifacts.json` snapshots).
/// P1b (schema v3) adds the Git source columns (`sources.url/ref/commit`), the `repo`
/// file-session mode, and `projects` (persistent repository/instructions records). Schema v4
/// adds tool sedimentation; v5 adds the ADR 0035 person registries; v6 adds
/// `console_audit.detail`, the JSON object identifying what a registry action targeted;
/// v7 adds the ADR 0037 Phase 4 transactional `outbox` for derived host-owned projections
/// (MCP catalogs and tool active dirs).
/// Artifact snapshot bytes, repo seeds, session records, the gateway usage ledger,
/// config/keys and MCP files stay files. See ADR 0032 and the P1a/P1b contracts.
///
/// The DB file is created 0600, uses WAL (verified on every open; a filesystem that refuses
/// WAL is a hard error, never a silent fallback to rollback), `synchronous=FULL`,
/// `foreign_keys=ON`, `busy_timeout=5000` and `wal_autocheckpoint=1000`.
///
/// One connection is held by `ControlDb`. The MoonBit console's event loop is
/// single-threaded; calls are synchronous, so two calls cannot interleave inside one
/// transaction. The legacy importer opens its own write transaction with `BEGIN IMMEDIATE`
/// so concurrent first opens serialize.

///|
/// The control-plane database filename under the state root.
pub let control_db_file : String = "console.db"

///|
/// Join a path below a base, keeping a single separator.
fn join_path(base : String, child : String) -> String {
  if base.length() == 0 {
    return child
  }
  if base.has_suffix("/") || base.has_suffix("\\") {
    base + child
  } else {
    base + "/" + child
  }
}

///|
/// The database path for a state root: `<home>/console.db`.
pub fn control_db_path(home : String) -> String {
  join_path(home, control_db_file)
}

///|
/// The parent of a `/`-separated path ("." for a bare name, "/" at the root).
fn parent_dir(path : String) -> String {
  let chars = path.to_array()
  let mut end = chars.length()
  while end > 1 && chars[end - 1] == '/' {
    end -= 1
  }
  let mut index = end - 1
  while index >= 0 {
    if chars[index] == '/' {
      let mut cut = index
      while cut > 1 && chars[cut - 1] == '/' {
        cut -= 1
      }
      if cut == 0 {
        return "/"
      }
      return String::from_array(chars[0:cut])
    }
    index -= 1
  }
  "."
}

///|
fn current_kind(path : String) -> @fs.FileKind {
  @fs.kind(path, follow_symlink=false) catch {
    _ => @fs.Unknown
  }
}

///|
/// `mkdir -p` for the state root, with the same directory semantics as the rest of the
/// console (`@fs.create_dir`; an existing directory is fine, an existing non-directory is
/// an error).
fn ensure_dir_all(path : String) -> Result[Unit, String] {
  if path.length() == 0 {
    return Ok(())
  }
  match current_kind(path) {
    @fs.Directory => return Ok(())
    @fs.Unknown => ()
    _ => return Err("the path exists and is not a directory")
  }
  let parent = parent_dir(path)
  if parent.length() > 0 && parent != path {
    match ensure_dir_all(parent) {
      Err(error) => return Err(error)
      Ok(_) => ()
    }
  }
  match
    (try {
      @fs.create_dir(path)
      Ok(())
    } catch {
      @fs.IOError(message) => Err(message)
    }) {
    Ok(_) => Ok(())
    Err(message) =>
      match current_kind(path) {
        @fs.Directory => Ok(())
        _ => Err(message)
      }
  }
}

///|
/// An open handle to `<home>/console.db`. Close it with `close` when done; the one-shot
/// helpers in this file open and close for you.
pub(all) struct ControlDb {
  priv handle : @sqlite3.Connection
}

///|
fn open_raw(path : String) -> Result[@sqlite3.Connection, String] {
  match open_connection(path) {
    Ok(conn) => Ok(conn)
    Err(detail) => Err("could not open " + path + ": " + detail)
  }
}

///|
/// Open (creating if needed) the control-plane database at `<home>/console.db`: create
/// `<home>` recursively, verify WAL is actually active, migrate the schema to the current
/// version (v7; a fresh DB runs v1→v2→v3→v4→v5→v6→v7, and an older DB runs only the
/// remaining steps), and run the one-time legacy import. Any failure closes the handle and
/// returns a clear error.
pub fn open_control_db(home : String) -> Result[ControlDb, String] {
  match ensure_dir_all(home) {
    Err(error) => return Err("could not create " + home + ": " + error)
    Ok(_) => ()
  }
  let path = control_db_path(home)
  let handle = match open_raw(path) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let db : ControlDb = { handle, }
  match configure_connection(handle) {
    Err(error) => {
      db.close()
      return Err("could not open " + path + ": " + error)
    }
    Ok(_) => ()
  }
  match migrate_schema(handle) {
    Err(error) => {
      db.close()
      return Err("could not open " + path + ": " + error)
    }
    Ok(_) => ()
  }
  match import_legacy_state(handle, home, path) {
    Err(error) => {
      db.close()
      return Err(error)
    }
    Ok(_) => ()
  }
  Ok(db)
}

///|
/// Close the database handle. The handle must not be used afterwards.
pub fn ControlDb::close(self : ControlDb) -> Unit {
  close_connection(self.handle)
}

// --- shared row helpers ----------------------------------------------------------------

///|
fn parse_launch_fields(
  record_json : String,
) -> Result[(Int64, String, String?), String] {
  let parsed = @json.parse(record_json) catch {
    error => return Err("the launch record is not valid JSON: \{error}")
  }
  let map = match parsed {
    Object(fields) => fields
    _ => return Err("the launch record is not a JSON object")
  }
  let ts = match map.get("ts") {
    Some(Number(number, ..)) => number.to_int64()
    _ => return Err("the launch record is missing an integer \"ts\" field")
  }
  let session = match map.get("session") {
    Some(String(text)) => text
    _ => return Err("the launch record is missing a string \"session\" field")
  }
  let request_id = match map.get("request_id") {
    Some(String(text)) => Some(text)
    _ => None
  }
  Ok((ts, session, request_id))
}

///|
fn insert_launch_row(
  handle : @sqlite3.Connection,
  ts : Int64,
  session : String,
  request_id : String?,
  record_json : String,
) -> Result[Unit, String] {
  let request_bind : Bind = match request_id {
    Some(value) => Bind::Text(value)
    None => Bind::Null
  }
  run_write(
    handle,
    "INSERT INTO launches(ts, session, request_id, record_json) VALUES (?, ?, ?, ?)",
    [Bind::Int(ts), Bind::Text(session), request_bind, Bind::Text(record_json)],
  )
}

///|
fn insert_audit_row(
  handle : @sqlite3.Connection,
  ts : Int64,
  user : String,
  action : String,
  session : String,
  ok : Bool,
  detail : String,
) -> Result[Unit, String] {
  run_write(
    handle,
    "INSERT INTO console_audit(ts, user, action, session, ok, detail) VALUES (?, ?, ?, ?, ?, ?)",
    [
      Bind::Int(ts),
      Bind::Text(user),
      Bind::Text(action),
      Bind::Text(session),
      Bind::Int(if ok { 1L } else { 0L }),
      Bind::Text(detail),
    ],
  )
}

///|
fn insert_source_row(
  handle : @sqlite3.Connection,
  row : SourceRow,
) -> Result[Unit, String] {
  run_write(
    handle,
    "INSERT INTO sources(id, session, kind, title, path, bytes, sha256, original_name, created_at, url, ref, \"commit\") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
    [
      Bind::Text(row.id),
      Bind::Text(row.session),
      Bind::Text(row.kind),
      Bind::Text(row.title),
      Bind::Text(row.path),
      Bind::Int(row.bytes),
      Bind::Text(row.sha256),
      Bind::Text(row.original_name),
      Bind::Int(row.created_at),
      bind_opt(row.url),
      bind_opt(row.ref),
      bind_opt(row.commit),
    ],
  )
}

///|
/// True when `value` is exactly 40 lowercase hexadecimal characters (a resolved Git
/// commit id, as the launcher records it).
fn is_commit_sha(value : String) -> Bool {
  if value.length() != 40 {
    return false
  }
  for c in value {
    let digit = c >= '0' && c <= '9'
    let lower_hex = c >= 'a' && c <= 'f'
    if !(digit || lower_hex) {
      return false
    }
  }
  true
}

///|
/// Validate one source row against the session's mode. Returns an unprefixed message;
/// `save_sources` adds `could not save sources: `.
///
/// The one-mode-per-session contract (P1b):
///   - `files`: upload rows only — `url`/`ref`/`commit` NULL, `path` a relative path
///     under `sources/`;
///   - `empty`: no rows (checked by the caller);
///   - `repo`: exactly one git row — `kind="git"`, `path=""`, `bytes=0`, `sha256=""`,
///     `original_name=url`, non-empty `url`, optional non-empty `ref`, `commit` 40
///     lowercase hex — and no uploads.
fn validate_source_row(
  session : String,
  mode : String,
  row : SourceRow,
) -> Result[Unit, String] {
  if row.session != session {
    return Err(
      "source " +
      row.id +
      " belongs to session " +
      row.session +
      ", not " +
      session,
    )
  }
  if row.kind == "git" {
    if mode != "repo" {
      return Err(
        "mode \"" +
        mode +
        "\" accepts upload sources only; source " +
        row.id +
        " is a git repository",
      )
    }
    if row.path != "" {
      return Err(
        "git source " +
        row.id +
        " must have path \"\", got \"" +
        row.path +
        "\"",
      )
    }
    if row.bytes != 0L {
      return Err("git source " + row.id + " must have bytes 0")
    }
    if row.sha256 != "" {
      return Err("git source " + row.id + " must have sha256 \"\"")
    }
    let url = match row.url {
      Some(value) => value
      None => ""
    }
    if url.length() == 0 {
      return Err("git source " + row.id + " must have a non-empty url")
    }
    if row.original_name != url {
      return Err("git source " + row.id + " original_name must equal its url")
    }
    match row.ref {
      Some(value) =>
        if value.length() == 0 {
          return Err("git source " + row.id + " ref must be null or non-empty")
        }
      None => ()
    }
    let commit = match row.commit {
      Some(value) => value
      None => ""
    }
    if !is_commit_sha(commit) {
      return Err(
        "git source " + row.id + " commit must be 40 lowercase hex characters",
      )
    }
    Ok(())
  } else {
    if mode == "repo" {
      return Err(
        "mode \"repo\" requires exactly one git source row; source " +
        row.id +
        " has kind \"" +
        row.kind +
        "\"",
      )
    }
    if row.url is Some(_) || row.ref is Some(_) || row.commit is Some(_) {
      return Err("upload source " + row.id + " must not carry url/ref/commit")
    }
    if !is_valid_relative_path(row.path) || !row.path.has_prefix("sources/") {
      return Err(
        "upload source " +
        row.id +
        " path must be a relative path under \"sources/\"",
      )
    }
    Ok(())
  }
}

///|
fn insert_artifact_row(
  handle : @sqlite3.Connection,
  row : ArtifactRow,
) -> Result[Unit, String] {
  run_write(
    handle,
    "INSERT INTO artifacts(id, session, title, path, bytes, sha256, \"from\", created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
    [
      Bind::Text(row.id),
      Bind::Text(row.session),
      Bind::Text(row.title),
      Bind::Text(row.path),
      Bind::Int(row.bytes),
      Bind::Text(row.sha256),
      Bind::Text(row.from),
      Bind::Int(row.created_at),
    ],
  )
}

///|
fn insert_human_file_row(
  handle : @sqlite3.Connection,
  row : HumanFileRow,
) -> Result[Unit, String] {
  run_write(
    handle,
    "INSERT INTO human_files(id, session, name, bytes, sha256, created_at) VALUES (?, ?, ?, ?, ?, ?)",
    [
      Bind::Text(row.id),
      Bind::Text(row.session),
      Bind::Text(row.name),
      Bind::Int(row.bytes),
      Bind::Text(row.sha256),
      Bind::Int(row.created_at),
    ],
  )
}

// --- launches ---------------------------------------------------------------------------

///|
/// Append one launch record. `record_json` is the exact launch-record JSON line stored in
/// `record_json`; `ts`, `session` and `request_id` are extracted from it for indexes.
/// Fails when the record is not a JSON object with an integer `ts` and a string `session`.
pub fn ControlDb::append_launch(
  self : ControlDb,
  record_json : String,
) -> Result[Unit, String] {
  match parse_launch_fields(record_json) {
    Err(error) => Err("could not append the launch record: " + error)
    Ok((ts, session, request_id)) =>
      match
        insert_launch_row(self.handle, ts, session, request_id, record_json) {
        Err(error) => Err("could not append the launch record: " + error)
        Ok(_) => Ok(())
      }
  }
}

///|
/// The newest launch record for a session (`ORDER BY seq DESC LIMIT 1`), or `None`.
pub fn ControlDb::current_launch_json(
  self : ControlDb,
  session : String,
) -> Result[String?, String] {
  let rows = match
    query_text_column(
      self.handle,
      "SELECT record_json FROM launches WHERE session = ? ORDER BY seq DESC LIMIT 1",
      [Bind::Text(session)],
    ) {
    Ok(values) => values
    Err(error) => return Err("could not read the launch record: " + error)
  }
  if rows.length() == 0 {
    Ok(None)
  } else {
    Ok(Some(rows[0]))
  }
}

///|
/// The newest launch record for every session, in unspecified order.
pub fn ControlDb::current_launches_json(
  self : ControlDb,
) -> Result[Array[String], String] {
  match
    query_text_column(
      self.handle,
      "SELECT l.record_json FROM launches l JOIN (SELECT MAX(seq) AS newest FROM launches GROUP BY session) n ON l.seq = n.newest ORDER BY l.seq ASC",
      [],
    ) {
    Ok(values) => Ok(values)
    Err(error) => Err("could not read the launch records: " + error)
  }
}

///|
/// The newest launch record carrying a client request id. Stop-marked copies repeat the
/// original's `request_id`, so the newest row is the one a retry sees.
pub fn ControlDb::find_launch_json_by_request_id(
  self : ControlDb,
  request_id : String,
) -> Result[String?, String] {
  let rows = match
    query_text_column(
      self.handle,
      "SELECT record_json FROM launches WHERE request_id = ? ORDER BY seq DESC LIMIT 1",
      [Bind::Text(request_id)],
    ) {
    Ok(values) => values
    Err(error) => return Err("could not read the launch record: " + error)
  }
  if rows.length() == 0 {
    Ok(None)
  } else {
    Ok(Some(rows[0]))
  }
}

///|
/// Every launch record in append order (`seq ASC`): tests, harness and migration
/// diagnostics.
pub fn ControlDb::launch_log_json(
  self : ControlDb,
) -> Result[Array[String], String] {
  match
    query_text_column(
      self.handle,
      "SELECT record_json FROM launches ORDER BY seq ASC",
      [],
    ) {
    Ok(values) => Ok(values)
    Err(error) => Err("could not read the launch log: " + error)
  }
}

// --- console audit ----------------------------------------------------------------------

///|
/// One row of the console's own append-only audit trail. `detail` is the JSON object string
/// written for a registry action (schema v6), or `""` for legacy/other rows.
pub(all) struct AuditRow {
  seq : Int64
  ts : Int64
  user : String
  action : String
  session : String
  ok : Bool
  detail : String
}

///|
/// One newest-first page of `console_audit` rows: `events` in `seq DESC` order and
/// `has_more` true when at least one older row exists past the page.
pub(all) struct AuditPage {
  events : Array[AuditRow]
  has_more : Bool
}

///|
/// Append one audit row (`ts` Unix seconds; `ok` is stored as 1/0; `detail` is the optional
/// JSON object string identifying the target, default `""` for legacy/session rows).
pub fn ControlDb::append_audit(
  self : ControlDb,
  ts : Int64,
  user : String,
  action : String,
  session : String,
  ok : Bool,
  detail~ : String = "",
) -> Result[Unit, String] {
  match insert_audit_row(self.handle, ts, user, action, session, ok, detail) {
    Err(error) => Err("could not append the audit record: " + error)
    Ok(_) => Ok(())
  }
}

///|
/// Build an `AuditRow` from the seven selected `console_audit` columns.
fn audit_row_from_stmt(stmt : Stmt) -> AuditRow {
  {
    seq: column_int64(stmt, 0),
    ts: column_int64(stmt, 1),
    user: column_text(stmt, 2),
    action: column_text(stmt, 3),
    session: column_text(stmt, 4),
    ok: column_int64(stmt, 5) != 0,
    detail: column_text(stmt, 6),
  }
}

///|
/// Every audit row in append order (`seq ASC`).
pub fn ControlDb::list_audit(
  self : ControlDb,
) -> Result[Array[AuditRow], String] {
  let stmt = match
    prepare_stmt(
      self.handle,
      "SELECT seq, ts, user, action, session, ok, detail FROM console_audit ORDER BY seq ASC",
    ) {
    Ok(value) => value
    Err(error) => return Err("could not read the audit records: " + error)
  }
  defer finalize_stmt(stmt)
  let rows : Array[AuditRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => rows.push(audit_row_from_stmt(stmt))
      Ok(false) => break
      Err(error) => return Err("could not read the audit records: " + error)
    }
  }
  Ok(rows)
}

///|
/// One newest-first page of audit rows (`seq DESC`): at most `limit` rows, and when `before`
/// is `Some(seq)` only rows with `seq < before` (exclusive cursor). The query fetches
/// `limit + 1` rows so `has_more` is exact rather than inferred from a full page. `limit`
/// must be positive; the server validates/clamps the HTTP `limit` query parameter first.
pub fn ControlDb::list_audit_events(
  self : ControlDb,
  limit : Int32,
  before : Int64?,
) -> Result[AuditPage, String] {
  if limit <= 0 {
    return Err("could not read the audit records: limit must be positive")
  }
  let fetch = (limit + 1).to_int64()
  let stmt = match
    prepare_stmt(
      self.handle,
      match before {
        Some(_) =>
          "SELECT seq, ts, user, action, session, ok, detail FROM console_audit WHERE seq < ? ORDER BY seq DESC LIMIT ?"
        None =>
          "SELECT seq, ts, user, action, session, ok, detail FROM console_audit ORDER BY seq DESC LIMIT ?"
      },
    ) {
    Ok(value) => value
    Err(error) => return Err("could not read the audit records: " + error)
  }
  defer finalize_stmt(stmt)
  let binds : Array[Bind] = match before {
    Some(seq) => [Bind::Int(seq), Bind::Int(fetch)]
    None => [Bind::Int(fetch)]
  }
  match bind_stmt(stmt, binds) {
    Err(error) => return Err("could not read the audit records: " + error)
    Ok(_) => ()
  }
  let rows : Array[AuditRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => rows.push(audit_row_from_stmt(stmt))
      Ok(false) => break
      Err(error) => return Err("could not read the audit records: " + error)
    }
  }
  let has_more = rows.length() > limit
  let events : Array[AuditRow] = []
  let keep = if has_more { limit } else { rows.length() }
  for index in 0..<keep {
    events.push(rows[index])
  }
  Ok({ events, has_more, })
}

// --- host file facts: file_sessions, sources, artifacts --------------------------------

///|
/// One attached source as a `sources` row. Upload rows have `path` under `sources/`,
/// `original_name` the normalized upload name, and NULL `url`/`ref`/`commit`. A git source
/// row (schema v3) has `kind = "git"`, `path = ""`, `bytes = 0`, `sha256 = ""`,
/// `original_name = url`, a non-empty `url`, an optional `ref`, and `commit` = the resolved
/// 40-lowercase-hex commit.
pub(all) struct SourceRow {
  id : String
  session : String
  kind : String
  title : String
  path : String
  bytes : Int64
  sha256 : String
  original_name : String
  created_at : Int64
  url : String?
  ref : String?
  commit : String?
}

///|
/// One immutable deliverable as an `artifacts` row. `path` is workspace-relative
/// (`outputs/<rel>`, the pinned path, or a model-declared path); `from` is `"outputs"`,
/// `"pinned"` or `"declared"` (schema v2; legacy rows carry only the first two).
pub(all) struct ArtifactRow {
  id : String
  session : String
  title : String
  path : String
  bytes : Int64
  sha256 : String
  from : String
  created_at : Int64
}

///|
/// The recorded file-facts mode (`"files"`, `"empty"` or `"repo"`) for a session, or `None`
/// when the session has no `file_sessions` row.
pub fn ControlDb::file_facts_mode(
  self : ControlDb,
  session : String,
) -> Result[String?, String] {
  let rows = match
    query_text_column(
      self.handle,
      "SELECT mode FROM file_sessions WHERE session = ?",
      [Bind::Text(session)],
    ) {
    Ok(values) => values
    Err(error) => return Err("could not read file facts: " + error)
  }
  if rows.length() == 0 {
    Ok(None)
  } else {
    Ok(Some(rows[0]))
  }
}

///|
/// A session's sources in insertion order (`rowid ASC`), including the nullable
/// `url`/`ref`/`commit` git columns (`None` for upload and legacy rows).
pub fn ControlDb::list_sources(
  self : ControlDb,
  session : String,
) -> Result[Array[SourceRow], String] {
  let stmt = match
    prepare_stmt(
      self.handle,
      "SELECT id, session, kind, title, path, bytes, sha256, original_name, created_at, url, ref, \"commit\" FROM sources WHERE session = ? ORDER BY rowid ASC",
    ) {
    Ok(value) => value
    Err(error) => return Err("could not read sources: " + error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, [Bind::Text(session)]) {
    Err(error) => return Err("could not read sources: " + error)
    Ok(_) => ()
  }
  let rows : Array[SourceRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => {
        let row : SourceRow = {
          id: column_text(stmt, 0),
          session: column_text(stmt, 1),
          kind: column_text(stmt, 2),
          title: column_text(stmt, 3),
          path: column_text(stmt, 4),
          bytes: column_int64(stmt, 5),
          sha256: column_text(stmt, 6),
          original_name: column_text(stmt, 7),
          created_at: column_int64(stmt, 8),
          url: column_text_opt(stmt, 9),
          ref: column_text_opt(stmt, 10),
          commit: column_text_opt(stmt, 11),
        }
        rows.push(row)
      }
      Ok(false) => break
      Err(error) => return Err("could not read sources: " + error)
    }
  }
  Ok(rows)
}

///|
/// Replace a session's file facts in one transaction: upsert `file_sessions(session, mode)`,
/// delete the session's old sources, then insert `rows` in order. Validation runs before
/// the transaction: `files` accepts upload rows only, `empty` takes no rows, `repo` takes
/// exactly one consistent git row (see `validate_source_row`). Invalid input leaves the
/// previous rows/mode untouched.
pub fn ControlDb::save_sources(
  self : ControlDb,
  session : String,
  mode : String,
  rows : Array[SourceRow],
) -> Result[Unit, String] {
  if mode != "files" && mode != "empty" && mode != "repo" {
    return Err(
      "could not save sources: mode must be \"files\", \"empty\" or \"repo\", got \"" +
      mode +
      "\"",
    )
  }
  if mode == "empty" && rows.length() > 0 {
    return Err(
      "could not save sources: mode \"empty\" takes no source rows, got " +
      rows.length().to_string(),
    )
  }
  if mode == "repo" && rows.length() != 1 {
    return Err(
      "could not save sources: mode \"repo\" requires exactly one git source row, got " +
      rows.length().to_string(),
    )
  }
  for row in rows {
    match validate_source_row(session, mode, row) {
      Err(error) => return Err("could not save sources: " + error)
      Ok(_) => ()
    }
  }
  in_transaction(self.handle, "could not save sources: ", () => {
    match
      run_write(
        self.handle,
        "INSERT OR REPLACE INTO file_sessions(session, mode) VALUES (?, ?)",
        [Bind::Text(session), Bind::Text(mode)],
      ) {
      Err(error) => return Err("could not save sources: " + error)
      Ok(_) => ()
    }
    match
      run_write(self.handle, "DELETE FROM sources WHERE session = ?", [
        Bind::Text(session),
      ]) {
      Err(error) => return Err("could not save sources: " + error)
      Ok(_) => ()
    }
    for row in rows {
      match insert_source_row(self.handle, row) {
        Err(error) => return Err("could not save sources: " + error)
        Ok(_) => ()
      }
    }
    Ok(())
  })
}

///|
/// Remove a session's file facts after a failed create: delete its sources and its
/// `file_sessions` row in one transaction. Artifacts are untouched.
pub fn ControlDb::delete_sources(
  self : ControlDb,
  session : String,
) -> Result[Unit, String] {
  in_transaction(self.handle, "could not delete sources: ", () => {
    match
      run_write(self.handle, "DELETE FROM sources WHERE session = ?", [
        Bind::Text(session),
      ]) {
      Err(error) => return Err("could not delete sources: " + error)
      Ok(_) => ()
    }
    match
      run_write(self.handle, "DELETE FROM file_sessions WHERE session = ?", [
        Bind::Text(session),
      ]) {
      Err(error) => return Err("could not delete sources: " + error)
      Ok(_) => ()
    }
    Ok(())
  })
}

///|
/// A session's artifacts ordered by `created_at ASC, id ASC` (matching the launcher's
/// `artifact_compare`: byte order on `id` for equal timestamps).
pub fn ControlDb::list_artifacts(
  self : ControlDb,
  session : String,
) -> Result[Array[ArtifactRow], String] {
  let stmt = match
    prepare_stmt(
      self.handle,
      "SELECT id, session, title, path, bytes, sha256, \"from\", created_at FROM artifacts WHERE session = ? ORDER BY created_at ASC, id ASC",
    ) {
    Ok(value) => value
    Err(error) => return Err("could not read artifacts: " + error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, [Bind::Text(session)]) {
    Err(error) => return Err("could not read artifacts: " + error)
    Ok(_) => ()
  }
  let rows : Array[ArtifactRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => {
        let row : ArtifactRow = {
          id: column_text(stmt, 0),
          session: column_text(stmt, 1),
          title: column_text(stmt, 2),
          path: column_text(stmt, 3),
          bytes: column_int64(stmt, 4),
          sha256: column_text(stmt, 5),
          from: column_text(stmt, 6),
          created_at: column_int64(stmt, 7),
        }
        rows.push(row)
      }
      Ok(false) => break
      Err(error) => return Err("could not read artifacts: " + error)
    }
  }
  Ok(rows)
}

///|
/// Replace a session's artifacts in one transaction: delete the session's old artifacts,
/// then insert `rows` in order. `file_sessions` and other sessions are untouched.
pub fn ControlDb::save_artifacts(
  self : ControlDb,
  session : String,
  rows : Array[ArtifactRow],
) -> Result[Unit, String] {
  for row in rows {
    if row.session != session {
      return Err(
        "could not save artifacts: artifact " +
        row.id +
        " belongs to session " +
        row.session +
        ", not " +
        session,
      )
    }
    if row.from != "outputs" && row.from != "pinned" && row.from != "declared" {
      return Err(
        "could not save artifacts: artifact " +
        row.id +
        " has an unknown from value \"" +
        row.from +
        "\"",
      )
    }
  }
  in_transaction(self.handle, "could not save artifacts: ", () => {
    match
      run_write(self.handle, "DELETE FROM artifacts WHERE session = ?", [
        Bind::Text(session),
      ]) {
      Err(error) => return Err("could not save artifacts: " + error)
      Ok(_) => ()
    }
    for row in rows {
      match insert_artifact_row(self.handle, row) {
        Err(error) => return Err("could not save artifacts: " + error)
        Ok(_) => ()
      }
    }
    Ok(())
  })
}

///|
/// One artifact of a session by id, or `None`. An artifact of another session is not
/// returned.
pub fn ControlDb::get_artifact(
  self : ControlDb,
  session : String,
  artifact_id : String,
) -> Result[ArtifactRow?, String] {
  let stmt = match
    prepare_stmt(
      self.handle,
      "SELECT id, session, title, path, bytes, sha256, \"from\", created_at FROM artifacts WHERE session = ? AND id = ? LIMIT 1",
    ) {
    Ok(value) => value
    Err(error) => return Err("could not read artifact: " + error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, [Bind::Text(session), Bind::Text(artifact_id)]) {
    Err(error) => return Err("could not read artifact: " + error)
    Ok(_) => ()
  }
  match step_stmt(stmt) {
    Err(error) => Err("could not read artifact: " + error)
    Ok(false) => Ok(None)
    Ok(true) => {
      let row : ArtifactRow = {
        id: column_text(stmt, 0),
        session: column_text(stmt, 1),
        title: column_text(stmt, 2),
        path: column_text(stmt, 3),
        bytes: column_int64(stmt, 4),
        sha256: column_text(stmt, 5),
        from: column_text(stmt, 6),
        created_at: column_int64(stmt, 7),
      }
      Ok(Some(row))
    }
  }
}

// --- human files (P1a) -----------------------------------------------------------------

///|
/// One file a person attached to a running session's human channel. `name` is the
/// normalized relative name under `<home>/human/<session>/files/` (the agent reads it at
/// `/human/files/<name>`); the blob itself stays a file on the human channel, not in SQLite.
pub(all) struct HumanFileRow {
  id : String
  session : String
  name : String
  bytes : Int64
  sha256 : String
  created_at : Int64
}

///|
/// A session's human files in insertion order (`rowid ASC`).
pub fn ControlDb::list_human_files(
  self : ControlDb,
  session : String,
) -> Result[Array[HumanFileRow], String] {
  let stmt = match
    prepare_stmt(
      self.handle,
      "SELECT id, session, name, bytes, sha256, created_at FROM human_files WHERE session = ? ORDER BY rowid ASC",
    ) {
    Ok(value) => value
    Err(error) => return Err("could not read human files: " + error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, [Bind::Text(session)]) {
    Err(error) => return Err("could not read human files: " + error)
    Ok(_) => ()
  }
  let rows : Array[HumanFileRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => {
        let row : HumanFileRow = {
          id: column_text(stmt, 0),
          session: column_text(stmt, 1),
          name: column_text(stmt, 2),
          bytes: column_int64(stmt, 3),
          sha256: column_text(stmt, 4),
          created_at: column_int64(stmt, 5),
        }
        rows.push(row)
      }
      Ok(false) => break
      Err(error) => return Err("could not read human files: " + error)
    }
  }
  Ok(rows)
}

///|
/// One human file of a session by id, or `None`. A file of another session is not returned.
pub fn ControlDb::get_human_file(
  self : ControlDb,
  session : String,
  id : String,
) -> Result[HumanFileRow?, String] {
  let stmt = match
    prepare_stmt(
      self.handle,
      "SELECT id, session, name, bytes, sha256, created_at FROM human_files WHERE session = ? AND id = ? LIMIT 1",
    ) {
    Ok(value) => value
    Err(error) => return Err("could not read human file: " + error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, [Bind::Text(session), Bind::Text(id)]) {
    Err(error) => return Err("could not read human file: " + error)
    Ok(_) => ()
  }
  match step_stmt(stmt) {
    Err(error) => Err("could not read human file: " + error)
    Ok(false) => Ok(None)
    Ok(true) => {
      let row : HumanFileRow = {
        id: column_text(stmt, 0),
        session: column_text(stmt, 1),
        name: column_text(stmt, 2),
        bytes: column_int64(stmt, 3),
        sha256: column_text(stmt, 4),
        created_at: column_int64(stmt, 5),
      }
      Ok(Some(row))
    }
  }
}

///|
/// Insert one human file row. Not a transaction on its own: a duplicate `id` or a duplicate
/// `(session, name)` is rejected by the table's constraints and returned as an error; the
/// caller maps that to its conflict response.
pub fn ControlDb::insert_human_file(
  self : ControlDb,
  row : HumanFileRow,
) -> Result[Unit, String] {
  match insert_human_file_row(self.handle, row) {
    Err(error) => Err("could not insert the human file: " + error)
    Ok(_) => Ok(())
  }
}

// --- projects (P1b) --------------------------------------------------------------------

///|
/// A persistent Project record: a repository URL/ref plus operator instructions kept for
/// reuse by new sessions. `id` is `prj_<24hex>` by convention (the server validates it;
/// the DB keeps the id generic). `project_id` is carried in the launch record, not as a
/// foreign key here. `ref` is optional (`None` = the repository's default branch).
pub(all) struct ProjectRow {
  id : String
  name : String
  repo_url : String
  ref : String?
  instructions : String
  created_at : Int64
  updated_at : Int64
}

///|
/// Build a project row from the current statement's seven columns.
fn project_from_stmt(stmt : Stmt) -> ProjectRow {
  {
    id: column_text(stmt, 0),
    name: column_text(stmt, 1),
    repo_url: column_text(stmt, 2),
    ref: column_text_opt(stmt, 3),
    instructions: column_text(stmt, 4),
    created_at: column_int64(stmt, 5),
    updated_at: column_int64(stmt, 6),
  }
}

///|
/// All projects, newest first: `created_at DESC, id ASC`.
pub fn ControlDb::list_projects(
  self : ControlDb,
) -> Result[Array[ProjectRow], String] {
  let stmt = match
    prepare_stmt(
      self.handle,
      "SELECT id, name, repo_url, ref, instructions, created_at, updated_at FROM projects ORDER BY created_at DESC, id ASC",
    ) {
    Ok(value) => value
    Err(error) => return Err("could not read projects: " + error)
  }
  defer finalize_stmt(stmt)
  let rows : Array[ProjectRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => rows.push(project_from_stmt(stmt))
      Ok(false) => break
      Err(error) => return Err("could not read projects: " + error)
    }
  }
  Ok(rows)
}

///|
/// One project by id, or `None`.
pub fn ControlDb::get_project(
  self : ControlDb,
  id : String,
) -> Result[ProjectRow?, String] {
  let stmt = match
    prepare_stmt(
      self.handle,
      "SELECT id, name, repo_url, ref, instructions, created_at, updated_at FROM projects WHERE id = ? LIMIT 1",
    ) {
    Ok(value) => value
    Err(error) => return Err("could not read project: " + error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, [Bind::Text(id)]) {
    Err(error) => return Err("could not read project: " + error)
    Ok(_) => ()
  }
  match step_stmt(stmt) {
    Err(error) => Err("could not read project: " + error)
    Ok(false) => Ok(None)
    Ok(true) => Ok(Some(project_from_stmt(stmt)))
  }
}

///|
/// Insert a project. A duplicate `id` is rejected by the primary key and returned as an
/// error; string validation (non-empty name/repo_url, ref/instructions rules) belongs to
/// the API layer.
pub fn ControlDb::insert_project(
  self : ControlDb,
  row : ProjectRow,
) -> Result[Unit, String] {
  match
    run_write(
      self.handle,
      "INSERT INTO projects(id, name, repo_url, ref, instructions, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
      [
        Bind::Text(row.id),
        Bind::Text(row.name),
        Bind::Text(row.repo_url),
        bind_opt(row.ref),
        Bind::Text(row.instructions),
        Bind::Int(row.created_at),
        Bind::Int(row.updated_at),
      ],
    ) {
    Err(error) => Err("could not insert the project: " + error)
    Ok(_) => Ok(())
  }
}

///|
/// Replace a project's mutable fields (`name`, `repo_url`, `ref`, `instructions`,
/// `updated_at`) and return the row as stored. `created_at` is preserved from the original
/// row. A missing project is an error (`does not exist`), never an insert.
pub fn ControlDb::update_project(
  self : ControlDb,
  row : ProjectRow,
) -> Result[ProjectRow, String] {
  match
    run_write(
      self.handle,
      "UPDATE projects SET name = ?, repo_url = ?, ref = ?, instructions = ?, updated_at = ? WHERE id = ?",
      [
        Bind::Text(row.name),
        Bind::Text(row.repo_url),
        bind_opt(row.ref),
        Bind::Text(row.instructions),
        Bind::Int(row.updated_at),
        Bind::Text(row.id),
      ],
    ) {
    Err(error) => Err("could not update the project: " + error)
    Ok(_) =>
      match self.get_project(row.id) {
        Ok(Some(updated)) => Ok(updated)
        Ok(None) =>
          Err(
            "could not update the project: project \"" +
            row.id +
            "\" does not exist",
          )
        Err(error) => Err("could not update the project: " + error)
      }
  }
}

///|
/// Delete a project by id. Returns `true` when a row was removed and `false` when the id
/// was already missing (not an error). Sessions, seeds and `project_id` launch records are
/// untouched.
pub fn ControlDb::delete_project(
  self : ControlDb,
  id : String,
) -> Result[Bool, String] {
  match
    run_write(self.handle, "DELETE FROM projects WHERE id = ?", [Bind::Text(id)]) {
    Err(error) => Err("could not delete the project: " + error)
    Ok(_) =>
      match query_int_column(self.handle, "SELECT changes()", []) {
        Ok(values) => Ok(values.length() > 0 && values[0] > 0L)
        Err(error) => Err("could not delete the project: " + error)
      }
  }
}

// --- convenience one-shot helpers (open + close) ----------------------------------------

///|
/// Append one launch record to `<home>/console.db` and close it again.
pub fn append_launch(
  home : String,
  record_json : String,
) -> Result[Unit, String] {
  let db = match open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err("could not append the launch record: " + error)
  }
  let result = db.append_launch(record_json)
  db.close()
  result
}

///|
/// Read a session's newest launch record from `<home>/console.db` and close it again.
pub fn current_launch_json(
  home : String,
  session : String,
) -> Result[String?, String] {
  let db = match open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err("could not read the launch record: " + error)
  }
  let result = db.current_launch_json(session)
  db.close()
  result
}

///|
/// Read every session's newest launch record from `<home>/console.db` and close it again.
pub fn current_launches_json(home : String) -> Result[Array[String], String] {
  let db = match open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err("could not read the launch records: " + error)
  }
  let result = db.current_launches_json()
  db.close()
  result
}

///|
/// Find the newest launch record with a request id in `<home>/console.db` and close it
/// again.
pub fn find_launch_json_by_request_id(
  home : String,
  request_id : String,
) -> Result[String?, String] {
  let db = match open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err("could not read the launch record: " + error)
  }
  let result = db.find_launch_json_by_request_id(request_id)
  db.close()
  result
}

///|
/// Append one audit row to `<home>/console.db` and close it again.
pub fn append_audit(
  home : String,
  ts : Int64,
  user : String,
  action : String,
  session : String,
  ok : Bool,
  detail~ : String = "",
) -> Result[Unit, String] {
  let db = match open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err("could not append the audit record: " + error)
  }
  let result = db.append_audit(ts, user, action, session, ok, detail~)
  db.close()
  result
}

///|
/// One newest-first page of audit rows from `<home>/console.db` and close it again.
pub fn list_audit_events(
  home : String,
  limit : Int32,
  before : Int64?,
) -> Result[AuditPage, String] {
  let db = match open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err("could not read the audit records: " + error)
  }
  let result = db.list_audit_events(limit, before)
  db.close()
  result
}
