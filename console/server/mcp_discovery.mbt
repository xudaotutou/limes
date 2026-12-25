/// Person-triggered MCP tool discovery (the `Discover tools` action and
/// `POST /api/mcp-servers/{name}/discover`).
///
/// The console is the credential authority, so this is the one place besides the gateway
/// lease that reads a person MCP server's secret: only to add its auth header to the
/// console's own `initialize` → `tools/list` probe. The credential is never returned,
/// logged, or put in an error sentence. The probe runs only when the person asks (never on
/// create or in the background), is bounded in time, response size, pages and tool count,
/// and saves the discovered tools into the server row on success.
///
/// Protocol: Streamable HTTP MCP. One POST per JSON-RPC message with
/// `Accept: application/json, text/event-stream`; JSON and SSE responses are both read.
/// `initialize` negotiates a protocol version (with a fallback list for older servers) and
/// may return an `Mcp-Session-Id` header, which subsequent requests carry along with
/// `MCP-Protocol-Version`. `notifications/initialized` is sent best-effort before
/// `tools/list`; `tools/list` follows `nextCursor` pages. The supported surface is tools
/// only: no resources, prompts, sampling, elicitation or OAuth.

///|
/// Per-request timeout for initialize / tools/list (10 s). The whole action is at most a
/// few requests (initialize + notification + pages), so it stays bounded.
let mcp_discovery_timeout_ms : Int32 = 10_000

///|
/// Maximum tools one discovery may save. Keeps a hostile or misconfigured server from
/// growing the catalog (and every session catalog) without bound.
let mcp_discovery_max_tools : Int32 = 256

///|
/// Maximum `tools/list` pages followed per discovery.
let mcp_discovery_max_pages : Int32 = 20

///|
/// Maximum upstream body read for one discovery response (4 MiB, the gateway's MCP limit).
let mcp_discovery_max_response_bytes : Int32 = 4 * 1024 * 1024

///|
/// Protocol versions offered to `initialize`, newest first. A server that answers with a
/// JSON-RPC error is retried with the next older version; a transport or HTTP error stops
/// immediately (it is not a version problem).
let mcp_discovery_protocol_versions : Array[String] = [
  "2025-06-18", "2025-03-26", "2024-11-05",
]

///|
let mcp_discovery_init_id : String = "limes-console-discover-initialize"

///|
let mcp_discovery_list_id : String = "limes-console-discover-tools-list"

///|
/// The client identity sent in `initialize` (informational for the server).
let mcp_discovery_client_name : String = "limes-console"

///|
let mcp_discovery_client_version : String = "0.1.0"

///|
/// A bounded error detail: never let an untrusted response flood a notice.
fn mcp_discovery_clip(text : String, max_chars : Int32) -> String {
  let buf = StringBuilder()
  let mut count = 0
  let mut clipped = false
  for ch in text {
    if count >= max_chars {
      clipped = true
      break
    }
    buf.write_char(ch)
    count += 1
  }
  let out = buf.to_string().trim().to_owned()
  if clipped {
    out + "…"
  } else {
    out
  }
}

///|
fn mcp_discovery_str(obj : Map[String, @json.Json], key : String) -> String? {
  match obj.get(key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}

///|
/// The sentence from a JSON-RPC `error` member, when present. Includes the code when it is
/// a number, matching the client-side error style.
fn mcp_discovery_rpc_error(obj : Map[String, @json.Json]) -> String? {
  match obj.get("error") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::Object(err)) => {
      let message = match err.get("message") {
        Some(@json.Json::String(text)) if text.trim().length() > 0 =>
          text.trim().to_owned()
        _ => "unknown JSON-RPC error"
      }
      let code = match err.get("code") {
        Some(@json.Json::Number(value, ..)) =>
          " (JSON-RPC code " + value.to_string() + ")"
        _ => ""
      }
      Some(mcp_discovery_clip(message + code, 400))
    }
    Some(@json.Json::String(text)) =>
      Some(mcp_discovery_clip(text.trim().to_owned(), 400))
    Some(_) => Some("unknown JSON-RPC error")
  }
}

