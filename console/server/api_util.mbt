///|
/// Shared API helpers: owner attribution, session resolution, capabilities, quotas, and the
/// JSON views of session records. Every rule here is a port of crates/console/src/api.rs; the
/// Rust oracle defines the messages and statuses.

///|
const MAX_MODEL_BYTES : Int32 = 512

///|
/// The intake `request_id` bound (ADR 0025): opaque, 1..=128 bytes.
const MAX_REQUEST_ID_BYTES : Int32 = 128

///|
fn not_found_session(id : String) -> ApiError {
  api_error(404, "no session with id " + rust_quote(id))
}

///|
fn json_string_array(items : Array[String]) -> @json.Json {
  let out : Array[@json.Json] = []
  for item in items {
    out.push(Json::string(item))
  }
  Json::array(out)
}

///|
/// The numeric start time encoded in a session's `started` field (`epoch:<secs>`), or 0.
fn started_sort_seconds(started : String) -> UInt64 {
  match started.strip_prefix("epoch:") {
    Some(rest) =>
      match parse_u64(rest.to_owned()) {
        Some(value) => value
        None => 0UL
      }
    None => 0UL
  }
}

///|
/// Every session's newest launch record. Unreadable is "no records", the fail-closed answer.
async fn launch_records(
  state : ServerState,
) -> Map[String, @launcher.LaunchRecord] {
  match @launcher.read_launches(state.config.home) {
    Ok(records) => records
    Err(error) => {
      eprintln(
        "limes-console: warning: could not read the launch record (" +
        @core.join_path(state.config.home, @launcher.launches_file) +
        "); treating every session as unowned: " +
        error,
      )
      Map([])
    }
  }
}

///|
fn record_owner(
  records : Map[String, @launcher.LaunchRecord],
  id : String,
) -> String? {
  match records.get(id) {
    Some(record) => record.owner
    None => None
  }
}

///|
/// Validate a URL session id before any filesystem or launch-record work: malformed ids are a
/// 400 naming the id rule.
fn check_id(id : String) -> Result[Unit, ApiError] {
  match @core.validate_session_id(id) {
    Ok(_) => Ok(())
    Err(error) => Err(api_error(400, error.message()))
  }
}

///|
/// Resolve the URL id to an open session, validating before any filesystem call and
/// confirming the canonical directory still lives under `<home>/sessions`.
async fn open_session(
  state : ServerState,
  id : String,
) -> Result[(@session.Session, String), ApiError] {
  match check_id(id) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let sessions_root = @core.join_path(state.config.home, "sessions")
  let dir = @core.join_path(sessions_root, id)
  if !path_is_directory(sessions_root) {
    return Err(not_found_session(id))
  }
  if !path_is_directory(dir) {
    return Err(not_found_session(id))
  }
  let resolved_root = @fs.realpath(sessions_root) catch {
    error =>
      return Err(
        api_error(500, "could not read the sessions root: " + error.to_string()),
      )
  }
  let resolved_dir = @fs.realpath(dir) catch {
    error =>
      return Err(
        api_error(
          404,
          "no session with id " + rust_quote(id) + ": " + error.to_string(),
        ),
      )
  }
  if !path_within(resolved_root, resolved_dir) {
    return Err(
      api_error(
        400,
        "session id " + rust_quote(id) + " resolves outside the sessions root",
      ),
    )
  }
  match @session.Session::open(dir) {
    Ok(session) => Ok((session, dir))
    Err(error) =>
      Err(
        api_error(
          500,
          "could not open session " + rust_quote(id) + ": " + error,
        ),
      )
  }
}

///|
/// Resolve a session id that may be a launch-only record without a local directory.
/// Returns the open session when the directory exists, and the launch record when this
/// console started it. Every session and launch record is visible to the token holder; a
/// malformed id is a 400 and an id naming neither is the same 404.
async fn resolve_session(
  state : ServerState,
  id : String,
) -> Result[(@session.Session?, @launcher.LaunchRecord?), ApiError] {
  match check_id(id) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let records = launch_records(state)
  let record = records.get(id)
  let dir = @core.join_path(@core.join_path(state.config.home, "sessions"), id)
  if path_is_directory(dir) {
    let (session, _dir) = match open_session(state, id) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    return Ok((Some(session), record))
  }
  match record {
    Some(_) => Ok((None, record))
    None => Err(not_found_session(id))
  }
}

