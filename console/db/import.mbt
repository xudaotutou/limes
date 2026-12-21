///|
/// One-time import of the pre-SQLite control-plane files into `console.db`.
///
/// The legacy set is exactly:
///   - `<home>/launches.jsonl`
///   - `<home>/console-audit.jsonl`
///   - `<home>/files/<session>/sources.json`
///   - `<home>/files/<session>/artifacts.json`
///
/// `open_control_db` runs this inside `BEGIN IMMEDIATE` before returning, guarded by
/// `meta['legacy_imported']`. The guard is re-read after the write lock is held, so two
/// processes racing on a fresh home serialize and only one imports. Malformed lines and
/// entries are skipped (torn appends must not hide earlier evidence); I/O and database
/// failures abort the transaction, leave the flag unset and return the error, so the next
/// open retries. Only after a successful commit are consumed files renamed to
/// `<name>.imported`; a failed rename is a warning, never an import failure.
///
/// This is the only writer of legacy files: it renames them, it never edits or deletes
/// them. Snapshot blobs (`files/<session>/artifacts/<id>/...`) are left untouched.
///
/// The importer is deliberately frozen at the v1 readers' rules: it accepts only
/// `from` values `outputs` and `pinned`, even though schema v2 allows `declared` for rows
/// written by the new launcher. A legacy `artifacts.json` entry with `from: "declared"` is
/// malformed as legacy input and is skipped like any other bad entry. Legacy
/// `sources.json` documents are uploads only; imported rows get NULL `url`/`ref`/`commit`
/// (schema v3) and `file_sessions.mode` stays `files`/`empty` (never `repo`).

///|
let legacy_launches_file : String = "launches.jsonl"

///|
let legacy_audit_file : String = "console-audit.jsonl"

///|
let legacy_files_dir : String = "files"

///|
let legacy_sources_file : String = "sources.json"

///|
let legacy_artifacts_file : String = "artifacts.json"

///|
let imported_suffix : String = ".imported"

///|
fn legacy_imported_prefix(db_path : String) -> String {
  "could not import legacy state into " + db_path + ": "
}

///|
/// Read a legacy file. `Ok(None)` when it does not exist; an existing but unreadable path
/// (a directory, a permission error) is an import failure, not "missing".
fn read_legacy_file(path : String) -> Result[String?, String] {
  if !@fs.path_exists(path) {
    return Ok(None)
  }
  match
    (Ok(@fs.read_file_to_string(path)) catch {
      @fs.IOError(message) => Err(message)
    }) {
    Ok(text) => Ok(Some(text))
    Err(message) => Err("could not read legacy file " + path + ": " + message)
  }
}

///|
fn rename_legacy_file(from : String, to : String) -> Result[Unit, String] {
  let error = raw_rename_ffi(@utf8.encode(from), @utf8.encode(to))
  if error.length() == 0 {
    Ok(())
  } else {
    Err(@utf8.decode_lossy(error))
  }
}

///|
/// The `meta['legacy_imported']` guard.
fn read_legacy_imported(handle : Int64) -> Result[Bool, String] {
  let values = match
    query_text_column(handle, "SELECT value FROM meta WHERE key = ?", [
      Bind::Text("legacy_imported"),
    ]) {
    Ok(values) => values
    Err(error) => return Err(error)
  }
  Ok(values.length() > 0 && values[0] == "1")
}

///|
/// Split a JSONL file into non-empty lines, stripping CR like Rust's `lines()` (a torn
/// final line without a newline is still a line and will fail to parse as JSON and be
/// skipped).
fn legacy_lines(text : String) -> Array[String] {
  let lines : Array[String] = []
  for part in text.split("\n") {
    let line = part.to_owned()
    let line = match line.strip_suffix("\r") {
      Some(value) => value.to_owned()
      None => line
    }
    if line.length() > 0 {
      lines.push(line)
    }
  }
  lines
}

///|
fn json_string_field(map : Map[String, Json], key : String) -> String? {
  match map.get(key) {
    Some(String(text)) => Some(text)
    _ => None
  }
}

///|
fn json_int_field(map : Map[String, Json], key : String) -> Int64? {
  match map.get(key) {
    Some(Number(number, ..)) => Some(number.to_int64())
    _ => None
  }
}

