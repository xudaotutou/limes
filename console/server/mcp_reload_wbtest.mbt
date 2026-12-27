///|
/// MCP registry refresh tests (ADR 0035). The registry is `console.db`: a person's
/// create/update/delete through `/api/mcp-servers` takes effect on the next MCP-touching
/// request (`GET /api/tools`, `/internal/mcp/lease`, session create) without a restart, and
/// the catalog under `<home>/mcp/catalog.json` is rewritten when the effective control
/// changes. Invalid input is refused before the store, so the previous state and catalog
/// stay untouched. No golden case is involved.

///|
const RELOAD_SOURCE_SHA : String = "1111111111111111111111111111111111111111111111111111111111111111"

///|
const RELOAD_WASM_SHA : String = "2222222222222222222222222222222222222222222222222222222222222222"

///|
const RELOAD_SECOND_SERVER : String = "{\"name\":\"second_tools\",\"url\":\"http://127.0.0.1:9878/mcp\",\"auth_header\":\"\",\"tools\":[{\"name\":\"second_tool\",\"description\":\"second\",\"inputSchema\":{\"type\":\"object\"}}],\"artifact\":{\"name\":\"second_tool\",\"version\":\"0.2.0\",\"description\":\"A second tool artifact used by the reload tests\",\"runtime\":\"moonrun-v1\",\"inputSchema\":{\"type\":\"object\"},\"permissions\":{},\"sourceSha256\":\"" +
  RELOAD_SOURCE_SHA +
  "\",\"wasmSha256\":\"" +
  RELOAD_WASM_SHA +
  "\",\"visibility\":\"shared\"}}"

///|
const RELOAD_SERVICE_TOKEN : String = "reload-service-token"

///|
fn config_mcp_reload(home : String) -> @core.Config {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_MCP_INTERNAL_TOKEN" => Some(RELOAD_SERVICE_TOKEN)
      _ => None
    }
  }
  match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
}

///|
fn reload_tool_names(body : String) -> Array[String] {
  let names : Array[String] = []
  for item in tools_array(parse_json(body)) {
    names.push(tools_field_string(as_object(item), "name"))
  }
  names
}

///|
async fn reload_lease(port : UInt16, server : String) -> Resp {
  request_ok(
    port,
    "POST",
    "/internal/mcp/lease",
    Some(RELOAD_SERVICE_TOKEN),
    Some("application/json"),
    Some("{\"session_id\":\"session-b\",\"server\":\"" + server + "\"}"),
  )
}

///|
async fn reload_add_server(port : UInt16, entry : String) -> Resp {
  request_ok(
    port,
    "POST",
    "/api/mcp-servers",
    Some(TOKEN),
    Some("application/json"),
    Some(entry),
  )
}

