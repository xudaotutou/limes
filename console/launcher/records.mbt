///|
/// The launcher's own evidence: launch-record append/read/stop markers in
/// `<home>/console.db` (`launches`), the per-session owner file, and the human channel
/// outside the model-writable directory.

///|
/// The host directory of one session's human channel: `<home>/human/<session>`.
pub fn human_dir(home : String, session : String) -> String {
  join_path(join_path(home, human_root_dir), session)
}

///|
/// Create the shared human channel directory `<home>/human/<session>`.
pub async fn ensure_human_dir(
  home : String,
  session : String,
) -> Result[String, String] {
  let dir = human_dir(home, session)
  let mkdir_error = try {
    @fs.mkdir(dir, recursive=true, allow_existing=true)
    None
  } catch {
    error => Some(error.to_string())
  }
  match mkdir_error {
    None => Ok(dir)
    Some(error) => {
      let detail = rust_io_detail(error)
      let suffix = if detail.length() > 0 { ": " + detail } else { "" }
      Err(
        "could not create the human channel directory \{dir} for \{launcher_human_pvc_var}; the session Pod mounts subPath \{debug_quote(session)} from the shared claim and needs that directory to exist\{suffix}",
      )
    }
  }
}

///|
/// Ensure the per-session workspace seed directory exists under `<home>/workspaces`. With
/// `LIMES_LAUNCHER_STATE_PVC` every session Pod mounts `subPath: workspaces/<session>`
/// read-only at `/work`, including a plain session with no uploads/repo/project (which
/// otherwise creates no seed directory), so the launcher pre-creates it before `create`.
pub async fn ensure_workspace_dir(
  home : String,
  session : String,
) -> Result[String, String] {
  let dir = join_path(join_path(home, "workspaces"), session)
  let mkdir_error = try {
    @fs.mkdir(dir, recursive=true, allow_existing=true)
    None
  } catch {
    error => Some(error.to_string())
  }
  match mkdir_error {
    None => Ok(dir)
    Some(error) => {
      let detail = rust_io_detail(error)
      let suffix = if detail.length() > 0 { ": " + detail } else { "" }
      Err(
        "could not create the workspace seed directory \{dir} for \{launcher_state_pvc_var}; the session Pod mounts subPath \{debug_quote("workspaces/" + session)} from the shared claim and needs that directory to exist\{suffix}",
      )
    }
  }
}

///|
/// Append one line to a session's human channel, creating the directory if needed.
/// The file is opened append-only, so a console restart never truncates a conversation.
pub async fn append_human(dir : String, text : String) -> Result[Unit, String] {
  let created = try {
    @fs.mkdir(dir, recursive=true, allow_existing=true)
    true
  } catch {
    _ => false
  }
  if !created {
    return Err("could not create \{dir}")
  }
  let path = join_path(dir, "inbox.jsonl")
  try {
    @fs.write_text(path, text + "\n", append=true, create_mode=OpenOrCreate)
    Ok(())
  } catch {
    error => Err("could not append to \{path}: \{error}")
  }
}

///|
/// Write `<session>/owner` once. An existing owner file is never overwritten; the same
/// owner is a no-op, a different owner is an error. The file is convenience metadata:
/// the authoritative owner is the append-only launch record.
pub async fn write_owner_if_absent(
  state_dir : String,
  owner : String,
) -> Result[Unit, String] {
  if contains_control(owner) {
    return Err("owner \{debug_quote(owner)} contains control characters")
  }
  let path = join_path(state_dir, owner_file)
  let write_error = try {
    @fs.write_text(path, owner + "\n", create_mode=CreateNew)
    None
  } catch {
    error => Some(error.to_string())
  }
  match write_error {
    None => Ok(())
    Some(error) =>
      if path_exists(path) {
        let existing = @fs.read_text(path) catch {
          read_error => return Err("could not read \{path}: \{read_error}")
        }
        let existing = existing.trim().to_owned()
        if existing == owner {
          Ok(())
        } else {
          Err(
            "session directory \{state_dir} already belongs to \{debug_quote(existing)}, not \{debug_quote(owner)}; the owner is never overwritten",
          )
        }
      } else {
        Err("could not create \{path}: \{error}")
      }
  }
}

///|
/// The owner recorded in `<session>/owner`, if any. Convenience only; the launch
/// record is authoritative.
pub async fn read_owner_file(state_dir : String) -> String? {
  let path = join_path(state_dir, owner_file)
  let text = @fs.read_text(path) catch { _ => return None }
  let trimmed = text.trim().to_owned()
  if trimmed.length() == 0 {
    None
  } else {
    Some(trimmed)
  }
}

///|
/// Append one launch record to the `launches` table in `<home>/console.db` (through
/// `console/repo`). The table is append-only and existing rows are never rewritten; a
/// failed append is fatal to the start and the caller rolls the runtime back. The store
/// creates the home directory when it is missing.
pub fn append_launch(
  home : String,
  record : LaunchRecord,
) -> Result[Unit, String] {
  @repo.append_launch(home, record.to_json_string())
}

///|
/// Append a stop-marked copy of the newest launch record for a session; the original
/// row is untouched. This is the only way a stop writes to the `launches` table. The
/// stop copy repeats `request_id`, so retries still find the launch.
pub fn record_stop(
  home : String,
  record : LaunchRecord,
) -> Result[Unit, String] {
  let stopped = LaunchRecord::{
    ts: record.ts,
    session: record.session,
    backend: record.backend,
    task: record.task,
    containers: record.containers,
    owner: record.owner,
    model_endpoint: record.model_endpoint,
    human_claim: record.human_claim,
    stopped_at: Some(now_seconds()),
    runtime: record.runtime,
    request_id: record.request_id,
    project_id: record.project_id,
  }
  append_launch(home, stopped)
}

