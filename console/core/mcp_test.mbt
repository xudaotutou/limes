///|
fn mcp_fixture() -> (String, String) raise {
  let root = "/tmp/limes-mcp-control-" + @env.now().to_string()
  let secrets = root + "/secrets"
  @fs.create_dir(root)
  @fs.create_dir(secrets)
  @fs.write_string_to_file(secrets + "/github", "ghp_test\n")
  let config = root + "/servers.json"
  @fs.write_string_to_file(
    config,
    "{\"servers\":[" +
    "{\"name\":\"github\",\"url\":\"https://mcp.example/github\",\"tools\":[" +
    "{\"name\":\"search\",\"description\":\"Search\",\"inputSchema\":{\"type\":\"object\"}}]}," +
    "{\"name\":\"public\",\"url\":\"https://mcp.example/public\",\"auth_header\":\"\",\"tools\":[]}" +
    "],\"sessions\":{\"s1\":[\"github\"]}}",
  )
  (root, config)
}

///|
fn mcp_cleanup(root : String) -> Unit {
  for name in ["servers.json", "secrets/github"] {
    @fs.remove_file(root + "/" + name) catch {
      _ => ()
    }
  }
  @fs.remove_dir(root + "/secrets") catch {
    _ => ()
  }
  @fs.remove_dir(root) catch {
    _ => ()
  }
}

///|
test "mcp control: leases a credential, applies session allowlist and renders policy" {
  let (root, config) = mcp_fixture()
  let control = match @core.McpControl::load(config, root + "/secrets") {
    Ok(control) => control
    Err(error) => fail(error)
  }
  let lease = match control.lease("s1", "github") {
    Ok(lease) => lease
    Err(error) => fail(error)
  }
  assert_eq(lease.url, "https://mcp.example/github")
  assert_eq(lease.value, "ghp_test")
  assert_eq(lease.auth_header, "authorization")
  match control.lease("s1", "public") {
    Ok(_) => fail("a session allowlist must refuse a server it does not name")
    Err(_) => ()
  }
  let policy = control.policy_json("s1")
  match policy {
    @json.Json::Object(obj) =>
      match obj.get("servers") {
        Some(@json.Json::Array(servers)) => assert_eq(servers.length(), 1)
        _ => fail("policy has no servers array")
      }
    _ => fail("policy is not an object")
  }
  mcp_cleanup(root)
}

///|
test "mcp control: a missing credential file fails closed" {
  let (root, config) = mcp_fixture()
  let control = match @core.McpControl::load(config, root + "/secrets") {
    Ok(control) => control
    Err(error) => fail(error)
  }
  @fs.remove_file(root + "/secrets/github")
  match control.lease("s1", "github") {
    Ok(_) => fail("a missing credential must not become an empty credential")
    Err(error) => assert_true(error.contains("cannot read the credential"))
  }
  @fs.remove_file(root + "/servers.json")
  @fs.remove_dir(root + "/secrets")
  @fs.remove_dir(root)
}