///|
/// The `data:` JSON objects of an SSE body, in order. Each `data:` payload is parsed as one
/// JSON-RPC message (`[DONE]` and non-JSON payloads are skipped); an event may span one
/// line, which is what MCP Streamable HTTP sends. Non-SSE bodies yield no objects.
fn mcp_discovery_sse_objects(text : String) -> Array[Map[String, @json.Json]] {
  let out : Array[Map[String, @json.Json]] = []
  for line in text.split("\n") {
    let trimmed = line.trim().to_owned()
    if trimmed.has_prefix("data:") {
      let payload = trimmed[5:].trim().to_owned()
      if payload.length() > 0 && payload != "[DONE]" {
        let parsed = Some(@json.parse(payload)) catch { _ => None }
        match parsed {
          Some(@json.Json::Object(obj)) => out.push(obj)
          _ => ()
        }
      }
    }
  }
  out
}

///|
/// One JSON-RPC response object from a JSON or SSE body, preferring a message whose `id`
/// matches the request. An empty body (for example a 202 to a notification) is an error.
fn mcp_discovery_select_response(
  text : String,
  expected_id : String,
) -> Result[Map[String, @json.Json], String] {
  let trimmed = text.trim().to_owned()
  if trimmed.length() == 0 {
    return Err("the server returned an empty response")
  }
  let direct = Some(@json.parse(trimmed)) catch { _ => None }
  match direct {
    Some(@json.Json::Object(obj)) => return Ok(obj)
    _ => ()
  }
  let objects = mcp_discovery_sse_objects(text)
  for obj in objects {
    match obj.get("id") {
      Some(@json.Json::String(id)) => if id == expected_id { return Ok(obj) }
      _ => ()
    }
  }
  for obj in objects {
    if obj.get("result") is Some(_) || obj.get("error") is Some(_) {
      return Ok(obj)
    }
  }
  Err("the response was neither JSON nor an SSE JSON-RPC message")
}

///|
/// The auth/transport headers for one MCP request, without a session/protocol header.
/// Mirrors the gateway lease: a non-empty `auth_header` requires a credential; an
/// `authorization` header gets `Bearer <token>` and any other header gets the raw token.
/// A blank `auth_header` is a public server (any stored credential is ignored, as in the
/// lease).
fn mcp_discovery_auth_headers(
  state : ServerState,
  row : @db.McpServerRow,
) -> Result[Map[@http.CaseInsensitiveString, String], (Int32, String)] {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers["content-type"] = "application/json"
  headers["accept"] = "application/json, text/event-stream"
  let header_name = row.auth_header.trim().to_owned()
  if header_name.length() > 0 {
    let credential_ref = match row.credential_ref {
      Some(ref_id) if ref_id.trim().length() > 0 => ref_id.trim().to_owned()
      _ =>
        return Err(
          (
            400,
            "MCP server " +
            rust_quote(row.name) +
            " has no credential configured; add a token or clear auth_header",
          ),
        )
    }
    let value = match
      @core.secret_read_sync(state.config.secrets_dir, credential_ref) {
      Ok(text) => text.trim().to_owned()
      Err(error) =>
        return Err(
          (
            500,
            "cannot read the credential for MCP server " +
            rust_quote(row.name) +
            ": " +
            error,
          ),
        )
    }
    if value.length() > 0 {
      let key = @http.CaseInsensitiveString(header_name)
      if header_name.to_lower() == "authorization" {
        headers[key] = "Bearer " + value
      } else {
        headers[key] = value
      }
    }
  }
  Ok(headers)
}

///|
/// A copy of the auth/transport headers plus the negotiated session and protocol headers.
fn mcp_discovery_transport_headers(
  base : Map[@http.CaseInsensitiveString, String],
  session_id : String?,
  protocol_version : String?,
) -> Map[@http.CaseInsensitiveString, String] {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  for pair in base {
    headers[pair.0] = pair.1
  }
  match session_id {
    Some(value) =>
      if value.length() > 0 {
        headers[@http.CaseInsensitiveString("mcp-session-id")] = value
      }
    None => ()
  }
  match protocol_version {
    Some(value) =>
      if value.length() > 0 {
        headers[@http.CaseInsensitiveString("mcp-protocol-version")] = value
      }
    None => ()
  }
  headers
}