///|
/// The launcher-derived status and failure diagnostics for a launch-only row.
async fn launched_view(
  state : ServerState,
  record : @launcher.LaunchRecord,
) -> (String, @launcher.SessionDiagnostics?) {
  let handle = match
    @launcher.handle_for_backend(record.session, record.backend) {
    Ok(handle) => handle
    Err(_) => return ("unknown", None)
  }
  let diagnostics = match state.launcher.diagnose(handle) {
    Ok(value) => value
    Err(_) => None
  }
  match diagnostics {
    Some(_) => ("failed", diagnostics)
    None => {
      // A recorded stop wins over the backend's status.
      if record.stopped_at is Some(_) {
        return ("stopped", None)
      }
      let status = match state.launcher.status(handle) {
        Ok(value) => value
        Err(_) => @launcher.SessionStatus::Unknown
      }
      let label = match status {
        @launcher.SessionStatus::Running => "launching"
        @launcher.SessionStatus::Exited(code) =>
          if code == 0 {
            "exited"
          } else {
            "failed"
          }
        @launcher.SessionStatus::Unknown => "unknown"
      }
      (label, None)
    }
  }
}

///|
async fn record_diagnostics(
  state : ServerState,
  record : @launcher.LaunchRecord,
) -> @launcher.SessionDiagnostics? {
  let handle = match
    @launcher.handle_for_backend(record.session, record.backend) {
    Ok(handle) => handle
    Err(_) => return None
  }
  match state.launcher.diagnose(handle) {
    Ok(value) => value
    Err(_) => None
  }
}

///|
priv struct Capabilities {
  send_message : Bool
  stop_command : Bool
  stop_session : Bool
}

///|
/// Derive the action capabilities for one session from the launch record and this
/// console's configuration, never from anything the model can write.
fn session_capabilities(
  state : ServerState,
  record : @launcher.LaunchRecord?,
  running : Bool,
  has_local_dir : Bool,
) -> Capabilities {
  let backend = match record {
    Some(record) => Some(record.backend)
    None => None
  }
  let is_k8s = match backend {
    Some(backend) => backend == "k8s"
    None => false
  }
  let stopped = match record {
    Some(record) => record.stopped_at is Some(_)
    None => false
  }
  let send_message = if is_k8s {
    let claim = match record {
      Some(record) => record.human_claim
      None => None
    }
    let configured = state.config.launcher.human_pvc
    let claim_ok = match (claim, configured) {
      (Some(claim), Some(configured)) => claim == configured
      _ => false
    }
    !stopped && claim_ok
  } else {
    true
  }
  // Soft stop reaches the host process inside the session: the socket launcher signals
  // the agent container through the Engine API, and the legacy local backend uses
  // host.pid. A Kubernetes Pod's PID namespace is unreachable, so it stays false.
  let stop_command = !is_k8s && running && has_local_dir
  let stop_session = record is Some(_) &&
    !stopped &&
    !(state.config.launcher.backend is @core.LauncherBackend::NoLauncher)
  { send_message, stop_command, stop_session, }
}

///|
fn capabilities_json(capabilities : Capabilities) -> @json.Json {
  Json::object({
    "send_message": json_bool(capabilities.send_message),
    "stop_command": json_bool(capabilities.stop_command),
    "stop_session": json_bool(capabilities.stop_session),
  })
}

///|
/// The 201 body for a started session, matching Rust's SessionHandle fields exactly:
/// session, backend, containers. (Launcher handles carry an additive local runtime
/// profile internally; the HTTP contract stays the Rust one.)
fn session_handle_json(handle : @launcher.SessionHandle) -> @json.Json {
  let containers : Array[@json.Json] = []
  for name in handle.containers {
    containers.push(Json::string(name))
  }
  Json::object({
    "session": Json::string(handle.session),
    "backend": Json::string(handle.backend),
    "containers": Json::array(containers),
  })
}

