///|
/// Route and HTTP tests for `GET /api/tools`, the read-only tool-artifact metadata surface.
/// The route is exact and GET/HEAD only; auth, 401, 404 and 405 come from the generic
/// dispatch, so these tests pin that no special case crept in. The registry carries one
/// artifact server, one legacy MCP server (which must not be listed), an explicit session
/// allowlist and a credential file whose value must never appear in the body.

///|
const TOOL_SOURCE_SHA : String = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

///|
const TOOL_WASM_SHA : String = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"

///|
const TOOL_ARTIFACT_SERVER : String = "{\"name\":\"limes_tools\",\"url\":\"http://127.0.0.1:9876/mcp\",\"auth_header\":\"\",\"tools\":[{\"name\":\"hello_tool\",\"description\":\"hello\",\"inputSchema\":{\"type\":\"object\"}}],\"artifact\":{\"name\":\"hello_tool\",\"version\":\"0.1.0\",\"description\":\"A tiny tool artifact used by the offline tests\",\"runtime\":\"moonrun-v1\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}},\"permissions\":{\"fs\":{\"read\":[],\"write\":[]}},\"sourceSha256\":\"" +
  TOOL_SOURCE_SHA +
  "\",\"wasmSha256\":\"" +
  TOOL_WASM_SHA +
  "\",\"visibility\":\"shared\"}}"

///|
const LEGACY_ARTIFACT_SERVER : String = "{\"name\":\"legacy\",\"url\":\"http://127.0.0.1:9877/mcp\",\"auth_header\":\"authorization\",\"credential\":\"legacy-secret\",\"tools\":[]}"

///|
async fn config_tools(
  home : String,
  registry : String,
  secrets_dir : String,
) -> @core.Config {
  let _ = secrets_dir
  // Seed console.db from the legacy registry fixture when the test wrote one; the console
  // itself never reads a registry file (ADR 0035).
  seed_registry_file(home, registry)
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      _ => None
    }
  }
  match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
}

///|
fn tools_array(body : @json.Json) -> Array[@json.Json] {
  let fields = as_object(body)
  as_array(
    match fields.get("tools") {
      Some(value) => value
      None => abort("missing tools")
    },
  )
}

///|
fn tools_field_string(obj : Map[String, @json.Json], key : String) -> String {
  match obj.get(key) {
    Some(@json.Json::String(value)) => value
    _ => abort("expected string field " + key)
  }
}

///|
fn tools_field_array(
  obj : Map[String, @json.Json],
  key : String,
) -> Array[@json.Json] {
  match obj.get(key) {
    Some(@json.Json::Array(items)) => items
    _ => abort("expected array field " + key)
  }
}

///|
fn tools_field_object(
  obj : Map[String, @json.Json],
  key : String,
) -> Map[String, @json.Json] {
  match obj.get(key) {
    Some(@json.Json::Object(fields)) => fields
    _ => abort("expected object field " + key)
  }
}

///|
fn tools_string_at(items : Array[@json.Json], index : Int32) -> String {
  match items[index] {
    @json.Json::String(value) => value
    _ => abort("expected a JSON string at index " + index.to_string())
  }
}

///|
test "tools route is exact, GET/HEAD only, and not the catch-all" {
  let route = match_route("/api/tools")
  assert_true(route.kind is Tools)
  assert_eq(route.raw_id, "")
  assert_eq(route.raw_tail, "")
  assert_eq(route.allow, "GET,HEAD")
  assert_true(route_allows(route, Get))
  assert_true(route_allows(route, Head))
  assert_true(!route_allows(route, Post))
  assert_true(!route_allows(route, Delete))
  // Suffixed, trailing-slash and lookalike paths are not the tools route: they fall to the
  // GET/HEAD-only catch-all, so a POST there is 405 and an authenticated GET is 404.
  for
    path in [
      "/api/tools/", "/api/tools/x", "/api/tools/x/y", "/api/tool", "/api/tools%2fx",
      "/api/tools/prune",
    ] {
    let other = match_route(path)
    assert_true(other.kind is Static, msg=path)
    assert_eq(other.allow, "GET,HEAD", msg=path)
    assert_true(route_allows(other, Get), msg=path)
    assert_true(route_allows(other, Head), msg=path)
    assert_true(!route_allows(other, Post), msg=path)
  }
}

