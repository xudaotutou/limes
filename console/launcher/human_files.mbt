///|
/// Human files (P1a): files a person attaches to a running session's human channel.
/// They live under `<home>/human/<session>/files/<name>` so the existing read-only
/// `/human` mount exposes them to the agent at `/human/files/<name>`. They are not
/// sources (no seed copy, no `sources` rows, no restart) and the agent can never write
/// them; the launcher is the only writer.
///
/// Limits reuse `FileLimits`: per file `max_upload_bytes`, per session count
/// `max_sources`, per session total bytes `max_session_source_bytes`. The metadata rows
/// live in the `human_files` table of `<home>/console.db`; blobs are 0644 under 0755
/// directories so the session's agent can read them even when it runs as a different uid
/// under the root bootstrap (the sibling `inbox.jsonl` is readable for the same reason;
/// the mount itself is read-only in the agent). Staging uploads are consumed only after a
/// successful attach; a failed attach keeps the staging upload for a retry.

///|
/// Prefix of human-file ids (`hf_` + 24 lowercase hex).
pub let human_file_id_prefix : String = "hf_"

///|
/// Error prefix when a human file is attached to a session that is not running.
pub let human_file_not_running_prefix : String = "human files need a running session: "

///|
/// One human file as attached to a session's human channel. `path` is the agent-visible
/// path (`/human/files/<name>`); `name` is the normalized workspace-relative name under
/// `<home>/human/<session>/files/`.
#derive(Eq, Debug)
pub(all) struct HumanFile {
  id : String
  name : String
  path : String
  bytes : Int64
  sha256 : String
  created_at : Int64
}

///|
pub fn HumanFile::to_json(self : HumanFile) -> Json {
  Json::object({
    "id": Json::string(self.id),
    "name": Json::string(self.name),
    "path": Json::string(self.path),
    "bytes": json_int(self.bytes),
    "sha256": Json::string(self.sha256),
    "created_at": json_int(self.created_at),
  })
}

///|
/// The agent-visible path of a human file name.
fn human_file_agent_path(name : String) -> String {
  "/human/files/" + name
}

///|
/// The host directory holding one session's human files:
/// `<home>/human/<session>/files` (the parent `<home>/human/<session>` is the mounted
/// human channel).
pub fn human_files_dir(home : String, session : String) -> String {
  join_path(human_dir(home, session), "files")
}

///|
/// Convert one `human_files` row into a `HumanFile`.
fn human_file_from_row(row : @db.HumanFileRow) -> HumanFile {
  HumanFile::{
    id: row.id,
    name: row.name,
    path: human_file_agent_path(row.name),
    bytes: row.bytes,
    sha256: row.sha256,
    created_at: row.created_at,
  }
}

///|
/// The directories a human file write may create, outermost first: the human channel
/// directory, its `files` root, and any nested parent directories of `name`.
fn human_file_dir_chain(
  home : String,
  session : String,
  name : String,
) -> Array[String] {
  let human = human_dir(home, session)
  let root = human_files_dir(home, session)
  let dirs : Array[String] = [human, root]
  let parts : Array[String] = []
  for part in name.split("/") {
    parts.push(part.to_owned())
  }
  let mut current = root
  for index in 0..<(parts.length() - 1) {
    current = join_path(current, parts[index])
    dirs.push(current)
  }
  dirs
}

///|
/// Ensure a human-channel directory exists and stays traversable by the agent. The human
/// channel is read by the session's agent (which may run as a different uid under the
/// root bootstrap), so unlike the console's private state dirs these are 0755 and a
/// pre-existing mode is left alone; `inbox.jsonl` beside them is 0644 for the same reason.
async fn ensure_human_dir_mode(path : String) -> Result[Unit, String] {
  let exists = @fs.exists(path) catch { _ => false }
  if exists {
    let kind = @fs.kind(path, follow_symlink=false) catch {
      error =>
        return Err(
          "could not inspect \{debug_quote(path)}: \{error.to_string()}",
        )
    }
    match kind {
      Directory => Ok(())
      SymLink =>
        Err(
          conflict_prefix + debug_quote(path) + " is a symlink, not a directory",
        )
      _ =>
        Err(
          conflict_prefix + debug_quote(path) + " exists but is not a directory",
        )
    }
  } else {
    @fs.mkdir(path, permission=0o755, recursive=true, allow_existing=true) catch {
      error =>
        return Err(
          "could not create \{debug_quote(path)}: \{error.to_string()}",
        )
    }
    Ok(())
  }
}