///|
/// The 201 body for a repeated intake request: the original launch record's handle plus
/// `"replayed": true`, so a caller can tell a deduplicated request from a fresh start.
fn replayed_handle_json(record : @launcher.LaunchRecord) -> @json.Json {
  let containers : Array[@json.Json] = []
  for name in record.containers {
    containers.push(Json::string(name))
  }
  Json::object({
    "session": Json::string(record.session),
    "backend": Json::string(record.backend),
    "containers": Json::array(containers),
    "replayed": Json::boolean(true),
  })
}

///|
/// The API view of a session's append-only task ledger.
fn task_views(session : @session.Session) -> Array[@json.Json] {
  let out : Array[@json.Json] = []
  for task in session.tasks() {
    out.push(
      Json::object({
        "id": json_u32(task.id),
        "kind": Json::string(task.kind),
        "harness": json_opt_string(task.harness),
        "at": Json::string(task.at),
        "state": Json::string(task.state),
        "output": json_opt_string(task.output),
      }),
    )
  }
  out
}

///|
/// One timeline row as the API returns it; `at` is omitted when the source has none.
fn event_rows(events : Array[@session.Event]) -> Array[@json.Json] {
  let out : Array[@json.Json] = []
  for event in events {
    let fields : Map[String, @json.Json] = {
      "seq": json_int(event.seq),
      "kind": Json::string(event.kind.as_str()),
      "detail": Json::string(event.detail),
    }
    match event.at {
      Some(at) => fields["at"] = Json::string(at)
      None => ()
    }
    out.push(Json::object(fields))
  }
  out
}

///|
/// A task must be a real prompt: non-blank and bounded.
fn validate_task(task : String) -> Result[Unit, ApiError] {
  if is_blank(task) {
    return Err(api_error(400, "task must not be empty"))
  }
  if byte_len(task) > max_body_bytes {
    return Err(
      api_error(
        413,
        "task must be at most " + max_body_bytes.to_string() + " bytes",
      ),
    )
  }
  Ok(())
}

///|
/// A model name must be a plain token, not something the runtime could interpret oddly.
fn validate_model(model : String) -> Result[Unit, ApiError] {
  if is_blank(model) {
    return Err(api_error(400, "model must not be blank when present"))
  }
  if byte_len(model) > MAX_MODEL_BYTES {
    return Err(
      api_error(
        400,
        "model must be at most " + MAX_MODEL_BYTES.to_string() + " bytes",
      ),
    )
  }
  if has_control_chars(model) {
    return Err(api_error(400, "model must not contain control characters"))
  }
  Ok(())
}

///|
/// An intake key is opaque but bounded: a present key must be non-blank and at most 128
/// bytes. The value itself is stored verbatim (never trimmed or interpreted).
fn validate_request_id(request_id : String) -> Result[Unit, ApiError] {
  if is_blank(request_id) {
    return Err(api_error(400, "request_id must not be blank when present"))
  }
  if byte_len(request_id) > MAX_REQUEST_ID_BYTES {
    return Err(
      api_error(
        400,
        "request_id must be at most " +
        MAX_REQUEST_ID_BYTES.to_string() +
        " bytes",
      ),
    )
  }
  Ok(())
}

///|
/// A message is one non-blank line: the inbox is line-oriented.
fn validate_message(text : String) -> Result[Unit, ApiError] {
  if is_blank(text) {
    return Err(api_error(400, "text must not be empty"))
  }
  if text.contains("\n") || text.contains("\r") {
    return Err(
      api_error(
        400, "text must be one line: the inbox is one message per line, so newlines are refused",
      ),
    )
  }
  if byte_len(text) > max_body_bytes {
    return Err(
      api_error(
        413,
        "text must be at most " + max_body_bytes.to_string() + " bytes",
      ),
    )
  }
  Ok(())
}