///|
fn json_bool_field(map : Map[String, Json], key : String) -> Bool? {
  match map.get(key) {
    Some(True) => Some(true)
    Some(False) => Some(false)
    _ => None
  }
}

///|
fn parse_json_object(text : String) -> Map[String, Json]? {
  let parsed = @json.parse(text) catch { _ => return None }
  match parsed {
    Object(fields) => Some(fields)
    _ => None
  }
}

// --- naming / path validation (mirrors the launcher's rules, kept local to avoid a
// package cycle: `console/launcher` imports `console/db`, never the other way) ---------

///|
fn bytes_len(text : String) -> Int32 {
  @utf8.encode(text).length()
}

///|
/// A legacy session directory name must be one plain component a session id could have
/// been: non-empty, at most 128 bytes, not hidden, no separator, no "..", no control
/// characters, not blank. A "plain name check" is deliberately not a full session-id
/// parse: launches are imported without session-id validation because readers filter.
fn is_plain_session_name(name : String) -> Bool {
  if name.length() == 0 || bytes_len(name) > 128 {
    return false
  }
  if name.has_prefix(".") ||
    name.contains("/") ||
    name.contains("\\") ||
    name.contains("..") {
    return false
  }
  let mut has_text = false
  for c in name {
    if c.is_control() {
      return false
    }
    if !c.is_whitespace() {
      has_text = true
    }
  }
  has_text
}

///|
/// A relative path that cannot escape its root: non-empty, `/`-separated, no leading or
/// trailing `/`, no empty segment, no `.`/`..`, no `\`, no `:`, no control character,
/// each segment at most 255 bytes, at most 16 segments, at most 1024 bytes.
fn is_valid_relative_path(raw : String) -> Bool {
  if raw.length() == 0 {
    return false
  }
  if raw.has_prefix("/") || raw.has_suffix("/") {
    return false
  }
  if raw.contains("\\") || raw.contains(":") || raw.contains("//") {
    return false
  }
  for c in raw {
    if c.is_control() {
      return false
    }
  }
  if bytes_len(raw) > 1024 {
    return false
  }
  let segments = raw.split("/").to_array()
  if segments.length() > 16 {
    return false
  }
  for segment in segments {
    if segment == "." || segment == ".." {
      return false
    }
    if bytes_len(segment.to_owned()) > 255 {
      return false
    }
  }
  true
}

///|
/// A source/artifact id: `prefix` followed by exactly 24 lowercase hex characters.
fn is_valid_prefixed_id(id : String, prefix : String) -> Bool {
  if !id.has_prefix(prefix) {
    return false
  }
  let rest = id[prefix.length():].to_owned()
  if rest.length() != 24 {
    return false
  }
  for c in rest {
    let digit = c >= '0' && c <= '9'
    let lowercase_hex = c >= 'a' && c <= 'f'
    if !(digit || lowercase_hex) {
      return false
    }
  }
  true
}

// --- launches ---------------------------------------------------------------------------

///|
fn import_launches_text(handle : Int64, text : String) -> Result[Unit, String] {
  for line in legacy_lines(text) {
    match parse_launch_fields(line) {
      Err(_) => () // torn or invalid line: skip, like the old reader
      Ok((ts, session, request_id)) =>
        match insert_launch_row(handle, ts, session, request_id, line) {
          Err(error) => return Err("could not import a launch record: " + error)
          Ok(_) => ()
        }
    }
  }
  Ok(())
}

// --- console audit ----------------------------------------------------------------------

///|
fn parse_legacy_audit_line(
  line : String,
) -> (Int64, String, String, String, Bool)? {
  let map = match parse_json_object(line) {
    Some(value) => value
    None => return None
  }
  let ts = match json_int_field(map, "ts") {
    Some(value) => value
    None => return None
  }
  let user = match json_string_field(map, "user") {
    Some(value) => value
    None => return None
  }
  let action = match json_string_field(map, "action") {
    Some(value) => value
    None => return None
  }
  let session = match json_string_field(map, "session") {
    Some(value) => value
    None => return None
  }
  let ok = match json_bool_field(map, "ok") {
    Some(value) => value
    None => return None
  }
  Some((ts, user, action, session, ok))
}

