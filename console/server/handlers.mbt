///|
/// The console's /api handlers: sessions list/detail/events/messages/stop/create/delete,
/// the retention endpoints and the read-only tool-artifact metadata. Each returns an ApiReply
/// or a JSON ApiError; the dispatcher in dispatch.mbt renders it. Behaviour and messages
/// follow crates/console/src/api.rs.

///|
fn extract_message_payload(
  json : @json.Json,
  prefix : String,
) -> Result[(String, String?), ApiError] {
  match json {
    @json.Json::Object(fields) => {
      let text = match fields.get("text") {
        Some(@json.Json::String(text)) => text
        Some(_) =>
          return Err(
            api_reject(
              prefix, "Failed to deserialize the JSON body into the target type: text: invalid type, expected a string",
            ),
          )
        None =>
          return Err(
            api_reject(
              prefix, "Failed to deserialize the JSON body into the target type: missing field `text`",
            ),
          )
      }
      let request_id = match
        optional_string_field(fields, "request_id", prefix) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      Ok((text, request_id))
    }
    _ =>
      Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: expected a JSON object",
        ),
      )
  }
}

///|
fn optional_string_field(
  fields : Map[String, @json.Json],
  name : String,
  prefix : String,
) -> Result[String?, ApiError] {
  match fields.get(name) {
    None => Ok(None)
    Some(@json.Json::Null) => Ok(None)
    Some(@json.Json::String(value)) => Ok(Some(value))
    Some(_) =>
      Err(
        api_reject(
          prefix,
          "Failed to deserialize the JSON body into the target type: " +
          name +
          ": invalid type, expected a string",
        ),
      )
  }
}

///|
fn optional_bool_field(
  fields : Map[String, @json.Json],
  name : String,
  prefix : String,
) -> Result[Bool?, ApiError] {
  match fields.get(name) {
    None => Ok(None)
    Some(@json.Json::Null) => Ok(None)
    Some(@json.Json::True) => Ok(Some(true))
    Some(@json.Json::False) => Ok(Some(false))
    Some(_) =>
      Err(
        api_reject(
          prefix,
          "Failed to deserialize the JSON body into the target type: " +
          name +
          ": invalid type, expected a boolean",
        ),
      )
  }
}

///|
fn extract_create_payload(
  json : @json.Json,
  prefix : String,
) -> Result[(String, String?, String?, Bool, Bool, String?), ApiError] {
  match json {
    @json.Json::Object(fields) => {
      let task = match fields.get("task") {
        Some(@json.Json::String(value)) => value
        Some(_) =>
          return Err(
            api_reject(
              prefix, "Failed to deserialize the JSON body into the target type: task: invalid type, expected a string",
            ),
          )
        None =>
          return Err(
            api_reject(
              prefix, "Failed to deserialize the JSON body into the target type: missing field `task`",
            ),
          )
      }
      let session = match optional_string_field(fields, "session", prefix) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      let model = match optional_string_field(fields, "model", prefix) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      let allow_shell = match
        optional_bool_field(fields, "allow_shell", prefix) {
        Ok(value) => value.unwrap_or(false)
        Err(error) => return Err(error)
      }
      let allow_forge = match
        optional_bool_field(fields, "allow_forge", prefix) {
        Ok(value) => value.unwrap_or(false)
        Err(error) => return Err(error)
      }
      let request_id = match
        optional_string_field(fields, "request_id", prefix) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      Ok((task, session, model, allow_shell, allow_forge, request_id))
    }
    _ =>
      Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: expected a JSON object",
        ),
      )
  }
}