///|
/// Refuse a supplied session id that already names a session: an existing launch record, a
/// session directory with a `meta.json`, or an owner file is a 409. A directory left behind
/// by a failed launch has neither meta nor owner, so retrying that id keeps working. There is
/// no existence oracle: the token holder gets the same 409 whatever the owner or absence of
/// one.
async fn reject_existing_session(
  state : ServerState,
  id : String,
) -> Result[Unit, ApiError] {
  let records = launch_records(state)
  match records.get(id) {
    Some(_) =>
      return Err(
        api_error(
          409,
          "session " +
          rust_quote(id) +
          " already exists; a session record is never reused. Choose another id, or omit \"session\" and let the console generate one.",
        ),
      )
    None => ()
  }
  let state_dir = @core.join_path(
    @core.join_path(state.config.home, "sessions"),
    id,
  )
  if path_is_regular(@core.join_path(state_dir, "meta.json")) {
    return Err(
      api_error(
        409,
        "a session record with id " +
        rust_quote(id) +
        " already exists; a session record is never reused. Choose another id, or omit \"session\" and let the console generate one.",
      ),
    )
  }
  match @launcher.read_owner_file(state_dir) {
    Some(owner) =>
      return Err(
        api_error(
          409,
          "session " +
          rust_quote(id) +
          " already belongs to " +
          rust_quote(owner) +
          "; a session record is never reused",
        ),
      )
    None => ()
  }
  Ok(())
}

///|
/// The number of the owner's sessions the backend still reports as running (or cannot
/// say); an unanswerable state counts as active so a broken runtime cannot bypass quota.
async fn active_sessions(
  state : ServerState,
  owner : String,
) -> Result[Int32, ApiError] {
  let records = match @launcher.read_launches(state.config.home) {
    Ok(records) => records
    Err(error) =>
      return Err(
        api_error(
          500,
          "could not read the launch record to count active sessions: " + error,
        ),
      )
  }
  let mut active : Int32 = 0
  for (_id, record) in records {
    let owned = match record.owner {
      Some(value) => value == owner
      None => false
    }
    if !owned {
      continue
    }
    let handle = match
      @launcher.handle_for_backend(record.session, record.backend) {
      Ok(handle) => handle
      Err(_) => {
        active += 1
        continue
      }
    }
    match state.launcher.status(handle) {
      Ok(@launcher.SessionStatus::Exited(_)) => ()
      _ => active += 1
    }
  }
  Ok(active)
}

///|
async fn enforce_session_quota(
  state : ServerState,
  owner : String,
) -> Result[Unit, ApiError] {
  let limit = state.config.max_sessions_per_owner
  if limit == 0UL {
    return Ok(())
  }
  let active = match active_sessions(state, owner) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if active.to_uint64() >= limit {
    return Err(
      api_error(
        409,
        "session quota reached for " +
        rust_quote(owner) +
        ": " +
        active.to_string() +
        " active session(s), limit " +
        limit.to_string() +
        " (LIMES_MAX_SESSIONS_PER_OWNER). Stop or delete one, or set LIMES_MAX_SESSIONS_PER_OWNER=0 for no limit.",
      ),
    )
  }
  Ok(())
}

///|
/// Format a dollar amount with two decimals like Rust's `{:.2}`.
fn format_usd(value : Double) -> String {
  let scaled = value * 100.0
  let rounded = (scaled + 0.5).to_int()
  let whole = rounded / 100
  let cents = rounded % 100
  let cents_text = if cents < 10 {
    "0" + cents.to_string()
  } else {
    cents.to_string()
  }
  whole.to_string() + "." + cents_text
}

///|
fn enforce_spend_quota(
  state : ServerState,
  owner : String,
) -> Result[Unit, ApiError] {
  let limit = state.config.max_spend_usd_per_owner
  if limit <= 0.0 {
    return Ok(())
  }
  let spent = match @core.spend_usd_for_owner(state.config.audit_file, owner) {
    Ok(value) => value
    Err(error) =>
      return Err(
        api_error(
          500,
          "could not read the usage ledger " +
          state.config.audit_file +
          " to check the spend quota: " +
          error,
        ),
      )
  }
  if spent > limit {
    return Err(
      api_error(
        403,
        "spend quota reached for " +
        rust_quote(owner) +
        ": $" +
        format_usd(spent) +
        " attributed in " +
        state.config.audit_file +
        " against a limit of $" +
        format_usd(limit) +
        " (LIMES_MAX_SPEND_USD_PER_OWNER). Lines without an owner field are not counted; set LIMES_MAX_SPEND_USD_PER_OWNER=0 for no limit.",
      ),
    )
  }
  Ok(())
}