///|
/// POST one JSON-RPC body and read a bounded response. A transport failure/timeout is a
/// 502 sentence; `None` from the inner catch keeps timeout and network errors separate
/// from HTTP status errors inside the response.
async fn mcp_discovery_post(
  server_name : String,
  url : String,
  headers : Map[@http.CaseInsensitiveString, String],
  body : String,
) -> Result[
  (Int32, Map[@http.CaseInsensitiveString, String], String),
  (Int32, String),
] {
  let posted = @async.with_timeout(mcp_discovery_timeout_ms, async fn() {
    Some(@http.post_text(url, body, headers~)) catch {
      _ => None
    }
  }) catch {
    _ => None
  }
  let (head, message) = match posted {
    Some(value) => value
    None =>
      return Err(
        (
          502,
          "could not reach MCP server " +
          rust_quote(server_name) +
          " (network error or no answer within 10s)",
        ),
      )
  }
  let bytes = message.binary()
  if bytes.length() > mcp_discovery_max_response_bytes {
    return Err(
      (
        502,
        "MCP server " +
        rust_quote(server_name) +
        " returned a response larger than 4 MiB",
      ),
    )
  }
  let text = @utf8.decode_lossy(bytes)
  Ok((head.code, head.headers, text))
}

///|
/// A short detail for a non-2xx MCP response: its JSON-RPC/JSON error message when it sent
/// one, else just the HTTP status. The response body is never echoed wholesale.
fn mcp_discovery_http_detail(text : String) -> String {
  let parsed = Some(@json.parse(text.trim())) catch { _ => None }
  match parsed {
    Some(@json.Json::Object(obj)) =>
      match mcp_discovery_rpc_error(obj) {
        Some(message) => message
        None =>
          match mcp_discovery_str(obj, "error") {
            Some(message) => mcp_discovery_clip(message, 400)
            None =>
              match mcp_discovery_str(obj, "message") {
                Some(message) => mcp_discovery_clip(message, 400)
                None => ""
              }
          }
      }
    _ => ""
  }
}

///|
/// Run `initialize` (trying the supported protocol versions newest first), returning the
/// negotiated protocol version and the optional `Mcp-Session-Id`.
async fn mcp_discovery_initialize(
  server_name : String,
  url : String,
  auth : Map[@http.CaseInsensitiveString, String],
) -> Result[(String, String?), (Int32, String)] {
  let mut last_error = ""
  for version in mcp_discovery_protocol_versions {
    let body = @json.Json::object({
      "jsonrpc": @json.Json::string("2.0"),
      "id": @json.Json::string(mcp_discovery_init_id),
      "method": @json.Json::string("initialize"),
      "params": @json.Json::object({
        "protocolVersion": @json.Json::string(version),
        "capabilities": @json.Json::object(Map([])),
        "clientInfo": @json.Json::object({
          "name": @json.Json::string(mcp_discovery_client_name),
          "version": @json.Json::string(mcp_discovery_client_version),
        }),
      }),
    }).stringify()
    let (code, resp_headers, text) = match
      mcp_discovery_post(server_name, url, auth, body) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    if code < 200 || code >= 300 {
      let detail = mcp_discovery_http_detail(text)
      let suffix = if detail.length() > 0 { ": " + detail } else { "" }
      return Err(
        (
          502,
          "MCP server " +
          rust_quote(server_name) +
          " refused initialize (HTTP " +
          code.to_string() +
          ")" +
          suffix,
        ),
      )
    }
    let obj = match mcp_discovery_select_response(text, mcp_discovery_init_id) {
      Ok(value) => value
      Err(error) =>
        return Err(
          (
            502,
            "MCP server " +
            rust_quote(server_name) +
            " returned an invalid initialize response: " +
            error,
          ),
        )
    }
    match mcp_discovery_rpc_error(obj) {
      Some(error) =>
        // A version the server does not know is worth retrying older; other errors are
        // answers too, but retrying a lower version is harmless and lets a server that only
        // reports a generic error for an unknown version succeed.
        last_error = error
      None => {
        let result = match obj.get("result") {
          Some(@json.Json::Object(map)) => map
          _ =>
            return Err(
              (
                502,
                "MCP server " +
                rust_quote(server_name) +
                " returned no initialize result",
              ),
            )
        }
        let negotiated = match mcp_discovery_str(result, "protocolVersion") {
          Some(value) if value.trim().length() > 0 => value.trim().to_owned()
          _ => version
        }
        let session_id = match
          resp_headers.get(@http.CaseInsensitiveString("mcp-session-id")) {
          Some(value) if value.trim().length() > 0 =>
            Some(value.trim().to_owned())
          _ => None
        }
        return Ok((negotiated, session_id))
      }
    }
  }
  Err(
    (
      502,
      "MCP server " +
      rust_quote(server_name) +
      " rejected initialize: " +
      last_error,
    ),
  )
}

