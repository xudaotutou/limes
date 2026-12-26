///|
/// Model-proposed tool sedimentation control plane (ADR 0033 Phase 1): the model-facing
/// `POST /mcp` JSON-RPC endpoint (`tool.propose`) and the operator API under
/// `/api/tool-proposals`.
///
/// Model path: the console authenticates the call with `LIMES_MCP_INTERNAL_TOKEN`, takes
/// the session from the gateway-added `x-limes-session-id` header (never from the body and
/// never model-chosen), validates the manifest/Wasm from the session work copy, stores the
/// candidate under `<home>/tools/candidates/`, records `tool_proposed` and either leaves
/// the tool pending (any requested capability) or auto-activates it (`permissions_empty`;
/// scope `session` by default, `shared` only under `LIMES_TOOL_AUTO_GLOBAL=1`) with a
/// `capability_grants` row and the active materialization. Validation/policy/limit
/// failures are JSON-RPC errors and `tool_propose_denied` facts; the model cannot grant
/// itself, widen scope, or choose a session.
///
/// Operator path: list/get views (no paths/manifest/secrets), grant/reject/revoke; each
/// action appends `control_events` only (the console audit actions stay as they are). The
/// operator's action is a capability/safety grant or deny, never a judgment on the
/// abstraction. File writes stay in `console/launcher/tools.mbt`; DB rows go through
/// `console/repo`.

// --- shared helpers ---------------------------------------------------------------------

///|
fn tool_event_detail(fields : Map[String, @json.Json]) -> String {
  @json.Json::object(fields).stringify()
}

///|
fn tool_request_header(req : @moonback.Request, name : String) -> String? {
  match req.headers.get(name) {
    Some(value) => Some(value.to_owned())
    None => {
      let lower = name.to_lower()
      match req.headers.get(lower) {
        Some(value) => Some(value.to_owned())
        None => {
          // MoonBack's Headers preserves the sender's spelling; the gateway and curl may
          // send the conventional title-case form.
          let title = if lower == "x-limes-session-id" {
            "X-Limes-Session-Id"
          } else if lower == "content-type" {
            "Content-Type"
          } else {
            name
          }
          match req.headers.get(title) {
            Some(value) => Some(value.to_owned())
            None => None
          }
        }
      }
    }
  }
}

///|
fn tool_record_event(
  home : String,
  actor : String,
  action : String,
  tool_id : String?,
  session_id : String?,
  detail_json : String,
  ts : Int64,
) -> Result[Unit, String] {
  @repo.append_control_event(
    home, actor, action, tool_id, session_id, detail_json, ts,
  )
}

///|
fn tool_record_event_best_effort(
  home : String,
  actor : String,
  action : String,
  tool_id : String?,
  session_id : String?,
  detail_json : String,
  ts : Int64,
) -> Unit {
  match
    tool_record_event(home, actor, action, tool_id, session_id, detail_json, ts) {
    Ok(_) => ()
    Err(error) =>
      eprintln(
        "limes-console: warning: could not record control event " +
        action +
        ": " +
        error,
      )
  }
}

///|
fn json_nullable_int64(value : Int64?) -> @json.Json {
  match value {
    Some(v) => json_int64(v)
    None => @json.Json::null()
  }
}

///|
fn parse_requested_permissions(text : String) -> @json.Json {
  @json.parse(text) catch {
    _ => @json.Json::object(Map([]))
  }
}

///|
/// One operator view of a tool: no filesystem paths, manifest text, secrets or backend
/// URLs. `validation` is the parsed build validation record (or null); `served` is true iff
/// the tool is active and a toolhost is serving tool artifacts (the managed local toolhost
/// running, or an external `LIMES_TOOLHOST_URL` override).
fn tool_view(
  state : ServerState,
  tool : @repo.ToolRecord,
) -> Result[@json.Json, String] {
  let build = match @repo.get_tool_build(state.config.home, tool.id) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let validation = match build {
    Some(build) =>
      @json.parse(build.validation_json) catch {
        _ => @json.Json::null()
      }
    None => @json.Json::null()
  }
  let served = tool.status == "active" &&
    served_toolhost_url(state).length() > 0
  Ok(
    @json.Json::object({
      "id": @json.Json::string(tool.id),
      "name": @json.Json::string(tool.name),
      "version": @json.Json::string(tool.version),
      "description": @json.Json::string(tool.description),
      "status": @json.Json::string(tool.status),
      "scope": @json.Json::string(tool.scope),
      "session_id": json_opt_string(tool.session_id),
      "requested_permissions": parse_requested_permissions(
        tool.requested_permissions,
      ),
      "validation": validation,
      "created_at": json_int64(tool.created_at),
      "activated_at": json_nullable_int64(tool.activated_at),
      "revoked_at": json_nullable_int64(tool.revoked_at),
      "served": json_bool(served),
    }),
  )
}

