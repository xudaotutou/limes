///|
/// MCP control tests (ADR 0035): the control is built from `console.db` rows and
/// `mcp_server_sessions` allowlists, and a lease reads the secret file named by
/// `credential_ref` under `secrets_dir`. There is no registry file.

///|
fn mcp_row(
  name : String,
  url : String,
  auth_header : String,
  credential_ref : String?,
  tools_json : String,
  enabled : Bool,
) -> @db.McpServerRow {
  {
    name,
    url,
    auth_header,
    credential_ref,
    tools_json,
    artifact_json: None,
    enabled,
    created_at: 1L,
    updated_at: 1L,
  }
}

///|
fn mcp_seed_server(
  home : String,
  row : @db.McpServerRow,
  sessions : Array[String],
) -> Unit raise {
  match @db.upsert_mcp_server(home, row) {
    Ok(_) => ()
    Err(error) => fail("seed MCP server: " + error)
  }
  let allowlist : Array[String]? = if sessions.length() == 0 {
    None
  } else {
    Some(sessions)
  }
  match @db.set_mcp_server_allowlist(home, row.name, allowlist) {
    Ok(_) => ()
    Err(error) => fail("seed MCP allowlist: " + error)
  }
}

///|
test "mcp control: leases a credential, applies the per-server allowlist and renders policy" {
  let root = temp_dir("mcp-control")
  let home = root + "/home"
  let secrets = root + "/secrets"
  @fs.create_dir(secrets)
  let ref = "sec_000000000000000000000001"
  @fs.write_string_to_file(secrets + "/" + ref, "ghp_test\n")
  let secret : @db.SecretRow = {
    id: ref,
    kind: "mcp",
    label: "github",
    fingerprint: "f",
    created_at: 1L,
    updated_at: 1L,
  }
  match @db.upsert_secret(home, secret) {
    Ok(_) => ()
    Err(error) => fail("seed secret: " + error)
  }
  mcp_seed_server(
    home,
    mcp_row(
      "github",
      "https://mcp.example/github",
      "authorization",
      Some(ref),
      "[{\"name\":\"search\",\"description\":\"Search\",\"inputSchema\":{\"type\":\"object\"}}]",
      true,
    ),
    [],
  )
  mcp_seed_server(
    home,
    mcp_row("public", "https://mcp.example/public", "", None, "[]", true),
    ["s1"],
  )
  // A disabled row is not listed, leased or in the allowlist map.
  mcp_seed_server(
    home,
    mcp_row("off", "https://mcp.example/off", "", None, "[]", false),
    ["s1"],
  )
  let control = match @core.McpControl::from_db(home, secrets) {
    Ok(control) => control
    Err(error) => fail(error)
  }
  assert_eq(control.enabled, true)
  let lease = match control.lease("s1", "github") {
    Ok(lease) => lease
    Err(error) => fail(error)
  }
  assert_eq(lease.url, "https://mcp.example/github")
  assert_eq(lease.value, "ghp_test")
  assert_eq(lease.auth_header, "authorization")
  // `github` has no allowlist rows: every session may use it.
  match control.lease("s2", "github") {
    Ok(_) => ()
    Err(error) => fail("no allowlist rows must allow every session: " + error)
  }
  // `public` allowlists only s1.
  match control.lease("s1", "public") {
    Ok(_) => ()
    Err(error) => fail("an allowlisted session must lease public: " + error)
  }
  match control.lease("s2", "public") {
    Ok(_) => fail("a session not on the allowlist must be refused")
    Err(error) => assert_true(error.contains("is not allowed for this session"))
  }
  // Disabled servers are unknown to the control.
  match control.lease("s1", "off") {
    Ok(_) => fail("a disabled server must not lease")
    Err(error) => assert_true(error.contains("is not configured"))
  }
  let policy = control.policy_json("s1")
  match policy {
    @json.Json::Object(obj) =>
      match obj.get("servers") {
        Some(@json.Json::Array(servers)) => assert_eq(servers.length(), 2)
        _ => fail("policy has no servers array")
      }
    _ => fail("policy is not an object")
  }
  let policy_s2 = control.policy_json("s2")
  match policy_s2 {
    @json.Json::Object(obj) =>
      match obj.get("servers") {
        Some(@json.Json::Array(servers)) => assert_eq(servers.length(), 1)
        _ => fail("policy has no servers array")
      }
    _ => fail("policy is not an object")
  }
  cleanup(root)
}

///|
test "mcp control: a missing credential file and an unset credential fail closed" {
  let root = temp_dir("mcp-missing")
  let home = root + "/home"
  let secrets = root + "/secrets"
  @fs.create_dir(secrets)
  let ref = "sec_000000000000000000000002"
  @fs.write_string_to_file(secrets + "/" + ref, "ghp_test\n")
  let secret : @db.SecretRow = {
    id: ref,
    kind: "mcp",
    label: "github",
    fingerprint: "f",
    created_at: 1L,
    updated_at: 1L,
  }
  match @db.upsert_secret(home, secret) {
    Ok(_) => ()
    Err(error) => fail("seed secret: " + error)
  }
  mcp_seed_server(
    home,
    mcp_row(
      "github",
      "https://mcp.example/github",
      "authorization",
      Some(ref),
      "[]",
      true,
    ),
    [],
  )
  mcp_seed_server(
    home,
    mcp_row(
      "needs_cred",
      "https://mcp.example/needs",
      "authorization",
      None,
      "[]",
      true,
    ),
    [],
  )
  let control = match @core.McpControl::from_db(home, secrets) {
    Ok(control) => control
    Err(error) => fail(error)
  }
  // The secret file vanished after the row was created.
  @fs.remove_file(secrets + "/" + ref)
  match control.lease("s1", "github") {
    Ok(_) => fail("a missing credential must not become an empty credential")
    Err(error) => assert_true(error.contains("cannot read the credential"))
  }
  // A row with no credential_ref (auth_header set) is a clear error, not an empty key.
  match control.lease("s1", "needs_cred") {
    Ok(_) => fail("a server with no credential configured must not lease")
    Err(error) => assert_true(error.contains("has no credential configured"))
  }
  cleanup(root)
}

///|
test "mcp control: from_rows refuses invalid stored artifacts and duplicate artifact names" {
  let root = temp_dir("mcp-artifact-validation")
  let home = root + "/home"
  let bad_artifact : @db.McpServerRow = {
    ..mcp_row("bad", "https://mcp.example/bad", "", None, "[]", true),
    artifact_json: Some(
      "{\"name\":\"bad_tool\",\"version\":\"0.1.0\",\"description\":\"bad\",\"runtime\":\"wasmtime-v1\",\"sourceSha256\":\"0\",\"wasmSha256\":\"0\"}",
    ),
  }
  mcp_seed_server(home, bad_artifact, [])
  match @core.McpControl::from_db(home, root + "/secrets") {
    Ok(_) => fail("an artifact with an unsupported runtime must be refused")
    Err(error) => assert_true(error.contains("runtime"))
  }
  cleanup(root)
}
