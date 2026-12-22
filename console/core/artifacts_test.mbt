// Black-box tests for tool-artifact metadata on MCP server entries (ADR 0017 §4):
// registry validation, `visibility` semantics and the secret-free `GET /api/tools` body.

///|
let artifact_source_sha256 : String = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

///|
let artifact_wasm_sha256 : String = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"

///|
fn artifact_valid_json() -> String {
  "{\"name\":\"hello_tool\",\"version\":\"0.1.0\",\"description\":\"A tiny tool artifact used by the offline tests\",\"runtime\":\"moonrun-v1\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}},\"permissions\":{\"fs\":{\"read\":[],\"write\":[]}},\"sourceSha256\":\"" +
  artifact_source_sha256 +
  "\",\"wasmSha256\":\"" +
  artifact_wasm_sha256 +
  "\",\"visibility\":\"shared\"}"
}

///|
fn artifact_named_json(name : String) -> String {
  artifact_valid_json().replace_all(
    old="\"name\":\"hello_tool\"",
    new="\"name\":\"" + name + "\"",
  )
}

///|
/// One MCP server entry; `artifact` is the raw JSON value for the `artifact` field, or None
/// for a legacy server. `auth_header: ""` lets `lease` succeed without a credential file.
fn artifact_server(name : String, artifact : String?) -> String {
  let base = "{\"name\":\"" +
    name +
    "\",\"url\":\"https://mcp.example/" +
    name +
    "\",\"auth_header\":\"\",\"tools\":[{\"name\":\"hello_tool\",\"description\":\"hello\",\"inputSchema\":{\"type\":\"object\"}}]"
  match artifact {
    Some(artifact) => base + ",\"artifact\":" + artifact + "}"
    None => base + "}"
  }
}

///|
/// A server whose URL, auth header, credential and secrets directory all carry sentinels, to
/// prove `tools_json` never renders any of them. The credential becomes a secret row and
/// `credential_ref`; the reference and the value must both stay out of the artifact body.
fn artifact_server_with_secrets(name : String, artifact : String) -> String {
  "{\"name\":\"" +
  name +
  "\",\"url\":\"https://mcp.example/URL-SENTINEL\",\"auth_header\":\"AUTH-HEADER-SENTINEL\",\"credential\":\"CREDENTIAL-SENTINEL\",\"tools\":[],\"artifact\":" +
  artifact +
  "}"
}

///|
fn registry_body(servers : Array[String], sessions : String?) -> String {
  let mut body = "{\"servers\":[" + servers.join(",") + "]"
  match sessions {
    Some(sessions) => body = body + ",\"sessions\":" + sessions
    None => ()
  }
  body + "}"
}

///|
const ARTIFACT_TEST_SECRET_REF : String = "sec_000000000000000000000001"

