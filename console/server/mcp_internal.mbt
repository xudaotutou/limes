/// The console-internal MCP and LLM-provider API used by the per-session gateway.
///
/// This surface is deliberately separate from `/api`: it is authenticated by a dedicated
/// service token, never by the operator's browser token, and it is not mounted into an
/// agent container. The gateway can read a session policy and a short-lived credential
/// lease; it cannot mutate either registry.

///|
fn mcp_internal_bearer(req : @moonback.Request) -> String? {
  let raw = match req.headers.get("Authorization") {
    Some(value) => value
    None =>
      match req.headers.get("authorization") {
        Some(value) => value
        None => return None
      }
  }
  let trimmed = raw.trim()
  if !trimmed.to_lower().has_prefix("bearer ") {
    return None
  }
  let token = trimmed[7:].trim()
  if token.length() == 0 {
    None
  } else {
    Some(token.to_owned())
  }
}

///|
fn mcp_internal_authorized(
  state : ServerState,
  req : @moonback.Request,
) -> Bool {
  if state.config.mcp_internal_token.length() == 0 {
    return false
  }
  match mcp_internal_bearer(req) {
    Some(token) =>
      @core.constant_time_eq_str(token, state.config.mcp_internal_token)
    None => false
  }
}

///|
fn mcp_json_string_field(
  obj : Map[String, @json.Json],
  key : String,
) -> String? {
  match obj.get(key) {
    Some(@json.Json::String(value)) if value.trim().length() > 0 => Some(value)
    _ => None
  }
}

///|
/// POST /internal/mcp/lease
/// Body: {"session_id":"...","server":"..."}
/// Reply: {"server":...,"url":...,"auth_header":...,"value":...}
async fn handle_mcp_lease(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  let body = match read_json_body(req, "MCP lease request body must be JSON") {
    Ok(body) => body
    Err(error) => {
      send_error_json(req, res, error.status, error.message)
      return
    }
  }
  let obj = match body {
    @json.Json::Object(obj) => obj
    _ => {
      send_error_json(
        req, res, 400, "MCP lease request body must be a JSON object",
      )
      return
    }
  }
  let server = match mcp_json_string_field(obj, "server") {
    Some(server) => server
    None => {
      send_error_json(
        req, res, 400, "MCP lease request needs a non-empty \"server\"",
      )
      return
    }
  }
  let session_id = mcp_json_string_field(obj, "session_id").unwrap_or("")
  refresh_mcp_registry(state)
  match state.mcp.lease(session_id, server) {
    Ok(lease) =>
      send_json_value(
        req,
        res,
        200,
        @json.Json::object({
          "server": @json.Json::string(lease.server),
          "url": @json.Json::string(lease.url),
          "auth_header": @json.Json::string(lease.auth_header),
          "value": @json.Json::string(lease.value),
        }),
      )
    Err(error) => send_error_json(req, res, 403, error)
  }
}

///|
/// POST /internal/mcp/policy
/// Body: {"session_id":"..."}
async fn handle_mcp_policy(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  let body = match read_json_body(req, "MCP policy request body must be JSON") {
    Ok(body) => body
    Err(error) => {
      send_error_json(req, res, error.status, error.message)
      return
    }
  }
  let obj = match body {
    @json.Json::Object(obj) => obj
    _ => {
      send_error_json(
        req, res, 400, "MCP policy request body must be a JSON object",
      )
      return
    }
  }
  let session_id = mcp_json_string_field(obj, "session_id").unwrap_or("")
  refresh_mcp_registry(state)
  send_json_value(req, res, 200, state.mcp.policy_json(session_id))
}

///|
/// POST /internal/provider/lease
/// Body: {"session_id":"...","provider":"..."} (provider optional)
/// Reply: the one provider credential a session gateway may use for its next model call.
async fn handle_provider_lease(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  let body = match
    read_json_body(req, "provider lease request body must be JSON") {
    Ok(body) => body
    Err(error) => {
      send_error_json(req, res, error.status, error.message)
      return
    }
  }
  let obj = match body {
    @json.Json::Object(obj) => obj
    _ => {
      send_error_json(
        req, res, 400, "provider lease request body must be a JSON object",
      )
      return
    }
  }
  let session_id = mcp_json_string_field(obj, "session_id").unwrap_or("")
  let requested = mcp_json_string_field(obj, "provider")
  match state.provider.lease(session_id, requested) {
    Ok(lease) => {
      let tags : Array[@json.Json] = []
      for tag in lease.api_tags {
        tags.push(@json.Json::string(tag))
      }
      let fields : Map[String, @json.Json] = {
        "name": @json.Json::string(lease.name),
        "base_url": @json.Json::string(lease.base_url),
        "style": @json.Json::string(lease.style),
        "api_key": @json.Json::string(lease.api_key),
        "api_tags": @json.Json::array(tags),
      }
      match lease.anthropic_version {
        Some(version) =>
          fields["anthropic_version"] = @json.Json::string(version)
        None => ()
      }
      send_json_value(req, res, 200, @json.Json::object(fields))
    }
    Err(error) => send_error_json(req, res, 403, error)
  }
}

///|
/// Dispatch the console-internal MCP/provider surface. This is called before the operator
/// API's auth middleware: the service token is the only credential accepted here.
async fn handle_internal_control(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  if state.config.mcp_internal_token.length() == 0 {
    send_error_json(
      req, res, 503, "MCP internal API is disabled (LIMES_MCP_INTERNAL_TOKEN is unset)",
    )
    return
  }
  if !mcp_internal_authorized(state, req) {
    send_error_json(req, res, 401, "missing or invalid MCP service token", extra={
      "WWW-Authenticate": "Bearer",
    })
    return
  }
  if !(req.meth is @http.Post) {
    send_error_json(req, res, 405, "MCP internal API accepts POST only", extra={
      "Allow": "POST",
    })
    return
  }
  match req.path {
    "/internal/mcp/lease" => handle_mcp_lease(state, req, res)
    "/internal/mcp/policy" => handle_mcp_policy(state, req, res)
    "/internal/provider/lease" => handle_provider_lease(state, req, res)
    _ =>
      send_error_json(req, res, 404, "no such internal MCP/provider endpoint")
  }
}