///|
/// Read an optional JSON object body for grant/reject/revoke: an empty body is accepted
/// (returns None), a non-empty body must be an object with `Content-Type: application/json`.
/// Unknown fields are ignored; field type checks belong to the callers.
async fn read_optional_json_object(
  req : @moonback.Request,
  prefix : String,
) -> Result[Map[String, @json.Json]?, ApiError] {
  let raw = match read_body_limited(req, MAX_JSON_BODY_BYTES) {
    Ok(value) => value
    Err(BodyTooLarge) =>
      return Err(
        api_reject(
          prefix, "Failed to buffer the request body: length limit exceeded",
        ),
      )
    Err(BodyReadFailed) =>
      return Err(
        api_reject(
          prefix, "Failed to buffer the request body: could not read it",
        ),
      )
  }
  if raw.length() == 0 {
    return Ok(None)
  }
  let content_type_ok = match tool_request_header(req, "Content-Type") {
    Some(value) => json_mime_ok(value)
    None => false
  }
  if !content_type_ok {
    return Err(
      api_reject(
        prefix, "Expected request with `Content-Type: application/json`",
      ),
    )
  }
  let text = @utf8.decode(raw) catch {
    _ =>
      return Err(
        api_reject(
          prefix, "Failed to parse the request body as JSON: body is not valid UTF-8",
        ),
      )
  }
  let parsed = @json.parse(text) catch {
    error =>
      return Err(
        api_reject(
          prefix,
          "Failed to parse the request body as JSON: " + error.to_string(),
        ),
      )
  }
  match parsed {
    @json.Json::Object(fields) => Ok(Some(fields))
    _ =>
      Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: expected a JSON object",
        ),
      )
  }
}

// --- operator API -----------------------------------------------------------------------

///|
/// `GET,HEAD /api/tool-proposals` — every DB tool (all statuses), newest first.
fn handle_tool_proposals_list(
  state : ServerState,
) -> Result[ApiReply, ApiError] {
  let tools = match @repo.list_tools(state.config.home) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  let items : Array[@json.Json] = []
  for tool in tools {
    match tool_view(state, tool) {
      Ok(view) => items.push(view)
      Err(error) => return Err(api_error(500, error))
    }
  }
  Ok(reply(200, @json.Json::object({ "tools": @json.Json::array(items) })))
}

///|
/// `GET,HEAD /api/tool-proposals/{id}` — one tool view, or 404.
fn handle_tool_proposal_get(
  state : ServerState,
  id : String,
) -> Result[ApiReply, ApiError] {
  let tool = match @repo.get_tool(state.config.home, id) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  match tool {
    Some(tool) =>
      match tool_view(state, tool) {
        Ok(view) => Ok(reply(200, @json.Json::object({ "tool": view })))
        Err(error) => Err(api_error(500, error))
      }
    None => Err(api_error(404, "no tool with id " + rust_quote(id)))
  }
}