///|
/// Seed `console.db` from the legacy registry-fixture JSON the tests author, then build the
/// MCP control from the DB rows + allowlists (`McpControl::from_db`). ADR 0035: the console
/// reads `mcp_servers`/`mcp_server_sessions` and the secret store, never a registry file.
fn seeded_artifact_control(
  root : String,
  body : String,
) -> Result[@core.McpControl, String] {
  let home = root + "/home"
  let parsed = @json.parse(body) catch {
    _ => return Err("registry fixture is not valid JSON")
  }
  let obj = match parsed {
    @json.Json::Object(map) => map
    _ => return Err("registry fixture is not a JSON object")
  }
  let servers = match obj.get("servers") {
    Some(@json.Json::Array(items)) => items
    _ => []
  }
  let session_map : Map[String, @json.Json] = match obj.get("sessions") {
    Some(@json.Json::Object(map)) => map
    _ => Map([])
  }
  // The fixture may name a credential; keep a secret row so the FK is satisfied and the
  // ref exists to be checked for leaks.
  let secret : @db.SecretRow = {
    id: ARTIFACT_TEST_SECRET_REF,
    kind: "mcp",
    label: "fixture",
    fingerprint: "fixture",
    created_at: 1L,
    updated_at: 1L,
  }
  match @db.upsert_secret(home, secret) {
    Ok(_) => ()
    Err(error) => return Err("seed secret: " + error)
  }
  let mut index = 0
  for item in servers {
    let entry = match item {
      @json.Json::Object(map) => map
      _ => return Err("registry fixture server is not a JSON object")
    }
    let name = match entry.get("name") {
      Some(@json.Json::String(value)) => value
      _ => return Err("registry fixture server has no name")
    }
    let url = match entry.get("url") {
      Some(@json.Json::String(value)) => value
      _ => return Err("registry fixture server has no url")
    }
    let auth_header = match entry.get("auth_header") {
      Some(@json.Json::String(value)) => value
      None => "authorization"
      _ => return Err("registry fixture auth_header is not a string")
    }
    let tools_json = match entry.get("tools") {
      Some(@json.Json::Array(items)) => @json.Json::array(items).stringify()
      None => "[]"
      _ => return Err("registry fixture tools is not an array")
    }
    let artifact_json : String? = match entry.get("artifact") {
      None | Some(@json.Json::Null) => None
      Some(value) => Some(value.stringify())
    }
    let credential_ref : String? = match entry.get("credential") {
      Some(@json.Json::String(_)) => Some(ARTIFACT_TEST_SECRET_REF)
      _ => None
    }
    let row : @db.McpServerRow = {
      name,
      url,
      auth_header,
      credential_ref,
      tools_json,
      artifact_json,
      enabled: true,
      created_at: 1L + index.to_int64(),
      updated_at: 1L + index.to_int64(),
    }
    match @db.upsert_mcp_server(home, row) {
      Ok(_) => ()
      Err(error) => return Err("seed MCP server: " + error)
    }
    let allowlist : Array[String] = []
    for session, names in session_map {
      match names {
        @json.Json::Array(items) =>
          for candidate in items {
            match candidate {
              @json.Json::String(server) =>
                if server == name {
                  allowlist.push(session)
                }
              _ => ()
            }
          }
        _ => ()
      }
    }
    allowlist.sort_by(fn(left, right) { left.compare(right) })
    let value : Array[String]? = if allowlist.length() == 0 {
      None
    } else {
      Some(allowlist)
    }
    match @db.set_mcp_server_allowlist(home, name, value) {
      Ok(_) => ()
      Err(error) => return Err("seed MCP allowlist: " + error)
    }
    index += 1
  }
  @core.McpControl::from_db(home, root + "/SECRETS-DIR-SENTINEL")
}

///|
fn load_artifact_registry(
  tag : String,
  body : String,
) -> (String, @core.McpControl) raise {
  let root = temp_dir("artifact-" + tag)
  let control = match seeded_artifact_control(root, body) {
    Ok(control) => control
    Err(error) => fail("expected a valid registry (" + tag + "), got: " + error)
  }
  (root, control)
}

///|
fn expect_artifact_refused(
  tag : String,
  body : String,
  needle : String,
) -> Unit raise {
  let root = temp_dir("artifact-" + tag)
  let result = seeded_artifact_control(root, body)
  cleanup(root)
  match result {
    Ok(_) => fail("expected the registry to be refused (" + tag + ")")
    Err(error) =>
      if !error.contains(needle) {
        fail(
          "expected the refusal for " +
          tag +
          " to mention '" +
          needle +
          "', got: " +
          error,
        )
      }
  }
}

///|
fn json_object_field(value : @json.Json, key : String) -> @json.Json raise {
  match value {
    @json.Json::Object(map) =>
      match map.get(key) {
        Some(field) => field
        None => fail("missing JSON field '" + key + "'")
      }
    _ => fail("expected a JSON object")
  }
}

///|
fn json_string_field(value : @json.Json, key : String) -> String raise {
  match json_object_field(value, key) {
    @json.Json::String(text) => text
    _ => fail("JSON field '" + key + "' is not a string")
  }
}