///|
fn import_audit_text(handle : Int64, text : String) -> Result[Unit, String] {
  for line in legacy_lines(text) {
    match parse_legacy_audit_line(line) {
      None => ()
      Some((ts, user, action, session, ok)) =>
        match insert_audit_row(handle, ts, user, action, session, ok) {
          Err(error) => return Err("could not import an audit record: " + error)
          Ok(_) => ()
        }
    }
  }
  Ok(())
}

// --- file facts -------------------------------------------------------------------------

///|
fn parse_legacy_source_entry(item : Json, session : String) -> SourceRow? {
  let map = match item {
    Object(fields) => fields
    _ => return None
  }
  let id = match json_string_field(map, "id") {
    Some(value) => value
    None => return None
  }
  if !is_valid_prefixed_id(id, "src_") {
    return None
  }
  let kind = match json_string_field(map, "kind") {
    Some(value) => value
    None => return None
  }
  let title = match json_string_field(map, "title") {
    Some(value) => value
    None => return None
  }
  let path = match json_string_field(map, "path") {
    Some(value) => value
    None => return None
  }
  if !is_valid_relative_path(path) || !path.has_prefix("sources/") {
    return None
  }
  let bytes = match json_int_field(map, "bytes") {
    Some(value) => value
    None => return None
  }
  if bytes < 0 {
    return None
  }
  let sha256 = match json_string_field(map, "sha256") {
    Some(value) => value
    None => return None
  }
  let original_name = match json_string_field(map, "original_name") {
    Some(value) => value
    None => return None
  }
  let created_at = match json_int_field(map, "created_at") {
    Some(value) => value
    None => return None
  }
  Some({
    id,
    session,
    kind,
    title,
    path,
    bytes,
    sha256,
    original_name,
    created_at,
    // Legacy upload rows predate schema v3's Git columns; they stay NULL.
    url: None,
    ref: None,
    commit: None,
  })
}

///|
fn parse_legacy_artifact_entry(item : Json, session : String) -> ArtifactRow? {
  let map = match item {
    Object(fields) => fields
    _ => return None
  }
  let id = match json_string_field(map, "id") {
    Some(value) => value
    None => return None
  }
  if !is_valid_prefixed_id(id, "art_") {
    return None
  }
  let title = match json_string_field(map, "title") {
    Some(value) => value
    None => return None
  }
  let path = match json_string_field(map, "path") {
    Some(value) => value
    None => return None
  }
  if !is_valid_relative_path(path) {
    return None
  }
  let bytes = match json_int_field(map, "bytes") {
    Some(value) => value
    None => return None
  }
  if bytes < 0 {
    return None
  }
  let sha256 = match json_string_field(map, "sha256") {
    Some(value) => value
    None => return None
  }
  let from = match json_string_field(map, "from") {
    Some(value) => value
    None => return None
  }
  // Legacy files predate schema v2; only the two v1 values are accepted here. `declared`
  // is valid for new rows (schema CHECK) but not for the one-time legacy import.
  if from != "outputs" && from != "pinned" {
    return None
  }
  let created_at = match json_int_field(map, "created_at") {
    Some(value) => value
    None => return None
  }
  Some({ id, session, title, path, bytes, sha256, from, created_at, })
}

