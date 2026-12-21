// Gateway MCP bridge tests: env stems, headers, JSON-RPC body and argument envelopes.
// Whitebox: same package as main.mbt, so the private helpers are visible. `moon test`
// (native) runs them; the release build does not include `*_wbtest.mbt`.

///|
/// A gateway config with a fixed session id for the header tests. Pure: it parses a map,
/// not the process environment.
fn mcp_test_cfg(session_id : String) -> Cfg {
  let env : Map[String, String] = Map([])
  env["LIMES_SESSION_ID"] = session_id
  config_from_env(env, Some("sk-test")).unwrap()
}

///|
test "mcp: the env stem uppercases and folds non-alphanumerics" {
  @debug.assert_eq(mcp_env_stem("github"), "LIMES_MCP_GITHUB")
  @debug.assert_eq(mcp_env_stem("my-server.v2"), "LIMES_MCP_MY_SERVER_V2")
  @debug.assert_eq(mcp_env_stem("a b/c"), "LIMES_MCP_A_B_C")
}

///|
test "mcp: headers carry accept, content-type and the right auth style" {
  // A configured session id must not reach an external server: these leases have no
  // session_header flag, so none of their upstream headers carries it.
  let cfg = mcp_test_cfg("session-42")
  let bearer : McpServer = {
    url: "https://mcp.example/rpc",
    key: "gh-secret",
    auth_header: "authorization",
    session_header: false,
  }
  let headers = mcp_headers(cfg, bearer)
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("content-type")).unwrap_or(""),
    "application/json",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("accept")).unwrap_or(""),
    "application/json, text/event-stream",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("Authorization")).unwrap_or(""),
    "Bearer gh-secret",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("x-limes-session-id")).unwrap_or(""),
    "",
  )
  let custom : McpServer = {
    url: "https://mcp.example/rpc",
    key: "k-9",
    auth_header: "x-api-key",
    session_header: false,
  }
  let custom_headers = mcp_headers(cfg, custom)
  @debug.assert_eq(
    custom_headers.get(@http.CaseInsensitiveString("x-api-key")).unwrap_or(""),
    "k-9",
  )
  @debug.assert_eq(
    custom_headers
    .get(@http.CaseInsensitiveString("x-limes-session-id"))
    .unwrap_or(""),
    "",
  )
  // No key: a public endpoint, called unauthenticated.
  let anon : McpServer = {
    url: "https://mcp.example/rpc",
    key: "",
    auth_header: "authorization",
    session_header: false,
  }
  let anon_headers = mcp_headers(cfg, anon)
  @debug.assert_eq(
    anon_headers.get(@http.CaseInsensitiveString("authorization")).unwrap_or(""),
    "",
  )
  @debug.assert_eq(
    anon_headers.get(@http.CaseInsensitiveString("content-type")).unwrap_or(""),
    "application/json",
  )
  @debug.assert_eq(
    anon_headers
    .get(@http.CaseInsensitiveString("x-limes-session-id"))
    .unwrap_or(""),
    "",
  )
}

///|
test "mcp: the session header is sent only when the lease flags it" {
  let cfg = mcp_test_cfg("session-42")
  let control : McpServer = {
    url: "http://limes-console:18991/mcp",
    key: "internal-token",
    auth_header: "authorization",
    session_header: true,
  }
  let control_headers = mcp_headers(cfg, control)
  @debug.assert_eq(
    control_headers
    .get(@http.CaseInsensitiveString("x-limes-session-id"))
    .unwrap_or(""),
    "session-42",
  )
  // The credential injection is unchanged for the control server.
  @debug.assert_eq(
    control_headers
    .get(@http.CaseInsensitiveString("authorization"))
    .unwrap_or(""),
    "Bearer internal-token",
  )
  let external : McpServer = {
    url: "https://mcp.example/rpc",
    key: "external-secret",
    auth_header: "authorization",
    session_header: false,
  }
  let external_headers = mcp_headers(cfg, external)
  @debug.assert_eq(
    external_headers
    .get(@http.CaseInsensitiveString("x-limes-session-id"))
    .unwrap_or(""),
    "",
  )
  @debug.assert_eq(
    external_headers
    .get(@http.CaseInsensitiveString("authorization"))
    .unwrap_or(""),
    "Bearer external-secret",
  )
}

