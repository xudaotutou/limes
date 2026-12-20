///|
/// Local-first MCP wiring through the `start` path: the operator's MCP environment survives
/// `start`'s overrides, reaches `Config::from_env`, produces the console's catalog under
/// `<home>/mcp/catalog.json`, and lands in the gateway and agent environments the launcher
/// builds. Unix only: the start preflight uses the fake runtime scripts.

///|
#cfg(not(platform="windows"))
fn gateway_value(entries : Array[@launcher.Env], name : String) -> String? {
  for entry in entries {
    if entry.name == name {
      match entry.value {
        @launcher.EnvValue::Literal(value) => return Some(value)
        @launcher.EnvValue::Inherited | @launcher.EnvValue::Secret(_) =>
          return None
      }
    }
  }
  None
}

///|
#cfg(not(platform="windows"))
fn agent_value(entries : Array[(String, String)], name : String) -> String? {
  for entry in entries {
    let (key, value) = entry
    if key == name {
      return Some(value)
    }
  }
  None
}

///|
#cfg(not(platform="windows"))
async test "start env: MCP variables reach the console catalog, the gateway lease env and the agent env" {
  let root = @fs.tmpdir(prefix="limes-cli-start-mcp-")
  install_fake(root, "kiri")
  fake_mark(root, "kiri", "has-image")
  put_ui(@launcher.join_path(root, "ui"))
  // The console listen address must be reachable by the gateway container, so setup stores
  // a non-loopback address; the matching internal URL is the operator's value below.
  let options = setup_options(root, Some(@launcher.RuntimeProfile::Kiri))
  options.listen = "0.0.0.0:19001"
  match
    run_setup_with(
      options,
      env_get(runtime_env(root, [])),
      root,
      @launcher.join_path(root, "exe"),
      "linux",
    ) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let home = @launcher.join_path(root, "home")
  let mcp_dir = @launcher.join_path(root, "mcp")
  let secrets = @launcher.join_path(mcp_dir, "secrets")
  @fs.mkdir(secrets, recursive=true, allow_existing=true)
  @fs.write_text(
    @launcher.join_path(secrets, "limes_tools"),
    "tool-credential\n",
  )
  let registry = @launcher.join_path(mcp_dir, "registry.json")
  @fs.write_text(
    registry, "{\"servers\":[{\"name\":\"limes_tools\",\"url\":\"http://127.0.0.1:9876/mcp\",\"auth_header\":\"Authorization\",\"credential\":\"limes_tools\",\"tools\":[{\"name\":\"hello_tool\",\"description\":\"hello\",\"inputSchema\":{\"type\":\"object\"}}]}],\"sessions\":{}}",
  )
  let console_url = "http://192.0.2.10:19001"
  let env = runtime_env(root, [
    ("LIMES_MCP_CONFIG_FILE", registry),
    ("LIMES_MCP_SECRETS_DIR", secrets),
    ("LIMES_MCP_INTERNAL_TOKEN", "service-token"),
    ("LIMES_LAUNCHER_MCP_INTERNAL_URL", console_url),
  ])
  let prepared = match
    prepare_start_with(start_options(root), env_get(env), root, "linux") {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  for pair in prepared.env {
    env.set(pair.0, pair.1)
  }
  let config = match @core.Config::from_source(env_get(env), None) {
    Ok(value) => value
    Err(error) => abort("start env config: " + error)
  }
  // `start` keeps the operator's MCP variables and stored listen while it supplies the
  // token, home, launcher and listen overrides.
  @debug.assert_eq(config.home, home)
  @debug.assert_eq(config.listen.to_string(), "0.0.0.0:19001")
  @debug.assert_eq(prepared.token, config.auth.token)
  @debug.assert_eq(config.mcp_config_file, registry)
  @debug.assert_eq(config.mcp_secrets_dir, secrets)
  @debug.assert_eq(config.mcp_internal_token, "service-token")
  @debug.assert_eq(config.launcher.mcp_internal_url, Some(console_url))
  @debug.assert_eq(config.launcher.mcp_internal_token, Some("service-token"))
  // An internal URL plus the service token implies provider leasing, so the gateway gets a
  // lease instead of a long-lived key.
  @debug.assert_eq(config.launcher.provider_lease, true)

  // The server constructor consumes those fields: it writes the catalog under the home the
  // launcher mounts at /state, with the registered server and tool in it.
  let app = @server.build_app_with_config(config, @launcher.Launcher::Noop)
  app.close()
  let catalog = read_text_or_empty(
    @launcher.join_path(home, "mcp/catalog.json"),
  )
  check(
    catalog.contains("limes_tools"),
    "console writes the MCP catalog: " + catalog,
  )
  check(
    catalog.contains("hello_tool"),
    "catalog lists the registered tool: " + catalog,
  )

  // The same config maps to launcher settings, and from there to the two container envs.
  let settings = @server.launcher_settings_from(config)
  @debug.assert_eq(settings.provider_lease, true)
  @debug.assert_eq(settings.mcp_internal_url, Some(console_url))
  @debug.assert_eq(settings.mcp_internal_token, Some("service-token"))
  let spec = @launcher.SessionSpec::new("use the tool")
  spec.session = Some("session-b")
  spec.session_token = "session-token-123"
  spec.grants.shell = true
  spec.grants.forge = true
  let gateway = @launcher.gateway_environment(
    settings,
    spec,
    @launcher.EnvValue::Inherited,
    "session-b",
  )
  @debug.assert_eq(gateway_value(gateway, "LIMES_PROVIDER_LEASE"), Some("1"))
  @debug.assert_eq(
    gateway_value(gateway, "LIMES_CONSOLE_INTERNAL_URL"),
    Some(console_url),
  )
  @debug.assert_eq(
    gateway_value(gateway, "LIMES_CONSOLE_INTERNAL_TOKEN"),
    Some("service-token"),
  )
  @debug.assert_eq(
    gateway_value(gateway, "LIMES_SESSION_ID"),
    Some("session-b"),
  )
  @debug.assert_eq(
    gateway_value(gateway, "LIMES_MCP_SESSION_TOKEN"),
    Some("session-token-123"),
  )
  // No long-lived provider key is handed to the gateway when it leases from the console.
  @debug.assert_eq(gateway_value(gateway, "LIMES_API_KEY"), None)

  let agent = @launcher.agent_environment(spec)
  @debug.assert_eq(
    agent_value(agent, "LIMES_MCP_CATALOG"),
    Some("/state/mcp/catalog.json"),
  )
  @debug.assert_eq(
    agent_value(agent, "LIMES_MCP_SESSION_TOKEN"),
    Some("session-token-123"),
  )
  @debug.assert_eq(agent_value(agent, "LIMES_ALLOW_SHELL"), Some("1"))
  @debug.assert_eq(agent_value(agent, "LIMES_ALLOW_FORGE"), Some("1"))
  let grants = agent_value(agent, "LIMES_TOOL_GRANTS").unwrap_or("")
  check(grants.contains("\"shell\":true"), "tool grants carry shell: " + grants)
  check(grants.contains("\"forge\":true"), "tool grants carry forge: " + grants)
  // The agent never gets the console service token or the provider key.
  @debug.assert_eq(agent_value(agent, "LIMES_CONSOLE_INTERNAL_URL"), None)
  @debug.assert_eq(agent_value(agent, "LIMES_CONSOLE_INTERNAL_TOKEN"), None)
  @debug.assert_eq(agent_value(agent, "LIMES_API_KEY"), None)

  // The default grants are tools-only: both shell and forge are denied unless granted.
  let restricted = @launcher.SessionSpec::new("read only")
  let restricted_agent = @launcher.agent_environment(restricted)
  @debug.assert_eq(
    agent_value(restricted_agent, "LIMES_ALLOW_SHELL"),
    Some("0"),
  )
  @debug.assert_eq(
    agent_value(restricted_agent, "LIMES_ALLOW_FORGE"),
    Some("0"),
  )

  // The gateway's env also renders as container arguments; the console token is literal and
  // the provider key is absent, so the lease is the only credential path.
  let rendered = @launcher.podman_env_arguments(gateway)
  check(
    rendered.contains("LIMES_CONSOLE_INTERNAL_TOKEN=service-token"),
    "gateway -e renders the service token",
  )
  check(
    !rendered.contains("LIMES_API_KEY"),
    "gateway -e carries no provider key under leasing",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}