///|
/// `POST /api/tool-proposals/{id}/grant` — grant the requested capabilities to one pending
/// tool and materialize it active. Body `{scope?: "session"|"shared"}`; empty/`{}` means
/// `session`. The active artifacts are materialized before the DB activation so a
/// materialize failure leaves the tool pending with no active directory and no grant.
async fn handle_tool_proposal_grant(
  state : ServerState,
  req : @moonback.Request,
  identity : @core.Identity,
  id : String,
) -> Result[ApiReply, ApiError] {
  let prefix = "tool grant body must be a JSON object with an optional \"scope\" string"
  let fields = match read_optional_json_object(req, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let mut scope = "session"
  match fields {
    Some(map) =>
      match map.get("scope") {
        None | Some(@json.Json::Null) => ()
        Some(@json.Json::String(value)) =>
          if value == "session" || value == "shared" {
            scope = value
          } else {
            return Err(
              api_error(
                400,
                "tool grant scope must be \"session\" or \"shared\", got " +
                rust_quote(value),
              ),
            )
          }
        Some(_) =>
          return Err(
            api_reject(
              prefix, "Failed to deserialize the JSON body into the target type: scope: invalid type, expected a string",
            ),
          )
      }
    None => ()
  }
  let home = state.config.home
  let tool = match @repo.get_tool(home, id) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  let tool = match tool {
    Some(value) => value
    None => return Err(api_error(404, "no tool with id " + rust_quote(id)))
  }
  if tool.status != "pending" {
    return Err(
      api_error(
        409,
        "tool " +
        rust_quote(id) +
        " is not pending (status " +
        rust_quote(tool.status) +
        "); only a pending tool can be granted",
      ),
    )
  }
  if scope == "session" && tool.session_id is None {
    return Err(
      api_error(
        400,
        "tool " +
        rust_quote(id) +
        " has no proposing session; grant it with scope \"shared\" or re-propose it from a session",
      ),
    )
  }
  // Materialize from the candidate artifact: read the validated manifest/Wasm back from
  // `<home>/tools/candidates/<id>/` so a grant works after a console restart too.
  let candidate_manifest = @core.join_path(
    @launcher.tool_candidate_dir(home, id),
    @launcher.tool_manifest_filename,
  )
  let artifact = match
    read_tool_artifact_from_candidate(home, id, candidate_manifest) {
    Ok(value) => value
    Err(error) =>
      return Err(
        api_error(500, "could not materialize the active tool: " + error),
      )
  }
  match @launcher.materialize_active_tool(home, tool.name, artifact) {
    Ok(_) => ()
    Err(error) =>
      return Err(
        api_error(500, "could not materialize the active tool: " + error),
      )
  }
  let now = @launcher.now_seconds()
  let grant_id = @launcher.random_id(@launcher.capability_grant_id_prefix)
  let activated = @repo.activate_tool(
    home,
    id,
    grant_id,
    scope,
    identity.user,
    "person",
    tool.requested_permissions,
    now,
  )
  match activated {
    Ok(_) => ()
    Err(error) => {
      let _ = @launcher.remove_active_tool(home, tool.name)
      return Err(api_error(500, "could not grant the tool: " + error))
    }
  }
  // A Wasm tool is now active: start the optional managed toolhost on demand (best effort;
  // a missing image stays a soft failure and the catalog reports it unserved).
  ensure_managed_toolhost(state)
  let detail = tool_event_detail({
    "scope": @json.Json::string(scope),
    "granted_by": @json.Json::string(identity.user),
    "grant_kind": @json.Json::string("person"),
    "auto_activated": @json.Json::boolean(false),
  })
  match
    tool_record_event(
      home,
      identity.user,
      "tool_granted",
      Some(id),
      tool.session_id,
      detail,
      now,
    ) {
    Ok(_) => ()
    Err(error) =>
      return Err(api_error(500, "could not record the control event: " + error))
  }
  match
    tool_record_event(
      home,
      identity.user,
      "tool_activated",
      Some(id),
      tool.session_id,
      detail,
      now,
    ) {
    Ok(_) => ()
    Err(error) =>
      return Err(api_error(500, "could not record the control event: " + error))
  }
  refresh_mcp_registry(state)
  let updated = match @repo.get_tool(home, id) {
    Ok(Some(value)) => value
    Ok(None) => return Err(api_error(500, "the granted tool disappeared"))
    Err(error) => return Err(api_error(500, error))
  }
  match tool_view(state, updated) {
    Ok(view) => Ok(reply(200, @json.Json::object({ "tool": view })))
    Err(error) => Err(api_error(500, error))
  }
}

///|
/// `POST /api/tool-proposals/{id}/reject` — reject one pending proposal. Body is optional
/// `{reason?}`; the candidate artifact is kept as proposal history and no active directory
/// exists.
async fn handle_tool_proposal_reject(
  state : ServerState,
  req : @moonback.Request,
  identity : @core.Identity,
  id : String,
) -> Result[ApiReply, ApiError] {
  let prefix = "tool reject body must be a JSON object with an optional \"reason\" string"
  let fields = match read_optional_json_object(req, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let mut reason : String? = None
  match fields {
    Some(map) =>
      match map.get("reason") {
        None | Some(@json.Json::Null) => ()
        Some(@json.Json::String(value)) => reason = Some(value)
        Some(_) =>
          return Err(
            api_reject(
              prefix, "Failed to deserialize the JSON body into the target type: reason: invalid type, expected a string",
            ),
          )
      }
    None => ()
  }
  let home = state.config.home
  let tool = match @repo.get_tool(home, id) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  let tool = match tool {
    Some(value) => value
    None => return Err(api_error(404, "no tool with id " + rust_quote(id)))
  }
  if tool.status != "pending" {
    return Err(
      api_error(
        409,
        "tool " +
        rust_quote(id) +
        " is not pending (status " +
        rust_quote(tool.status) +
        "); only a pending tool can be rejected",
      ),
    )
  }
  let now = @launcher.now_seconds()
  match @repo.reject_tool(home, id, now) {
    Ok(_) => ()
    Err(error) => return Err(api_error(500, error))
  }
  let fields : Map[String, @json.Json] = Map([])
  match reason {
    Some(value) => fields["reason"] = @json.Json::string(value)
    None => ()
  }
  match
    tool_record_event(
      home,
      identity.user,
      "tool_rejected",
      Some(id),
      tool.session_id,
      @json.Json::object(fields).stringify(),
      now,
    ) {
    Ok(_) => ()
    Err(error) =>
      return Err(api_error(500, "could not record the control event: " + error))
  }
  refresh_mcp_registry(state)
  let updated = match @repo.get_tool(home, id) {
    Ok(Some(value)) => value
    Ok(None) => return Err(api_error(500, "the rejected tool disappeared"))
    Err(error) => return Err(api_error(500, error))
  }
  match tool_view(state, updated) {
    Ok(view) => Ok(reply(200, @json.Json::object({ "tool": view })))
    Err(error) => Err(api_error(500, error))
  }
}

///|
/// `POST /api/tool-proposals/{id}/revoke` — revoke one active tool: remove its active
/// directory, mark the tool and its live grant revoked, and append `tool_revoked`. Body
/// `{}` or empty.
async fn handle_tool_proposal_revoke(
  state : ServerState,
  req : @moonback.Request,
  identity : @core.Identity,
  id : String,
) -> Result[ApiReply, ApiError] {
  let prefix = "tool revoke body must be a JSON object"
  match read_optional_json_object(req, prefix) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let home = state.config.home
  let tool = match @repo.get_tool(home, id) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  let tool = match tool {
    Some(value) => value
    None => return Err(api_error(404, "no tool with id " + rust_quote(id)))
  }
  if tool.status != "active" {
    return Err(
      api_error(
        409,
        "tool " +
        rust_quote(id) +
        " is not active (status " +
        rust_quote(tool.status) +
        "); only an active tool can be revoked",
      ),
    )
  }
  match @launcher.remove_active_tool(home, tool.name) {
    Ok(_) => ()
    Err(error) =>
      return Err(api_error(500, "could not remove the active tool: " + error))
  }
  let now = @launcher.now_seconds()
  match @repo.revoke_tool(home, id, now) {
    Ok(_) => ()
    Err(error) => return Err(api_error(500, error))
  }
  match
    tool_record_event(
      home,
      identity.user,
      "tool_revoked",
      Some(id),
      tool.session_id,
      "{}",
      now,
    ) {
    Ok(_) => ()
    Err(error) =>
      return Err(api_error(500, "could not record the control event: " + error))
  }
  refresh_mcp_registry(state)
  let updated = match @repo.get_tool(home, id) {
    Ok(Some(value)) => value
    Ok(None) => return Err(api_error(500, "the revoked tool disappeared"))
    Err(error) => return Err(api_error(500, error))
  }
  match tool_view(state, updated) {
    Ok(view) => Ok(reply(200, @json.Json::object({ "tool": view })))
    Err(error) => Err(api_error(500, error))
  }
}

// --- model-facing control MCP -----------------------------------------------------------

///|
async fn send_jsonrpc_result(
  req : @moonback.Request,
  res : @moonback.Responder,
  id : @json.Json,
  result : @json.Json,
) -> Unit {
  send_json_value(
    req,
    res,
    200,
    @json.Json::object({
      "jsonrpc": @json.Json::string("2.0"),
      "id": id,
      "result": result,
    }),
  )
}

///|
async fn send_jsonrpc_error(
  req : @moonback.Request,
  res : @moonback.Responder,
  id : @json.Json,
  code : Int32,
  message : String,
) -> Unit {
  send_json_value(
    req,
    res,
    200,
    @json.Json::object({
      "jsonrpc": @json.Json::string("2.0"),
      "id": id,
      "error": @json.Json::object({
        "code": json_int(code),
        "message": @json.Json::string(message),
      }),
    }),
  )
}

///|
fn tool_propose_candidate_json(
  tool_id : String,
  artifact : @launcher.ToolProposalArtifact,
  status : String,
  scope : String,
  session_id : String?,
  requested_permissions : @json.Json,
) -> @json.Json {
  @json.Json::object({
    "id": @json.Json::string(tool_id),
    "name": @json.Json::string(artifact.manifest.name),
    "version": @json.Json::string(artifact.manifest.version),
    "status": @json.Json::string(status),
    "scope": @json.Json::string(scope),
    "session_id": json_opt_string(session_id),
    "requested_permissions": requested_permissions,
  })
}

///|
/// Read a validated artifact from the candidate directory for operator activation (so a
/// grant works after a restart without trusting mutable workspace files).
async fn read_tool_artifact_from_candidate(
  home : String,
  tool_id : String,
  manifest_abs : String,
) -> Result[@launcher.ToolProposalArtifact, String] {
  let manifest_bytes = @fs.read_binary(manifest_abs) catch {
    error =>
      return Err("could not read the candidate manifest: " + error.to_string())
  }
  let manifest_text = @utf8.decode(manifest_bytes) catch {
    _ => return Err("the candidate manifest is not valid UTF-8")
  }
  let manifest = match @launcher.parse_tool_manifest(manifest_text) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let entry_abs = @core.join_path(
    @launcher.tool_candidate_dir(home, tool_id),
    manifest.entry,
  )
  let wasm_bytes = @fs.read_binary(entry_abs) catch {
    error =>
      return Err(
        "could not read the candidate wasm " +
        manifest.entry +
        ": " +
        error.to_string(),
      )
  }
  let wasm_sha256 = @launcher.sha256_hex(wasm_bytes)
  if wasm_sha256 != manifest.wasm_sha256 {
    return Err(
      "candidate wasm sha256 does not match the manifest (expected " +
      manifest.wasm_sha256 +
      ", got " +
      wasm_sha256 +
      ")",
    )
  }
  Ok(@launcher.ToolProposalArtifact::{
    manifest_bytes,
    manifest_text,
    manifest_sha256: @launcher.sha256_hex(manifest_bytes),
    manifest,
    wasm_bytes,
    wasm_sha256,
    requested_permissions_json: @launcher.canonical_tool_json(
      manifest.permissions,
    ),
    permissions_empty: @launcher.permissions_empty(manifest.permissions),
  })
}

///|
/// Outcome of one accepted proposal, rendered into the model-facing result content.
priv struct ToolProposalOutcome {
  tool_id : String
  artifact : @launcher.ToolProposalArtifact
  status : String
  scope : String
  session_id : String?
  auto_activated : Bool
  message : String
}

///|
/// Validate, store and (when pure-compute) auto-activate one proposal. Every rejected
/// attempt appends `tool_propose_denied` with the reason and leaves no rows/artifacts.
async fn propose_and_activate(
  state : ServerState,
  session : String,
  manifest_path : String,
) -> Result[ToolProposalOutcome, String] {
  let home = state.config.home
  let actor = "session:" + session
  let now = @launcher.now_seconds()
  let deny = fn(error : String) -> Result[ToolProposalOutcome, String] {
    tool_record_event_best_effort(
      home,
      actor,
      "tool_propose_denied",
      None,
      Some(session),
      tool_event_detail({
        "error": @json.Json::string(error),
        "manifest_path": @json.Json::string(manifest_path),
      }),
      now,
    )
    Err(error)
  }
  let artifact = match
    @launcher.read_tool_proposal(home, session, manifest_path) {
    Ok(value) => value
    Err(error) => return deny(error)
  }
  let name = artifact.manifest.name
  // Collision and quota facts are checked before any file/DB write.
  let live = match @repo.find_live_tool_by_name(home, name) {
    Ok(value) => value
    Err(error) => return deny("could not check existing tools: " + error)
  }
  match live {
    Some(existing) =>
      return deny(
        "a tool named " +
        rust_quote(name) +
        " is already live (status " +
        rust_quote(existing.status) +
        "); one live tool per name is allowed",
      )
    None => ()
  }
  let same_version = match
    @repo.find_tool_by_name_version(home, name, artifact.manifest.version) {
    Ok(value) => value
    Err(error) => return deny("could not check existing tools: " + error)
  }
  match same_version {
    Some(_) =>
      return deny(
        "tool " +
        rust_quote(name) +
        " version " +
        rust_quote(artifact.manifest.version) +
        " has already been proposed; versions are unique",
      )
    None => ()
  }
  let live_count = match @repo.count_live_tools(home) {
    Ok(value) => value
    Err(error) => return deny("could not count live tools: " + error)
  }
  if live_count >= @launcher.max_live_tools {
    return deny(
      "tool limit reached: at most " +
      @launcher.max_live_tools.to_string() +
      " live tools (pending + active) are allowed",
    )
  }
  if !artifact.permissions_empty {
    let pending_count = match @repo.count_pending_tools(home) {
      Ok(value) => value
      Err(error) => return deny("could not count pending tools: " + error)
    }
    if pending_count >= @launcher.max_pending_tools {
      return deny(
        "pending tool limit reached: at most " +
        @launcher.max_pending_tools.to_string() +
        " pending proposals are allowed",
      )
    }
  }
  let tool_id = @launcher.random_id(@launcher.tool_id_prefix)
  let build_id = @launcher.random_id(@launcher.tool_build_id_prefix)
  let tool : @repo.ToolRecord = {
    id: tool_id,
    name,
    version: artifact.manifest.version,
    description: artifact.manifest.description,
    manifest_json: artifact.manifest_text,
    manifest_sha256: artifact.manifest_sha256,
    wasm_sha256: artifact.wasm_sha256,
    entry: artifact.manifest.entry,
    requested_permissions: artifact.requested_permissions_json,
    status: "pending",
    scope: "session",
    session_id: Some(session),
    created_by: "session:" + session,
    created_at: now,
    activated_at: None,
    revoked_at: None,
  }
  let validation_json = tool_event_detail({
    "valid": @json.Json::boolean(true),
    "manifest_sha256": @json.Json::string(artifact.manifest_sha256),
    "wasm_sha256": @json.Json::string(artifact.wasm_sha256),
    "entry": @json.Json::string(artifact.manifest.entry),
    "permissions_empty": @json.Json::boolean(artifact.permissions_empty),
  })
  let build : @repo.ToolBuildRecord = {
    id: build_id,
    tool_id,
    session_id: Some(session),
    source_sha256: artifact.manifest.source_sha256,
    wasm_sha256: artifact.wasm_sha256,
    artifact_dir: @launcher.tool_candidate_relative_dir(tool_id),
    validation_json,
    validation_status: "valid",
    created_at: now,
  }
  // Copy the artifact first; a storage failure leaves no DB rows.
  match @launcher.store_tool_candidate(home, tool_id, artifact) {
    Ok(_) => ()
    Err(error) => return deny("could not store the tool candidate: " + error)
  }
  match @repo.insert_tool_proposal(home, tool, build) {
    Ok(_) => ()
    Err(error) => {
      let _ = @launcher.remove_tool_candidate(home, tool_id)
      return deny("could not store the tool proposal: " + error)
    }
  }
  let proposed_detail = tool_event_detail({
    "name": @json.Json::string(artifact.manifest.name),
    "version": @json.Json::string(artifact.manifest.version),
    "scope": @json.Json::string("session"),
    "requested_permissions": artifact.manifest.permissions,
    "manifest_path": @json.Json::string(manifest_path),
  })
  match
    tool_record_event(
      home,
      actor,
      "tool_proposed",
      Some(tool_id),
      Some(session),
      proposed_detail,
      now,
    ) {
    Ok(_) => ()
    Err(error) => {
      let _ = @repo.reject_tool(home, tool_id, now)
      let _ = @launcher.remove_tool_candidate(home, tool_id)
      return Err("could not record the proposal: " + error)
    }
  }
  if artifact.permissions_empty {
    let scope = if state.config.tool_auto_global { "shared" } else { "session" }
    let auto_session : String? = if scope == "shared" {
      None
    } else {
      Some(session)
    }
    // Materialize the active directory before recording the activation; a failure rejects
    // the pending row and removes the candidate (no half-active state).
    match
      @launcher.materialize_active_tool(home, artifact.manifest.name, artifact) {
      Ok(_) => ()
      Err(error) => {
        let _ = @repo.reject_tool(home, tool_id, now)
        let _ = @launcher.remove_tool_candidate(home, tool_id)
        tool_record_event_best_effort(
          home,
          "auto",
          "tool_rejected",
          Some(tool_id),
          Some(session),
          tool_event_detail({
            "reason": @json.Json::string(
              "could not materialize the active tool: " + error,
            ),
          }),
          now,
        )
        return Err("could not materialize the active tool: " + error)
      }
    }
    let grant_id = @launcher.random_id(@launcher.capability_grant_id_prefix)
    let activated = @repo.activate_tool(
      home,
      tool_id,
      grant_id,
      scope,
      "auto",
      "auto",
      artifact.requested_permissions_json,
      now,
    )
    match activated {
      Ok(_) => ()
      Err(error) => {
        let _ = @launcher.remove_active_tool(home, artifact.manifest.name)
        let _ = @repo.reject_tool(home, tool_id, now)
        let _ = @launcher.remove_tool_candidate(home, tool_id)
        tool_record_event_best_effort(
          home,
          "auto",
          "tool_rejected",
          Some(tool_id),
          Some(session),
          tool_event_detail({
            "reason": @json.Json::string(
              "could not activate the tool: " + error,
            ),
          }),
          now,
        )
        return Err("could not activate the tool: " + error)
      }
    }
    // Pure-compute auto-activation needs the managed toolhost only now; start it on demand.
    ensure_managed_toolhost(state)
    let activated_detail = tool_event_detail({
      "scope": @json.Json::string(scope),
      "granted_by": @json.Json::string("auto"),
      "grant_kind": @json.Json::string("auto"),
      "auto_activated": @json.Json::boolean(true),
      "toolhost_served": @json.Json::boolean(
        served_toolhost_url(state).length() > 0,
      ),
    })
    tool_record_event_best_effort(
      home,
      "auto",
      "tool_activated",
      Some(tool_id),
      Some(session),
      activated_detail,
      now,
    )
    let served_note = if served_toolhost_url(state).length() > 0 {
      ""
    } else {
      "; no toolhost is running (managed local toolhost or LIMES_TOOLHOST_URL), so it is not served yet"
    }
    let message = if scope == "shared" {
      "the tool is active for all sessions (shared scope)" + served_note
    } else {
      "the tool is active for this session" + served_note
    }
    return Ok(ToolProposalOutcome::{
      tool_id,
      artifact,
      status: "active",
      scope,
      session_id: auto_session,
      auto_activated: true,
      message,
    })
  }
  Ok(ToolProposalOutcome::{
    tool_id,
    artifact,
    status: "pending",
    scope: "session",
    session_id: Some(session),
    auto_activated: false,
    message: "the tool was proposed; its requested capabilities need a person grant before it can be used",
  })
}

///|
/// `POST /mcp` — the model-facing control MCP endpoint (ADR 0033 §5). Internal service
/// token + `x-limes-session-id`; JSON-RPC 2.0 `tools/call` for `tool.propose`. Unknown
/// methods/tools/params are JSON-RPC -32601/-32602; validation/policy/limit failures are
/// -32000 facts; proposals disabled is a -32000 error naming `LIMES_TOOL_PROPOSALS`.
async fn handle_control_mcp(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  if !mcp_internal_authorized(state, req) {
    send_error_json(req, res, 401, "missing or invalid MCP service token", extra={
      "WWW-Authenticate": "Bearer",
    })
    return
  }
  if !(req.meth is @http.Post) {
    send_error_json(req, res, 405, "MCP control endpoint accepts POST only", extra={
      "Allow": "POST",
    })
    return
  }
  let prefix = "MCP control request body must be JSON"
  let raw = match read_json_body(req, prefix) {
    Ok(value) => value
    Err(error) => {
      send_error_json(req, res, error.status, error.message)
      return
    }
  }
  let body = match raw {
    @json.Json::Object(map) => map
    _ => {
      send_jsonrpc_error(
        req,
        res,
        @json.Json::null(),
        -32600,
        "invalid JSON-RPC request: body must be a JSON object",
      )
      return
    }
  }
  let id = body.get("id").unwrap_or(@json.Json::null())
  let sid = match tool_request_header(req, "x-limes-session-id") {
    Some(value) if value.trim().length() > 0 => value.trim().to_owned()
    _ => {
      send_error_json(
        req, res, 400, "MCP control request needs a non-empty x-limes-session-id header",
      )
      return
    }
  }
  match @core.validate_session_id(sid) {
    Err(error) => {
      send_error_json(
        req,
        res,
        400,
        "invalid session id " + rust_quote(sid) + ": " + error.message(),
      )
      return
    }
    Ok(_) => ()
  }
  let session_dir = @core.join_path(
    @core.join_path(state.config.home, "sessions"),
    sid,
  )
  if !path_is_directory(session_dir) {
    send_error_json(
      req,
      res,
      403,
      "session " + rust_quote(sid) + " does not exist",
    )
    return
  }
  match body.get("jsonrpc") {
    Some(@json.Json::String(version)) if version == "2.0" => ()
    _ => {
      send_jsonrpc_error(
        req, res, id, -32600, "invalid JSON-RPC request: jsonrpc must be \"2.0\"",
      )
      return
    }
  }
  if !state.config.tool_proposals {
    send_jsonrpc_error(
      req, res, id, -32000, "tool proposals are disabled on this console (LIMES_TOOL_PROPOSALS)",
    )
    return
  }
  let method = match body.get("method") {
    Some(@json.Json::String(value)) => value
    Some(_) => {
      send_jsonrpc_error(
        req, res, id, -32600, "invalid JSON-RPC request: method must be a string",
      )
      return
    }
    None => {
      send_jsonrpc_error(
        req, res, id, -32600, "invalid JSON-RPC request: missing method",
      )
      return
    }
  }
  if method != "tools/call" {
    send_jsonrpc_error(req, res, id, -32601, "method not found: " + method)
    return
  }
  let params = match body.get("params") {
    Some(@json.Json::Object(map)) => map
    _ => {
      send_jsonrpc_error(
        req, res, id, -32602, "invalid params: tools/call needs a params object",
      )
      return
    }
  }
  let tool_name = match params.get("name") {
    Some(@json.Json::String(value)) => value
    None => {
      send_jsonrpc_error(
        req, res, id, -32602, "invalid params: tools/call needs a string params.name",
      )
      return
    }
    Some(_) => {
      send_jsonrpc_error(
        req, res, id, -32602, "invalid params: params.name must be a string",
      )
      return
    }
  }
  if tool_name != "tool.propose" {
    send_jsonrpc_error(req, res, id, -32602, "unknown tool: " + tool_name)
    return
  }
  let arguments = match params.get("arguments") {
    Some(@json.Json::Object(map)) => map
    _ => {
      send_jsonrpc_error(
        req, res, id, -32602, "invalid params: tool.propose needs an arguments object",
      )
      return
    }
  }
  let manifest_path = match arguments.get("manifest_path") {
    Some(@json.Json::String(value)) => value
    None => {
      send_jsonrpc_error(
        req, res, id, -32602, "invalid params: tool.propose needs a string arguments.manifest_path",
      )
      return
    }
    Some(_) => {
      send_jsonrpc_error(
        req, res, id, -32602, "invalid params: arguments.manifest_path must be a string",
      )
      return
    }
  }
  match propose_and_activate(state, sid, manifest_path) {
    Ok(outcome) => {
      refresh_mcp_registry(state)
      let candidate = tool_propose_candidate_json(
        outcome.tool_id,
        outcome.artifact,
        outcome.status,
        outcome.scope,
        outcome.session_id,
        outcome.artifact.manifest.permissions,
      )
      let text = @json.Json::object({
        "candidate": candidate,
        "auto_activated": @json.Json::boolean(outcome.auto_activated),
        "message": @json.Json::string(outcome.message),
      }).stringify()
      send_jsonrpc_result(
        req,
        res,
        id,
        @json.Json::object({
          "content": @json.Json::array([
            @json.Json::object({
              "type": @json.Json::string("text"),
              "text": @json.Json::string(text),
            }),
          ]),
        }),
      )
    }
    Err(error) => send_jsonrpc_error(req, res, id, -32000, error)
  }
}
