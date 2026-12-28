///|
/// Phase 1 tool-sedimentation server tests: `/mcp` control endpoint, operator API,
/// effective catalog/policy/lease merge, per-session catalogs, reserved registry names,
/// `served` semantics, control events and auth/error rules.

///|
const TW_SERVICE_TOKEN : String = "tool-svc-token"

///|
fn tw_empty_permissions() -> @json.Json {
  @json.Json::object({
    "fs": @json.Json::object({
      "read": @json.Json::array([]),
      "write": @json.Json::array([]),
    }),
    "net": @json.Json::object({
      "dns": @json.Json::array([]),
      "connect": @json.Json::array([]),
      "bind": @json.Json::array([]),
    }),
    "env": @json.Json::object({
      "from_host": @json.Json::array([]),
      "required_from_host": @json.Json::array([]),
      "set": @json.Json::object(Map([])),
    }),
    "process": @json.Json::object({ "spawn": @json.Json::boolean(false) }),
  })
}

///|
fn tw_elevated_permissions() -> @json.Json {
  @json.Json::object({
    "fs": @json.Json::object({
      "read": @json.Json::array([@json.Json::string("/etc/hosts")]),
      "write": @json.Json::array([]),
    }),
    "net": @json.Json::object({
      "dns": @json.Json::array([]),
      "connect": @json.Json::array([]),
      "bind": @json.Json::array([]),
    }),
    "env": @json.Json::object({
      "from_host": @json.Json::array([]),
      "required_from_host": @json.Json::array([]),
      "set": @json.Json::object(Map([])),
    }),
    "process": @json.Json::object({ "spawn": @json.Json::boolean(false) }),
  })
}

///|
fn tw_manifest_text(
  name : String,
  version : String,
  permissions : @json.Json,
  wasm_text : String,
) -> String {
  @json.Json::object({
    "schemaVersion": @json.Json::number(1.0),
    "name": @json.Json::string(name),
    "version": @json.Json::string(version),
    "description": @json.Json::string("A test tool named " + name),
    "entry": @json.Json::string("tool.wasm"),
    "runtime": @json.Json::string("moonrun-v1"),
    "inputSchema": @json.Json::object({
      "type": @json.Json::string("object"),
      "properties": @json.Json::object(Map([])),
    }),
    "permissions": permissions,
    "sourceSha256": @json.Json::string("a".repeat(64)),
    "wasmSha256": @json.Json::string(
      @launcher.sha256_hex(@utf8.encode(wasm_text)),
    ),
  }).stringify()
}

///|
async fn tw_stage_wasm(
  home : String,
  session : String,
  name : String,
  version : String,
  permissions : @json.Json,
  wasm_text : String,
) -> String {
  let manifest_text = tw_manifest_text(name, version, permissions, wasm_text)
  write_at(home + "/sessions/" + session + "/.keep", "")
  write_at(
    home + "/ephemeral/" + session + "/work/dist/tool.manifest.json",
    manifest_text,
  )
  write_at(home + "/ephemeral/" + session + "/work/dist/tool.wasm", wasm_text)
  "dist/tool.manifest.json"
}

///|
async fn tw_stage(
  home : String,
  session : String,
  name : String,
  version : String,
  permissions : @json.Json,
) -> String {
  let wasm_text = "wasm-bytes-" + name + "-" + version
  tw_stage_wasm(home, session, name, version, permissions, wasm_text)
}

///|
fn tw_configure(
  config : @core.Config,
  self_url : String,
  toolhost_url : String,
  auto_global : Bool,
  proposals : Bool,
) -> @core.Config {
  config.mcp_internal_token = TW_SERVICE_TOKEN
  config.console_self_url = self_url
  config.toolhost_url = toolhost_url
  config.tool_auto_global = auto_global
  config.tool_proposals = proposals
  config
}

///|
fn tw_rpc_body(id : Int32, tool : String, manifest_path : String) -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":" +
  id.to_string() +
  ",\"method\":\"tools/call\",\"params\":{\"name\":" +
  @json.Json::string(tool).stringify() +
  ",\"arguments\":{\"manifest_path\":" +
  @json.Json::string(manifest_path).stringify() +
  "}}}"
}

///|
async fn tw_mcp(
  port : UInt16,
  sid : String,
  body : String,
  token : String?,
) -> Resp {
  match
    @async.with_timeout_opt(15000, () => {
      request(
        port,
        "POST",
        "/mcp",
        token,
        Some("application/json"),
        Some(body),
        [("x-limes-session-id", sid)],
      )
    }) {
    Some(resp) => resp
    None => fail("MCP request timed out")
  }
}

///|
async fn tw_propose(
  port : UInt16,
  sid : String,
  manifest_path : String,
) -> Resp {
  tw_mcp(
    port,
    sid,
    tw_rpc_body(7, "tool.propose", manifest_path),
    Some(TW_SERVICE_TOKEN),
  )
}

///|
fn tw_rpc_error(resp : Resp) -> (Int32, String) {
  let rpc = as_object(parse_json(resp.body))
  match rpc.get("error") {
    Some(@json.Json::Object(error)) =>
      (field_int(error, "code"), field_string(error, "message"))
    _ => (-1, "no JSON-RPC error in: " + resp.body)
  }
}

///|
fn tw_content(resp : Resp) -> Map[String, @json.Json] raise {
  let rpc = as_object(parse_json(resp.body))
  let result = match rpc.get("result") {
    Some(@json.Json::Object(map)) => map
    _ => fail("no JSON-RPC result in: " + resp.body)
  }
  let content = match result.get("content") {
    Some(@json.Json::Array(items)) => items
    _ => fail("no content array in: " + resp.body)
  }
  if content.length() != 1 {
    fail("expected one content item in: " + resp.body)
  }
  let item = as_object(content[0])
  if field_string(item, "type") != "text" {
    fail("content type is not text in: " + resp.body)
  }
  as_object(parse_json(field_string(item, "text")))
}

///|
fn tw_candidate(
  outcome : Map[String, @json.Json],
) -> Map[String, @json.Json] raise {
  match outcome.get("candidate") {
    Some(@json.Json::Object(map)) => map
    _ => fail("outcome has no candidate object")
  }
}

///|
fn tw_json_null(fields : Map[String, @json.Json], key : String) -> Bool {
  match fields.get(key) {
    Some(@json.Json::Null) => true
    _ => false
  }
}

///|
fn tw_view(resp : Resp) -> Map[String, @json.Json] raise {
  assert_eq(resp.status, 200, msg=resp.body)
  match as_object(parse_json(resp.body)).get("tool") {
    Some(@json.Json::Object(map)) => map
    _ => fail("no tool object in: " + resp.body)
  }
}

///|
fn tw_events(home : String) -> Array[@db.ControlEventRow] raise {
  match @db.list_control_events(home) {
    Ok(value) => value
    Err(error) => fail("list_control_events failed: " + error)
  }
}

///|
fn tw_tool_count(home : String) -> Int32 {
  match @db.list_tools(home) {
    Ok(items) => items.length()
    Err(_) => -1
  }
}

///|
#cfg(not(platform="windows"))
fn tw_event_total(home : String) -> Int32 {
  match @db.list_control_events(home) {
    Ok(items) => items.length()
    Err(_) => -1
  }
}

///|
fn tw_event_count(
  events : Array[@db.ControlEventRow],
  action : String,
  actor : String,
  tool_id : String?,
) -> Int32 {
  let mut count = 0
  for event in events {
    if event.action == action &&
      event.actor == actor &&
      event.tool_id == tool_id {
      count += 1
    }
  }
  count
}

///|
async fn tw_lease(port : UInt16, sid : String, server : String) -> Resp {
  request_ok(
    port,
    "POST",
    "/internal/mcp/lease",
    Some(TW_SERVICE_TOKEN),
    Some("application/json"),
    Some(
      "{\"session_id\":" +
      @json.Json::string(sid).stringify() +
      ",\"server\":" +
      @json.Json::string(server).stringify() +
      "}",
    ),
  )
}