///|
fn json_array_field(
  value : @json.Json,
  key : String,
) -> Array[@json.Json] raise {
  match json_object_field(value, key) {
    @json.Json::Array(items) => items
    _ => fail("JSON field '" + key + "' is not an array")
  }
}

///|
fn tools_list(control : @core.McpControl) -> Array[@json.Json] raise {
  json_array_field(control.tools_json(), "tools")
}

///|
fn assert_allowed_sessions(
  tool : @json.Json,
  expected : Array[String]?,
) -> Unit raise {
  match expected {
    None =>
      match json_object_field(tool, "allowedSessions") {
        @json.Json::Null => ()
        _ => fail("expected allowedSessions: null")
      }
    Some(expected) => {
      let items = json_array_field(tool, "allowedSessions")
      assert_eq(items.length(), expected.length())
      for index in 0..<expected.length() {
        match items[index] {
          @json.Json::String(value) => assert_eq(value, expected[index])
          _ =>
            fail("allowedSessions[" + index.to_string() + "] is not a string")
        }
      }
    }
  }
}

///|
test "artifact metadata: tools_json lists only artifacts and every field" {
  let body = registry_body(
    [
      artifact_server("legacy_mcp", None),
      artifact_server("limes_tools", Some(artifact_valid_json())),
    ],
    None,
  )
  let (root, control) = load_artifact_registry("list", body)
  let tools = tools_list(control)
  assert_eq(tools.length(), 1)
  let tool = tools[0]
  assert_eq(json_string_field(tool, "name"), "hello_tool")
  assert_eq(json_string_field(tool, "version"), "0.1.0")
  assert_eq(
    json_string_field(tool, "description"),
    "A tiny tool artifact used by the offline tests",
  )
  assert_eq(json_string_field(tool, "runtime"), "moonrun-v1")
  assert_eq(json_string_field(tool, "sourceSha256"), artifact_source_sha256)
  assert_eq(json_string_field(tool, "wasmSha256"), artifact_wasm_sha256)
  assert_eq(json_string_field(tool, "visibility"), "shared")
  assert_eq(json_string_field(tool, "server"), "limes_tools")
  assert_allowed_sessions(tool, None)
  match json_object_field(tool, "inputSchema") {
    @json.Json::Object(map) =>
      match map.get("type") {
        Some(@json.Json::String(kind)) => assert_eq(kind, "object")
        _ => fail("inputSchema lost its type")
      }
    _ => fail("inputSchema is not an object")
  }
  match json_object_field(tool, "permissions") {
    @json.Json::Object(map) =>
      match map.get("fs") {
        Some(@json.Json::Object(fs)) =>
          assert_eq(fs.get("read") is Some(_), true)
        _ => fail("permissions lost its fs entry")
      }
    _ => fail("permissions is not an object")
  }
  let artifacts = control.artifacts()
  assert_eq(artifacts.length(), 1)
  let (server_name, artifact) = artifacts[0]
  assert_eq(server_name, "limes_tools")
  assert_eq(artifact.name, "hello_tool")
  assert_eq(artifact.version, "0.1.0")
  assert_eq(artifact.runtime, "moonrun-v1")
  assert_eq(artifact.source_sha256, artifact_source_sha256)
  assert_eq(artifact.wasm_sha256, artifact_wasm_sha256)
  assert_eq(artifact.visibility, "shared")
  cleanup(root)
}

