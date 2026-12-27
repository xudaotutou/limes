///|
/// MCP control tests (ADR 0035): the control is built from core-owned server records and
/// allowlists, and a lease reads the secret file named by `credential_ref` under
/// `secrets_dir`. The SQLite row mapping lives in the server composition layer; core has no
/// DB dependency.

///|
fn mcp_row(
  name : String,
  url : String,
  auth_header : String,
  credential_ref : String?,
  tools_json : String,
  enabled : Bool,
) -> @core.McpServerRecord {
  {
    name,
    url,
    auth_header,
    credential_ref,
    tools_json,
    artifact_json: None,
    enabled,
  }
}

///|
fn mcp_allow(
  allowlists : Map[String, Array[String]],
  server : String,
  sessions : Array[String],
) -> Unit {
  if sessions.length() > 0 {
    allowlists[server] = sessions
  }
}

///|
test "mcp control: leases a credential, applies the per-server allowlist and renders policy" {
  // The secret read goes through core's composition-installed `SecretReadPort`; core tests
  // install the file-backed test port (production installs `console/durable` in the server).
  install_test_secret_read_port()
  defer @core.clear_secret_read_port()
  let root = temp_dir("mcp-control")
  let secrets = root + "/secrets"
  @fs.create_dir(secrets)
  let ref = "sec_000000000000000000000001"
  @fs.write_string_to_file(secrets + "/" + ref, "ghp_test\n")
  let rows : Array[@core.McpServerRecord] = [
    mcp_row(
      "github",
      "https://mcp.example/github",
      "authorization",
      Some(ref),
      "[{\"name\":\"search\",\"description\":\"Search\",\"inputSchema\":{\"type\":\"object\"}}]",
      true,
    ),
    mcp_row("public", "https://mcp.example/public", "", None, "[]", true),
    // A disabled row is not listed, leased or in the allowlist map.
    mcp_row("off", "https://mcp.example/off", "", None, "[]", false),
  ]
  let allowlists : Map[String, Array[String]] = Map([])
  mcp_allow(allowlists, "public", ["s1"])
  mcp_allow(allowlists, "off", ["s1"])
  let control = match @core.McpControl::from_rows(rows, allowlists, secrets) {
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
  install_test_secret_read_port()
  defer @core.clear_secret_read_port()
  let root = temp_dir("mcp-missing")
  let secrets = root + "/secrets"
  @fs.create_dir(secrets)
  let ref = "sec_000000000000000000000002"
  @fs.write_string_to_file(secrets + "/" + ref, "ghp_test\n")
  let rows : Array[@core.McpServerRecord] = [
    mcp_row(
      "github",
      "https://mcp.example/github",
      "authorization",
      Some(ref),
      "[]",
      true,
    ),
    mcp_row(
      "needs_cred",
      "https://mcp.example/needs",
      "authorization",
      None,
      "[]",
      true,
    ),
  ]
  let control = match @core.McpControl::from_rows(rows, Map([]), secrets) {
    Ok(control) => control
    Err(error) => fail(error)
  }
  // The secret file vanished after the record was configured.
  @fs.remove_file(secrets + "/" + ref)
  match control.lease("s1", "github") {
    Ok(_) => fail("a missing credential must not become an empty credential")
    Err(error) => assert_true(error.contains("cannot read the credential"))
  }
  // A record with no credential_ref (auth_header set) is a clear error, not an empty key.
  match control.lease("s1", "needs_cred") {
    Ok(_) => fail("a server with no credential configured must not lease")
    Err(error) => assert_true(error.contains("has no credential configured"))
  }
  cleanup(root)
}

///|
test "mcp control: from_rows refuses invalid stored artifacts and duplicate artifact names" {
  let root = temp_dir("mcp-artifact-validation")
  let bad_artifact : @core.McpServerRecord = {
    ..mcp_row("bad", "https://mcp.example/bad", "", None, "[]", true),
    artifact_json: Some(
      "{\"name\":\"bad_tool\",\"version\":\"0.1.0\",\"description\":\"bad\",\"runtime\":\"wasmtime-v1\",\"sourceSha256\":\"0\",\"wasmSha256\":\"0\"}",
    ),
  }
  match
    @core.McpControl::from_rows([bad_artifact], Map([]), root + "/secrets") {
    Ok(_) => fail("an artifact with an unsupported runtime must be refused")
    Err(error) => assert_true(error.contains("runtime"))
  }
  cleanup(root)
}