///|
/// Write one human file at `<root>/<relpath>` (both already validated and normalized):
/// parent directories 0755, the file 0644 (readable by the agent), never overwriting
/// (`CreateNew`). The caller has already checked the target does not exist and is not a
/// symlink.
async fn write_human_file_under(
  root : String,
  relpath : String,
  bytes : Bytes,
) -> Result[Unit, String] {
  let parts : Array[String] = []
  for part in relpath.split("/") {
    parts.push(part.to_owned())
  }
  let mut current = root
  for index in 0..<parts.length() {
    current = join_path(current, parts[index])
    if index == parts.length() - 1 {
      @fs.write_binary(current, bytes, create_mode=CreateNew, permission=0o644) catch {
        error =>
          return Err(
            "could not write \{debug_quote(current)}: \{error.to_string()}",
          )
      }
      @fs.chmod(current, 0o644) catch {
        _ => ()
      }
    } else {
      match ensure_human_dir_mode(current) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    }
  }
  Ok(())
}

///|
/// Undo a failed human-file write: remove the target file if it was created, then remove
/// only the directories this attempt created, deepest first, and only when empty. A
/// pre-existing human channel directory (for example the K8s mount point or one holding
/// `inbox.jsonl`) is never removed.
async fn rollback_human_file_write(
  target : String,
  dirs : Array[String],
  existed : Array[Bool],
) -> Unit {
  @fs.remove(target, allow_missing=true) catch {
    _ => ()
  }
  let mut index = dirs.length() - 1
  while index >= 0 {
    if !existed[index] {
      let names = @fs.readdir(dirs[index], sort=true) catch {
        _ => ["<unreadable>"]
      }
      if names.length() == 0 {
        @fs.remove(dirs[index], allow_missing=true) catch {
          _ => ()
        }
      }
    }
    index -= 1
  }
}

///|
/// Whether `error` is the launcher's "human files need a running session" refusal.
pub fn is_human_file_not_running(error : String) -> Bool {
  error.has_prefix(human_file_not_running_prefix)
}