///|
test "artifact visibility is metadata only: the per-server allowlist decides" {
  let session_artifact = artifact_valid_json().replace_all(
    old="\"visibility\":\"shared\"",
    new="\"visibility\":\"session\"",
  )
  let body = registry_body(
    [artifact_server("limes_tools", Some(session_artifact))],
    None,
  )
  // ADR 0035: no allowlist rows means every session is allowed, even for a
  // visibility "session" artifact (visibility is display metadata, never authorization).
  let (root, control) = load_artifact_registry("session-none", body)
  assert_eq(control.session_allows("s1", "limes_tools"), true)
  let tools = tools_list(control)
  assert_eq(tools.length(), 1)
  assert_allowed_sessions(tools[0], None)
  match control.lease("s1", "limes_tools") {
    Ok(lease) => assert_eq(lease.server, "limes_tools")
    Err(error) => fail("no allowlist rows must allow every session: " + error)
  }
  cleanup(root)
  let explicitly_allowed = registry_body(
    [artifact_server("limes_tools", Some(session_artifact))],
    Some("{\"s1\":[\"limes_tools\"]}"),
  )
  let (root2, control2) = load_artifact_registry(
    "session-s1", explicitly_allowed,
  )
  assert_eq(control2.session_allows("s1", "limes_tools"), true)
  assert_eq(control2.session_allows("s2", "limes_tools"), false)
  let tools2 = tools_list(control2)
  assert_eq(tools2.length(), 1)
  assert_allowed_sessions(tools2[0], Some(["s1"]))
  match control2.lease("s1", "limes_tools") {
    Ok(lease) => assert_eq(lease.server, "limes_tools")
    Err(error) => fail("an explicitly allowed session must lease: " + error)
  }
  match control2.lease("s2", "limes_tools") {
    Ok(_) =>
      fail("a session-only artifact must not lease to a session not listed")
    Err(error) => assert_true(error.contains("is not allowed for this session"))
  }
  cleanup(root2)
}

///|
test "artifact visibility: shared without an entry is allowed, legacy unchanged" {
  let body = registry_body(
    [
      artifact_server("limes_tools", Some(artifact_valid_json())),
      artifact_server("legacy_mcp", None),
    ],
    None,
  )
  let (root, control) = load_artifact_registry("shared", body)
  assert_eq(control.session_allows("s1", "limes_tools"), true)
  assert_eq(control.session_allows("s1", "legacy_mcp"), true)
  assert_eq(control.session_allows("s1", "missing_server"), false)
  match control.lease("s1", "limes_tools") {
    Ok(_) => ()
    Err(error) =>
      fail("a shared artifact must lease without an allowlist entry: " + error)
  }
  cleanup(root)
}

///|
test "artifact metadata: registry order and explicit session lists" {
  let body = registry_body(
    [
      artifact_server("zeta_srv", Some(artifact_named_json("zeta_tool"))),
      artifact_server("legacy_mcp", None),
      artifact_server("alpha_srv", Some(artifact_named_json("alpha_tool"))),
    ],
    Some("{\"s2\":[\"alpha_srv\"],\"s1\":[\"alpha_srv\"],\"s3\":[]}"),
  )
  let (root, control) = load_artifact_registry("order", body)
  let tools = tools_list(control)
  assert_eq(tools.length(), 2)
  assert_eq(json_string_field(tools[0], "name"), "zeta_tool")
  assert_eq(json_string_field(tools[0], "server"), "zeta_srv")
  assert_allowed_sessions(tools[0], None)
  assert_eq(json_string_field(tools[1], "name"), "alpha_tool")
  assert_eq(json_string_field(tools[1], "server"), "alpha_srv")
  assert_allowed_sessions(tools[1], Some(["s1", "s2"]))
  let artifacts = control.artifacts()
  assert_eq(artifacts.length(), 2)
  assert_eq(artifacts[0].0, "zeta_srv")
  assert_eq(artifacts[0].1.name, "zeta_tool")
  assert_eq(artifacts[1].0, "alpha_srv")
  assert_eq(artifacts[1].1.name, "alpha_tool")
  // The allowlist is per server: zeta_srv has no rows, so every session may use it;
  // alpha_srv allowlists s1 and s2 only, so s3 is refused it.
  assert_eq(control.session_allows("s3", "zeta_srv"), true)
  assert_eq(control.session_allows("s1", "zeta_srv"), true)
  assert_eq(control.session_allows("s1", "alpha_srv"), true)
  assert_eq(control.session_allows("s2", "alpha_srv"), true)
  assert_eq(control.session_allows("s3", "alpha_srv"), false)
  cleanup(root)
}