///|
fn opt_string_field(
  map : Map[String, Json],
  key : String,
) -> Result[String?, Unit] {
  match map.get(key) {
    None => Ok(None)
    Some(Null) => Ok(None)
    Some(String(text)) => Ok(Some(text))
    Some(_) => Err(())
  }
}

///|
/// Parse one launch-record line. Missing optional fields default cleanly; a line with
/// a missing required field or a wrong type is skipped by readers.
pub fn parse_launch_record(line : String) -> LaunchRecord? {
  let parsed = @json.parse(line) catch { _ => return None }
  let map = match parsed {
    Object(fields) => fields
    _ => return None
  }
  let ts = match map.get("ts") {
    Some(value) =>
      match json_int64(value) {
        Some(number) => number
        None => return None
      }
    None => return None
  }
  let session = match map.get("session") {
    Some(String(text)) => text
    _ => return None
  }
  let backend = match map.get("backend") {
    Some(String(text)) => text
    _ => return None
  }
  let task = match map.get("task") {
    Some(String(text)) => text
    _ => return None
  }
  let containers : Array[String] = []
  match map.get("containers") {
    Some(Array(items)) =>
      for item in items {
        match item {
          String(name) => containers.push(name)
          _ => return None
        }
      }
    _ => return None
  }
  let owner = match opt_string_field(map, "owner") {
    Ok(value) => value
    Err(_) => return None
  }
  let human_claim = match opt_string_field(map, "human_claim") {
    Ok(value) => value
    Err(_) => return None
  }
  let runtime = match opt_string_field(map, "runtime") {
    Ok(value) => value
    Err(_) => return None
  }
  let request_id = match opt_string_field(map, "request_id") {
    Ok(value) => value
    Err(_) => return None
  }
  let project_id = match opt_string_field(map, "project_id") {
    Ok(value) => value
    Err(_) => return None
  }
  let model_endpoint = match map.get("model_endpoint") {
    None | Some(Null) => None
    Some(Object(fields)) => {
      let api_base = match opt_string_field(fields, "api_base") {
        Ok(value) => value
        Err(_) => return None
      }
      let api_style = match opt_string_field(fields, "api_style") {
        Ok(value) => value
        Err(_) => return None
      }
      Some(ModelEndpoint::{ api_base, api_style, })
    }
    Some(_) => return None
  }
  let stopped_at = match map.get("stopped_at") {
    None | Some(Null) => None
    Some(value) =>
      match json_int64(value) {
        Some(number) => Some(number)
        None => return None
      }
  }
  Some(LaunchRecord::{
    ts,
    session,
    backend,
    task,
    containers,
    owner,
    model_endpoint,
    human_claim,
    stopped_at,
    runtime,
    request_id,
    project_id,
  })
}

///|
/// The newest launch record for a session, if this console ever started it.
pub fn read_launch(
  home : String,
  session : String,
) -> Result[LaunchRecord?, String] {
  let line = match @repo.current_launch_json(home, session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match line {
    Some(text) => Ok(parse_launch_record(text))
    None => Ok(None)
  }
}

///|
/// The newest launch record carrying a client request id, if this console ever recorded
/// one. Newest like `read_launch`, so a later stop-marked copy of the same launch
/// (identical handle fields) is the record a retry sees.
pub fn find_by_request_id(
  home : String,
  request_id : String,
) -> Result[LaunchRecord?, String] {
  let line = match @repo.find_launch_json_by_request_id(home, request_id) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match line {
    Some(text) => Ok(parse_launch_record(text))
    None => Ok(None)
  }
}

///|
/// Every session's newest launch record, keyed by session id. Unparseable records are
/// skipped.
pub fn read_launches(
  home : String,
) -> Result[Map[String, LaunchRecord], String] {
  let lines = match @repo.current_launches_json(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let records : Map[String, LaunchRecord] = Map([])
  for line in lines {
    match parse_launch_record(line) {
      Some(record) => records.set(record.session, record)
      None => ()
    }
  }
  Ok(records)
}

///|
/// Snapshot the launcher settings for a launch record / API response, redacting any
/// credential embedded in the endpoint URL's userinfo.
pub fn model_endpoint_from_settings(
  settings : LauncherSettings,
) -> ModelEndpoint {
  ModelEndpoint::{
    api_base: match settings.api_base {
      Some(base) => Some(public_endpoint_base(base))
      None => None
    },
    api_style: settings.api_style,
  }
}

///|
/// Drop `userinfo@` from a URL-like endpoint while keeping scheme, host and path.
pub fn public_endpoint_base(base : String) -> String {
  let (prefix, rest) = match base.find("://") {
    Some(index) => (base[0:index + 3].to_owned(), base[index + 3:].to_owned())
    None => ("", base)
  }
  let authority_end = match rest.find("/") {
    Some(index) => index
    None => rest.length()
  }
  let authority = rest[0:authority_end].to_owned()
  match authority.rev_find("@") {
    None => base
    Some(at) =>
      prefix + authority[at + 1:].to_owned() + rest[authority_end:].to_owned()
  }
}