///|
/// Attach one completed staging upload as a human file on a running session's human
/// channel. The upload's normalized name becomes the file name; the blob is copied to
/// `<home>/human/<session>/files/<name>` (0644, 0755 parents so the agent can read it, no
/// overwrite, no symlink following), a `human_files` row is inserted, and the staging
/// upload is consumed. On a DB failure the written file and any directories this call
/// created are removed; a failed attach keeps the staging upload.
pub async fn attach_human_file(
  home : String,
  session : String,
  upload_id : String,
  limits : FileLimits,
) -> Result[HumanFile, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  if !is_valid_upload_id(upload_id) {
    return Err(not_found_prefix + "human file upload " + debug_quote(upload_id))
  }
  if !session_running(home, session) {
    return Err(
      human_file_not_running_prefix +
      "session " +
      debug_quote(session) +
      " is not running",
    )
  }
  let info = match
    load_attach_upload(
      home, upload_id, "human file upload", "before attaching the human file",
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let name = match normalize_relative_path(info.name) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if info.size > limits.max_upload_bytes {
    return Err(
      too_large_prefix +
      "human file " +
      debug_quote(name) +
      " is " +
      info.size.to_string() +
      " bytes; the upload limit is " +
      limits.max_upload_bytes.to_string() +
      " bytes",
    )
  }
  let (bytes, hash) = match verified_staged_bytes(home, info) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let size = bytes.length().to_int64()
  if size > limits.max_upload_bytes {
    return Err(
      too_large_prefix +
      "human file " +
      debug_quote(name) +
      " is " +
      size.to_string() +
      " bytes; the upload limit is " +
      limits.max_upload_bytes.to_string() +
      " bytes",
    )
  }
  let db = match open_facts_db(home, "could not read human files") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let existing = match db.list_human_files(session) {
    Ok(value) => value
    Err(error) => return Err("could not read human files: " + error)
  }
  let duplicate_error = conflict_prefix +
    "a human file named " +
    debug_quote(name) +
    " already exists in this session's human channel"
  for row in existing {
    if row.name == name {
      return Err(duplicate_error)
    }
  }
  if existing.length() >= limits.max_sources {
    return Err(
      conflict_prefix +
      "this session's human channel already holds " +
      existing.length().to_string() +
      " files; the limit is " +
      limits.max_sources.to_string(),
    )
  }
  let mut total : Int64 = 0
  for row in existing {
    total += row.bytes
  }
  let new_total = total + size
  if new_total > limits.max_session_source_bytes {
    return Err(
      too_large_prefix +
      "this session's human channel would hold " +
      new_total.to_string() +
      " bytes; the limit is " +
      limits.max_session_source_bytes.to_string(),
    )
  }
  // Check the target before creating anything: an existing file/directory/symlink at the
  // target is never overwritten or followed (the DB row check above is the common case;
  // this also covers an orphan on disk).
  let human = human_dir(home, session)
  let files_root = human_files_dir(home, session)
  let target = join_path(files_root, name)
  let target_kind = @fs.kind(target, follow_symlink=false) catch {
    _ => @fs.Unknown
  }
  if target_kind != @fs.Unknown {
    return Err(duplicate_error)
  }
  // Allocate a fresh id that is not already used by a row.
  let taken : Map[String, Bool] = Map([])
  for row in existing {
    taken.set(row.id, true)
  }
  let mut id = ""
  let mut attempts = 0
  while attempts < 32 {
    let candidate = random_id(human_file_id_prefix)
    if taken.get(candidate) is None {
      id = candidate
      break
    }
    attempts += 1
  }
  if id.length() == 0 {
    return Err("could not allocate a fresh human file id")
  }
  // Record which directories already existed so a failure only removes what this call
  // created.
  let dirs = human_file_dir_chain(home, session, name)
  let existed : Array[Bool] = []
  for dir in dirs {
    existed.push(path_is_dir(dir))
  }
  match ensure_human_dir_mode(human) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match ensure_human_dir_mode(files_root) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match write_human_file_under(files_root, name, bytes) {
    Ok(_) => ()
    Err(error) => {
      rollback_human_file_write(target, dirs, existed)
      return Err(error)
    }
  }
  let row : @db.HumanFileRow = {
    id,
    session,
    name,
    bytes: size,
    sha256: hash,
    created_at: now_seconds(),
  }
  match db.insert_human_file(row) {
    Ok(_) => ()
    Err(error) => {
      rollback_human_file_write(target, dirs, existed)
      if error.contains("UNIQUE constraint failed: human_files") {
        return Err(duplicate_error)
      }
      return Err("could not record the human file: " + error)
    }
  }
  // Consume the staging upload only after the row and blob exist. A cleanup failure is a
  // warning; the file is already attached and the TTL sweep removes staging later.
  match upload_delete(home, upload_id) {
    Ok(_) => ()
    Err(error) =>
      eprintln(
        "limes-console: warning: could not remove the staging upload " +
        debug_quote(upload_id) +
        ": " +
        error,
      )
  }
  Ok(human_file_from_row(row))
}

///|
/// List a session's human files in insertion order (`[]` when it has none).
pub fn list_human_files(
  home : String,
  session : String,
) -> Result[Array[HumanFile], String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let db = match open_facts_db(home, "could not read human files") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let rows = match db.list_human_files(session) {
    Ok(value) => value
    Err(error) => return Err("could not read human files: " + error)
  }
  let files : Array[HumanFile] = []
  for row in rows {
    files.push(human_file_from_row(row))
  }
  Ok(files)
}