///|
test "artifact metadata: unknown extra fields are ignored" {
  let artifact = artifact_valid_json().replace_all(
    old="\"visibility\":\"shared\"",
    new="\"visibility\":\"shared\",\"builder\":{\"tool\":\"forge\"},\"entry\":\"tool.wasm\"",
  )
  let body = registry_body(
    [artifact_server("limes_tools", Some(artifact))],
    None,
  )
  let (root, control) = load_artifact_registry("extra", body)
  let tools = tools_list(control)
  assert_eq(tools.length(), 1)
  assert_eq(json_string_field(tools[0], "name"), "hello_tool")
  cleanup(root)
}

///|
test "artifact validation: malformed metadata is refused at load" {
  let valid = artifact_valid_json()
  // Wrong runtime.
  expect_artifact_refused(
    "runtime",
    registry_body(
      [
        artifact_server(
          "limes_tools",
          Some(
            valid.replace_all(
              old="\"runtime\":\"moonrun-v1\"",
              new="\"runtime\":\"wasmtime-v1\"",
            ),
          ),
        ),
      ],
      None,
    ),
    "runtime",
  )
  // 63-hex source digest.
  expect_artifact_refused(
    "short-digest",
    registry_body(
      [
        artifact_server(
          "limes_tools",
          Some(
            valid.replace_all(
              old="\"sourceSha256\":\"" + artifact_source_sha256 + "\"",
              new="\"sourceSha256\":\"" +
                artifact_source_sha256[0:63].to_owned() +
                "\"",
            ),
          ),
        ),
      ],
      None,
    ),
    "sourceSha256",
  )
  // Uppercase hex wasm digest.
  expect_artifact_refused(
    "upper-digest",
    registry_body(
      [
        artifact_server(
          "limes_tools",
          Some(
            valid.replace_all(
              old="\"wasmSha256\":\"" + artifact_wasm_sha256 + "\"",
              new="\"wasmSha256\":\"" +
                artifact_wasm_sha256.replace_all(old="a", new="A") +
                "\"",
            ),
          ),
        ),
      ],
      None,
    ),
    "wasmSha256",
  )
  // Bad names.
  for bad_name in ["Hello", "a/b", ""] {
    expect_artifact_refused(
      "bad-name",
      registry_body(
        [artifact_server("limes_tools", Some(artifact_named_json(bad_name)))],
        None,
      ),
      "invalid name",
    )
  }
  // Unknown visibility.
  expect_artifact_refused(
    "visibility",
    registry_body(
      [
        artifact_server(
          "limes_tools",
          Some(
            valid.replace_all(
              old="\"visibility\":\"shared\"",
              new="\"visibility\":\"public\"",
            ),
          ),
        ),
      ],
      None,
    ),
    "visibility",
  )
  // Non-object artifact (JSON null means "no artifact metadata" in a DB row, so it is not
  // a malformed artifact).
  for bad_artifact in ["\"not-an-object\"", "[]"] {
    expect_artifact_refused(
      "non-object",
      registry_body([artifact_server("limes_tools", Some(bad_artifact))], None),
      "not a JSON object",
    )
  }
  // Missing required fields.
  expect_artifact_refused(
    "no-description",
    registry_body(
      [
        artifact_server(
          "limes_tools",
          Some(
            valid.replace_all(
              old=",\"description\":\"A tiny tool artifact used by the offline tests\"",
              new="",
            ),
          ),
        ),
      ],
      None,
    ),
    "description",
  )
  expect_artifact_refused(
    "no-source",
    registry_body(
      [
        artifact_server(
          "limes_tools",
          Some(
            valid.replace_all(
              old=",\"sourceSha256\":\"" + artifact_source_sha256 + "\"",
              new="",
            ),
          ),
        ),
      ],
      None,
    ),
    "sourceSha256",
  )
  expect_artifact_refused(
    "no-wasm",
    registry_body(
      [
        artifact_server(
          "limes_tools",
          Some(
            valid.replace_all(
              old=",\"wasmSha256\":\"" + artifact_wasm_sha256 + "\"",
              new="",
            ),
          ),
        ),
      ],
      None,
    ),
    "wasmSha256",
  )
  expect_artifact_refused(
    "empty-version",
    registry_body(
      [
        artifact_server(
          "limes_tools",
          Some(
            valid.replace_all(
              old="\"version\":\"0.1.0\"",
              new="\"version\":\"\"",
            ),
          ),
        ),
      ],
      None,
    ),
    "version",
  )
  // Duplicate artifact name across two servers, naming the artifact.
  expect_artifact_refused(
    "duplicate",
    registry_body(
      [
        artifact_server("server_one", Some(valid)),
        artifact_server("server_two", Some(valid)),
      ],
      None,
    ),
    "hello_tool",
  )
}