///|
/// `GET /api/sessions` — every session plus launch-only records, newest first.
async fn handle_list(state : ServerState) -> Result[ApiReply, ApiError] {
  let records = launch_records(state)
  let listed : Map[String, Bool] = Map([])
  let rows : Array[(UInt64, String, @json.Json)] = []
  for info in @session.Session::list(state.config.home) {
    let id = info.id()
    listed[id] = true
    let owner = record_owner(records, id)
    let status = if info.meta.status == "running" && !info.running {
      "stopped"
    } else {
      info.meta.status
    }
    let row = Json::object({
      "session": Json::string(id),
      "status": Json::string(status),
      "turns": json_u64(info.meta.turns),
      "cost_usd": json_cost(info.meta.cost_usd),
      "task": Json::string(info.meta.task),
      "owner": json_opt_string(owner),
    })
    rows.push((started_sort_seconds(info.meta.started), id, row))
  }
  // Launch records whose session has no meta.json yet: the record — not a directory — is
  // what makes a launch visible, and a tampered non-id session string is skipped.
  let extra : Array[@launcher.LaunchRecord] = []
  for (_id, record) in records {
    let already = match listed.get(record.session) {
      Some(_) => true
      None => false
    }
    let valid = match @core.validate_session_id(record.session) {
      Ok(_) => true
      Err(_) => false
    }
    if !already && valid {
      extra.push(record)
    }
  }
  if extra.length() == 0 {
    // Keep the session crate's exact ordering when there is nothing to merge.
    let out : Array[@json.Json] = []
    for row in rows {
      out.push(row.2)
    }
    return Ok(reply(200, Json::array(out)))
  }
  extra.sort_by((left, right) => {
    let order = right.ts.compare(left.ts)
    if order != 0 {
      order
    } else {
      left.session.compare(right.session)
    }
  })
  for record in extra {
    let (status, _diagnostics) = launched_view(state, record)
    let row = Json::object({
      "session": Json::string(record.session),
      "status": Json::string(status),
      "turns": json_u64(0UL),
      "cost_usd": json_cost(0.0),
      "task": Json::string(record.task),
      "owner": json_opt_string(record.owner),
    })
    rows.push((record.ts.reinterpret_as_uint64(), record.session, row))
  }
  rows.sort_by((left, right) => {
    let order = right.0.compare(left.0)
    if order != 0 {
      order
    } else {
      left.1.compare(right.1)
    }
  })
  let out : Array[@json.Json] = []
  for row in rows {
    out.push(row.2)
  }
  Ok(reply(200, Json::array(out)))
}

///|
/// `GET /api/sessions/{id}` — meta.json plus the summary, launch-record fields and
/// capabilities; a launch-only session is answered from its launch record.
async fn handle_detail(
  state : ServerState,
  id : String,
) -> Result[ApiReply, ApiError] {
  let (session_opt, record_opt) = match resolve_session(state, id) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let owner = match record_opt {
    Some(record) => record.owner
    None => None
  }
  let backend = match record_opt {
    Some(record) => Some(record.backend)
    None => None
  }
  let model_endpoint = match record_opt {
    Some(record) => record.model_endpoint
    None => None
  }
  let meta_opt = match session_opt {
    Some(session) => Some(session.meta())
    None => None
  }
  let launch_only = match meta_opt {
    Some(meta) => meta.session.length() == 0
    None => true
  }
  let launch_record = if launch_only { record_opt } else { None }
  match launch_record {
    Some(record) => {
      // No meta.json yet, but the console's own launch record proves it started this
      // session: show it from the record and ask the launcher what happened.
      let (status, diagnostics) = launched_view(state, record)
      let running = match session_opt {
        Some(session) => session.is_running()
        None => false
      }
      let has_local_dir = path_is_directory(
        @core.join_path(@core.join_path(state.config.home, "sessions"), id),
      )
      let capabilities = session_capabilities(
        state,
        Some(record),
        running,
        has_local_dir,
      )
      let subtasks = match session_opt {
        Some(session) => task_views(session)
        None => []
      }
      let fields : Map[String, @json.Json] = {
        "session": Json::string(id),
        "task": Json::string(record.task),
        "status": Json::string(status),
        "turns": json_u64(0UL),
        "in_tokens": json_u64(0UL),
        "out_tokens": json_u64(0UL),
        "cached_tokens": json_u64(0UL),
        "cost_usd": json_cost(0.0),
        "started": Json::string("epoch:" + record.ts.to_string()),
        "finished": Json::null(),
        "summary": Json::null(),
        "running": json_bool(running),
        "owner": json_opt_string(owner),
        "backend": json_opt_string(backend),
        "capabilities": capabilities_json(capabilities),
        "harness": Json::null(),
        "component_sha256": Json::null(),
        "subtasks": Json::array(subtasks),
      }
      match model_endpoint {
        Some(endpoint) => fields["model_endpoint"] = endpoint.to_json()
        None => ()
      }
      match diagnostics {
        Some(value) => fields["diagnostics"] = value.to_json()
        None => ()
      }
      Ok(reply(200, Json::object(fields)))
    }
    None => {
      // A directory with no meta.json and no launch record keeps the default-meta answer.
      let session = match session_opt {
        Some(session) => session
        None => return Err(not_found_session(id))
      }
      let meta = match meta_opt {
        Some(meta) => meta
        None => @session.Meta::new()
      }
      let running = session.is_running()
      let status = if meta.status == "running" && !running {
        "stopped"
      } else {
        meta.status
      }
      let has_local_dir = path_is_directory(
        @core.join_path(
          @core.join_path(state.config.home, "sessions"),
          session.id(),
        ),
      )
      let capabilities = session_capabilities(
        state, record_opt, running, has_local_dir,
      )
      let diagnostics = match record_opt {
        Some(record) => record_diagnostics(state, record)
        None => None
      }
      let fields : Map[String, @json.Json] = {
        "session": Json::string(session.id()),
        "task": Json::string(meta.task),
        "status": Json::string(status),
        "turns": json_u64(meta.turns),
        "in_tokens": json_u64(meta.in_tokens),
        "out_tokens": json_u64(meta.out_tokens),
        "cached_tokens": json_u64(meta.cached_tokens),
        "cost_usd": json_cost(meta.cost_usd),
        "started": Json::string(meta.started),
        "finished": json_opt_string(meta.finished),
        "summary": json_opt_string(meta.summary),
        "running": json_bool(running),
        "owner": json_opt_string(owner),
        "backend": json_opt_string(backend),
        "capabilities": capabilities_json(capabilities),
        "harness": json_opt_string(meta.harness),
        "component_sha256": json_opt_string(meta.component_sha256),
        "subtasks": Json::array(task_views(session)),
      }
      match model_endpoint {
        Some(endpoint) => fields["model_endpoint"] = endpoint.to_json()
        None => ()
      }
      match diagnostics {
        Some(value) => fields["diagnostics"] = value.to_json()
        None => ()
      }
      Ok(reply(200, Json::object(fields)))
    }
  }
}