///|
test "mcp: the upstream body is one JSON-RPC tools/call" {
  let arguments = match
    mcp_arguments("{\"arguments\":{\"owner\":\"me\"}}", "list_issues") {
    Ok(a) => a
    Err(e) => fail(e)
  }
  let text = mcp_call_body_with_key(42.0, "list_issues", arguments, None)
  match @json.parse(text) {
    @json.Json::Object(m) => {
      @debug.assert_eq(json_str(m, "jsonrpc").unwrap_or(""), "2.0")
      @debug.assert_eq(json_str(m, "method").unwrap_or(""), "tools/call")
      @debug.assert_eq(json_num(m, "id"), Some(42.0))
      match json_obj(m, "params") {
        Some(params) => {
          @debug.assert_eq(
            json_str(params, "name").unwrap_or(""),
            "list_issues",
          )
          match params.get("arguments") {
            Some(@json.Json::Object(a)) =>
              @debug.assert_eq(json_str(a, "owner").unwrap_or(""), "me")
            _ => fail("expected an arguments object")
          }
        }
        None => fail("expected a params object")
      }
    }
    _ => fail("expected a JSON object")
  }
}

///|
test "mcp: arguments accept the documented shape and a matching envelope" {
  match mcp_arguments("{\"arguments\":{\"owner\":\"me\"}}", "list_issues") {
    Ok(arguments) =>
      match arguments {
        @json.Json::Object(m) =>
          @debug.assert_eq(json_str(m, "owner").unwrap_or(""), "me")
        _ => fail("expected the arguments object")
      }
    Err(e) => fail(e)
  }
  match
    mcp_arguments(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_issues\",\"arguments\":{\"x\":1}}}",
      "list_issues",
    ) {
    Ok(_) => ()
    Err(e) => fail(e)
  }
}

///|
test "mcp: arguments reject a mismatch, a missing field and a malformed body" {
  let cases : Array[String] = [
    // envelope names a different tool
    "{\"jsonrpc\":\"2.0\",\"params\":{\"name\":\"other\",\"arguments\":{}}}",
    // envelope without params.name
     "{\"jsonrpc\":\"2.0\",\"params\":{\"arguments\":{}}}",
    // envelope without params.arguments
     "{\"jsonrpc\":\"2.0\",\"params\":{\"name\":\"list_issues\"}}",
    // envelope without params
     "{\"jsonrpc\":\"2.0\"}",
    // documented shape without arguments
     "{\"x\":1}",
    // not a JSON object
     "[]", "42",
    // not JSON at all
     "not json",
  ]
  for body in cases {
    match mcp_arguments(body, "list_issues") {
      Ok(_) => fail("expected an error for " + body)
      Err(_) => ()
    }
  }
}

///|
test "mcp: the session token compare is exact and accepts only the configured value" {
  if !mcp_token_eq("abc123", "abc123") {
    fail("equal tokens must compare equal")
  }
  if mcp_token_eq("abc123", "abc124") {
    fail("different tokens must compare unequal")
  }
  if mcp_token_eq("abc123", "abc1234") {
    fail("a longer token must compare unequal")
  }
}

///|
test "mcp: a console lease accepts the direct and enveloped shapes" {
  let direct = mcp_lease_from_json(
    "{\"url\":\"https://mcp.example/rpc\",\"auth_header\":\"authorization\",\"value\":\"secret\"}",
    "github",
  )
  match direct {
    Ok(srv) => {
      @debug.assert_eq(srv.url, "https://mcp.example/rpc")
      @debug.assert_eq(srv.key, "secret")
      @debug.assert_eq(srv.auth_header, "authorization")
      @debug.assert_eq(srv.session_header, false)
    }
    Err(reason) => fail(reason)
  }
  let enveloped = mcp_lease_from_json(
    "{\"server\":{\"url\":\"https://mcp.example/rpc\",\"value\":\"\"}}", "public",
  )
  match enveloped {
    Ok(srv) => @debug.assert_eq(srv.auth_header, "authorization")
    Err(reason) => fail(reason)
  }
  if mcp_lease_from_json("{\"value\":\"x\"}", "bad") is Ok(_) {
    fail("a lease without a url must be refused")
  }
}