///|
test "tools_json never leaks url, auth header, credential or secrets path" {
  let body = registry_body(
    [artifact_server_with_secrets("limes_tools", artifact_valid_json())],
    None,
  )
  let root = temp_dir("artifact-secret")
  let control = match seeded_artifact_control(root, body) {
    Ok(control) => control
    Err(error) => fail(error)
  }
  let text = control.tools_json().stringify()
  assert_eq(text.contains("hello_tool"), true)
  for
    forbidden in [
      "URL-SENTINEL",
      "AUTH-HEADER-SENTINEL",
      "CREDENTIAL-SENTINEL",
      "SECRETS-DIR-SENTINEL",
      "\"url\"",
      "\"auth_header\"",
      "\"credential\"",
      "\"secrets_dir\"",
      ARTIFACT_TEST_SECRET_REF,
    ] {
    if text.contains(forbidden) {
      fail("tools_json leaked '" + forbidden + "': " + text)
    }
  }
  cleanup(root)
}

///|
test "artifact defaults: visibility shared, empty schemas and empty description" {
  let minimal = "{\"name\":\"minimal_tool\",\"version\":\"1.0.0\",\"description\":\"\",\"runtime\":\"moonrun-v1\",\"sourceSha256\":\"" +
    artifact_source_sha256 +
    "\",\"wasmSha256\":\"" +
    artifact_wasm_sha256 +
    "\"}"
  let body = registry_body(
    [artifact_server("limes_tools", Some(minimal))],
    None,
  )
  let (root, control) = load_artifact_registry("defaults", body)
  let tools = tools_list(control)
  assert_eq(tools.length(), 1)
  let tool = tools[0]
  assert_eq(json_string_field(tool, "name"), "minimal_tool")
  assert_eq(json_string_field(tool, "description"), "")
  assert_eq(json_string_field(tool, "visibility"), "shared")
  assert_eq(json_object_field(tool, "inputSchema").stringify(), "{}")
  assert_eq(json_object_field(tool, "permissions").stringify(), "{}")
  assert_allowed_sessions(tool, None)
  assert_eq(control.session_allows("s1", "limes_tools"), true)
  cleanup(root)
}

///|
test "tools_json: disabled control returns an empty tools array" {
  let disabled = @core.McpControl::disabled()
  assert_eq(disabled.tools_json().stringify(), "{\"tools\":[]}")
  assert_eq(disabled.artifacts().length(), 0)
  // An empty DB registry is still an active control (it rewrites catalogs); it lists no
  // artifacts.
  let loaded = match @core.McpControl::from_rows([], Map([]), "") {
    Ok(control) => control
    Err(error) => fail(error)
  }
  assert_eq(loaded.tools_json().stringify(), "{\"tools\":[]}")
  assert_eq(loaded.artifacts().length(), 0)
}