///|
async test "GET /api/tools keeps the generic auth, 404 and 405 rules and leaks no secrets" {
  let home = new_home("limes-console-tools")
  @fs.mkdir(home + "/secrets", recursive=true, allow_existing=true)
  @fs.write_text(home + "/secrets/legacy-secret", "legacy-secret-value\n")
  @fs.write_text(
    home + "/servers.json",
    "{\"servers\":[" +
    TOOL_ARTIFACT_SERVER +
    "," +
    LEGACY_ARTIFACT_SERVER +
    "],\"sessions\":{\"session-a\":[\"limes_tools\"]}}",
  )
  let config = config_tools(home, home + "/servers.json", home + "/secrets")
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // Auth is the generic middleware: no token is 401, before method and before 404.
    let unauth = request_ok(port, "GET", "/api/tools", None, None, None)
    assert_eq(unauth.status, 401)
    assert_eq(header_of(unauth, "www-authenticate"), "Bearer")
    assert_eq(unauth.body, "{\"error\":\"missing or invalid bearer token\"}")
    assert_eq(header_of(unauth, "allow"), "")
    let unauth_post = request_ok(port, "POST", "/api/tools", None, None, None)
    assert_eq(unauth_post.status, 401)
    assert_eq(header_of(unauth_post, "allow"), "GET,HEAD")
    let unauth_nested = request_ok(
      port,
      "GET",
      "/api/tools/x",
      None,
      None,
      None,
    )
    assert_eq(unauth_nested.status, 401)

    // A wrong method on the exact route is the generic 405 with the route's Allow header.
    for verb in ["POST", "DELETE", "PUT", "PATCH"] {
      let wrong = request_ok(port, verb, "/api/tools", token, None, None)
      assert_eq(wrong.status, 405, msg=verb)
      assert_eq(header_of(wrong, "allow"), "GET,HEAD", msg=verb)
      assert_eq(wrong.body, "", msg=verb)
    }
    // `/api/tools/x` is not a route: authenticated, it is the JSON 404, never the handler.
    for path in ["/api/tools/x", "/api/tools/"] {
      let nested = request_ok(port, "GET", path, token, None, None)
      assert_eq(nested.status, 404, msg=path)
      assert_eq(nested.body, "{\"error\":\"no such endpoint\"}", msg=path)
    }

    // GET /api/tools returns every contract field for the artifact server only.
    let listed = request_ok(port, "GET", "/api/tools", token, None, None)
    assert_eq(listed.status, 200)
    assert_eq(header_of(listed, "content-type"), "application/json")
    let tools = tools_array(parse_json(listed.body))
    assert_eq(tools.length(), 1)
    let tool = as_object(tools[0])
    assert_eq(tools_field_string(tool, "name"), "hello_tool")
    assert_eq(tools_field_string(tool, "version"), "0.1.0")
    assert_eq(
      tools_field_string(tool, "description"),
      "A tiny tool artifact used by the offline tests",
    )
    assert_eq(tools_field_string(tool, "runtime"), "moonrun-v1")
    assert_eq(tools_field_string(tool, "sourceSha256"), TOOL_SOURCE_SHA)
    assert_eq(tools_field_string(tool, "wasmSha256"), TOOL_WASM_SHA)
    assert_eq(tools_field_string(tool, "visibility"), "shared")
    assert_eq(tools_field_string(tool, "server"), "limes_tools")
    let schema = tools_field_object(tool, "inputSchema")
    assert_true(schema.contains("properties"))
    let permissions = tools_field_object(tool, "permissions")
    let fs = tools_field_object(permissions, "fs")
    assert_eq(tools_field_array(fs, "read").length(), 0)
    assert_eq(tools_field_array(fs, "write").length(), 0)
    // An explicit session entry is reflected as the allowlist array.
    let allowed = tools_field_array(tool, "allowedSessions")
    assert_eq(allowed.length(), 1)
    assert_eq(tools_string_at(allowed, 0), "session-a")

    // The legacy server is absent and nothing server-side leaks: no URL, credential,
    // auth header, secret path, secret value or operator token.
    for
      forbidden in [
        "legacy",
        "http://127.0.0.1",
        "auth_header",
        "credential",
        "9877",
        "legacy-secret-value",
        home + "/secrets",
        TOKEN,
      ] {
      assert_true(
        !listed.body.contains(forbidden),
        msg="response must not contain " + forbidden,
      )
    }

    // HEAD is allowed and carries the same headers without a body.
    let head = request_ok(port, "HEAD", "/api/tools", token, None, None)
    assert_eq(head.status, 200)
    assert_eq(head.body, "")
    assert_eq(header_of(head, "content-type"), "application/json")
    assert_eq(
      header_of(head, "content-length"),
      @utf8.encode(listed.body).length().to_string(),
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)

  // Without an artifact the endpoint still answers 200 with an empty list: the handler is
  // generic and the registry (not the server) decides what is listed.
  let legacy_home = new_home("limes-console-tools-legacy")
  @fs.write_text(
    legacy_home + "/servers.json",
    "{\"servers\":[" + LEGACY_ARTIFACT_SERVER + "]}",
  )
  let legacy_config = config_tools(
    legacy_home,
    legacy_home + "/servers.json",
    legacy_home + "/secrets",
  )
  with_configured_app(legacy_config, @launcher.Launcher::Noop, port => {
    let listed = request_ok(port, "GET", "/api/tools", Some(TOKEN), None, None)
    assert_eq(listed.status, 200)
    assert_eq(tools_array(parse_json(listed.body)).length(), 0)
  })
  @fs.remove(legacy_home, recursive=true, allow_missing=true)
}
