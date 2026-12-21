/// MCP gateway v2: a per-session, credential-injecting proxy.
///
/// This file deliberately keeps protocol parsing small. The gateway verifies the session
/// capability token, leases credentials from the console, injects the auth header and
/// forwards the body. The richer MCP client (initialize, tools/list, SSE) lives in
/// `crates/mcp`; the console owns OAuth refresh tokens and the server catalog.

///|
/// The size cap for one MCP upstream response. A tool result is model context, not an
/// unbounded file transfer; a larger result must be fetched by an explicit tool call.
let mcp_max_response_bytes : Int32 = 4 * 1024 * 1024

///|
/// Constant-time string compare for the opaque session token. Length is not secret here;
/// the value is. The loop keeps the per-byte work constant.
fn mcp_token_eq(a : String, b : String) -> Bool {
  let ab = @utf8.encode(a)
  let bb = @utf8.encode(b)
  if ab.length() != bb.length() {
    return false
  }
  let mut diff = 0
  for i in 0..<ab.length() {
    diff = diff | (ab[i].to_int() ^ bb[i].to_int())
  }
  diff == 0
}

///|
/// Whether this request carries the session capability token configured for the gateway.
/// An unset token means MCP is disabled, not "open": fail closed.
fn mcp_request_authorized(cfg : Cfg, req : @http.RequestHeader) -> Bool {
  if cfg.session_token.length() == 0 {
    return false
  }
  let supplied = match
    req.headers.get(@http.CaseInsensitiveString("x-limes-session-token")) {
    Some(value) => value
    None => ""
  }
  supplied.length() > 0 && mcp_token_eq(supplied, cfg.session_token)
}

///|
fn mcp_json_object(pairs : Array[(String, @json.Json)]) -> @json.Json {
  let m : Map[String, @json.Json] = Map([])
  for (key, value) in pairs {
    m[key] = value
  }
  @json.Json::object(m)
}

///|
/// The transport endpoint for a server, from the console lease. The console response may be
/// either the server object itself or `{"server": {...}}`; accepting both keeps the lease
/// endpoint easy to evolve.
fn mcp_lease_from_json(
  text : String,
  server : String,
) -> Result[McpServer, String] {
  let parsed = @json.parse(text) catch {
    _ => return Err("console returned non-JSON for MCP server '\{server}'")
  }
  let object = match parsed {
    @json.Json::Object(m) =>
      match m.get("server") {
        Some(@json.Json::Object(inner)) => inner
        _ => m
      }
    _ => return Err("console returned a non-object MCP lease for '\{server}'")
  }
  let url = match json_str(object, "url") {
    Some(value) if value.trim().length() > 0 => value
    _ =>
      return Err(
        "console lease for MCP server '\{server}' has no non-empty url",
      )
  }
  let key = json_str(object, "value").unwrap_or("")
  let auth_header = match json_str(object, "auth_header") {
    Some(value) if value.trim().length() > 0 => value
    _ => "authorization"
  }
  // Only an explicit boolean `true` enables the session header; anything else (absent,
  // false, wrong type) keeps the external-server default: no session identity.
  let session_header = match object.get("session_header") {
    Some(@json.Json::True) => true
    _ => false
  }
  Ok({ url, key, auth_header, session_header, })
}

///|
/// Get one server's transport and credential. With `LIMES_CONSOLE_INTERNAL_URL` configured
/// this is a read-only lease request to the console; otherwise the Phase 1 environment
/// configuration is used as a compatibility path.
async fn mcp_server_for(
  cfg : Cfg,
  server : String,
) -> Result[McpServer, String] {
  if cfg.console_url.trim().length() > 0 {
    let base = cfg.console_url.trim().to_owned()
    let endpoint = if base.has_suffix("/") {
      base[:base.length() - 1].to_owned() + "/internal/mcp/lease"
    } else {
      base + "/internal/mcp/lease"
    }
    let body = mcp_json_object([
      ("session_id", @json.Json::string(cfg.session_id)),
      ("server", @json.Json::string(server)),
    ]).stringify()
    let headers : Map[@http.CaseInsensitiveString, String] = Map([])
    headers["content-type"] = "application/json"
    headers["accept"] = "application/json"
    if cfg.console_token.length() > 0 {
      headers["authorization"] = "Bearer \{cfg.console_token}"
    }
    let result = @http.post_text(endpoint, body, headers~) catch {
      _ =>
        return Err(
          "console credential lease for MCP server '\{server}' is unreachable",
        )
    }
    let (head, msg) = result
    let text = @utf8.decode_lossy(msg.binary())
    if head.code < 200 || head.code >= 300 {
      let message = mcp_error_message(text, head.code)
      return Err(
        "console refused the MCP credential lease for '\{server}': \{message}",
      )
    }
    return mcp_lease_from_json(text, server)
  }
  match mcp_configured(server) {
    McpNotConfigured =>
      Err(
        "MCP server '\{server}' is not configured (set LIMES_CONSOLE_INTERNAL_URL or the legacy LIMES_MCP_<SERVER>_* variables)",
      )
    McpMisconfigured(reason) =>
      Err("MCP server '\{server}' is not usable: \{reason}")
    McpConfigured(srv) => Ok(srv)
  }
}