///|
async test "mcp registry refresh: API add/delete, catalog rewrite and refused invalid input" {
  let home = new_home("limes-console-mcp-reload")
  let catalog_path = home + "/mcp/catalog.json"
  let config = config_mcp_reload(home)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // Startup derives the effective control from console.db and writes the catalog (empty
    // registry here).
    assert_true(path_is_regular(catalog_path), msg="startup writes the catalog")
    let empty = request_ok(port, "GET", "/api/tools", token, None, None)
    assert_eq(empty.status, 200)
    assert_eq(reload_tool_names(empty.body).length(), 0)

    // Add A through the person API; the next GET /api/tools picks it up and rewrites the
    // catalog.
    let added_a = reload_add_server(port, TOOL_ARTIFACT_SERVER)
    assert_eq(added_a.status, 201, msg=added_a.body)
    let first = request_ok(port, "GET", "/api/tools", token, None, None)
    assert_eq(first.status, 200)
    assert_eq(reload_tool_names(first.body).join(","), "hello_tool")
    let catalog_a = read_text_or_empty(catalog_path)
    assert_true(
      catalog_a.contains("hello_tool"),
      msg="catalog A has hello_tool",
    )

    // Add B without a restart; the next GET sees both and rewrites the catalog.
    let added_b = reload_add_server(port, RELOAD_SECOND_SERVER)
    assert_eq(added_b.status, 201, msg=added_b.body)
    let second = request_ok(port, "GET", "/api/tools", token, None, None)
    assert_eq(second.status, 200)
    assert_eq(
      reload_tool_names(second.body).join(","),
      "hello_tool,second_tool",
    )
    let catalog_b = read_text_or_empty(catalog_path)
    assert_true(catalog_b != catalog_a, msg="catalog is rewritten on a change")
    assert_true(
      catalog_b.contains("second_tool"),
      msg="catalog B has second_tool",
    )
    assert_true(
      catalog_b.contains("second_tools"),
      msg="catalog B has second_tools",
    )
    let lease_b = reload_lease(port, "second_tools")
    assert_eq(lease_b.status, 200)
    assert_true(
      lease_b.body.contains("http://127.0.0.1:9878/mcp"),
      msg="lease targets the added server URL",
    )

    // Invalid input is refused before the store: the effective state and catalog stay
    // untouched (bad digest, reserved name, malformed body).
    let invalid_artifact = "{\"name\":\"bad_tools\",\"url\":\"http://127.0.0.1:9/mcp\",\"auth_header\":\"\",\"tools\":[],\"artifact\":{\"name\":\"bad_tool\",\"version\":\"0.1.0\",\"description\":\"bad\",\"runtime\":\"moonrun-v1\",\"sourceSha256\":\"" +
      RELOAD_SOURCE_SHA +
      "\",\"wasmSha256\":\"not-a-digest\",\"visibility\":\"shared\"}}"
    let refused = reload_add_server(port, invalid_artifact)
    assert_eq(refused.status, 400, msg=refused.body)
    let reserved = reload_add_server(
      port, "{\"name\":\"limes_control\",\"url\":\"http://127.0.0.1:9/mcp\",\"auth_header\":\"\",\"tools\":[]}",
    )
    assert_eq(reserved.status, 400, msg=reserved.body)
    assert_true(
      reserved.body.contains("reserved"),
      msg="reserved refusal names the rule: " + reserved.body,
    )
    let after_invalid = request_ok(port, "GET", "/api/tools", token, None, None)
    assert_eq(after_invalid.status, 200)
    assert_eq(
      reload_tool_names(after_invalid.body).join(","),
      "hello_tool,second_tool",
    )
    assert_eq(
      read_text_or_empty(catalog_path),
      catalog_b,
      msg="a refused edit must not rewrite the catalog",
    )

    // Delete B: the next request drops it and the catalog shrinks again.
    let deleted = request_ok(
      port,
      "DELETE",
      "/api/mcp-servers/second_tools",
      token,
      None,
      None,
    )
    assert_eq(deleted.status, 204, msg=deleted.body)
    let recovered = request_ok(port, "GET", "/api/tools", token, None, None)
    assert_eq(recovered.status, 200)
    assert_eq(reload_tool_names(recovered.body).join(","), "hello_tool")
    let catalog_c = read_text_or_empty(catalog_path)
    assert_true(catalog_c != catalog_b, msg="catalog is rewritten on delete")
    assert_true(
      !catalog_c.contains("second_tool"),
      msg="catalog C drops second_tool",
    )
    assert_eq(reload_lease(port, "second_tools").status, 403)

    // The lease endpoint is itself MCP-touching: when a DB row appears without an API
    // call in between, the lease refreshes the control and rewrites the catalog.
    seed_registry_text(home, "{\"servers\":[" + RELOAD_SECOND_SERVER + "]}")
    let lease_after_db = reload_lease(port, "second_tools")
    assert_eq(lease_after_db.status, 200, msg=lease_after_db.body)
    assert_true(
      read_text_or_empty(catalog_path).contains("second_tool"),
      msg="a lease triggers a refresh that rewrites the catalog",
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "mcp registry refresh: session create refreshes the catalog before launching" {
  let home = new_home("limes-console-mcp-create")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let command = install_fake_podman(home)
  let config = config_local(home, command, key_file, 0UL)
  config.mcp_internal_token = RELOAD_SERVICE_TOKEN
  let launcher = match
    @launcher.launcher_from_config(launcher_settings_from(config), config.home) {
    Ok(launcher) => launcher
    Err(error) => abort("launcher: " + error)
  }
  with_configured_app(config, launcher, port => {
    // Add a server straight into console.db, then let session creation be the first
    // MCP-touching request: the catalog must be refreshed before the launcher reads it.
    seed_registry_text(home, "{\"servers\":[" + RELOAD_SECOND_SERVER + "]}")
    let created = request_ok(
      port,
      "POST",
      "/api/sessions",
      Some(TOKEN),
      Some("application/json"),
      Some("{\"task\":\"use the tool\",\"session\":\"reload-create\"}"),
    )
    assert_eq(created.status, 201, msg=created.body)
    let catalog = read_text_or_empty(home + "/mcp/catalog.json")
    assert_true(
      catalog.contains("second_tool"),
      msg="session create refreshes the catalog before launch: " + catalog,
    )
    assert_eq(reload_lease(port, "second_tools").status, 200)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "mcp registry refresh: an empty registry writes an empty catalog, not a stale one" {
  let home = new_home("limes-console-mcp-empty")
  let config = config_mcp_reload(home)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let listed = request_ok(port, "GET", "/api/tools", Some(TOKEN), None, None)
    assert_eq(listed.status, 200)
    assert_eq(tools_array(parse_json(listed.body)).length(), 0)
    // The DB-backed control is always active, so startup rewrites the catalog to the
    // current (empty) registry instead of leaving a stale file behind.
    let catalog = read_text_or_empty(home + "/mcp/catalog.json")
    assert_true(
      catalog.contains("\"servers\":[]"),
      msg="empty registry writes an empty catalog: " + catalog,
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