///|
/// Send `notifications/initialized` best-effort. A transport failure stops the probe; a
/// non-2xx or JSON-RPC error is ignored (it is a notification, and some servers answer it
/// with an error while still accepting `tools/list`).
async fn mcp_discovery_notify_initialized(
  server_name : String,
  url : String,
  headers : Map[@http.CaseInsensitiveString, String],
) -> Result[Unit, (Int32, String)] {
  let body = @json.Json::object({
    "jsonrpc": @json.Json::string("2.0"),
    "method": @json.Json::string("notifications/initialized"),
    "params": @json.Json::object(Map([])),
  }).stringify()
  match mcp_discovery_post(server_name, url, headers, body) {
    Ok(_) => Ok(())
    Err(error) => Err(error)
  }
}

///|
/// Validate and append one `tools/list` page. Returns the page's tools and the optional
/// next cursor.
fn mcp_discovery_page(
  server_name : String,
  obj : Map[String, @json.Json],
) -> Result[(Array[@core.McpTool], String?), (Int32, String)] {
  match mcp_discovery_rpc_error(obj) {
    Some(error) =>
      return Err(
        (
          502,
          "MCP server " +
          rust_quote(server_name) +
          " returned an error for tools/list: " +
          error,
        ),
      )
    None => ()
  }
  let result = match obj.get("result") {
    Some(@json.Json::Object(map)) => map
    _ =>
      return Err(
        (
          502,
          "MCP server " +
          rust_quote(server_name) +
          " returned no tools/list result",
        ),
      )
  }
  let raw_tools : @json.Json = match result.get("tools") {
    None | Some(@json.Json::Null) => @json.Json::array([])
    Some(@json.Json::Array(items)) => @json.Json::array(items)
    Some(_) =>
      return Err(
        (
          502,
          "MCP server " +
          rust_quote(server_name) +
          " returned a non-array tools field",
        ),
      )
  }
  let tools = match @core.mcp_tools_from_json(raw_tools) {
    Ok(value) => value
    Err(error) =>
      return Err(
        (
          502,
          "MCP server " +
          rust_quote(server_name) +
          " returned invalid tools: " +
          error,
        ),
      )
  }
  let cursor = match result.get("nextCursor") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::String(value)) =>
      if value.trim().length() == 0 {
        None
      } else {
        Some(value.trim().to_owned())
      }
    Some(_) =>
      return Err(
        (
          502,
          "MCP server " +
          rust_quote(server_name) +
          " returned an invalid nextCursor",
        ),
      )
  }
  Ok((tools, cursor))
}