///|
/// Import one legacy `files/<session>/sources.json`. A structurally malformed document
/// (not an object, wrong version/session/mode, no `sources` array) is skipped as a whole;
/// individually malformed entries are skipped one by one.
fn import_sources_doc(
  handle : Int64,
  session : String,
  text : String,
  seen_ids : Map[String, Bool],
) -> Result[Unit, String] {
  let map = match parse_json_object(text) {
    Some(value) => value
    None => return Ok(())
  }
  let version_ok = match map.get("version") {
    Some(Number(number, ..)) => number == 1.0
    _ => false
  }
  if !version_ok {
    return Ok(())
  }
  match map.get("session") {
    Some(String(doc_session)) => if doc_session != session { return Ok(()) }
    _ => return Ok(())
  }
  let mode = match map.get("mode") {
    Some(String(value)) => value
    _ => return Ok(())
  }
  if mode != "files" && mode != "empty" {
    return Ok(())
  }
  let items = match map.get("sources") {
    Some(Array(values)) => values
    _ => return Ok(())
  }
  let rows : Array[SourceRow] = []
  let seen_paths : Map[String, Bool] = Map([])
  for item in items {
    match parse_legacy_source_entry(item, session) {
      None => ()
      Some(row) => {
        match seen_ids.get(row.id) {
          Some(_) => continue
          None => ()
        }
        match seen_paths.get(row.path) {
          Some(_) => continue
          None => ()
        }
        seen_ids.set(row.id, true)
        seen_paths.set(row.path, true)
        rows.push(row)
      }
    }
  }
  match
    run_write(
      handle,
      "INSERT OR REPLACE INTO file_sessions(session, mode) VALUES (?, ?)",
      [Bind::Text(session), Bind::Text(mode)],
    ) {
    Err(error) =>
      return Err(
        "could not import file facts for session " + session + ": " + error,
      )
    Ok(_) => ()
  }
  for row in rows {
    match insert_source_row(handle, row) {
      Err(error) =>
        return Err("could not import source " + row.id + ": " + error)
      Ok(_) => ()
    }
  }
  Ok(())
}

///|
/// Import one legacy `files/<session>/artifacts.json`. Snapshot blobs under
/// `files/<session>/artifacts/` are left untouched.
fn import_artifacts_doc(
  handle : Int64,
  session : String,
  text : String,
  seen_ids : Map[String, Bool],
) -> Result[Unit, String] {
  let map = match parse_json_object(text) {
    Some(value) => value
    None => return Ok(())
  }
  match map.get("version") {
    Some(Number(number, ..)) => if number != 1.0 { return Ok(()) }
    Some(_) => return Ok(())
    None => ()
  }
  match map.get("session") {
    Some(String(doc_session)) => if doc_session != session { return Ok(()) }
    Some(_) => return Ok(())
    None => ()
  }
  let items = match map.get("artifacts") {
    Some(Array(values)) => values
    _ => return Ok(())
  }
  let rows : Array[ArtifactRow] = []
  for item in items {
    match parse_legacy_artifact_entry(item, session) {
      None => ()
      Some(row) => {
        match seen_ids.get(row.id) {
          Some(_) => continue
          None => ()
        }
        seen_ids.set(row.id, true)
        rows.push(row)
      }
    }
  }
  for row in rows {
    match insert_artifact_row(handle, row) {
      Err(error) =>
        return Err("could not import artifact " + row.id + ": " + error)
      Ok(_) => ()
    }
  }
  Ok(())
}

///|
/// Scan `<home>/files/` for legacy metadata. Invalid session directory names, non-directory
/// entries and decoy `sessions/<id>/...` files are ignored; a legacy file whose document is
/// malformed is skipped (and still renamed after commit, so it is visibly inert).
fn import_legacy_files(
  handle : Int64,
  home : String,
  rename_jobs : Array[(String, String)],
) -> Result[Unit, String] {
  let files_dir = join_path(home, legacy_files_dir)
  if !@fs.path_exists(files_dir) {
    return Ok(())
  }
  match
    (Ok(@fs.kind(files_dir, follow_symlink=false)) catch {
      @fs.IOError(message) => Err(message)
    }) {
    Ok(@fs.Directory) => ()
    Ok(_) => return Err("legacy path " + files_dir + " is not a directory")
    Err(message) =>
      return Err("could not inspect " + files_dir + ": " + message)
  }
  let names = match
    (Ok(@fs.read_dir(files_dir).to_owned()) catch {
      @fs.IOError(message) => Err(message)
    }) {
    Ok(values) => values
    Err(message) => return Err("could not read " + files_dir + ": " + message)
  }
  names.sort()
  let seen_ids : Map[String, Bool] = Map([])
  for session in names {
    if !is_plain_session_name(session) {
      continue
    }
    let dir = join_path(files_dir, session)
    match current_kind(dir) {
      @fs.Directory => ()
      _ => continue
    }
    let sources_path = join_path(dir, legacy_sources_file)
    match read_legacy_file(sources_path) {
      Err(error) => return Err(error)
      Ok(Some(text)) => {
        match import_sources_doc(handle, session, text, seen_ids) {
          Err(error) => return Err(error)
          Ok(_) => ()
        }
        rename_jobs.push((sources_path, sources_path + imported_suffix))
      }
      Ok(None) => ()
    }
    let artifacts_path = join_path(dir, legacy_artifacts_file)
    match read_legacy_file(artifacts_path) {
      Err(error) => return Err(error)
      Ok(Some(text)) => {
        match import_artifacts_doc(handle, session, text, seen_ids) {
          Err(error) => return Err(error)
          Ok(_) => ()
        }
        rename_jobs.push((artifacts_path, artifacts_path + imported_suffix))
      }
      Ok(None) => ()
    }
  }
  Ok(())
}

