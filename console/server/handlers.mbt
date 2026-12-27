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
/// One entry of the optional `sources` array of `POST /api/sessions`: an uploaded file
/// (`kind: "upload"`, `upload_id`) or a git repository (`kind: "git"`, `url`, `ref?`).
/// The shape is parsed before replay/validation so a malformed request is still a 400,
/// while semantic checks (unknown kind, mixed uploads+git, URL/ref validation, project
/// existence) wait for the request to be a real create.
priv struct CreateSource {
  kind : String
  upload_id : String?
  url : String?
  ref : String?
}

///|
/// The parsed `POST /api/sessions` body (existing fields plus P1a/P1b `sources` and
/// `project_id`).
priv struct CreatePayload {
  task : String
  session : String?
  model : String?
  /// Optional provider chosen before launch: the console writes the per-session override
  /// before starting the session, so the gateway's first lease already uses it.
  provider : String?
  allow_shell : Bool
  allow_forge : Bool
  request_id : String?
  project_id : String?
  sources : Array[CreateSource]
}

///|
fn extract_create_payload(
  json : @json.Json,
  prefix : String,
) -> Result[CreatePayload, ApiError] {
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
      let provider = match optional_string_field(fields, "provider", prefix) {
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
      let project_id = match
        optional_string_field(fields, "project_id", prefix) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      let sources : Array[CreateSource] = match fields.get("sources") {
        None | Some(@json.Json::Null) => []
        Some(@json.Json::Array(items)) => {
          let out : Array[CreateSource] = []
          let mut index = 0
          for item in items {
            let at = "sources[" + index.to_string() + "]"
            match item {
              @json.Json::Object(entry) => {
                let kind = match entry.get("kind") {
                  Some(@json.Json::String(value)) => value
                  Some(_) =>
                    return Err(
                      api_reject(
                        prefix,
                        "Failed to deserialize the JSON body into the target type: " +
                        at +
                        ".kind: invalid type, expected a string",
                      ),
                    )
                  None =>
                    return Err(
                      api_reject(
                        prefix,
                        "Failed to deserialize the JSON body into the target type: " +
                        at +
                        ": missing field `kind`",
                      ),
                    )
                }
                let upload_id = match entry.get("upload_id") {
                  None | Some(@json.Json::Null) => None
                  Some(@json.Json::String(value)) => Some(value)
                  Some(_) =>
                    return Err(
                      api_reject(
                        prefix,
                        "Failed to deserialize the JSON body into the target type: " +
                        at +
                        ".upload_id: invalid type, expected a string",
                      ),
                    )
                }
                let url = match entry.get("url") {
                  None | Some(@json.Json::Null) => None
                  Some(@json.Json::String(value)) => Some(value)
                  Some(_) =>
                    return Err(
                      api_reject(
                        prefix,
                        "Failed to deserialize the JSON body into the target type: " +
                        at +
                        ".url: invalid type, expected a string",
                      ),
                    )
                }
                let ref : String? = match entry.get("ref") {
                  None | Some(@json.Json::Null) => None
                  Some(@json.Json::String(value)) => Some(value)
                  Some(_) =>
                    return Err(
                      api_reject(
                        prefix,
                        "Failed to deserialize the JSON body into the target type: " +
                        at +
                        ".ref: invalid type, expected a string",
                      ),
                    )
                }
                out.push(CreateSource::{ kind, upload_id, url, ref, })
              }
              _ =>
                return Err(
                  api_reject(
                    prefix,
                    "Failed to deserialize the JSON body into the target type: " +
                    at +
                    ": invalid type, expected an object",
                  ),
                )
            }
            index += 1
          }
          out
        }
        Some(_) =>
          return Err(
            api_reject(
              prefix, "Failed to deserialize the JSON body into the target type: sources: invalid type, expected a sequence",
            ),
          )
      }
      Ok({
        task,
        session,
        model,
        provider,
        allow_shell,
        allow_forge,
        request_id,
        project_id,
        sources,
      })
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
/// The error prefix for `sources` validation (same `body must be ... (reason)` shape as
/// the other create fields).
const SOURCES_PREFIX : String = "body \"sources\" must be an array of {\"kind\":\"upload\",\"upload_id\":\"...\"} objects"

///|
/// Validate the `sources` array of a create request *before* anything is written: every
/// upload exists, is complete and unexpired; names normalize and do not collide; count
/// and total bytes fit the limits; then the launcher's own validator confirms the same
/// rules. Returns the requests to materialize. Nothing is staged or removed here.
async fn prepare_source_requests(
  state : ServerState,
  sources : Array[CreateSource],
) -> Result[Array[@launcher.SourceRequest], ApiError] {
  let home = state.config.home
  let limits = match file_limits() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let requests : Array[@launcher.SourceRequest] = []
  let names : Map[String, Bool] = Map([])
  let mut total : Int64 = 0
  let mut index = 0
  for source in sources {
    let at = "sources[" + index.to_string() + "]"
    let upload_id = match source.upload_id {
      Some(value) =>
        if is_blank(value) {
          return Err(
            api_reject(SOURCES_PREFIX, at + ": upload_id must not be blank"),
          )
        } else {
          value
        }
      None =>
        return Err(
          api_reject(
            SOURCES_PREFIX,
            at + ": upload_id is required for kind \"upload\"",
          ),
        )
    }
    match check_upload_id(upload_id) {
      Ok(_) => ()
      Err(error) =>
        return Err(api_reject(SOURCES_PREFIX, at + ": " + error.message))
    }
    let info = match @launcher.upload_get(home, upload_id) {
      Ok(Some(info)) => info
      Ok(None) =>
        return Err(
          api_error(400, at + ": no upload with id " + rust_quote(upload_id)),
        )
      Err(error) =>
        return Err(
          api_error(
            500,
            "could not read upload " + rust_quote(upload_id) + ": " + error,
          ),
        )
    }
    if info.state != "complete" {
      return Err(
        api_error(
          400,
          at +
          ": upload " +
          rust_quote(upload_id) +
          " is still pending; finish PUT /api/uploads/" +
          upload_id +
          "/content before creating the session",
        ),
      )
    }
    if info.expires_at <= @launcher.now_seconds() {
      return Err(
        api_error(
          400,
          at +
          ": upload " +
          rust_quote(upload_id) +
          " has expired; upload the file again",
        ),
      )
    }
    let name = match @launcher.normalize_relative_path(info.name) {
      Ok(value) => value
      Err(error) => return Err(api_reject(SOURCES_PREFIX, at + ": " + error))
    }
    match names.get(name) {
      Some(_) =>
        return Err(
          api_error(
            409,
            "duplicate source path " +
            rust_quote("sources/" + name) +
            ": two attached files normalize to the same target",
          ),
        )
      None => ()
    }
    names[name] = true
    total += info.bytes
    requests.push(@launcher.SourceRequest::{ upload_id, name, })
    index += 1
  }
  if requests.length() > limits.max_sources {
    return Err(
      api_error(
        409,
        "a session can attach at most " +
        limits.max_sources.to_string() +
        " files (LIMES_MAX_SOURCES), got " +
        requests.length().to_string(),
      ),
    )
  }
  if total > limits.max_session_source_bytes {
    return Err(
      api_error(
        413,
        "the attached files total " +
        total.to_string() +
        " bytes; the limit is " +
        limits.max_session_source_bytes.to_string() +
        " bytes (LIMES_MAX_SESSION_SOURCE_BYTES)",
      ),
    )
  }
  match @launcher.validate_sources(home, requests, limits) {
    Ok(_) => ()
    Err(error) => return Err(map_source_validation_error(error))
  }
  Ok(requests)
}

///|
/// Only a session created with `allow_shell: true` can read its attached files: the five
/// guest imports expose the workspace only through shell commands.
const SOURCES_NEED_SHELL : String = "files are read through shell commands; create the session with \"allow_shell\": true (the console's \"Run commands\" toggle) or remove the files"

///|
/// The source mode a create request resolves to after replay and semantic validation:
/// plain (no seed), uploads, one git repository, or a project.
priv enum CreateSourceMode {
  SourceNone
  SourceUploads(Array[@launcher.SourceRequest])
  SourceGit(String, String?)
  SourceProject(@repo.ProjectRecord)
}

///|
/// Map a repository/project materialization error. Invalid URLs/refs, clone/auth/remote
/// failures and a missing project are 400; seed conflicts are 409; seed-size limits are
/// 413; missing git, token-file configuration and DB/human-channel failures are 500.
fn map_repo_materialize_error(error : String) -> ApiError {
  if @launcher.is_too_large_error(error) {
    api_error(413, error)
  } else if @launcher.is_conflict_error(error) {
    api_error(409, error)
  } else if @launcher.is_git_input_error(error) ||
    @launcher.is_git_clone_failure(error) ||
    @launcher.is_not_found_error(error) {
    api_error(400, error)
  } else {
    api_error(500, "could not materialize the repository source: " + error)
  }
}

///|
/// Validate the source-bearing part of a create request after replay: `project_id` and
/// `sources` are mutually exclusive; a source is either uploads or exactly one git
/// repository (mixed uploads+git is refused); a git URL/ref and the project are validated
/// before any capability or filesystem work. Uploads, git and projects all require the
/// files capability and explicit shell consent (the same tool-first refusal). Returns the
/// resolved mode; nothing is materialized here.
async fn resolve_create_source_mode(
  state : ServerState,
  sources : Array[CreateSource],
  project_id : String?,
  allow_shell : Bool,
) -> Result[CreateSourceMode, ApiError] {
  let home = state.config.home
  match (project_id, sources.length() > 0) {
    (Some(_), true) =>
      return Err(
        api_error(
          400, "project_id cannot be combined with sources; create the session from a project or from sources, not both",
        ),
      )
    (Some(id), false) => {
      let project = match load_project(home, id) {
        Ok(Some(value)) => value
        Ok(None) =>
          return Err(
            api_error(400, "project " + rust_quote(id) + " does not exist"),
          )
        Err(error) =>
          return Err(api_error(500, "could not read the project: " + error))
      }
      if !files_available(state.config) {
        return Err(api_error(400, files_unavailable_message(state.config)))
      }
      if !allow_shell {
        return Err(api_error(400, SOURCES_NEED_SHELL))
      }
      Ok(SourceProject(project))
    }
    (None, false) => Ok(SourceNone)
    (None, true) => {
      let uploads : Array[CreateSource] = []
      let git_sources : Array[CreateSource] = []
      let mut index = 0
      for source in sources {
        let at = "sources[" + index.to_string() + "]"
        if source.kind == "upload" {
          uploads.push(source)
        } else if source.kind == "git" {
          git_sources.push(source)
        } else {
          return Err(
            api_error(
              400,
              at +
              ": sources kind " +
              rust_quote(source.kind) +
              " is not supported; use \"upload\" or \"git\"",
            ),
          )
        }
        index += 1
      }
      if uploads.length() > 0 && git_sources.length() > 0 {
        return Err(
          api_error(
            400, "sources cannot mix a git repository with uploads; use one repository or uploads",
          ),
        )
      }
      if git_sources.length() > 1 {
        return Err(
          api_error(
            400,
            "sources may contain at most one git repository; got " +
            git_sources.length().to_string(),
          ),
        )
      }
      if !files_available(state.config) {
        return Err(api_error(400, files_unavailable_message(state.config)))
      }
      if !allow_shell {
        return Err(api_error(400, SOURCES_NEED_SHELL))
      }
      if git_sources.length() == 1 {
        let source = git_sources[0]
        let raw_url = match source.url {
          Some(value) => value
          None =>
            return Err(
              api_error(
                400, "sources[0]: a git source needs a \"url\" string (the repository URL)",
              ),
            )
        }
        let url = match @launcher.validate_git_url(raw_url) {
          Ok(value) => value
          Err(error) => return Err(api_error(400, error))
        }
        let ref : String? = match source.ref {
          Some(value) =>
            match @launcher.validate_git_ref(value) {
              Ok(normalized) => normalized
              Err(error) => return Err(api_error(400, error))
            }
          None => None
        }
        Ok(SourceGit(url, ref))
      } else {
        let requests = match prepare_source_requests(state, uploads) {
          Ok(value) => value
          Err(error) => return Err(error)
        }
        Ok(SourceUploads(requests))
      }
    }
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
    let row : Map[String, @json.Json] = {
      "session": Json::string(id),
      "status": Json::string(status),
      "turns": json_u64(info.meta.turns),
      "cost_usd": json_cost(info.meta.cost_usd),
      "task": Json::string(info.meta.task),
      "owner": json_opt_string(owner),
    }
    match records.get(id) {
      Some(record) =>
        match record.project_id {
          Some(project_id) => row["project_id"] = Json::string(project_id)
          None => ()
        }
      None => ()
    }
    rows.push((started_sort_seconds(info.meta.started), id, Json::object(row)))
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
    let row : Map[String, @json.Json] = {
      "session": Json::string(record.session),
      "status": Json::string(status),
      "turns": json_u64(0UL),
      "cost_usd": json_cost(0.0),
      "task": Json::string(record.task),
      "owner": json_opt_string(record.owner),
    }
    match record.project_id {
      Some(project_id) => row["project_id"] = Json::string(project_id)
      None => ()
    }
    rows.push(
      (record.ts.reinterpret_as_uint64(), record.session, Json::object(row)),
    )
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
      match record.project_id {
        Some(project_id) => fields["project_id"] = Json::string(project_id)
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
      match record_opt {
        Some(record) =>
          match record.project_id {
            Some(project_id) => fields["project_id"] = Json::string(project_id)
            None => ()
          }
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
  let payload = match extract_create_payload(raw, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let task = payload.task
  let session = payload.session
  let model = payload.model
  let provider : String? = match payload.provider {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() == 0 {
        return Err(
          api_error(
            400, "provider must be a provider name string or null/omitted",
          ),
        )
      }
      Some(trimmed)
    }
    None => None
  }
  let allow_shell = payload.allow_shell
  let allow_forge = payload.allow_forge
  let request_id = payload.request_id
  let project_id = payload.project_id
  let sources = payload.sources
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
  match provider {
    Some(name) =>
      match @repo.get_provider(state.config.home, name) {
        Ok(Some(row)) =>
          if !row.enabled {
            @core.record(
              state.config.home,
              identity.user,
              @core.ACTION_PROVIDER_UPDATE,
              match session {
                Some(id) => id
                None => ""
              },
              false,
            )
            return Err(
              api_error(409, "provider " + rust_quote(name) + " is disabled"),
            )
          }
        Ok(None) => {
          @core.record(
            state.config.home,
            identity.user,
            @core.ACTION_PROVIDER_UPDATE,
            match session {
              Some(id) => id
              None => ""
            },
            false,
          )
          return Err(api_error(404, "no provider named " + rust_quote(name)))
        }
        Err(error) =>
          return Err(api_error(500, "could not read provider: " + error))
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
  // Resolve and validate the source mode after replay and the existing create checks:
  // uploads, one git repository, or one project (mutually exclusive); URL/ref/project
  // validation comes before any capability or filesystem work. Git/project sessions require
  // the same files capability and explicit shell consent as file sessions.
  let mode = match
    resolve_create_source_mode(state, sources, project_id, allow_shell) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let requests : Array[@launcher.SourceRequest] = match mode {
    SourceUploads(value) => value
    _ => []
  }
  let has_seed = match mode {
    SourceNone => false
    _ => true
  }
  // Resolve the session id before materializing and before launch: the seed/source rows
  // and the per-session MCP catalog are written under the resolved id, and the session
  // that starts must be the one they were written for. The server generates an omitted id
  // (the same generator the launcher uses) so the catalog can be written before launch.
  let resolved_session : String? = Some(
    match session {
      Some(id) => id
      None => @launcher.generate_session_id()
    },
  )
  let home = state.config.home
  let mut created_workspace = false
  match mode {
    SourceNone => ()
    SourceUploads(_) => {
      let session_id = match resolved_session {
        Some(id) => id
        None => ""
      }
      let workspace_dir = @core.join_path(
        @core.join_path(home, "workspaces"),
        session_id,
      )
      created_workspace = !path_is_directory(workspace_dir)
      let limits = match file_limits() {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      match @launcher.materialize_sources(home, session_id, requests, limits) {
        Ok(_) => ()
        Err(error) => {
          let _ = @launcher.rollback_materialized_sources(
            home, session_id, created_workspace,
          )
          @core.record(
            home,
            identity.user,
            @core.ACTION_ATTACH,
            session_id,
            false,
          )
          return Err(map_materialize_error(error))
        }
      }
    }
    SourceGit(url, ref) => {
      let session_id = match resolved_session {
        Some(id) => id
        None => ""
      }
      let limits = match file_limits() {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      match
        @launcher.materialize_repo_source(home, session_id, url, ref, limits) {
        Ok(_) => ()
        Err(error) => {
          let _ = @launcher.rollback_repo_source(home, session_id)
          @core.record(
            home,
            identity.user,
            @core.ACTION_ATTACH,
            session_id,
            false,
          )
          return Err(map_repo_materialize_error(error))
        }
      }
    }
    SourceProject(project) => {
      let session_id = match resolved_session {
        Some(id) => id
        None => ""
      }
      let limits = match file_limits() {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      match
        @launcher.materialize_project_source(
          home,
          session_id,
          project.id,
          limits,
        ) {
        Ok(_) => ()
        Err(error) => {
          let _ = @launcher.rollback_repo_source(home, session_id)
          @core.record(
            home,
            identity.user,
            @core.ACTION_ATTACH,
            session_id,
            false,
          )
          return Err(map_repo_materialize_error(error))
        }
      }
    }
  }
  let recorded_project_id : String? = match mode {
    SourceProject(project) => Some(project.id)
    _ => None
  }
  // Write the pre-launch provider override before starting the session so the gateway's
  // first lease already sees it. `None` also clears any stale row for the resolved id.
  let session_id_for_override = match resolved_session {
    Some(id) => id
    None => ""
  }
  match @repo.set_session_provider(home, session_id_for_override, provider) {
    Ok(_) => ()
    Err(error) => {
      // The seed is materialized but the session never starts: undo it like a launch failure.
      if has_seed {
        match mode {
          SourceUploads(_) => {
            let _ = @launcher.rollback_materialized_sources(
              home, session_id_for_override, created_workspace,
            )
          }
          SourceGit(_, _) | SourceProject(_) => {
            let _ = @launcher.rollback_repo_source(
              home, session_id_for_override,
            )
          }
          SourceNone => ()
        }
        @core.record(
          home,
          identity.user,
          @core.ACTION_ATTACH,
          session_id_for_override,
          false,
        )
      }
      match provider {
        Some(_) =>
          @core.record(
            home,
            identity.user,
            @core.ACTION_PROVIDER_UPDATE,
            session_id_for_override,
            false,
          )
        None => ()
      }
      return Err(api_error(500, "could not set the session provider: " + error))
    }
  }
  let spec = @launcher.SessionSpec::{
    task,
    session: resolved_session,
    workspace: None,
    model,
    max_cost_usd: None,
    owner: Some(identity.user),
    session_token: "",
    grants: {
      let grants = @launcher.SessionGrants::new()
      grants.shell = allow_shell
      grants.forge = allow_forge
      // The guest reaches the workspace only through shell; a shell grant therefore makes
      // the capability document honest (fsWrite = allow_shell) without changing access.
      grants.fs_write = allow_shell
      grants
    },
    request_id,
    project_id: recorded_project_id,
    // A create request starts a new run, never a continuation. Only the person-triggered
    // continuation path sets resume=true.
    resume: false,
  }
  let requested = session
  // The session mounts its own catalog (<home>/mcp/catalogs/<session>.json); pick up a
  // registry/control change first and write this session's catalog before launch so the
  // agent and gateway see the current tools without a console restart.
  refresh_mcp_registry(state)
  match resolved_session {
    Some(session_id) => write_session_catalog_best_effort(state, session_id)
    None => ()
  }
  match state.launcher.start(spec) {
    Ok(handle) => {
      @core.record(
        home,
        identity.user,
        @core.ACTION_LAUNCH,
        handle.session,
        true,
      )
      match provider {
        Some(_) =>
          @core.record(
            home,
            identity.user,
            @core.ACTION_PROVIDER_UPDATE,
            handle.session,
            true,
          )
        None => ()
      }
      if requests.length() > 0 {
        // The seed and the DB source rows are in place and the session started: the staging
        // copies are no longer needed. A cleanup failure is only a warning (the TTL sweep
        // removes them later); it does not undo a started session.
        let upload_ids : Array[String] = []
        for request in requests {
          upload_ids.push(request.upload_id)
        }
        match @launcher.cleanup_uploads(home, upload_ids) {
          Ok(_) => ()
          Err(error) =>
            eprintln(
              "limes-console: warning: could not remove the consumed upload staging for session " +
              rust_quote(handle.session) +
              ": " +
              error,
            )
        }
        @core.record(
          home,
          identity.user,
          @core.ACTION_ATTACH,
          handle.session,
          true,
        )
      } else if has_seed {
        // A git repository or project seed is recorded as attached too (no staging to
        // consume; the repo row/project.md stay until the session is deleted, as with
        // uploads).
        @core.record(
          home,
          identity.user,
          @core.ACTION_ATTACH,
          handle.session,
          true,
        )
      }
      Ok(reply(201, session_handle_json(handle)))
    }
    Err(error) => {
      let session_id = match resolved_session {
        Some(id) => id
        None => ""
      }
      // A pre-launch override belongs to a session that never started; remove it again.
      match provider {
        Some(_) => {
          let _ = @repo.set_session_provider(home, session_id, None)
          @core.record(
            home,
            identity.user,
            @core.ACTION_PROVIDER_UPDATE,
            session_id,
            false,
          )
        }
        None => ()
      }
      if has_seed {
        match mode {
          // Keep the staging uploads for a retry, but remove the seed materialized for
          // the session that never started.
          SourceUploads(_) => {
            let _ = @launcher.rollback_materialized_sources(
              home, session_id, created_workspace,
            )
          }
          SourceGit(_, _) | SourceProject(_) => {
            let _ = @launcher.rollback_repo_source(home, session_id)
          }
          SourceNone => ()
        }
        @core.record(
          home,
          identity.user,
          @core.ACTION_ATTACH,
          session_id,
          false,
        )
      }
      // A failed start wrote no session record; a caller-supplied id still identifies it.
      match requested {
        Some(id) =>
          @core.record(home, identity.user, @core.ACTION_LAUNCH, id, false)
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
          @repo.control_db_path(state.config.home) +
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
        @repo.control_db_path(state.config.home) +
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
/// A Kubernetes session's human channel is reachable only when its launch record's
/// `human_claim` names the same shared claim as this console's `LIMES_LAUNCHER_HUMAN_PVC`.
/// `POST /messages` and `POST /human-files` both refuse an unreachable channel with this
/// 501. (The text names the message action; human files reuse the same message.)
fn check_k8s_human_channel(
  state : ServerState,
  id : String,
  record : @launcher.LaunchRecord,
) -> Result[Unit, ApiError] {
  let configured = state.config.launcher.human_pvc
  let claim = record.human_claim
  let claim_ok = match (claim, configured) {
    (Some(claim), Some(configured)) => claim == configured
    _ => false
  }
  if claim_ok {
    return Ok(())
  }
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
  Err(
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
    match check_k8s_human_channel(state, id, record) {
      Err(error) => return Err(error)
      Ok(_) => ()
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
      let outcome = state.launcher.continue_session(
        handle,
        text,
        record.owner,
        project_id=record.project_id,
      )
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
/// (`kill?signal=SIGUSR1`, at `limes` is PID 1); the legacy host-CLI local backend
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
            @repo.control_db_path(state.config.home) +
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
fn handle_tools(state : ServerState) -> Result[ApiReply, ApiError] {
  refresh_mcp_registry(state)
  Ok(reply(200, state.mcp.tools_json()))
}

///|
/// `GET /api/retention` — what the next sweep would remove.
fn handle_retention(state : ServerState) -> Result[ApiReply, ApiError] {
  let days = state.config.retention_days
  let now = @durable.now_seconds()
  let candidates = @durable.candidates(state.config.home, days, now)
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
  let root = @core.join_path(state.config.home, @durable.EPHEMERAL_DIR)
  Ok(
    reply(
      200,
      Json::object({
        "candidates": Json::array(items),
        "cutoff": json_u64(@durable.cutoff_for(days, now)),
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
  let now = @durable.now_seconds()
  let report = @durable.prune(state.config.home, days, now)
  @durable.log_report(report)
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