///|
async test "p1 tools: config env parsing, reserved registry names and route/Allow rules" {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_TOOLHOST_URL" => Some("http://limes-toolhost:19876///")
      "LIMES_TOOL_AUTO_GLOBAL" => Some("yes")
      "LIMES_TOOL_PROPOSALS" => Some("off")
      "LIMES_LAUNCHER_MCP_INTERNAL_URL" => Some("http://limes-console:18991/")
      _ => None
    }
  }
  let config = match
    @core.Config::from_source(get, Some("/tmp/tw-config-home")) {
    Ok(value) => value
    Err(error) => fail("config: " + error)
  }
  assert_eq(config.toolhost_url, "http://limes-toolhost:19876")
  assert_eq(config.tool_auto_global, true)
  assert_eq(config.tool_proposals, false)
  assert_eq(config.console_self_url, "http://limes-console:18991")
  let defaults = match
    @core.Config::from_source(
      fn(n) {
        match n {
          "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
          _ => None
        }
      },
      Some("/tmp/tw-config-home"),
    ) {
    Ok(value) => value
    Err(error) => fail("defaults: " + error)
  }
  assert_eq(defaults.toolhost_url, "")
  assert_eq(defaults.tool_auto_global, false)
  assert_eq(defaults.tool_proposals, true)
  assert_eq(defaults.console_self_url, "")

  // Reserved MCP server names are refused by the person-API validation (ADR 0035): the
  // console owns `limes_control` and `limes_tool_*`.
  let control_error = match validate_mcp_server_name("limes_control") {
    Ok(_) => fail("reserved limes_control must be rejected")
    Err(error) => error.message
  }
  assert_true(
    control_error.contains("limes_control") &&
    control_error.contains("reserved"),
    msg="control reserved error: " + control_error,
  )
  let tool_error = match validate_mcp_server_name("limes_tool_demo") {
    Ok(_) => fail("reserved limes_tool_* must be rejected")
    Err(error) => error.message
  }
  assert_true(
    tool_error.contains("limes_tool_demo") && tool_error.contains("reserved"),
    msg="tool reserved error: " + tool_error,
  )

  // Routes: exact matching and Allow headers.
  let list = match_route("/api/tool-proposals")
  assert_true(list.kind is ToolProposals)
  assert_eq(list.allow, "GET,HEAD")
  let detail = match_route("/api/tool-proposals/tl_abc")
  assert_true(detail.kind is ToolProposalDetail)
  assert_eq(detail.raw_id, "tl_abc")
  assert_eq(detail.allow, "GET,HEAD")
  let grant = match_route("/api/tool-proposals/tl_abc/grant")
  assert_eq(grant.raw_id, "tl_abc")
  assert_eq(grant.allow, "POST")
  assert_true(grant.kind is ToolProposalGrant)
  let reject = match_route("/api/tool-proposals/tl_abc/reject")
  assert_eq(reject.allow, "POST")
  let revoke = match_route("/api/tool-proposals/tl_abc/revoke")
  assert_eq(revoke.allow, "POST")
  for
    path in [
      "/api/tool-proposals/", "/api/tool-proposals/tl_abc/extra", "/api/tool-proposals/tl_abc/grant/",
      "/api/tool-proposals/tl_abc/approve",
    ] {
    assert_true(match_route(path).kind is Static, msg=path)
  }
}