///|
/// The tool name from a standard MCP `tools/call` body. Other methods are ledgered under
/// `tools/list` / the method name so the record stays useful without parsing arguments.
fn mcp_method_and_tool(body : String) -> (String, String) {
  let parsed = @json.parse(body) catch { _ => return ("unknown", "") }
  match parsed {
    @json.Json::Object(m) => {
      let rpc_method = json_str(m, "method").unwrap_or("unknown")
      let tool = match m.get("params") {
        Some(@json.Json::Object(params)) =>
          if rpc_method == "tools/call" {
            json_str(params, "name").unwrap_or("")
          } else {
            ""
          }
        _ => ""
      }
      (rpc_method, tool)
    }
    _ => ("unknown", "")
  }
}

///|
fn mcp_proxy_headers(
  cfg : Cfg,
  srv : McpServer,
  req : @http.RequestHeader,
) -> Map[@http.CaseInsensitiveString, String] {
  // Same credential and (only when leased) session header as the legacy tool shorthand.
  let headers = mcp_headers(cfg, srv)
  // Forward transport state exactly; the gateway does not interpret MCP sessions. Neither
  // a caller-supplied session id nor any other header is forwarded.
  for name in ["mcp-session-id", "mcp-protocol-version", "last-event-id"] {
    let key = @http.CaseInsensitiveString(name)
    match req.headers.get(key) {
      Some(value) if value.length() > 0 => headers[key] = value
      _ => ()
    }
  }
  headers
}

///|
/// Forward one standard MCP JSON-RPC body. On 401, ask the console for a fresh lease once
/// and retry once; a second 401 is returned as-is. The response is passed through so SSE
/// clients can read the upstream content type.
async fn handle_mcp_jsonrpc(
  cfg : Cfg,
  server : String,
  req : @http.RequestHeader,
  body : String,
  conn : @http.ServerConnection,
) -> Unit {
  let started = @env.now()
  let (rpc_method, tool) = mcp_method_and_tool(body)
  let ledger_tool = if tool.length() > 0 {
    tool
  } else if rpc_method == "tools/list" {
    "tools.list"
  } else if rpc_method == "initialize" {
    "initialize"
  } else {
    rpc_method
  }
  let mut attempt = 0
  while attempt < 2 {
    let srv = match mcp_server_for(cfg, server) {
      Ok(srv) => srv
      Err(reason) => {
        record_mcp(cfg, started, server, ledger_tool, 503, Some(reason))
        respond(conn, 503, "application/json", json_error("gateway: \{reason}"))
        return
      }
    }
    let result = Some(
      @http.post_text(srv.url, body, headers=mcp_proxy_headers(cfg, srv, req)),
    ) catch {
      _ => None
    }
    match result {
      None => {
        record_mcp(
          cfg,
          started,
          server,
          ledger_tool,
          502,
          Some("upstream unreachable"),
        )
        respond(
          conn,
          502,
          "application/json",
          json_error("gateway: the MCP upstream for '\{server}' is unreachable"),
        )
        return
      }
      Some((head, msg)) => {
        let bytes = msg.binary()
        let text = @utf8.decode_lossy(bytes)
        if head.code == 401 && attempt == 0 && cfg.console_url.length() > 0 {
          attempt = attempt + 1
          continue
        }
        if bytes.length() > mcp_max_response_bytes {
          record_mcp(
            cfg,
            started,
            server,
            ledger_tool,
            502,
            Some("response too large"),
          )
          respond(
            conn,
            502,
            "application/json",
            json_error(
              "gateway: MCP server '\{server}' returned more than \{mcp_max_response_bytes} bytes",
            ),
          )
          return
        }
        let content_type = head.headers
          .get("content-type")
          .unwrap_or("application/json")
        if head.code >= 200 && head.code < 300 {
          record_mcp(cfg, started, server, ledger_tool, head.code, None)
          conn.send_response(head.code, head.reason, extra_headers={
            "content-type": content_type,
          })
          conn.write(bytes)
          conn.end_response()
        } else {
          let message = mcp_error_message(text, head.code)
          record_mcp(
            cfg,
            started,
            server,
            ledger_tool,
            head.code,
            Some(message),
          )
          respond(
            conn,
            head.code,
            "application/json",
            json_error("gateway: MCP \{server} failed: \{message}"),
          )
        }
        return
      }
    }
  }
}