///|
/// Follow `tools/list` (and its `nextCursor` pages) until the server has no more, bounding
/// pages, tools and repeated cursors.
async fn mcp_discovery_list_tools(
  server_name : String,
  url : String,
  auth : Map[@http.CaseInsensitiveString, String],
  protocol_version : String,
  session_id : String?,
) -> Result[Array[@core.McpTool], (Int32, String)] {
  let tools : Array[@core.McpTool] = []
  let seen_tools : Map[String, Bool] = Map([])
  let seen_cursors : Map[String, Bool] = Map([])
  let mut cursor : String? = None
  let mut pages = 0
  while pages < mcp_discovery_max_pages {
    pages += 1
    let params : @json.Json = match cursor {
      Some(value) => @json.Json::object({ "cursor": @json.Json::string(value) })
      None => @json.Json::object(Map([]))
    }
    let body = @json.Json::object({
      "jsonrpc": @json.Json::string("2.0"),
      "id": @json.Json::string(mcp_discovery_list_id),
      "method": @json.Json::string("tools/list"),
      "params": params,
    }).stringify()
    let headers = mcp_discovery_transport_headers(
      auth,
      session_id,
      Some(protocol_version),
    )
    let (code, _resp_headers, text) = match
      mcp_discovery_post(server_name, url, headers, body) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    if code < 200 || code >= 300 {
      let detail = mcp_discovery_http_detail(text)
      let suffix = if detail.length() > 0 { ": " + detail } else { "" }
      return Err(
        (
          502,
          "MCP server " +
          rust_quote(server_name) +
          " refused tools/list (HTTP " +
          code.to_string() +
          ")" +
          suffix,
        ),
      )
    }
    let obj = match mcp_discovery_select_response(text, mcp_discovery_list_id) {
      Ok(value) => value
      Err(error) =>
        return Err(
          (
            502,
            "MCP server " +
            rust_quote(server_name) +
            " returned an invalid tools/list response: " +
            error,
          ),
        )
    }
    let (page_tools, next_cursor) = match mcp_discovery_page(server_name, obj) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    for tool in page_tools {
      // Duplicate names within one page are refused by `mcp_tools_from_json`; a repeat
      // across pages would poison the saved tools and hide the server from effective
      // control, so refuse it here before anything is written.
      if seen_tools.get(tool.name) is Some(_) {
        return Err(
          (
            502,
            "MCP server " +
            rust_quote(server_name) +
            " returned duplicate tool " +
            rust_quote(tool.name) +
            " across tools/list pages",
          ),
        )
      }
      seen_tools[tool.name] = true
      if tools.length() >= mcp_discovery_max_tools {
        return Err(
          (
            502,
            "MCP server " +
            rust_quote(server_name) +
            " returned more than " +
            mcp_discovery_max_tools.to_string() +
            " tools; at most that many can be saved",
          ),
        )
      }
      tools.push(tool)
    }
    match next_cursor {
      Some(value) => {
        if seen_cursors.get(value) is Some(_) {
          return Err(
            (
              502,
              "MCP server " +
              rust_quote(server_name) +
              " repeated a tools/list cursor",
            ),
          )
        }
        seen_cursors[value] = true
        cursor = Some(value)
      }
      None => return Ok(tools)
    }
  }
  Err(
    (
      502,
      "MCP server " +
      rust_quote(server_name) +
      " returned more than " +
      mcp_discovery_max_pages.to_string() +
      " tools/list pages",
    ),
  )
}

///|
/// Run the full discovery against one saved server row: read its credential (if its auth
/// header needs one), initialize, notify, and collect every `tools/list` page. Pure of DB
/// writes: the caller saves the tools only on `Ok`.
async fn discover_mcp_server_tools(
  state : ServerState,
  row : @db.McpServerRow,
) -> Result[Array[@core.McpTool], (Int32, String)] {
  let auth = match mcp_discovery_auth_headers(state, row) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let (protocol_version, session_id) = match
    mcp_discovery_initialize(row.name, row.url, auth) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let headers = mcp_discovery_transport_headers(
    auth,
    session_id,
    Some(protocol_version),
  )
  match mcp_discovery_notify_initialized(row.name, row.url, headers) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  mcp_discovery_list_tools(
    row.name,
    row.url,
    auth,
    protocol_version,
    session_id,
  )
}