///|
/// `POST /api/sessions` — start a session through the configured launcher.
async fn handle_create(
  state : ServerState,
  req : @moonback.Request,
  identity : @core.Identity,
) -> Result[ApiReply, ApiError] {
  if state.config.launcher.backend is @core.LauncherBackend::NoLauncher {
    return Err(api_error(501, @launcher.no_launcher_message()))
  }
  let prefix = "body must be a JSON object with a \"task\" string and optional \"session\" and \"model\" strings"
  let raw = match read_json_body(req, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let (task, session, model, allow_shell, allow_forge, request_id) = match
    extract_create_payload(raw, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // A repeat of an intake request that this console already accepted is answered from
  // its launch record before quota, validation or any start: the session exists, so
  // nothing is started, recorded or charged again.
  match request_id {
    Some(value) => {
      match validate_request_id(value) {
        Err(error) => return Err(error)
        Ok(_) => ()
      }
      match @launcher.find_by_request_id(state.config.home, value) {
        Ok(Some(record)) => return Ok(reply(201, replayed_handle_json(record)))
        Ok(None) => ()
        Err(error) =>
          return Err(
            api_error(500, "could not read the launch records: " + error),
          )
      }
    }
    None => ()
  }
  match validate_task(task) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  match session {
    Some(id) =>
      match @core.validate_session_id(id) {
        Err(error) =>
          return Err(
            api_error(
              400,
              "session id " + rust_quote(id) + " is invalid: " + error.message(),
            ),
          )
        Ok(_) => ()
      }
    None => ()
  }
  match model {
    Some(value) =>
      match validate_model(value) {
        Err(error) => return Err(error)
        Ok(_) => ()
      }
    None => ()
  }
  match enforce_session_quota(state, identity.user) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  match enforce_spend_quota(state, identity.user) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  match session {
    Some(id) =>
      match reject_existing_session(state, id) {
        Err(error) => return Err(error)
        Ok(_) => ()
      }
    None => ()
  }
  let spec = @launcher.SessionSpec::{
    task,
    session,
    workspace: None,
    model,
    max_cost_usd: None,
    owner: Some(identity.user),
    session_token: "",
    grants: {
      let grants = @launcher.SessionGrants::new()
      grants.shell = allow_shell
      grants.forge = allow_forge
      grants
    },
    request_id,
  }
  let requested = session
  // The launched session mounts <home>/mcp/catalog.json; pick up a registry change first so
  // the new session and its gateway see the current tools without a console restart.
  refresh_mcp_registry(state)
  match state.launcher.start(spec) {
    Ok(handle) => {
      @core.record(
        state.config.home,
        identity.user,
        @core.ACTION_LAUNCH,
        handle.session,
        true,
      )
      Ok(reply(201, session_handle_json(handle)))
    }
    Err(error) => {
      // A failed start wrote no session record; a caller-supplied id still identifies it.
      match requested {
        Some(id) =>
          @core.record(
            state.config.home,
            identity.user,
            @core.ACTION_LAUNCH,
            id,
            false,
          )
        None => ()
      }
      Err(api_error(500, "could not start the session: " + error))
    }
  }
}

///|
/// `DELETE /api/sessions/{id}` — stop a session this console started.
async fn handle_delete(
  state : ServerState,
  identity : @core.Identity,
  id : String,
) -> Result[ApiReply, ApiError] {
  if state.config.launcher.backend is @core.LauncherBackend::NoLauncher {
    return Err(api_error(501, @launcher.no_launcher_message()))
  }
  match check_id(id) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let record = match @launcher.read_launch(state.config.home, id) {
    Ok(value) => value
    Err(error) =>
      return Err(api_error(500, "could not read the launch record: " + error))
  }
  let record = match record {
    Some(record) => record
    None => {
      // An id with no directory is a 404; a directory with no record is a 409.
      if !path_is_directory(
          @core.join_path(@core.join_path(state.config.home, "sessions"), id),
        ) {
        return Err(not_found_session(id))
      }
      return Err(
        api_error(
          409,
          "session " +
          rust_quote(id) +
          " was not started by this console, so it cannot be stopped here: only sessions with a launch record in " +
          @core.join_path(state.config.home, @launcher.launches_file) +
          " are ours to remove",
        ),
      )
    }
  }
  let handle = match @launcher.handle_for_backend(id, record.backend) {
    Ok(handle) => handle
    Err(error) =>
      return Err(api_error(400, "could not build a handle: " + error))
  }
  let outcome = state.launcher.stop(handle)
  @core.record(
    state.config.home,
    identity.user,
    @core.ACTION_STOP,
    id,
    outcome is Ok(_),
  )
  match outcome {
    Err(error) =>
      return Err(
        api_error(
          500,
          "could not stop session " + rust_quote(id) + ": " + error,
        ),
      )
    Ok(_) => ()
  }
  match @launcher.record_stop(state.config.home, record) {
    Err(error) =>
      eprintln(
        "limes-console: warning: session " +
        rust_quote(id) +
        " was stopped but its stop marker could not be recorded in " +
        @core.join_path(state.config.home, @launcher.launches_file) +
        ": " +
        error,
      )
    Ok(_) => ()
  }
  let stopped : Array[@json.Json] = []
  for container in handle.containers {
    stopped.push(Json::string(container))
  }
  Ok(
    reply(
      200,
      Json::object({
        "backend": Json::string(record.backend),
        "ok": Json::boolean(true),
        "session": Json::string(id),
        "stopped": Json::array(stopped),
      }),
    ),
  )
}

///|
/// `GET /api/sessions/{id}/events?since=N` — the timeline, paged by absolute seq.
async fn handle_events(
  state : ServerState,
  req : @moonback.Request,
  id : String,
) -> Result[ApiReply, ApiError] {
  let mut since_raw : String? = None
  for pair in req.query().iter() {
    let (name, value) = pair
    if name == "since" {
      since_raw = Some(value)
    }
  }
  let since : Int32? = match since_raw {
    None => None
    Some(raw) =>
      match parse_u64(raw) {
        Some(value) => Some(since_to_int(value))
        None =>
          return Err(
            api_error(
              400,
              "since must be a non-negative integer, got " + rust_quote(raw),
            ),
          )
      }
  }
  let (session_opt, _record) = match resolve_session(state, id) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let events = match session_opt {
    Some(session) => session.timeline(since)
    None => []
  }
  Ok(reply(200, Json::array(event_rows(events))))
}

///|
/// `POST /api/sessions/{id}/messages` — append one line to the human's inbox.
async fn handle_messages(
  state : ServerState,
  req : @moonback.Request,
  identity : @core.Identity,
  id : String,
) -> Result[ApiReply, ApiError] {
  // Body parse + message validation come before visibility: a malformed message is a 400
  // even for an id that does not exist (the Rust extractor order).
  let prefix = "body must be a JSON object with a \"text\" string"
  let raw = match read_json_body(req, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let (text, request_id) = match extract_message_payload(raw, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match validate_message(text) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  match request_id {
    Some(value) =>
      match validate_request_id(value) {
        Err(error) => return Err(error)
        Ok(_) => ()
      }
    None => ()
  }
  match check_id(id) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let records = launch_records(state)
  let record = records.get(id)
  let backend = match record {
    Some(record) => Some(record.backend)
    None => None
  }
  let is_k8s = match backend {
    Some(backend) => backend == "k8s"
    None => false
  }
  if is_k8s {
    let record = match record {
      Some(record) => record
      None => return Err(not_found_session(id))
    }
    if record.stopped_at is Some(_) {
      return Err(
        api_error(
          409,
          "session " +
          rust_quote(id) +
          " is marked stopped: its Kubernetes Pod was stopped, so there is no running session to message. Start a new session instead.",
        ),
      )
    }
    let configured = state.config.launcher.human_pvc
    let claim = record.human_claim
    let claim_ok = match (claim, configured) {
      (Some(claim), Some(configured)) => claim == configured
      _ => false
    }
    if !claim_ok {
      let why = match (claim, configured) {
        (None, _) =>
          "its launch record has no human_claim: LIMES_LAUNCHER_HUMAN_PVC was not set when it launched, so the Pod's /human channel is a private emptyDir"
        (Some(claim), None) =>
          "its launch record has human_claim " +
          rust_quote(claim) +
          ", but this console has LIMES_LAUNCHER_HUMAN_PVC unset"
        (Some(claim), Some(configured)) =>
          "its launch record has human_claim " +
          rust_quote(claim) +
          ", but this console's LIMES_LAUNCHER_HUMAN_PVC is " +
          rust_quote(configured) +
          "; the console can only write a claim it shares with the Pod"
      }
      return Err(
        api_error(
          501,
          "session " +
          rust_quote(id) +
          " runs as a Kubernetes Pod and its human channel is not reachable from this console: " +
          why +
          ". Set LIMES_LAUNCHER_HUMAN_PVC to the same claim for both the console and the Pod at launch (and launch a new session); until then this session can be stopped, not talked to.",
        ),
      )
    }
  }
  let is_socket = state.config.launcher.backend is @core.LauncherBackend::Socket
  let is_local_record = match backend {
    Some(value) => value == "local"
    None => false
  }
  if is_socket && is_local_record {
    let record = match record {
      Some(value) => value
      None => return Err(not_found_session(id))
    }
    if record.stopped_at is Some(_) {
      return Err(
        api_error(
          409,
          "session " +
          rust_quote(id) +
          " is marked stopped: its containers were removed. Start a new session instead.",
        ),
      )
    }
    let (current, _dir) = match open_session(state, id) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    if !current.is_running() {
      // A finished socket session can continue with its next task on the same session
      // directory. A running session keeps the inbox path below unchanged.
      // A key already recorded for this session is a replay: no continue, no audit row.
      match request_id {
        Some(key) =>
          if @session.find_human_request(state.config.home, id, key) {
            return Ok(
              reply(
                200,
                Json::object({
                  "ok": Json::boolean(true),
                  "replayed": Json::boolean(true),
                }),
              ),
            )
          }
        None => ()
      }
      let handle = match @launcher.handle_for_backend(id, record.backend) {
        Ok(value) => value
        Err(error) =>
          return Err(
            api_error(
              500,
              "could not build a handle to continue session " +
              rust_quote(id) +
              ": " +
              error,
            ),
          )
      }
      let outcome = state.launcher.continue_session(handle, text, record.owner)
      @core.record(
        state.config.home,
        identity.user,
        @core.ACTION_MESSAGE,
        id,
        outcome is Ok(_),
      )
      match outcome {
        Err(error) =>
          return Err(
            api_error(
              500,
              "could not continue session " + rust_quote(id) + ": " + error,
            ),
          )
        Ok(_) => ()
      }
      match request_id {
        Some(key) =>
          match @session.record_human_request(state.config.home, id, key) {
            Err(error) =>
              return Err(
                api_error(
                  500,
                  "session " +
                  rust_quote(id) +
                  " was continued, but its request_id was not recorded: " +
                  error,
                ),
              )
            Ok(_) => ()
          }
        None => ()
      }
      return Ok(
        reply(
          200,
          Json::object({
            "ok": Json::boolean(true),
            "continued": Json::boolean(true),
          }),
        ),
      )
    }
  }
  match backend {
    None =>
      match open_session(state, id) {
        Err(error) => return Err(error)
        Ok(_) => ()
      }
    Some(_) => ()
  }
  // Check the session's intake sidecar before any side effect (the human dir on the
  // shared-claim path, the inbox append and the audit row). A recorded key is a replay.
  match request_id {
    Some(key) =>
      if @session.find_human_request(state.config.home, id, key) {
        return Ok(
          reply(
            200,
            Json::object({
              "ok": Json::boolean(true),
              "replayed": Json::boolean(true),
            }),
          ),
        )
      }
    None => ()
  }
  if is_k8s {
    match @launcher.ensure_human_dir(state.config.home, id) {
      Err(error) =>
        return Err(
          api_error(
            500,
            "could not prepare the shared human channel for session " +
            rust_quote(id) +
            ": " +
            error,
          ),
        )
      Ok(_) => ()
    }
  }
  let outcome = @session.send_human(state.config.home, id, text)
  @core.record(
    state.config.home,
    identity.user,
    @core.ACTION_MESSAGE,
    id,
    outcome is Ok(_),
  )
  match outcome {
    Err(error) =>
      return Err(api_error(500, "could not write the human inbox: " + error))
    Ok(_) => ()
  }
  // The inbox line is already written (and audited as ok); record the key afterwards.
  // A sidecar failure is loud and says the message was written: at-least-once, so a
  // retry may duplicate it.
  match request_id {
    Some(key) =>
      match @session.record_human_request(state.config.home, id, key) {
        Err(error) =>
          return Err(
            api_error(
              500,
              "the message was written to the human inbox, but its request_id was not recorded: " +
              error,
            ),
          )
        Ok(_) => ()
      }
    None => ()
  }
  Ok(reply(200, Json::object({ "ok": Json::boolean(true) })))
}

///|
/// `POST /api/sessions/{id}/stop` — ask the running host to stop the command in flight.
///
/// Three paths: a Kubernetes Pod answers 501 (its PID namespace is unreachable); the
/// socket launcher signals the agent container through the Engine API
/// (`kill?signal=SIGUSR1`, where `limes` is PID 1); the legacy host-CLI local backend
/// signals the host named by `<session>/host.pid` (and CLI-started sessions keep that
/// path). The action is recorded in the console audit either way.
async fn handle_stop(
  state : ServerState,
  identity : @core.Identity,
  id : String,
) -> Result[ApiReply, ApiError] {
  match check_id(id) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let records = launch_records(state)
  let record = records.get(id)
  let backend = match record {
    Some(record) => Some(record.backend)
    None => None
  }
  let is_k8s = match backend {
    Some(backend) => backend == "k8s"
    None => false
  }
  if is_k8s {
    return Err(
      api_error(
        501,
        "session " +
        rust_quote(id) +
        " runs as a Kubernetes Pod: soft stop needs the host process inside the Pod's PID namespace, which the console cannot reach. Use DELETE /api/sessions/" +
        id +
        " to stop the session itself.",
      ),
    )
  }
  if state.config.launcher.backend is @core.LauncherBackend::Socket {
    let record = match record {
      Some(record) => record
      None =>
        return Err(
          api_error(
            409,
            "session " +
            rust_quote(id) +
            " has no launch record in " +
            @core.join_path(state.config.home, @launcher.launches_file) +
            ", so the socket launcher does not know its agent container; soft stop only works for sessions this console started. Use DELETE /api/sessions/" +
            id +
            " to stop the session itself.",
          ),
        )
    }
    // Verify the record is a local one and derive the deterministic names, then prefer
    // the agent container the launch recorded (the fallback covers older records).
    let handle = match @launcher.handle_for_backend(id, record.backend) {
      Ok(value) => value
      Err(error) =>
        return Err(api_error(400, "could not build a handle: " + error))
    }
    let agent = if record.containers.length() > 0 {
      record.containers[0]
    } else {
      handle.containers[0]
    }
    let stop_handle = @launcher.SessionHandle::{
      session: handle.session,
      backend: handle.backend,
      containers: [agent],
      runtime: handle.runtime,
    }
    let outcome = state.launcher.soft_stop(stop_handle)
    @core.record(
      state.config.home,
      identity.user,
      @core.ACTION_STOP,
      id,
      outcome is Ok(_),
    )
    match outcome {
      Err(error) =>
        return Err(
          api_error(409, "could not stop the command in flight: " + error),
        )
      Ok(_) => ()
    }
    return Ok(reply(200, Json::object({ "ok": Json::boolean(true) })))
  }
  // Legacy host-CLI local backend (and sessions started outside the console): the host
  // publishes its pid in the session directory, and request_stop sends SIGUSR1 to it.
  let (session, _dir) = match open_session(state, id) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let outcome = session.request_stop()
  @core.record(
    state.config.home,
    identity.user,
    @core.ACTION_STOP,
    id,
    outcome is Ok(_),
  )
  match outcome {
    Err(error) =>
      return Err(
        api_error(409, "could not stop the command in flight: " + error),
      )
    Ok(_) => ()
  }
  Ok(reply(200, Json::object({ "ok": Json::boolean(true) })))
}

///|
/// `GET /api/tools` — the read-only tool-artifact metadata the operator registry declares:
/// name, version, description, runtime, schemas, digests, visibility and per-session
/// allowlist. Never a server URL, credential or secret path; the console does not execute or
/// spawn a tool. Auth, 404 and 405 come from the generic dispatch. A changed registry file is
/// reloaded before the list is built.
async fn handle_tools(state : ServerState) -> Result[ApiReply, ApiError] {
  refresh_mcp_registry(state)
  Ok(reply(200, state.mcp.tools_json()))
}

///|
/// `GET /api/retention` — what the next sweep would remove.
fn handle_retention(state : ServerState) -> Result[ApiReply, ApiError] {
  let days = state.config.retention_days
  let now = @core.now_seconds()
  let candidates = @core.candidates(state.config.home, days, now)
  let items : Array[@json.Json] = []
  for candidate in candidates {
    items.push(
      Json::object({
        "session": Json::string(candidate.session),
        "path": Json::string(candidate.path),
        "last_modified": json_u64(candidate.last_modified),
        "age_days": json_u64(candidate.age_days),
        "bytes": json_u64(candidate.bytes),
      }),
    )
  }
  let root = @core.join_path(state.config.home, @core.EPHEMERAL_DIR)
  Ok(
    reply(
      200,
      Json::object({
        "candidates": Json::array(items),
        "cutoff": json_u64(@core.cutoff_for(days, now)),
        "days": json_u64(days),
        "enabled": json_bool(days > 0UL),
        "root": Json::string(root),
      }),
    ),
  )
}

///|
/// `POST /api/retention/prune` — run the sweep now.
fn handle_retention_prune(state : ServerState) -> Result[ApiReply, ApiError] {
  let days = state.config.retention_days
  let now = @core.now_seconds()
  let report = @core.prune(state.config.home, days, now)
  @core.log_report(report)
  Ok(
    reply(
      200,
      Json::object({
        "bytes_freed": json_u64(report.bytes_freed),
        "cutoff": json_u64(report.cutoff),
        "days": json_u64(report.days),
        "errors": json_string_array(report.errors),
        "removed": json_string_array(report.removed),
      }),
    ),
  )
}