///|
/// Read and insert every legacy file into the open transaction, recording the post-commit
/// `.imported` rename jobs. Returns an error on I/O or DB failure (the caller rolls back).
fn import_legacy_into(
  handle : Int64,
  home : String,
  rename_jobs : Array[(String, String)],
) -> Result[Unit, String] {
  let launches_path = join_path(home, legacy_launches_file)
  match read_legacy_file(launches_path) {
    Err(error) => return Err(error)
    Ok(Some(text)) => {
      match import_launches_text(handle, text) {
        Err(error) => return Err(error)
        Ok(_) => ()
      }
      rename_jobs.push((launches_path, launches_path + imported_suffix))
    }
    Ok(None) => ()
  }
  let audit_path = join_path(home, legacy_audit_file)
  match read_legacy_file(audit_path) {
    Err(error) => return Err(error)
    Ok(Some(text)) => {
      match import_audit_text(handle, text) {
        Err(error) => return Err(error)
        Ok(_) => ()
      }
      rename_jobs.push((audit_path, audit_path + imported_suffix))
    }
    Ok(None) => ()
  }
  import_legacy_files(handle, home, rename_jobs)
}

///|
/// The one-time legacy import called by `open_control_db`. Returns `Ok` without touching
/// legacy files when `meta['legacy_imported']` is already set.
fn import_legacy_state(
  handle : Int64,
  home : String,
  db_path : String,
) -> Result[Unit, String] {
  let prefix = legacy_imported_prefix(db_path)
  match read_legacy_imported(handle) {
    Ok(true) => return Ok(())
    Ok(false) => ()
    Err(error) => return Err(prefix + error)
  }
  match exec_sql(handle, "BEGIN IMMEDIATE") {
    Ok(_) => ()
    Err(error) =>
      return Err(prefix + "could not start the import transaction: " + error)
  }
  // Another opener may have imported while this one waited for the write lock.
  match read_legacy_imported(handle) {
    Ok(true) => {
      let _ = exec_sql(handle, "COMMIT")
      return Ok(())
    }
    Ok(false) => ()
    Err(error) => {
      let _ = exec_sql(handle, "ROLLBACK")
      return Err(prefix + error)
    }
  }
  let rename_jobs : Array[(String, String)] = []
  match import_legacy_into(handle, home, rename_jobs) {
    Err(error) => {
      let _ = exec_sql(handle, "ROLLBACK")
      return Err(prefix + error)
    }
    Ok(_) => ()
  }
  match
    run_write(handle, "INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", [
      Bind::Text("legacy_imported"),
      Bind::Text("1"),
    ]) {
    Err(error) => {
      let _ = exec_sql(handle, "ROLLBACK")
      return Err(prefix + "could not record legacy_imported: " + error)
    }
    Ok(_) => ()
  }
  match exec_sql(handle, "COMMIT") {
    Err(error) => {
      let _ = exec_sql(handle, "ROLLBACK")
      return Err(prefix + "could not commit the import: " + error)
    }
    Ok(_) => ()
  }
  // The import is durable; the `.imported` markers are best-effort. A failure is a warning
  // (the flag prevents re-import, so the stale file is inert either way).
  for job in rename_jobs {
    let (from, to) = job
    match rename_legacy_file(from, to) {
      Ok(_) => ()
      Err(error) =>
        eprintln(
          "limes-console: warning: could not rename legacy file " +
          from +
          " to " +
          to +
          ": " +
          error,
        )
    }
  }
  Ok(())
}