///|
/// `POST /api/mcp-servers/{name}/discover` — probe the saved server (`initialize` +
/// `tools/list`) and save the discovered tools on success (`200 {server, discovered}`).
/// Failures leave the row untouched; a missing credential is `400`, an upstream failure is
/// `502`, and a bad/save error is `500`. The audit action is `mcp_server_update` (`ok`
/// true/false), because discovery changes the server's stored tool list; its schema-v6
/// detail is `{"name":<server>,"source":"discover","tools":N}` once the probe listed N
/// tools, or `{"name":<server>,"source":"discover"}` when the probe failed before listing
/// (manual PUT updates record `{"name":<server>,"source":"api"}`).
async fn handle_mcp_server_discover(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  name : String,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  let row = match @db.get_mcp_server(home, name) {
    Ok(Some(value)) => value
    Ok(None) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_UPDATE,
        "",
        false,
        detail=audit_detail_mcp_discover(name, None),
      )
      return Err(api_error(404, "no MCP server named " + rust_quote(name)))
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_UPDATE,
        "",
        false,
        detail=audit_detail_mcp_discover(name, None),
      )
      return Err(api_error(500, "could not read the MCP server: " + error))
    }
  }
  let tools = match discover_mcp_server_tools(state, row) {
    Ok(value) => value
    Err((status, message)) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_UPDATE,
        "",
        false,
        detail=audit_detail_mcp_discover(name, None),
      )
      return Err(api_error(status, message))
    }
  }
  // Re-read the row after the probe: a concurrent edit must not be clobbered by the copy
  // loaded before the request. A changed transport/credential makes the probed tools stale;
  // ask the person to run discovery again instead of saving them against the new target.
  let latest = match @db.get_mcp_server(home, name) {
    Ok(Some(value)) => value
    Ok(None) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_UPDATE,
        "",
        false,
        detail=audit_detail_mcp_discover(name, Some(tools.length())),
      )
      return Err(
        api_error(
          404,
          "MCP server " + rust_quote(name) + " disappeared during discovery",
        ),
      )
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_UPDATE,
        "",
        false,
        detail=audit_detail_mcp_discover(name, Some(tools.length())),
      )
      return Err(api_error(500, "could not read the MCP server: " + error))
    }
  }
  if latest.url != row.url ||
    latest.auth_header != row.auth_header ||
    latest.credential_ref != row.credential_ref {
    @core.record(
      home,
      who.user,
      @core.ACTION_MCP_SERVER_UPDATE,
      "",
      false,
      detail=audit_detail_mcp_discover(name, Some(tools.length())),
    )
    return Err(
      api_error(
        409,
        "MCP server " +
        rust_quote(name) +
        " changed while discovery was running; run Discover tools again",
      ),
    )
  }
  let updated : @db.McpServerRow = {
    name: latest.name,
    url: latest.url,
    auth_header: latest.auth_header,
    credential_ref: latest.credential_ref,
    tools_json: @core.mcp_tools_to_json(tools).stringify(),
    artifact_json: latest.artifact_json,
    enabled: latest.enabled,
    created_at: latest.created_at,
    updated_at: @launcher.now_seconds(),
  }
  match @db.upsert_mcp_server(home, updated) {
    Ok(_) => ()
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_UPDATE,
        "",
        false,
        detail=audit_detail_mcp_discover(name, Some(tools.length())),
      )
      return Err(
        api_error(500, "could not save the discovered tools: " + error),
      )
    }
  }
  refresh_mcp_registry(state)
  let allowlist = match @db.list_mcp_server_allowlist(home, name) {
    Ok(value) => value
    Err(error) =>
      return Err(
        api_error(500, "could not read the MCP server allowlist: " + error),
      )
  }
  let view = match
    mcp_server_json(state.config.secrets_dir, updated, allowlist) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  @core.record(
    home,
    who.user,
    @core.ACTION_MCP_SERVER_UPDATE,
    "",
    true,
    detail=audit_detail_mcp_discover(name, Some(tools.length())),
  )
  send_json_value(
    req,
    res,
    200,
    @json.Json::object({
      "server": view,
      "discovered": @json.Json::number(
        tools.length().to_double(),
        repr=tools.length().to_string(),
      ),
    }),
  )
  Ok(())
}