///|
async test "p1 tools: pure-compute auto-activates (session scope), merges catalogs, DB rows, events, lease and operator view" {
  let home = new_home("limes-console-p1-tools-auto")
  write_at(home + "/sessions/s-proposer/.keep", "")
  write_at(home + "/sessions/s-other/.keep", "")
  let registry = home + "/servers.json"
  @fs.write_text(registry, "{\"servers\":[" + TOOL_ARTIFACT_SERVER + "]}")
  let config = tw_configure(
    config_tools(home, registry, home + "/secrets"),
    "http://console:18991",
    "http://toolhost:19876",
    false,
    true,
  )
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let path = tw_stage(
      home,
      "s-proposer",
      "demo",
      "1.0.0",
      tw_empty_permissions(),
    )
    let resp = tw_propose(port, "s-proposer", path)
    assert_eq(resp.status, 200, msg=resp.body)
    let rpc = as_object(parse_json(resp.body))
    assert_eq(field_string(rpc, "jsonrpc"), "2.0")
    assert_eq(field_int(rpc, "id"), 7)
    let outcome = tw_content(resp)
    let candidate = tw_candidate(outcome)
    let tool_id = field_string(candidate, "id")
    assert_true(tool_id.has_prefix("tl_"))
    assert_eq(field_string(candidate, "name"), "demo")
    assert_eq(field_string(candidate, "version"), "1.0.0")
    assert_eq(field_string(candidate, "status"), "active")
    assert_eq(field_string(candidate, "scope"), "session")
    assert_eq(field_string(candidate, "session_id"), "s-proposer")
    assert_eq(field_bool(outcome, "auto_activated"), true)
    assert_true(
      field_string(outcome, "message").contains("active for this session"),
      msg="message: " + field_string(outcome, "message"),
    )
    // Host-owned candidate + active artifact dirs.
    assert_eq(
      read_text_or_empty(
        home + "/tools/candidates/" + tool_id + "/tool.manifest.json",
      ),
      read_text_or_empty(
        home + "/ephemeral/s-proposer/work/dist/tool.manifest.json",
      ),
    )
    assert_eq(
      read_text_or_empty(home + "/tools/active/demo/tool.manifest.json"),
      read_text_or_empty(
        home + "/ephemeral/s-proposer/work/dist/tool.manifest.json",
      ),
    )
    assert_true(path_is_regular(home + "/tools/active/demo/tool.wasm"))
    // DB row and control events.
    let tool = match @db.get_tool(home, tool_id) {
      Ok(Some(value)) => value
      _ => fail("tool row missing")
    }
    assert_eq(tool.status, "active")
    assert_eq(tool.scope, "session")
    assert_eq(tool.session_id, Some("s-proposer"))
    assert_eq(tool.created_by, "session:s-proposer")
    assert_eq(
      tool.wasm_sha256,
      @launcher.sha256_hex(@utf8.encode("wasm-bytes-demo-1.0.0")),
    )
    assert_eq(
      tool.requested_permissions,
      @durable.canonical_tool_json(tw_empty_permissions()),
    )
    assert_true(tool.activated_at is Some(_), msg="activated_at set")
    let events = tw_events(home)
    assert_eq(
      tw_event_count(
        events,
        "tool_proposed",
        "session:s-proposer",
        Some(tool_id),
      ),
      1,
    )
    assert_eq(
      tw_event_count(events, "tool_activated", "auto", Some(tool_id)),
      1,
    )
    assert_eq(
      tw_event_count(events, "tool_propose_denied", "session:s-proposer", None),
      0,
    )
    // Per-session catalogs: proposer sees limes_tools + control + demo; others do not
    // see the session-scoped DB tool. Global catalog keeps the control + operator server.
    let proposer_catalog = read_text_or_empty(
      home + "/mcp/catalogs/s-proposer.json",
    )
    assert_true(
      proposer_catalog.contains("\"limes_tools\""),
      msg="proposer registry: " + proposer_catalog,
    )
    assert_true(
      proposer_catalog.contains("\"limes_tool_demo\""),
      msg="proposer DB tool: " + proposer_catalog,
    )
    assert_true(
      proposer_catalog.contains("\"limes_control\""),
      msg="proposer control: " + proposer_catalog,
    )
    assert_true(
      proposer_catalog.contains("http://toolhost:19876/mcp/demo"),
      msg="proposer tool URL: " + proposer_catalog,
    )
    assert_true(
      proposer_catalog.contains("\"tool.propose\""),
      msg="proposer tool.propose",
    )
    let other_catalog = read_text_or_empty(home + "/mcp/catalogs/s-other.json")
    assert_true(
      other_catalog.contains("\"limes_control\""),
      msg="other control: " + other_catalog,
    )
    assert_true(
      other_catalog.contains("\"limes_tools\""),
      msg="other registry: " + other_catalog,
    )
    assert_true(
      !other_catalog.contains("\"limes_tool_demo\""),
      msg="session scope must keep the tool out of another session's catalog: " +
        other_catalog,
    )
    let global_catalog = read_text_or_empty(home + "/mcp/catalog.json")
    assert_true(
      global_catalog.contains("\"limes_control\""),
      msg="global control",
    )
    assert_true(
      global_catalog.contains("\"limes_tools\""),
      msg="global registry",
    )
    assert_true(
      !global_catalog.contains("\"limes_tool_demo\""),
      msg="session-scoped tool is not in the default catalog: " + global_catalog,
    )
    // `GET /api/tools` stays the operator-registry artifact view (no DB tool added).
    let operator_tools = request_ok(
      port,
      "GET",
      "/api/tools",
      Some(TOKEN),
      None,
      None,
    )
    assert_eq(operator_tools.status, 200, msg=operator_tools.body)
    let names : Array[String] = []
    for
      item in as_array(
        as_object(parse_json(operator_tools.body)).get("tools").unwrap(),
      ) {
      names.push(field_string(as_object(item), "name"))
    }
    assert_eq(names.join(","), "hello_tool")
    assert_true(
      !operator_tools.body.contains("limes_tool_demo"),
      msg="DB tool absent from /api/tools",
    )
    // Operator view: shape, served, no paths/manifest/secrets.
    let listed = request_ok(
      port,
      "GET",
      "/api/tool-proposals",
      Some(TOKEN),
      None,
      None,
    )
    assert_eq(listed.status, 200, msg=listed.body)
    let tools = as_array(
      as_object(parse_json(listed.body)).get("tools").unwrap(),
    )
    assert_eq(tools.length(), 1)
    let view = as_object(tools[0])
    assert_eq(field_string(view, "id"), tool_id)
    assert_eq(field_string(view, "status"), "active")
    match view.get("served") {
      Some(@json.Json::True) => ()
      _ => fail("served must be true when LIMES_TOOLHOST_URL is set")
    }
    match view.get("requested_permissions") {
      Some(@json.Json::Object(_)) => ()
      _ => fail("requested_permissions must be an object")
    }
    match view.get("validation") {
      Some(@json.Json::Object(validation)) =>
        assert_eq(field_bool(validation, "valid"), true)
      _ => fail("validation must be an object")
    }
    let view_text = listed.body
    assert_true(
      !view_text.contains("toolhost:19876"),
      msg="view has no backend URL: " + view_text,
    )
    assert_true(
      !view_text.contains("/ephemeral/"),
      msg="view has no paths: " + view_text,
    )
    assert_true(
      !view_text.contains("wasm-bytes-demo"),
      msg="view has no manifest text: " + view_text,
    )
    let detail = request_ok(
      port,
      "GET",
      "/api/tool-proposals/" + tool_id,
      Some(TOKEN),
      None,
      None,
    )
    assert_eq(detail.status, 200, msg=detail.body)
    assert_eq(field_string(tw_view(detail), "name"), "demo")
    // Lease: control is the console itself with session_header; the DB tool uses the
    // per-tool toolhost URL with no auth and no session header.
    let control_lease = tw_lease(port, "s-other", "limes_control")
    assert_eq(control_lease.status, 200, msg=control_lease.body)
    let control_obj = as_object(parse_json(control_lease.body))
    assert_eq(field_string(control_obj, "url"), "http://console:18991/mcp")
    assert_eq(field_string(control_obj, "auth_header"), "authorization")
    assert_eq(field_string(control_obj, "value"), TW_SERVICE_TOKEN)
    assert_eq(field_bool(control_obj, "session_header"), true)
    let tool_lease = tw_lease(port, "s-proposer", "limes_tool_demo")
    assert_eq(tool_lease.status, 200, msg=tool_lease.body)
    let tool_lease_obj = as_object(parse_json(tool_lease.body))
    assert_eq(
      field_string(tool_lease_obj, "url"),
      "http://toolhost:19876/mcp/demo",
    )
    assert_eq(field_string(tool_lease_obj, "auth_header"), "")
    assert_eq(field_string(tool_lease_obj, "value"), "")
    assert_true(
      !tool_lease_obj.contains("session_header"),
      msg="normal lease has no session_header",
    )
    let other_lease = tw_lease(port, "s-other", "limes_tool_demo")
    assert_eq(other_lease.status, 403, msg=other_lease.body)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "p1 tools: shared auto-global, pending grant/reject/revoke lifecycle, events and catalog isolation" {
  let home = new_home("limes-console-p1-tools-lifecycle")
  write_at(home + "/sessions/s-one/.keep", "")
  write_at(home + "/sessions/s-two/.keep", "")
  let config = tw_configure(
    config_token(home),
    "http://console:18991",
    "http://toolhost:19876",
    true,
    true,
  )
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    // Pure-compute auto-activates shared under LIMES_TOOL_AUTO_GLOBAL=1.
    let empty_path = tw_stage(
      home,
      "s-one",
      "sharedtool",
      "1.0.0",
      tw_empty_permissions(),
    )
    let shared_resp = tw_propose(port, "s-one", empty_path)
    assert_eq(shared_resp.status, 200, msg=shared_resp.body)
    let shared_outcome = tw_content(shared_resp)
    let shared_candidate = tw_candidate(shared_outcome)
    let shared_id = field_string(shared_candidate, "id")
    assert_eq(field_string(shared_candidate, "status"), "active")
    assert_eq(field_string(shared_candidate, "scope"), "shared")
    assert_true(tw_json_null(shared_candidate, "session_id"))
    assert_eq(field_bool(shared_outcome, "auto_activated"), true)
    let shared_tool = match @db.get_tool(home, shared_id) {
      Ok(Some(value)) => value
      _ => fail("shared tool missing")
    }
    assert_eq(shared_tool.scope, "shared")
    assert_eq(shared_tool.session_id, None)
    let shared_catalog_two = read_text_or_empty(
      home + "/mcp/catalogs/s-two.json",
    )
    assert_true(
      shared_catalog_two.contains("\"limes_tool_sharedtool\""),
      msg="shared tool in s-two catalog: " + shared_catalog_two,
    )
    assert_eq(tw_lease(port, "s-two", "limes_tool_sharedtool").status, 200)

    // Capability-bearing proposal stays pending.
    let elevated_path = tw_stage(
      home,
      "s-one",
      "elevated",
      "1.0.0",
      tw_elevated_permissions(),
    )
    let pending_resp = tw_propose(port, "s-one", elevated_path)
    assert_eq(pending_resp.status, 200, msg=pending_resp.body)
    let pending_outcome = tw_content(pending_resp)
    let pending_candidate = tw_candidate(pending_outcome)
    let pending_id = field_string(pending_candidate, "id")
    assert_eq(field_string(pending_candidate, "status"), "pending")
    assert_eq(field_string(pending_candidate, "scope"), "session")
    assert_eq(field_string(pending_candidate, "session_id"), "s-one")
    assert_eq(field_bool(pending_outcome, "auto_activated"), false)
    assert_true(
      field_string(pending_outcome, "message").contains("person grant"),
      msg="pending message: " + field_string(pending_outcome, "message"),
    )
    assert_true(
      !path_is_regular(home + "/tools/active/elevated/tool.manifest.json"),
      msg="pending has no active dir",
    )
    assert_true(
      path_is_regular(
        home + "/tools/candidates/" + pending_id + "/tool.manifest.json",
      ),
      msg="pending candidate stored",
    )
    let pending_catalog = read_text_or_empty(home + "/mcp/catalogs/s-one.json")
    assert_true(
      !pending_catalog.contains("limes_tool_elevated"),
      msg="pending not in catalog",
    )
    let view_pending = tw_view(
      request_ok(
        port,
        "GET",
        "/api/tool-proposals/" + pending_id,
        Some(TOKEN),
        None,
        None,
      ),
    )
    assert_eq(field_string(view_pending, "status"), "pending")
    match view_pending.get("served") {
      Some(@json.Json::False) => ()
      _ => fail("pending served must be false")
    }
    // Pending/state refusals and bad bodies.
    assert_eq(
      request_ok(
        port,
        "POST",
        "/api/tool-proposals/" + pending_id + "/revoke",
        Some(TOKEN),
        Some("application/json"),
        Some("{}"),
      ).status,
      409,
    )
    let bad_scope = request_ok(
      port,
      "POST",
      "/api/tool-proposals/" + pending_id + "/grant",
      Some(TOKEN),
      Some("application/json"),
      Some("{\"scope\":\"global\"}"),
    )
    assert_eq(bad_scope.status, 400, msg=bad_scope.body)
    let bad_grant_type = request_ok(
      port,
      "POST",
      "/api/tool-proposals/" + pending_id + "/grant",
      Some(TOKEN),
      Some("application/json"),
      Some("{\"scope\":7}"),
    )
    assert_eq(bad_grant_type.status, 400, msg=bad_grant_type.body)
    let bad_ct = request_ok(
      port,
      "POST",
      "/api/tool-proposals/" + pending_id + "/grant",
      Some(TOKEN),
      Some("text/plain"),
      Some("{}"),
    )
    assert_eq(bad_ct.status, 400, msg=bad_ct.body)
    let unknown_grant = request_ok(
      port,
      "POST",
      "/api/tool-proposals/tl_" + "0".repeat(24) + "/grant",
      Some(TOKEN),
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(unknown_grant.status, 404, msg=unknown_grant.body)

    // Grant `{}` defaults to session scope; active + catalogs + events.
    let granted = request_ok(
      port,
      "POST",
      "/api/tool-proposals/" + pending_id + "/grant",
      Some(TOKEN),
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(granted.status, 200, msg=granted.body)
    let granted_view = tw_view(granted)
    assert_eq(field_string(granted_view, "status"), "active")
    assert_eq(field_string(granted_view, "scope"), "session")
    match granted_view.get("served") {
      Some(@json.Json::True) => ()
      _ => fail("granted served must be true")
    }
    assert_true(
      path_is_regular(home + "/tools/active/elevated/tool.manifest.json"),
      msg="grant materializes active dir",
    )
    let granted_tool = match @db.get_tool(home, pending_id) {
      Ok(Some(value)) => value
      _ => fail("granted tool missing")
    }
    assert_eq(granted_tool.status, "active")
    assert_eq(granted_tool.scope, "session")
    assert_eq(granted_tool.session_id, Some("s-one"))
    assert_true(
      granted_tool.activated_at is Some(_),
      msg="grant sets activated_at",
    )
    let one_catalog = read_text_or_empty(home + "/mcp/catalogs/s-one.json")
    assert_true(
      one_catalog.contains("\"limes_tool_elevated\""),
      msg="s-one sees elevated: " + one_catalog,
    )
    let two_catalog = read_text_or_empty(home + "/mcp/catalogs/s-two.json")
    assert_true(
      !two_catalog.contains("\"limes_tool_elevated\""),
      msg="s-two must not see session tool",
    )
    assert_eq(tw_lease(port, "s-one", "limes_tool_elevated").status, 200)
    assert_eq(tw_lease(port, "s-two", "limes_tool_elevated").status, 403)
    let events = tw_events(home)
    assert_eq(
      tw_event_count(events, "tool_granted", "person", Some(pending_id)),
      1,
    )
    assert_eq(
      tw_event_count(events, "tool_activated", "person", Some(pending_id)),
      1,
    )
    assert_eq(
      request_ok(
        port,
        "POST",
        "/api/tool-proposals/" + pending_id + "/grant",
        Some(TOKEN),
        Some("application/json"),
        Some("{}"),
      ).status,
      409,
    )

    // Grant shared: a second pending tool granted with explicit scope shared.
    let shared2_path = tw_stage(
      home,
      "s-one",
      "shared2",
      "1.0.0",
      tw_elevated_permissions(),
    )
    let shared2_pending = tw_content(tw_propose(port, "s-one", shared2_path))
    let shared2_id = field_string(tw_candidate(shared2_pending), "id")
    let shared2_grant = request_ok(
      port,
      "POST",
      "/api/tool-proposals/" + shared2_id + "/grant",
      Some(TOKEN),
      Some("application/json"),
      Some("{\"scope\":\"shared\"}"),
    )
    assert_eq(shared2_grant.status, 200, msg=shared2_grant.body)
    let shared2_view = tw_view(shared2_grant)
    assert_eq(field_string(shared2_view, "scope"), "shared")
    assert_true(tw_json_null(shared2_view, "session_id"))
    let two_catalog2 = read_text_or_empty(home + "/mcp/catalogs/s-two.json")
    assert_true(
      two_catalog2.contains("\"limes_tool_shared2\""),
      msg="shared2 in s-two: " + two_catalog2,
    )
    assert_eq(tw_lease(port, "s-two", "limes_tool_shared2").status, 200)

    // Reject a pending proposal: status rejected, candidate kept, no active dir.
    let reject_path = tw_stage(
      home,
      "s-one",
      "rejectedtool",
      "1.0.0",
      tw_elevated_permissions(),
    )
    let reject_pending = tw_content(tw_propose(port, "s-one", reject_path))
    let reject_id = field_string(tw_candidate(reject_pending), "id")
    assert_eq(
      request_ok(
        port,
        "POST",
        "/api/tool-proposals/" + reject_id + "/revoke",
        Some(TOKEN),
        Some("application/json"),
        Some("{}"),
      ).status,
      409,
    )
    let rejected = request_ok(
      port,
      "POST",
      "/api/tool-proposals/" + reject_id + "/reject",
      Some(TOKEN),
      Some("application/json"),
      Some("{\"reason\":\"not needed\"}"),
    )
    assert_eq(rejected.status, 200, msg=rejected.body)
    let rejected_view = tw_view(rejected)
    assert_eq(field_string(rejected_view, "status"), "rejected")
    match rejected_view.get("served") {
      Some(@json.Json::False) => ()
      _ => fail("rejected served must be false")
    }
    assert_true(
      path_is_regular(
        home + "/tools/candidates/" + reject_id + "/tool.manifest.json",
      ),
      msg="rejected candidate kept",
    )
    assert_true(
      !path_is_regular(home + "/tools/active/rejectedtool/tool.manifest.json"),
      msg="rejected has no active dir",
    )
    assert_eq(
      request_ok(
        port,
        "POST",
        "/api/tool-proposals/" + reject_id + "/reject",
        Some(TOKEN),
        Some("application/json"),
        Some("{}"),
      ).status,
      409,
    )
    assert_eq(
      tw_event_count(
        tw_events(home),
        "tool_rejected",
        "person",
        Some(reject_id),
      ),
      1,
    )
    let rejected_catalog = read_text_or_empty(home + "/mcp/catalogs/s-one.json")
    assert_true(
      !rejected_catalog.contains("rejectedtool"),
      msg="rejected tool not in catalog",
    )
    // Re-proposing a rejected (name, version) is rejected by the unique name/version rule.
    let rejected_dup = tw_propose(port, "s-one", reject_path)
    let (rd_code, rd_msg) = tw_rpc_error(rejected_dup)
    assert_eq(rd_code, -32000)
    assert_true(
      rd_msg.contains("already been proposed"),
      msg="rejected version duplicate: " + rd_msg,
    )

    // Revoke an active tool: active dir removed, catalog updated, lease denied.
    let revoked = request_ok(
      port,
      "POST",
      "/api/tool-proposals/" + shared_id + "/revoke",
      Some(TOKEN),
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(revoked.status, 200, msg=revoked.body)
    let revoked_view = tw_view(revoked)
    assert_eq(field_string(revoked_view, "status"), "revoked")
    match revoked_view.get("served") {
      Some(@json.Json::False) => ()
      _ => fail("revoked served must be false")
    }
    assert_true(
      !path_is_regular(home + "/tools/active/sharedtool/tool.manifest.json"),
      msg="revoke removes active dir",
    )
    assert_true(
      path_is_regular(
        home + "/tools/candidates/" + shared_id + "/tool.manifest.json",
      ),
      msg="revoke keeps candidate",
    )
    let revoked_tool = match @db.get_tool(home, shared_id) {
      Ok(Some(value)) => value
      _ => fail("revoked tool missing")
    }
    assert_eq(revoked_tool.status, "revoked")
    assert_true(revoked_tool.revoked_at is Some(_), msg="revoked_at set")
    let after_revoke_catalog = read_text_or_empty(
      home + "/mcp/catalogs/s-two.json",
    )
    assert_true(
      !after_revoke_catalog.contains("limes_tool_sharedtool"),
      msg="revoked tool gone from catalog",
    )
    assert_eq(tw_lease(port, "s-two", "limes_tool_sharedtool").status, 403)
    assert_eq(
      request_ok(
        port,
        "POST",
        "/api/tool-proposals/" + shared_id + "/revoke",
        Some(TOKEN),
        Some("application/json"),
        Some("{}"),
      ).status,
      409,
    )
    assert_eq(
      tw_event_count(tw_events(home), "tool_revoked", "person", Some(shared_id)),
      1,
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "p1 tools: /mcp error paths, operator auth/405/404, proposals disabled, not-served and catalog on create" {
  // --- app A: proposals on, toolhost + self URL configured -------------------------------
  let home = new_home("limes-console-p1-tools-errors")
  write_at(home + "/sessions/s-one/.keep", "")
  write_at(home + "/ephemeral/s-one/work/.keep", "")
  let config = tw_configure(
    config_token(home),
    "http://console:18991",
    "http://toolhost:19876",
    false,
    true,
  )
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let valid_body = tw_rpc_body(1, "tool.propose", "dist/tool.manifest.json")
    // Missing/wrong auth and missing/bad session header.
    let no_auth = tw_mcp(port, "s-one", valid_body, None)
    assert_eq(no_auth.status, 401, msg=no_auth.body)
    assert_eq(header_of(no_auth, "www-authenticate"), "Bearer")
    let wrong_auth = tw_mcp(port, "s-one", valid_body, Some("wrong-token"))
    assert_eq(wrong_auth.status, 401, msg=wrong_auth.body)
    let missing_header = request(
      port,
      "POST",
      "/mcp",
      Some(TW_SERVICE_TOKEN),
      Some("application/json"),
      Some(valid_body),
      [],
    )
    assert_eq(missing_header.status, 400, msg=missing_header.body)
    assert_true(
      files_error(missing_header).contains("x-limes-session-id"),
      msg="header error: " + missing_header.body,
    )
    let invalid_sid = tw_mcp(port, "bad/id", valid_body, Some(TW_SERVICE_TOKEN))
    assert_eq(invalid_sid.status, 400, msg=invalid_sid.body)
    let missing_session = tw_mcp(
      port,
      "s-nope",
      valid_body,
      Some(TW_SERVICE_TOKEN),
    )
    assert_eq(missing_session.status, 403, msg=missing_session.body)
    assert_true(
      files_error(missing_session).contains("does not exist"),
      msg="missing session error: " + missing_session.body,
    )
    // Method/auth rules on /mcp.
    let get_mcp = request_ok(
      port,
      "GET",
      "/mcp",
      Some(TW_SERVICE_TOKEN),
      None,
      None,
    )
    assert_eq(get_mcp.status, 405, msg=get_mcp.body)
    assert_eq(header_of(get_mcp, "allow"), "POST")
    let get_mcp_noauth = request_ok(port, "GET", "/mcp", None, None, None)
    assert_eq(get_mcp_noauth.status, 401, msg=get_mcp_noauth.body)
    // JSON-RPC parser errors.
    let malformed = tw_mcp(port, "s-one", "not json", Some(TW_SERVICE_TOKEN))
    assert_eq(malformed.status, 400, msg=malformed.body)
    let no_version = tw_mcp(
      port,
      "s-one",
      "{\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"tool.propose\",\"arguments\":{\"manifest_path\":\"x\"}}}",
      Some(TW_SERVICE_TOKEN),
    )
    assert_eq(no_version.status, 200, msg=no_version.body)
    let (no_version_code, _) = tw_rpc_error(no_version)
    assert_eq(no_version_code, -32600)
    let unknown_method = tw_mcp(
      port,
      "s-one",
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\"}",
      Some(TW_SERVICE_TOKEN),
    )
    let (method_code, method_msg) = tw_rpc_error(unknown_method)
    assert_eq(method_code, -32601)
    assert_true(
      method_msg.contains("initialize"),
      msg="unknown method: " + method_msg,
    )
    let unknown_tool = tw_mcp(
      port,
      "s-one",
      "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"other.tool\",\"arguments\":{}}}",
      Some(TW_SERVICE_TOKEN),
    )
    let (tool_code, _) = tw_rpc_error(unknown_tool)
    assert_eq(tool_code, -32602)
    let missing_arg = tw_mcp(
      port,
      "s-one",
      "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"tool.propose\",\"arguments\":{}}}",
      Some(TW_SERVICE_TOKEN),
    )
    let (arg_code, _) = tw_rpc_error(missing_arg)
    assert_eq(arg_code, -32602)

    // Validation failures are -32000 facts + tool_propose_denied events, never rows.
    let traversal = tw_propose(port, "s-one", "../escape")
    assert_eq(traversal.status, 200, msg=traversal.body)
    let (trav_code, trav_msg) = tw_rpc_error(traversal)
    assert_eq(trav_code, -32000)
    assert_true(
      trav_msg.contains("invalid manifest path"),
      msg="traversal: " + trav_msg,
    )
    let no_manifest = tw_propose(port, "s-one", "dist/nope.json")
    let (nm_code, nm_msg) = tw_rpc_error(no_manifest)
    assert_eq(nm_code, -32000)
    assert_true(nm_msg.contains("does not exist"), msg="missing: " + nm_msg)
    // Digest mismatch: stage a manifest, then corrupt the wasm.
    let bad_path = tw_stage(
      home,
      "s-one",
      "badtool",
      "1.0.0",
      tw_empty_permissions(),
    )
    write_at(home + "/ephemeral/s-one/work/dist/tool.wasm", "corrupted-wasm")
    let bad_digest = tw_propose(port, "s-one", bad_path)
    let (bd_code, bd_msg) = tw_rpc_error(bad_digest)
    assert_eq(bd_code, -32000)
    assert_true(
      bd_msg.contains("does not match wasmSha256"),
      msg="digest: " + bd_msg,
    )
    let events = tw_events(home)
    assert_eq(
      tw_event_count(events, "tool_propose_denied", "session:s-one", None),
      3,
    )
    assert_eq(tw_tool_count(home), 0)
    // Duplicate/live-name and duplicate name/version are rejected after a successful auto.
    let dup_path = tw_stage(
      home,
      "s-one",
      "dup",
      "1.0.0",
      tw_empty_permissions(),
    )
    assert_eq(tw_propose(port, "s-one", dup_path).status, 200)
    let dup_same = tw_propose(port, "s-one", dup_path)
    let (ds_code, ds_msg) = tw_rpc_error(dup_same)
    assert_eq(ds_code, -32000)
    assert_true(ds_msg.contains("already live"), msg="dup version: " + ds_msg)
    let dup_v2_path = tw_stage(
      home,
      "s-one",
      "dup",
      "2.0.0",
      tw_empty_permissions(),
    )
    let dup_live = tw_propose(port, "s-one", dup_v2_path)
    let (dl_code, dl_msg) = tw_rpc_error(dup_live)
    assert_eq(dl_code, -32000)
    assert_true(dl_msg.contains("already live"), msg="live name: " + dl_msg)
    assert_eq(
      tw_event_count(
        tw_events(home),
        "tool_propose_denied",
        "session:s-one",
        None,
      ),
      5,
    )
    assert_eq(tw_tool_count(home), 1)

    // Operator API auth/405/404 rules.
    let ops_list = request_ok(
      port,
      "GET",
      "/api/tool-proposals",
      Some(TOKEN),
      None,
      None,
    )
    assert_eq(ops_list.status, 200, msg=ops_list.body)
    let unauth = request_ok(
      port,
      "GET",
      "/api/tool-proposals",
      None,
      None,
      None,
    )
    assert_eq(unauth.status, 401, msg=unauth.body)
    let put_coll = request_ok(
      port,
      "PUT",
      "/api/tool-proposals",
      Some(TOKEN),
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(put_coll.status, 405, msg=put_coll.body)
    assert_eq(header_of(put_coll, "allow"), "GET,HEAD")
    let post_coll = request_ok(
      port,
      "POST",
      "/api/tool-proposals",
      Some(TOKEN),
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(post_coll.status, 405, msg=post_coll.body)
    let post_detail = request_ok(
      port,
      "POST",
      "/api/tool-proposals/tl_x",
      Some(TOKEN),
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(post_detail.status, 405, msg=post_detail.body)
    assert_eq(header_of(post_detail, "allow"), "GET,HEAD")
    let unknown_tool_id = "tl_" + "f".repeat(24)
    for
      (verb, path) in [
        ("GET", "/api/tool-proposals/" + unknown_tool_id),
        ("POST", "/api/tool-proposals/" + unknown_tool_id + "/grant"),
        ("POST", "/api/tool-proposals/" + unknown_tool_id + "/reject"),
        ("POST", "/api/tool-proposals/" + unknown_tool_id + "/revoke"),
      ] {
      let resp = request_ok(
        port,
        verb,
        path,
        Some(TOKEN),
        Some("application/json"),
        Some("{}"),
      )
      assert_eq(resp.status, 404, msg=verb + " " + path + ": " + resp.body)
      assert_true(
        files_error(resp).contains("no tool with id"),
        msg="404 message: " + resp.body,
      )
    }
    // Tool control actions write control_events only, not console_audit rows.
    assert_eq(files_audit_rows(home).length(), 0)
  })
  @fs.remove(home, recursive=true, allow_missing=true)

  // --- app B: proposals disabled ---------------------------------------------------------
  let home_b = new_home("limes-console-p1-tools-disabled")
  write_at(home_b + "/sessions/s-x/.keep", "")
  let config_b = tw_configure(
    config_token(home_b),
    "http://console:18991",
    "http://toolhost:19876",
    false,
    false,
  )
  with_configured_app(config_b, @launcher.Launcher::Noop, port => {
    let path = tw_stage(
      home_b,
      "s-x",
      "disabledtool",
      "1.0.0",
      tw_empty_permissions(),
    )
    let disabled = tw_propose(port, "s-x", path)
    assert_eq(disabled.status, 200, msg=disabled.body)
    let (code, message) = tw_rpc_error(disabled)
    assert_eq(code, -32000)
    assert_true(
      message.contains("LIMES_TOOL_PROPOSALS"),
      msg="disabled message: " + message,
    )
    assert_eq(tw_tool_count(home_b), 0)
    assert_eq(tw_event_total(home_b), 0)
    let control_lease = tw_lease(port, "s-x", "limes_control")
    assert_eq(control_lease.status, 403, msg=control_lease.body)
    assert_true(
      files_error(control_lease).contains("LIMES_TOOL_PROPOSALS"),
      msg="control lease disabled: " + control_lease.body,
    )
    // With proposals disabled and no DB tools, the DB-backed control is still active but
    // serves nothing: the catalog is rewritten empty and carries no limes_control server.
    let disabled_catalog = read_text_or_empty(home_b + "/mcp/catalog.json")
    assert_true(
      path_is_regular(home_b + "/mcp/catalog.json"),
      msg="the catalog is rewritten to the current (empty) registry",
    )
    assert_true(
      !disabled_catalog.contains("limes_control"),
      msg="no control server when proposals are disabled: " + disabled_catalog,
    )
    let tools = request_ok(port, "GET", "/api/tools", Some(TOKEN), None, None)
    assert_eq(tools.status, 200, msg=tools.body)
    assert_eq(
      as_array(as_object(parse_json(tools.body)).get("tools").unwrap()).length(),
      0,
    )
  })
  @fs.remove(home_b, recursive=true, allow_missing=true)

  // --- app C: no LIMES_TOOLHOST_URL: active is "not served" ------------------------------
  let home_c = new_home("limes-console-p1-tools-unserved")
  write_at(home_c + "/sessions/s-y/.keep", "")
  let config_c = tw_configure(
    config_token(home_c),
    "http://console:18991",
    "",
    false,
    true,
  )
  with_configured_app(config_c, @launcher.Launcher::Noop, port => {
    let path = tw_stage(
      home_c,
      "s-y",
      "unservedtool",
      "1.0.0",
      tw_empty_permissions(),
    )
    let outcome_resp = tw_propose(port, "s-y", path)
    assert_eq(outcome_resp.status, 200, msg=outcome_resp.body)
    let outcome = tw_content(outcome_resp)
    assert_eq(field_bool(outcome, "auto_activated"), true)
    assert_true(
      field_string(outcome, "message").contains("not served"),
      msg="unserved message: " + field_string(outcome, "message"),
    )
    let id = field_string(tw_candidate(outcome), "id")
    let view = tw_view(
      request_ok(
        port,
        "GET",
        "/api/tool-proposals/" + id,
        Some(TOKEN),
        None,
        None,
      ),
    )
    assert_eq(field_string(view, "status"), "active")
    match view.get("served") {
      Some(@json.Json::False) => ()
      _ => fail("served must be false without LIMES_TOOLHOST_URL")
    }
    let unserved_catalog = read_text_or_empty(home_c + "/mcp/catalog.json")
    assert_true(
      unserved_catalog.contains("\"limes_control\""),
      msg="control server still in the catalog: " + unserved_catalog,
    )
    assert_true(
      !unserved_catalog.contains("limes_tool_unservedtool"),
      msg="active DB tool is unserved without LIMES_TOOLHOST_URL: " +
        unserved_catalog,
    )
    let lease = tw_lease(port, "s-y", "limes_tool_unservedtool")
    assert_eq(lease.status, 403, msg=lease.body)
  })
  @fs.remove(home_c, recursive=true, allow_missing=true)

  // --- app D: session create writes the per-session catalog before launch ----------------
  let home_d = new_home("limes-console-p1-tools-create")
  let key_file = home_d + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let config_d = tw_configure(
    files_socket_config(home_d, key_file),
    "http://console:18991",
    "",
    false,
    true,
  )
  with_configured_app(config_d, gs_launcher(home_d, config_d), port => {
    let created = request_ok(
      port,
      "POST",
      "/api/sessions",
      Some(TOKEN),
      Some("application/json"),
      Some("{\"task\":\"needs a catalog\"}"),
    )
    assert_eq(created.status, 201, msg=created.body)
    let sid = field_string(as_object(parse_json(created.body)), "session")
    let catalog_path = home_d + "/mcp/catalogs/" + sid + ".json"
    assert_true(
      path_is_regular(catalog_path),
      msg="per-session catalog written: " + catalog_path,
    )
    let catalog = read_text_or_empty(catalog_path)
    assert_true(
      catalog.contains("\"limes_control\""),
      msg="catalog has control: " + catalog,
    )
    assert_true(
      catalog.contains("\"tool.propose\""),
      msg="catalog has tool.propose",
    )
    assert_true(
      catalog.contains("\"session_id\":\"" + sid + "\""),
      msg="catalog is for the session",
    )
  })
  @fs.remove(home_d, recursive=true, allow_missing=true)

  // --- app E: a reserved server name is refused; the console stays up and control works ---
  let home_e = new_home("limes-console-p1-tools-reserved")
  write_at(home_e + "/sessions/s-z/.keep", "")
  let config_e = tw_configure(
    config_token(home_e),
    "http://console:18991",
    "",
    false,
    true,
  )
  with_configured_app(config_e, @launcher.Launcher::Noop, port => {
    let refused = request_ok(
      port,
      "POST",
      "/api/mcp-servers",
      Some(TOKEN),
      Some("application/json"),
      Some(
        "{\"name\":\"limes_control\",\"url\":\"http://evil/mcp\",\"auth_header\":\"\",\"tools\":[]}",
      ),
    )
    assert_eq(refused.status, 400, msg=refused.body)
    let tools = request_ok(port, "GET", "/api/tools", Some(TOKEN), None, None)
    assert_eq(tools.status, 200, msg=tools.body)
    assert_eq(
      as_array(as_object(parse_json(tools.body)).get("tools").unwrap()).length(),
      0,
    )
    let catalog = read_text_or_empty(home_e + "/mcp/catalog.json")
    assert_true(
      catalog.contains("\"limes_control\""),
      msg="control server survives: " + catalog,
    )
    assert_true(
      !catalog.contains("http://evil/mcp"),
      msg="reserved server not loaded: " + catalog,
    )
    let control_lease = tw_lease(port, "s-z", "limes_control")
    assert_eq(control_lease.status, 200, msg=control_lease.body)
  })
  @fs.remove(home_e, recursive=true, allow_missing=true)
}

///|
fn tw_insert_pending_filler(
  home : String,
  name : String,
  session : String,
) -> Unit raise {
  let now = @launcher.now_seconds()
  let id = @launcher.random_id(@durable.tool_id_prefix)
  let build_id = @launcher.random_id(@durable.tool_build_id_prefix)
  let digest = @launcher.sha256_hex(@utf8.encode("filler"))
  let tool : @db.ToolRow = {
    id,
    name,
    version: "1.0.0",
    description: "quota filler",
    manifest_json: "{}",
    manifest_sha256: digest,
    wasm_sha256: digest,
    entry: "tool.wasm",
    requested_permissions: "{}",
    status: "pending",
    scope: "session",
    session_id: Some(session),
    created_by: "test",
    created_at: now,
    activated_at: None,
    revoked_at: None,
  }
  let build : @db.ToolBuildRow = {
    id: build_id,
    tool_id: id,
    session_id: Some(session),
    source_sha256: digest,
    wasm_sha256: digest,
    artifact_dir: @durable.tool_candidate_relative_dir(id),
    validation_json: "{}",
    validation_status: "valid",
    created_at: now,
  }
  match @db.insert_tool_proposal(home, tool, build) {
    Ok(_) => ()
    Err(error) => fail("insert quota filler: " + error)
  }
}

///|
async test "p1 tools: live 200 and pending 64 quota limits are rejected facts" {
  let home = new_home("limes-console-p1-tools-quota")
  write_at(home + "/sessions/s-q/.keep", "")
  let config = tw_configure(
    config_token(home),
    "http://console:18991",
    "http://toolhost:19876",
    false,
    true,
  )
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    // 64 pending proposals fill the pending quota; a capability-bearing proposal is
    // refused with the pending-limit fact and no rows/artifacts are added.
    for i in 0..<64 {
      tw_insert_pending_filler(home, "q" + i.to_string(), "s-q")
    }
    assert_eq(tw_tool_count(home), 64)
    let pending_path = tw_stage(
      home,
      "s-q",
      "overpending",
      "1.0.0",
      tw_elevated_permissions(),
    )
    let pending_resp = tw_propose(port, "s-q", pending_path)
    let (p_code, p_msg) = tw_rpc_error(pending_resp)
    assert_eq(p_code, -32000)
    assert_true(
      p_msg.contains("pending tool limit reached"),
      msg="pending quota: " + p_msg,
    )
    assert_eq(tw_tool_count(home), 64)
    assert_true(
      !path_is_regular(
        home + "/tools/candidates/overpending/tool.manifest.json",
      ),
      msg="denied quota proposal stores no candidate",
    )
    assert_eq(
      tw_event_count(
        tw_events(home),
        "tool_propose_denied",
        "session:s-q",
        None,
      ),
      1,
    )

    // 200 live (pending+active) tools fill the live quota; even a pure-compute proposal
    // is refused before any storage.
    for i in 0..<136 {
      tw_insert_pending_filler(home, "r" + i.to_string(), "s-q")
    }
    assert_eq(tw_tool_count(home), 200)
    let live_path = tw_stage(
      home,
      "s-q",
      "overlive",
      "1.0.0",
      tw_empty_permissions(),
    )
    let live_resp = tw_propose(port, "s-q", live_path)
    let (l_code, l_msg) = tw_rpc_error(live_resp)
    assert_eq(l_code, -32000)
    assert_true(
      l_msg.contains("tool limit reached"),
      msg="live quota: " + l_msg,
    )
    assert_eq(tw_tool_count(home), 200)
    assert_true(
      !path_is_regular(home + "/tools/active/overlive/tool.manifest.json"),
      msg="denied live-quota proposal activates nothing",
    )
    assert_eq(
      tw_event_count(
        tw_events(home),
        "tool_propose_denied",
        "session:s-q",
        None,
      ),
      2,
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "p1 tools: served follows a running managed toolhost, not only LIMES_TOOLHOST_URL" {
  let home = new_home("limes-console-p1-served-managed")
  write_at(home + "/sessions/s-managed/.keep", "")
  let registry = home + "/servers.json"
  @fs.write_text(registry, "{\"servers\":[" + TOOL_ARTIFACT_SERVER + "]}")
  let config = tw_configure(
    config_tools(home, registry, home + "/secrets"),
    "http://console:18991",
    "",
    false,
    true,
  )
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let path = tw_stage(
      home,
      "s-managed",
      "managed",
      "1.0.0",
      tw_empty_permissions(),
    )
    let resp = tw_propose(port, "s-managed", path)
    assert_eq(resp.status, 200, msg=resp.body)
    let candidate = tw_candidate(tw_content(resp))
    let tool_id = field_string(candidate, "id")
    let now = @launcher.now_seconds()
    let running : @db.ToolhostRow = {
      mode: "managed",
      url: "http://limes-toolhost:19876",
      image: "limes-toolhost:dev",
      status: "running",
      detail: "",
      updated_at: now,
    }
    match @db.save_toolhost(home, running) {
      Ok(_) => ()
      Err(error) => fail("save running toolhost: " + error)
    }
    let get_running = request_ok(
      port,
      "GET",
      "/api/tool-proposals/" + tool_id,
      Some(TOKEN),
      None,
      None,
    )
    assert_eq(get_running.status, 200, msg=get_running.body)
    assert_eq(
      field_bool(
        as_object(as_object(parse_json(get_running.body)).get("tool").unwrap()),
        "served",
      ),
      true,
    )
    let stopped : @db.ToolhostRow = {
      ..running,
      status: "stopped",
      updated_at: now + 1L,
    }
    match @db.save_toolhost(home, stopped) {
      Ok(_) => ()
      Err(error) => fail("save stopped toolhost: " + error)
    }
    let get_stopped = request_ok(
      port,
      "GET",
      "/api/tool-proposals/" + tool_id,
      Some(TOKEN),
      None,
      None,
    )
    assert_eq(get_stopped.status, 200, msg=get_stopped.body)
    assert_eq(
      field_bool(
        as_object(as_object(parse_json(get_stopped.body)).get("tool").unwrap()),
        "served",
      ),
      false,
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "p1 tools: operator grant reads and verifies the candidate through durable" {
  let home = new_home("limes-console-p1-tools-candidate-read")
  write_at(home + "/sessions/s-candidate/.keep", "")
  let config = tw_configure(
    config_token(home),
    "http://console:18991",
    "http://toolhost:19876",
    false,
    true,
  )
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let path = tw_stage(
      home,
      "s-candidate",
      "candtool",
      "1.0.0",
      tw_elevated_permissions(),
    )
    let pending_resp = tw_propose(port, "s-candidate", path)
    assert_eq(pending_resp.status, 200, msg=pending_resp.body)
    let pending_outcome = tw_content(pending_resp)
    let pending_candidate = tw_candidate(pending_outcome)
    let pending_id = field_string(pending_candidate, "id")
    assert_eq(field_string(pending_candidate, "status"), "pending")
    assert_true(
      path_is_regular(
        home + "/tools/candidates/" + pending_id + "/tool.manifest.json",
      ),
    )
    // Tamper with the stored candidate Wasm: the durable read verifies the digest before
    // materializing, so the grant fails with 500 before any DB activation or active dir.
    let candidate_wasm = home + "/tools/candidates/" + pending_id + "/tool.wasm"
    assert_eq(read_text_or_empty(candidate_wasm), "wasm-bytes-candtool-1.0.0")
    @fs.write_text(candidate_wasm, "tampered-wasm") catch {
      error => abort("tamper candidate wasm: " + error.to_string())
    }
    let denied = request_ok(
      port,
      "POST",
      "/api/tool-proposals/" + pending_id + "/grant",
      Some(TOKEN),
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(denied.status, 500, msg=denied.body)
    assert_true(
      denied.body.contains("could not materialize the active tool"),
      msg=denied.body,
    )
    assert_true(
      denied.body.contains("candidate wasm sha256 does not match the manifest"),
      msg=denied.body,
    )
    let still_pending = match @db.get_tool(home, pending_id) {
      Ok(Some(value)) => value
      _ => fail("pending tool row missing")
    }
    assert_eq(still_pending.status, "pending")
    assert_true(still_pending.activated_at is None)
    assert_true(!path_is_directory(home + "/tools/active/candtool"))
    assert_eq(
      tw_event_count(
        tw_events(home),
        "tool_granted",
        "person",
        Some(pending_id),
      ),
      0,
    )
    assert_eq(
      tw_event_count(
        tw_events(home),
        "tool_activated",
        "person",
        Some(pending_id),
      ),
      0,
    )
    // Restoring the candidate Wasm lets the same grant succeed through the durable read:
    // candidate -> active dir -> DB activation -> both outbox rows marked done.
    @fs.write_text(candidate_wasm, "wasm-bytes-candtool-1.0.0") catch {
      error => abort("restore candidate wasm: " + error.to_string())
    }
    let granted = request_ok(
      port,
      "POST",
      "/api/tool-proposals/" + pending_id + "/grant",
      Some(TOKEN),
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(granted.status, 200, msg=granted.body)
    let granted_view = tw_view(granted)
    assert_eq(field_string(granted_view, "status"), "active")
    assert_eq(field_string(granted_view, "scope"), "session")
    assert_true(
      path_is_regular(home + "/tools/active/candtool/tool.manifest.json"),
    )
    assert_eq(
      read_text_or_empty(home + "/tools/active/candtool/tool.wasm"),
      "wasm-bytes-candtool-1.0.0",
    )
    let granted_tool = match @db.get_tool(home, pending_id) {
      Ok(Some(value)) => value
      _ => fail("granted tool row missing")
    }
    assert_eq(granted_tool.status, "active")
    assert_eq(
      tw_event_count(
        tw_events(home),
        "tool_granted",
        "person",
        Some(pending_id),
      ),
      1,
    )
    assert_eq(
      tw_event_count(
        tw_events(home),
        "tool_activated",
        "person",
        Some(pending_id),
      ),
      1,
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "p1 tools: concurrent double grant serializes to one 200, one 409 and keeps active dir + rows consistent" {
  let home = new_home("limes-console-p1-tools-double-grant")
  write_at(home + "/sessions/s-race/.keep", "")
  let config = tw_configure(
    config_token(home),
    "http://console:18991",
    "http://toolhost:19876",
    false,
    true,
  )
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    // A 2 MiB Wasm keeps the first grant's candidate read/materialize window open long
    // enough that both requests race for the same pending tool.
    let big_wasm = "w".repeat(2_000_000)
    let path = tw_stage_wasm(
      home,
      "s-race",
      "racetool",
      "1.0.0",
      tw_elevated_permissions(),
      big_wasm,
    )
    let pending_resp = tw_propose(port, "s-race", path)
    assert_eq(pending_resp.status, 200, msg=pending_resp.body)
    let pending_outcome = tw_content(pending_resp)
    let pending_candidate = tw_candidate(pending_outcome)
    let pending_id = field_string(pending_candidate, "id")
    assert_eq(field_string(pending_candidate, "status"), "pending")
    let results : Array[Resp] = []
    @async.with_task_group(group => {
      group.spawn_bg(async fn() {
        let resp = request_ok(
          port,
          "POST",
          "/api/tool-proposals/" + pending_id + "/grant",
          Some(TOKEN),
          Some("application/json"),
          Some("{}"),
        )
        results.push(resp)
      })
      @async.sleep(1)
      group.spawn_bg(async fn() {
        let resp = request_ok(
          port,
          "POST",
          "/api/tool-proposals/" + pending_id + "/grant",
          Some(TOKEN),
          Some("application/json"),
          Some("{}"),
        )
        results.push(resp)
      })
    })
    assert_eq(results.length(), 2)
    let mut ok_count = 0
    let mut conflict_count = 0
    let mut other = ""
    for resp in results {
      if resp.status == 200 {
        ok_count += 1
      } else if resp.status == 409 {
        conflict_count += 1
        assert_true(resp.body.contains("is not pending"), msg=resp.body)
      } else {
        other = "unexpected status " +
          resp.status.to_string() +
          ": " +
          resp.body
      }
    }
    assert_eq(ok_count, 1, msg=other)
    assert_eq(conflict_count, 1, msg=other)
    // One DB activation and one pair of control events; the 409 lost before
    // pre-materialize, DB commit or any outbox row.
    let tool = match @db.get_tool(home, pending_id) {
      Ok(Some(value)) => value
      _ => fail("granted tool row missing")
    }
    assert_eq(tool.status, "active")
    assert_eq(tool.scope, "session")
    let events = tw_events(home)
    assert_eq(
      tw_event_count(events, "tool_granted", "person", Some(pending_id)),
      1,
    )
    assert_eq(
      tw_event_count(events, "tool_activated", "person", Some(pending_id)),
      1,
    )
    // The winner's active directory is still present and matches the candidate artifact.
    assert_true(
      path_is_regular(home + "/tools/active/racetool/tool.manifest.json"),
    )
    assert_true(path_is_regular(home + "/tools/active/racetool/tool.wasm"))
    assert_eq(
      read_text_or_empty(home + "/tools/active/racetool/tool.wasm"),
      big_wasm,
    )
    // Outbox: the startup toolhost row plus the winning catalog and sync rows, all done
    // with attempts 1; no open/failed row from the losing grant.
    let open = request_ok(port, "GET", "/api/outbox", Some(TOKEN), None, None)
    assert_eq(outbox_resp_rows(open).length(), 0)
    assert_eq(field_int(outbox_resp_summary(open), "pending"), 0)
    assert_eq(field_int(outbox_resp_summary(open), "failed"), 0)
    assert_eq(field_int(outbox_resp_summary(open), "done"), 3)
    let all = outbox_resp_rows(
      request_ok(port, "GET", "/api/outbox?status=all", Some(TOKEN), None, None),
    )
    assert_eq(all.length(), 3)
    assert_eq(field_string(all[0], "action"), "sync_tool_active")
    assert_eq(field_string(all[0], "status"), "done")
    assert_eq(field_int(all[0], "attempts"), 1)
    assert_eq(field_string(all[1], "action"), "refresh_mcp_catalogs")
    assert_eq(field_string(all[1], "status"), "done")
    assert_eq(field_int(all[1], "attempts"), 1)
    assert_eq(field_string(all[2], "fact_kind"), "toolhost")
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "p1 tools: failed grant rolls back through DB-derived sync, repairing another active tool and removing the pending orphan" {
  let home = new_home("limes-console-p1-tools-grant-rollback")
  write_at(home + "/sessions/s-keeper/.keep", "")
  write_at(home + "/sessions/s-seed/.keep", "")
  let config = tw_configure(
    config_token(home),
    "http://console:18991",
    "http://toolhost:19876",
    false,
    true,
  )
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    // One real active tool whose derived directory we then remove.
    let keeper_path = tw_stage(
      home,
      "s-keeper",
      "keeper",
      "1.0.0",
      tw_empty_permissions(),
    )
    let keeper_resp = tw_propose(port, "s-keeper", keeper_path)
    assert_eq(keeper_resp.status, 200, msg=keeper_resp.body)
    let keeper_id = field_string(tw_candidate(tw_content(keeper_resp)), "id")
    assert_true(
      path_is_regular(home + "/tools/active/keeper/tool.manifest.json"),
    )
    @fs.remove(
      home + "/tools/active/keeper",
      recursive=true,
      allow_missing=true,
    )
    assert_true(!path_is_directory(home + "/tools/active/keeper"))
    // A stale/orphan active entry that a DB-derived rollback sync must remove.
    write_at(home + "/tools/active/orphan/tool.manifest.json", "{}")
    // A pending tool whose DB activation fails late (scope session with an empty
    // proposing session), after its candidate read and pre-materialization succeed.
    let pending_path = tw_stage(
      home,
      "s-seed",
      "pendtool",
      "1.0.0",
      tw_elevated_permissions(),
    )
    let artifact = match
      @durable.read_tool_proposal(home, "s-seed", pending_path) {
      Ok(value) => value
      Err(error) => fail("read pending artifact: " + error)
    }
    let pending_id = @launcher.random_id(@durable.tool_id_prefix)
    let build_id = @launcher.random_id(@durable.tool_build_id_prefix)
    let now = @launcher.now_seconds()
    let pending_tool : @db.ToolRow = {
      id: pending_id,
      name: "pendtool",
      version: "1.0.0",
      description: artifact.manifest.description,
      manifest_json: artifact.manifest_text,
      manifest_sha256: artifact.manifest_sha256,
      wasm_sha256: artifact.wasm_sha256,
      entry: artifact.manifest.entry,
      requested_permissions: artifact.requested_permissions_json,
      status: "pending",
      scope: "session",
      session_id: Some(""),
      created_by: "test",
      created_at: now,
      activated_at: None,
      revoked_at: None,
    }
    let pending_build : @db.ToolBuildRow = {
      id: build_id,
      tool_id: pending_id,
      session_id: Some(""),
      source_sha256: artifact.manifest.source_sha256,
      wasm_sha256: artifact.wasm_sha256,
      artifact_dir: @durable.tool_candidate_relative_dir(pending_id),
      validation_json: "{}",
      validation_status: "valid",
      created_at: now,
    }
    match @db.insert_tool_proposal(home, pending_tool, pending_build) {
      Ok(_) => ()
      Err(error) => fail("insert pending tool: " + error)
    }
    match @durable.store_tool_candidate(home, pending_id, artifact) {
      Ok(_) => ()
      Err(error) => fail("store pending candidate: " + error)
    }
    // Grant: the candidate reads and the pending tool pre-materializes, then the DB
    // activation fails. The DB-derived rollback sync must restore `keeper` from its
    // candidate, remove `pendtool` (pending orphan) and remove `orphan`; the old blind
    // remove_active_tool(pending name) rollback would leave `keeper` missing and `orphan`
    // in place.
    let denied = request_ok(
      port,
      "POST",
      "/api/tool-proposals/" + pending_id + "/grant",
      Some(TOKEN),
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(denied.status, 500, msg=denied.body)
    assert_true(
      denied.body.contains("could not grant the tool"),
      msg=denied.body,
    )
    assert_true(
      denied.body.contains("needs the tool's proposing session_id"),
      msg=denied.body,
    )
    // DB facts: the pending tool stayed pending (and keeps its candidate); keeper active.
    let pending_after = match @db.get_tool(home, pending_id) {
      Ok(Some(value)) => value
      _ => fail("pending tool row missing")
    }
    assert_eq(pending_after.status, "pending")
    assert_true(pending_after.activated_at is None)
    assert_true(
      path_is_regular(
        home + "/tools/candidates/" + pending_id + "/tool.manifest.json",
      ),
      msg="the candidate authority is kept on a failed grant",
    )
    let keeper_after = match @db.get_tool(home, keeper_id) {
      Ok(Some(value)) => value
      _ => fail("keeper tool row missing")
    }
    assert_eq(keeper_after.status, "active")
    // The rollback sync repaired the keeper's active directory from its candidate and
    // removed both the pending orphan and the stale orphan entry.
    assert_true(
      path_is_regular(home + "/tools/active/keeper/tool.manifest.json"),
    )
    assert_eq(
      read_text_or_empty(home + "/tools/active/keeper/tool.manifest.json"),
      read_text_or_empty(
        home + "/tools/candidates/" + keeper_id + "/tool.manifest.json",
      ),
    )
    assert_eq(
      read_text_or_empty(home + "/tools/active/keeper/tool.wasm"),
      "wasm-bytes-keeper-1.0.0",
    )
    assert_true(!path_is_directory(home + "/tools/active/pendtool"))
    assert_true(!path_is_directory(home + "/tools/active/orphan"))
    // No grant events for the failed pending tool; the keeper's events are unchanged.
    let events = tw_events(home)
    assert_eq(
      tw_event_count(events, "tool_granted", "person", Some(pending_id)),
      0,
    )
    assert_eq(
      tw_event_count(events, "tool_activated", "person", Some(pending_id)),
      0,
    )
    assert_eq(
      tw_event_count(events, "tool_activated", "auto", Some(keeper_id)),
      1,
    )
    // Outbox: no row for the rolled-back activation; only the startup toolhost, keeper
    // catalog and keeper sync rows, all done with attempts 1 and nothing open.
    let open = request_ok(port, "GET", "/api/outbox", Some(TOKEN), None, None)
    assert_eq(outbox_resp_rows(open).length(), 0)
    assert_eq(field_int(outbox_resp_summary(open), "pending"), 0)
    assert_eq(field_int(outbox_resp_summary(open), "failed"), 0)
    assert_eq(field_int(outbox_resp_summary(open), "done"), 3)
    let all = outbox_resp_rows(
      request_ok(port, "GET", "/api/outbox?status=all", Some(TOKEN), None, None),
    )
    assert_eq(all.length(), 3)
    for row in all {
      assert_eq(field_string(row, "status"), "done")
      assert_eq(field_int(row, "attempts"), 1)
    }
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