///|
test "mcp: a lease session_header is true only when explicitly flagged true" {
  // The control server's lease: the only shape that turns the session header on.
  let control = mcp_lease_from_json(
    "{\"url\":\"http://limes-console:18991/mcp\",\"auth_header\":\"authorization\",\"value\":\"internal-token\",\"session_header\":true}",
    "limes_control",
  )
  match control {
    Ok(srv) => {
      @debug.assert_eq(srv.url, "http://limes-console:18991/mcp")
      @debug.assert_eq(srv.key, "internal-token")
      @debug.assert_eq(srv.auth_header, "authorization")
      @debug.assert_eq(srv.session_header, true)
    }
    Err(reason) => fail(reason)
  }
  // Explicit false, absent, and a non-boolean value all keep it off.
  let cases : Array[(String, String)] = [
    (
      "{\"url\":\"https://mcp.example/rpc\",\"value\":\"secret\",\"session_header\":false}",
      "explicit false",
    ),
    ("{\"url\":\"https://mcp.example/rpc\",\"value\":\"secret\"}", "absent"),
    (
      "{\"url\":\"https://mcp.example/rpc\",\"value\":\"secret\",\"session_header\":\"true\"}",
      "string instead of bool",
    ),
    (
      "{\"url\":\"https://mcp.example/rpc\",\"value\":\"secret\",\"session_header\":1}",
      "number instead of bool",
    ),
  ]
  for (text, label) in cases {
    match mcp_lease_from_json(text, "external") {
      Ok(srv) =>
        if srv.session_header {
          fail("session_header must stay false for " + label)
        }
      Err(reason) => fail(reason)
    }
  }
  // The enveloped form carries the flag too.
  let enveloped = mcp_lease_from_json(
    "{\"server\":{\"url\":\"http://limes-console:18991/mcp\",\"value\":\"internal-token\",\"session_header\":true}}",
    "limes_control",
  )
  match enveloped {
    Ok(srv) => @debug.assert_eq(srv.session_header, true)
    Err(reason) => fail(reason)
  }
}

///|
async test "mcp: the legacy environment path never sends a session header" {
  let server = "legacy-header-test"
  let stem = mcp_env_stem(server)
  @env.set_env_var(stem + "_URL", "https://legacy.example/rpc")
  @env.set_env_var(stem + "_KEY", "legacy-secret")
  defer @env.unset_env_var(stem + "_URL")
  defer @env.unset_env_var(stem + "_KEY")
  let cfg = mcp_test_cfg("session-42")
  // No console URL: mcp_server_for takes the legacy environment compatibility path.
  let srv = match mcp_server_for(cfg, server) {
    Ok(srv) => srv
    Err(reason) => fail(reason)
  }
  @debug.assert_eq(srv.session_header, false)
  let headers = mcp_headers(cfg, srv)
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("x-limes-session-id")).unwrap_or(""),
    "",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("authorization")).unwrap_or(""),
    "Bearer legacy-secret",
  )
}

///|
test "mcp: standard JSON-RPC calls identify the method and tool for the ledger" {
  match
    mcp_method_and_tool(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"search\",\"arguments\":{}}}",
    ) {
    (rpc_method, tool) => {
      @debug.assert_eq(rpc_method, "tools/call")
      @debug.assert_eq(tool, "search")
    }
  }
  match mcp_method_and_tool("{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\"}") {
    (rpc_method, tool) => {
      @debug.assert_eq(rpc_method, "tools/list")
      @debug.assert_eq(tool, "")
    }
  }
}
