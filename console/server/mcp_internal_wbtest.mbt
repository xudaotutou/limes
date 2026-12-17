///|
async test "mcp internal: service token, lease, policy and session allowlist" {
  let home = @fs.tmpdir(prefix="limes-console-mcp")
  @fs.mkdir(home + "/sessions", recursive=true, allow_existing=true)
  @fs.mkdir(home + "/secrets", recursive=true, allow_existing=true)
  @fs.write_text(home + "/secrets/github", "ghp_internal_test\n")
  @fs.mkdir(home + "/provider-secrets", recursive=true, allow_existing=true)
  @fs.write_text(home + "/provider-secrets/openai", "sk-console-owned\n")
  @fs.write_text(
    home + "/providers.json",
    "{\"providers\":[{\"name\":\"leased\",\"base_url\":\"http://127.0.0.1:9/v1\",\"style\":\"openai\",\"credential\":\"openai\"}],\"default\":\"leased\"}",
  )
  @fs.write_text(
    home + "/servers.json",
    "{\"servers\":[{\"name\":\"github\",\"url\":\"https://mcp.example/github\",\"tools\":[" +
    "{\"name\":\"search\",\"description\":\"Search\"}]}]," +
    "\"sessions\":{\"allowed\":[\"github\"],\"denied\":[]}}",
  )
  let operator_token = "operator-test-token"
  let service_token = "service-test-token"
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(operator_token)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_MCP_CONFIG_FILE" => Some(home + "/servers.json")
      "LIMES_MCP_SECRETS_DIR" => Some(home + "/secrets")
      "LIMES_MCP_INTERNAL_TOKEN" => Some(service_token)
      "LIMES_PROVIDER_CONFIG_FILE" => Some(home + "/providers.json")
      "LIMES_PROVIDER_SECRETS_DIR" => Some(home + "/provider-secrets")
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
    assert_eq(lease.status, 200)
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
    assert_eq(policy.status, 200)
    assert_true(policy.body.contains("\"github\""))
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
    assert_eq(provider_lease.status, 200)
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
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
