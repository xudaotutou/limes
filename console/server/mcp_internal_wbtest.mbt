///|
/// Internal gateway API tests (ADR 0035): the service token authenticates
/// `/internal/mcp/lease`, `/internal/mcp/policy` and `/internal/provider/lease`; the
/// registry and the secrets are read from `console.db` / the console secret store, and the
/// per-server allowlist decides which session may lease an MCP server.

///|
const INTERNAL_MCP_SECRET_PREFIX : String = "sec_0000000000000000000000"

///|
async test "mcp internal: service token, lease, policy and session allowlist from console.db" {
  let home = new_home("limes-console-mcp-internal")
  @fs.mkdir(home + "/sessions", recursive=true, allow_existing=true)
  @fs.mkdir(home + "/secrets", recursive=true, allow_existing=true)
  let github_ref = INTERNAL_MCP_SECRET_PREFIX + "10"
  let provider_ref = INTERNAL_MCP_SECRET_PREFIX + "11"
  @fs.write_text(home + "/secrets/" + github_ref, "ghp_internal_test\n")
  @fs.write_text(home + "/secrets/" + provider_ref, "sk-console-owned\n")
  let now = @launcher.now_seconds()
  for
    pair in [
      (github_ref, "mcp", "github"),
      (provider_ref, "provider", "leased"),
    ] {
    let secret : @db.SecretRow = {
      id: pair.0,
      kind: pair.1,
      label: pair.2,
      fingerprint: "fixture",
      created_at: now,
      updated_at: now,
    }
    match @db.upsert_secret(home, secret) {
      Ok(_) => ()
      Err(error) => fail("seed secret: " + error)
    }
  }
  let provider : @db.ProviderRow = {
    name: "leased",
    base_url: "http://127.0.0.1:9/v1",
    style: "openai",
    api_tags_json: "[]",
    anthropic_version: None,
    credential_ref: Some(provider_ref),
    is_default: true,
    enabled: true,
    created_at: now,
    updated_at: now,
  }
  match @db.upsert_provider(home, provider) {
    Ok(_) => ()
    Err(error) => fail("seed provider: " + error)
  }
  let server : @db.McpServerRow = {
    name: "github",
    url: "https://mcp.example/github",
    auth_header: "authorization",
    credential_ref: Some(github_ref),
    tools_json: "[{\"name\":\"search\",\"description\":\"Search\",\"inputSchema\":{}}]",
    artifact_json: None,
    enabled: true,
    created_at: now,
    updated_at: now,
  }
  match @db.upsert_mcp_server(home, server) {
    Ok(_) => ()
    Err(error) => fail("seed MCP server: " + error)
  }
  match @db.set_mcp_server_allowlist(home, "github", Some(["allowed"])) {
    Ok(_) => ()
    Err(error) => fail("seed allowlist: " + error)
  }
  let operator_token = "operator-test-token"
  let service_token = "service-test-token"
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(operator_token)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_MCP_INTERNAL_TOKEN" => Some(service_token)
      "LIMES_CONSOLE_SECRETS_DIR" => Some(home + "/secrets")
      _ => None
    }
  }
  let config = match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => fail(error)
  }
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let unauth = request_ok(
      port,
      "POST",
      "/internal/mcp/lease",
      Some("wrong"),
      Some("application/json"),
      Some("{\"session_id\":\"allowed\",\"server\":\"github\"}"),
    )
    assert_eq(unauth.status, 401)
    let lease = request_ok(
      port,
      "POST",
      "/internal/mcp/lease",
      Some(service_token),
      Some("application/json"),
      Some("{\"session_id\":\"allowed\",\"server\":\"github\"}"),
    )
    assert_eq(lease.status, 200, msg=lease.body)
    assert_true(lease.body.contains("ghp_internal_test"))
    let denied = request_ok(
      port,
      "POST",
      "/internal/mcp/lease",
      Some(service_token),
      Some("application/json"),
      Some("{\"session_id\":\"denied\",\"server\":\"github\"}"),
    )
    assert_eq(denied.status, 403)
    let policy = request_ok(
      port,
      "POST",
      "/internal/mcp/policy",
      Some(service_token),
      Some("application/json"),
      Some("{\"session_id\":\"allowed\"}"),
    )
    assert_eq(policy.status, 200, msg=policy.body)
    assert_true(policy.body.contains("\"github\""))
    let policy_denied = request_ok(
      port,
      "POST",
      "/internal/mcp/policy",
      Some(service_token),
      Some("application/json"),
      Some("{\"session_id\":\"denied\"}"),
    )
    assert_eq(policy_denied.status, 200)
    assert_true(!policy_denied.body.contains("\"github\""))
    let provider_unauth = request_ok(
      port,
      "POST",
      "/internal/provider/lease",
      Some("wrong"),
      Some("application/json"),
      Some("{\"session_id\":\"allowed\"}"),
    )
    assert_eq(provider_unauth.status, 401)
    let provider_lease = request_ok(
      port,
      "POST",
      "/internal/provider/lease",
      Some(service_token),
      Some("application/json"),
      Some("{\"session_id\":\"allowed\"}"),
    )
    assert_eq(provider_lease.status, 200, msg=provider_lease.body)
    assert_true(provider_lease.body.contains("sk-console-owned"))
    assert_true(provider_lease.body.contains("http://127.0.0.1:9/v1"))
    let provider_refused = request_ok(
      port,
      "POST",
      "/internal/provider/lease",
      Some(service_token),
      Some("application/json"),
      Some("{\"session_id\":\"allowed\",\"provider\":\"missing\"}"),
    )
    assert_eq(provider_refused.status, 403)
    // A DB provider change takes effect on the next lease without a restart.
    let updated : @db.ProviderRow = {
      ..provider,
      base_url: "http://127.0.0.1:10/v1",
      updated_at: now + 1L,
    }
    match @db.upsert_provider(home, updated) {
      Ok(_) => ()
      Err(error) => fail("update provider: " + error)
    }
    let provider_lease_after = request_ok(
      port,
      "POST",
      "/internal/provider/lease",
      Some(service_token),
      Some("application/json"),
      Some("{\"session_id\":\"allowed\"}"),
    )
    assert_eq(provider_lease_after.status, 200, msg=provider_lease_after.body)
    assert_true(provider_lease_after.body.contains("http://127.0.0.1:10/v1"))
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
