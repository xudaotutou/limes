///|
/// MCP registry hot reload tests. The console keeps the last good `McpControl`; a changed
/// registry file is picked up by the next MCP-touching request (here `GET /api/tools` and
/// `/internal/mcp/lease`), the catalog under `<home>/mcp/catalog.json` is rewritten, and a
/// broken edit keeps both the old state and the old catalog. No golden case is involved.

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
fn config_mcp_reload(home : String, registry : String) -> @core.Config {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_MCP_CONFIG_FILE" => Some(registry)
      "LIMES_MCP_SECRETS_DIR" => Some(home + "/secrets")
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
fn reload_registry_text(servers : Array[String]) -> String {
  let entries : Array[String] = []
  for server in servers {
    entries.push(server)
  }
  "{\"servers\":[" +
  entries.join(",") +
  "],\"sessions\":{\"session-a\":[\"limes_tools\"]}}"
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
async test "mcp registry hot reload: adds a server, rewrites the catalog and keeps the last good state" {
  let home = new_home("limes-console-mcp-reload")
  @fs.mkdir(home + "/secrets", recursive=true, allow_existing=true)
  let registry = home + "/servers.json"
  let catalog_path = home + "/mcp/catalog.json"
  @fs.write_text(registry, reload_registry_text([TOOL_ARTIFACT_SERVER]))
  let config = config_mcp_reload(home, registry)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // Startup wrote the catalog for registry A; GET /api/tools lists only A.
    assert_true(path_is_regular(catalog_path), msg="startup writes the catalog")
    let catalog_a = read_text_or_empty(catalog_path)
    assert_true(
      catalog_a.contains("hello_tool"),
      msg="catalog A has hello_tool",
    )
    assert_true(
      !catalog_a.contains("second_tool"),
      msg="catalog A has no second_tool",
    )
    let first = request_ok(port, "GET", "/api/tools", token, None, None)
    assert_eq(first.status, 200)
    assert_eq(reload_tool_names(first.body).join(","), "hello_tool")

    // Hot-add B by editing the registry file; the next GET picks it up without a restart
    // and rewrites the catalog with the new server.
    @fs.write_text(
      registry,
      reload_registry_text([TOOL_ARTIFACT_SERVER, RELOAD_SECOND_SERVER]),
    )
    let second = request_ok(port, "GET", "/api/tools", token, None, None)
    assert_eq(second.status, 200)
    assert_eq(
      reload_tool_names(second.body).join(","),
      "hello_tool,second_tool",
    )
    let catalog_b = read_text_or_empty(catalog_path)
    assert_true(
      catalog_b != catalog_a,
      msg="catalog is rewritten on a valid reload",
    )
    assert_true(
      catalog_b.contains("second_tool"),
      msg="catalog B has second_tool",
    )
    assert_true(
      catalog_b.contains("second_tools"),
      msg="catalog B has second_tools",
    )

    // A lease for the new server succeeds after the reload, reading its entry from the
    // refreshed in-memory state.
    let lease_b = reload_lease(port, "second_tools")
    assert_eq(lease_b.status, 200)
    assert_true(
      lease_b.body.contains("http://127.0.0.1:9878/mcp"),
      msg="lease targets the new server URL",
    )

    // A parse error keeps the last good state and does not rewrite the catalog.
    @fs.write_text(registry, "{\"servers\":[{\"name\":\"broken_tools\"")
    let after_parse_error = request_ok(
      port,
      "GET",
      "/api/tools",
      token,
      None,
      None,
    )
    assert_eq(after_parse_error.status, 200)
    assert_eq(
      reload_tool_names(after_parse_error.body).join(","),
      "hello_tool,second_tool",
    )
    assert_eq(
      read_text_or_empty(catalog_path),
      catalog_b,
      msg="a parse error must not rewrite the catalog",
    )
    let lease_after_parse_error = reload_lease(port, "second_tools")
    assert_eq(lease_after_parse_error.status, 200)

    // A structurally valid but semantically broken registry (bad digest) is refused the same
    // way: the artifact is not served and the catalog stays untouched.
    let invalid_artifact = "{\"name\":\"bad_tools\",\"url\":\"http://127.0.0.1:9/mcp\",\"auth_header\":\"\",\"tools\":[],\"artifact\":{\"name\":\"bad_tool\",\"version\":\"0.1.0\",\"description\":\"bad\",\"runtime\":\"moonrun-v1\",\"sourceSha256\":\"" +
      RELOAD_SOURCE_SHA +
      "\",\"wasmSha256\":\"not-a-digest\",\"visibility\":\"shared\"}}"
    @fs.write_text(
      registry,
      reload_registry_text([
        TOOL_ARTIFACT_SERVER,
        RELOAD_SECOND_SERVER,
        invalid_artifact,
      ]),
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
      msg="an invalid registry must not rewrite the catalog",
    )

    // A later valid edit recovers: removing B is picked up and the catalog shrinks again.
    @fs.write_text(registry, reload_registry_text([TOOL_ARTIFACT_SERVER]))
    let recovered = request_ok(port, "GET", "/api/tools", token, None, None)
    assert_eq(recovered.status, 200)
    assert_eq(reload_tool_names(recovered.body).join(","), "hello_tool")
    let catalog_c = read_text_or_empty(catalog_path)
    assert_true(catalog_c != catalog_b, msg="catalog is rewritten on recovery")
    assert_true(
      !catalog_c.contains("second_tool"),
      msg="catalog C drops second_tool",
    )
    assert_eq(reload_lease(port, "second_tools").status, 403)

    // The lease endpoint is itself MCP-touching: when it is the first request after an edit
    // it reloads the registry and rewrites the catalog before answering.
    @fs.write_text(
      registry,
      reload_registry_text([TOOL_ARTIFACT_SERVER, RELOAD_SECOND_SERVER]),
    )
    assert_eq(reload_lease(port, "second_tools").status, 200)
    assert_true(
      read_text_or_empty(catalog_path).contains("second_tool"),
      msg="a lease triggers a reload that rewrites the catalog",
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "mcp registry hot reload: session create refreshes the catalog before launching" {
  let home = new_home("limes-console-mcp-create")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let command = install_fake_podman(home)
  @fs.mkdir(home + "/secrets", recursive=true, allow_existing=true)
  let registry = home + "/servers.json"
  @fs.write_text(registry, reload_registry_text([TOOL_ARTIFACT_SERVER]))
  let config = config_local(home, command, key_file, 0UL)
  config.mcp_config_file = registry
  config.mcp_secrets_dir = home + "/secrets"
  config.mcp_internal_token = RELOAD_SERVICE_TOKEN
  let launcher = match
    @launcher.launcher_from_config(launcher_settings_from(config), config.home) {
    Ok(launcher) => launcher
    Err(error) => abort("launcher: " + error)
  }
  with_configured_app(config, launcher, port => {
    // Edit the registry, then let session creation be the first MCP-touching request: the
    // catalog must be refreshed before the launcher reads it for the new session.
    @fs.write_text(
      registry,
      reload_registry_text([TOOL_ARTIFACT_SERVER, RELOAD_SECOND_SERVER]),
    )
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
async test "mcp registry hot reload: no registry configured stays disabled and writes no catalog" {
  let home = new_home("limes-console-mcp-disabled")
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      _ => None
    }
  }
  let config = match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let listed = request_ok(port, "GET", "/api/tools", Some(TOKEN), None, None)
    assert_eq(listed.status, 200)
    assert_eq(tools_array(parse_json(listed.body)).length(), 0)
    assert_true(
      !path_is_regular(home + "/mcp/catalog.json"),
      msg="no catalog is written without a configured registry",
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
