///|
/// Host file facts (ADR 0031, ADR 0032): the per-session `file_sessions`, `sources` and
/// `artifacts` metadata rows in `<home>/console.db`, mapped to repository records.
///
/// The launcher owns source/artifact validation, sampling and the snapshot/seed bytes under
/// `<home>/files/`, `workspaces/` and `uploads/`; this module only opens the control DB and
/// runs the SQL adapter's transactional reads/writes. Raw SQL adapter errors are returned
/// unchanged (the launcher adds its context prefix), and no path, bytes or secret value is
/// interpreted here.

// --- records ----------------------------------------------------------------------------

///|
/// One attached source as the repository sees it. Upload rows have `path` under `sources/`,
/// `original_name` the normalized upload name and `None` git columns. A git source row has
/// `kind = "git"`, an empty `path`, zero `bytes`, an empty `sha256`, `original_name` the
/// repository URL, a non-empty `url`, an optional `ref` and a 40-lowercase-hex `commit`.
pub(all) struct SourceRecord {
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
/// One immutable deliverable as the repository sees it. `path` is workspace-relative
/// (`outputs/<rel>`, the pinned path or a model-declared path); `from` is `"outputs"`,
/// `"pinned"` or `"declared"`.
pub(all) struct ArtifactRecord {
  id : String
  session : String
  title : String
  path : String
  bytes : Int64
  sha256 : String
  from : String
  created_at : Int64
}

// --- row mapping ------------------------------------------------------------------------

///|
fn source_record_from_row(row : @db.SourceRow) -> SourceRecord {
  {
    id: row.id,
    session: row.session,
    kind: row.kind,
    title: row.title,
    path: row.path,
    bytes: row.bytes,
    sha256: row.sha256,
    original_name: row.original_name,
    created_at: row.created_at,
    url: row.url,
    ref: row.ref,
    commit: row.commit,
  }
}

///|
fn source_row_from_record(record : SourceRecord) -> @db.SourceRow {
  {
    id: record.id,
    session: record.session,
    kind: record.kind,
    title: record.title,
    path: record.path,
    bytes: record.bytes,
    sha256: record.sha256,
    original_name: record.original_name,
    created_at: record.created_at,
    url: record.url,
    ref: record.ref,
    commit: record.commit,
  }
}

///|
fn artifact_record_from_row(row : @db.ArtifactRow) -> ArtifactRecord {
  {
    id: row.id,
    session: row.session,
    title: row.title,
    path: row.path,
    bytes: row.bytes,
    sha256: row.sha256,
    from: row.from,
    created_at: row.created_at,
  }
}

///|
fn artifact_row_from_record(record : ArtifactRecord) -> @db.ArtifactRow {
  {
    id: record.id,
    session: record.session,
    title: record.title,
    path: record.path,
    bytes: record.bytes,
    sha256: record.sha256,
    from: record.from,
    created_at: record.created_at,
  }
}

// --- file facts mode --------------------------------------------------------------------

///|
/// The recorded file-facts mode (`"files"`, `"empty"` or `"repo"`) for a session, or `None`
/// when the session has no `file_sessions` row.
pub fn file_facts_mode(
  home : String,
  session : String,
) -> Result[String?, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  db.file_facts_mode(session)
}

// --- sources ----------------------------------------------------------------------------

///|
/// A session's sources in insertion order (`[]` when it has none).
pub fn list_sources(
  home : String,
  session : String,
) -> Result[Array[SourceRecord], String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let rows = match db.list_sources(session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let records : Array[SourceRecord] = []
  for row in rows {
    records.push(source_record_from_row(row))
  }
  Ok(records)
}

///|
/// Replace a session's file facts in one transaction: upsert `file_sessions(session, mode)`,
/// delete the session's old sources, then insert `rows` in order. `mode` is `"files"`,
/// `"empty"` or `"repo"`; the SQL adapter validates the rows before the transaction and
/// leaves the previous facts untouched on invalid input.
pub fn save_sources(
  home : String,
  session : String,
  mode : String,
  rows : Array[SourceRecord],
) -> Result[Unit, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let db_rows : Array[@db.SourceRow] = []
  for row in rows {
    db_rows.push(source_row_from_record(row))
  }
  db.save_sources(session, mode, db_rows)
}

///|
/// Remove a session's sources and its `file_sessions` row in one transaction (artifact and
/// human-file rows are untouched). Missing rows are not an error.
pub fn delete_sources(home : String, session : String) -> Result[Unit, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  db.delete_sources(session)
}

// --- artifacts --------------------------------------------------------------------------

///|
/// A session's artifacts ordered by `created_at`, then `id` (`[]` when it has none).
pub fn list_artifacts(
  home : String,
  session : String,
) -> Result[Array[ArtifactRecord], String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let rows = match db.list_artifacts(session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let records : Array[ArtifactRecord] = []
  for row in rows {
    records.push(artifact_record_from_row(row))
  }
  Ok(records)
}

///|
/// One artifact of a session by id, or `None`. An artifact of another session is not
/// returned.
pub fn get_artifact(
  home : String,
  session : String,
  artifact_id : String,
) -> Result[ArtifactRecord?, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  match db.get_artifact(session, artifact_id) {
    Ok(Some(row)) => Ok(Some(artifact_record_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// Replace a session's artifacts in one transaction: delete the session's old rows, then
/// insert `rows` in order. `file_sessions` and other sessions are untouched; the SQL
/// adapter validates the rows before the transaction.
pub fn save_artifacts(
  home : String,
  session : String,
  rows : Array[ArtifactRecord],
) -> Result[Unit, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let db_rows : Array[@db.ArtifactRow] = []
  for row in rows {
    db_rows.push(artifact_row_from_record(row))
  }
  db.save_artifacts(session, db_rows)
}
