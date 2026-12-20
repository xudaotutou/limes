///|
/// Local-first MCP wiring through the containerized `start` path: the operator's MCP
/// files are mounted into the console container at the paths `serve` reads, the
/// container environment produces a socket-launcher Config with the console lease URL
/// and token, and those reach the gateway and agent environments the launcher builds.
/// Unix only: the preflight uses the fake runtime scripts.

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
async test "start env: MCP files are mounted at container paths and reach the lease env" {
  let root = @fs.tmpdir(prefix="limes-cli-start-mcp-")
  install_fake(root, "kiri")
  fake_mark(root, "kiri", "has-image")
  let _ = create_socket_placeholder(root)
  let options = setup_options(root, Some(@launcher.RuntimeProfile::Kiri))
  // The published port is the stored listen port; the console always listens on 18991
  // inside the container and is reached by the gateway at http://limes-console:18991.
  options.listen = "127.0.0.1:19001"
  put_ui(@launcher.join_path(root, "ui")) catch {
    _ => ()
  }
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
  let mcp_dir = @launcher.join_path(root, "mcp")
  let secrets = @launcher.join_path(mcp_dir, "secrets")
  @fs.mkdir(secrets, recursive=true, allow_existing=true)
  @fs.write_text(
    @launcher.join_path(secrets, "limes_tools"),
    "tool-credential\n",
  )
  let registry = @launcher.join_path(mcp_dir, "registry.json")
  @fs.write_text(
    registry, "{\"servers\":[{\"name\":\"limes_tools\",\"url\":\"http://limes-toolhost:19876/mcp\",\"auth_header\":\"Authorization\",\"credential\":\"limes_tools\",\"tools\":[{\"name\":\"hello_tool\",\"description\":\"hello\",\"inputSchema\":{\"type\":\"object\"}}]}],\"sessions\":{}}",
  )
  let env = runtime_env(root, [
    ("LIMES_MCP_CONFIG_FILE", registry),
    ("LIMES_MCP_SECRETS_DIR", secrets),
    // A stray ambient internal token must not win over the one start mints.
    ("LIMES_MCP_INTERNAL_TOKEN", "ambient-token"),
  ])
  let prepared = match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  let container_env = env_map_of(prepared.env)
  let real_registry = @fs.realpath(registry) catch { _ => registry }
  let real_secrets = @fs.realpath(secrets) catch { _ => secrets }
  // The host files are mounted at the container paths, and serve reads those paths.
  @debug.assert_eq(
    container_env.get("LIMES_MCP_CONFIG_FILE"),
    Some("/config/mcp-registry.json"),
  )
  @debug.assert_eq(
    container_env.get("LIMES_MCP_SECRETS_DIR"),
    Some("/config/mcp-secrets"),
  )
  @debug.assert_eq(
    container_env.get("LIMES_MCP_INTERNAL_TOKEN"),
    Some(prepared.mcp_token),
  )
  check(
    prepared.mcp_token != "ambient-token",
    "start mints a fresh service token",
  )
  let mounts = mount_args(console_run_argv(prepared.run_spec))
  check(
    mounts.contains(real_registry + ":/config/mcp-registry.json:ro"),
    mounts.join(" "),
  )
  check(
    mounts.contains(real_secrets + ":/config/mcp-secrets:ro"),
    mounts.join(" "),
  )
  check(
    container_env.get("LIMES_LAUNCHER_MCP_INTERNAL_URL") ==
    Some("http://limes-console:18991"),
    "internal lease URL is the network alias",
  )
  // The container environment parses into the console config, with provider leasing
  // implied by the internal URL + fresh service token.
  let config = match @core.Config::from_source(env_get(container_env), None) {
    Ok(value) => value
    Err(error) => abort("start env config: " + error)
  }
  @debug.assert_eq(config.home, "/state")
  @debug.assert_eq(config.listen.to_string(), "0.0.0.0:18991")
  @debug.assert_eq(config.mcp_config_file, "/config/mcp-registry.json")
  @debug.assert_eq(config.mcp_secrets_dir, "/config/mcp-secrets")
  @debug.assert_eq(config.mcp_internal_token, prepared.mcp_token)
  @debug.assert_eq(
    config.launcher.mcp_internal_url,
    Some("http://limes-console:18991"),
  )
  @debug.assert_eq(config.launcher.mcp_internal_token, Some(prepared.mcp_token))
  @debug.assert_eq(config.launcher.provider_lease, true)
  @debug.assert_eq(config.launcher.backend, @core.LauncherBackend::Socket)

  // The same config maps to launcher settings, and from there to the two container envs.
  let settings = @server.launcher_settings_from(config)
  @debug.assert_eq(settings.provider_lease, true)
  @debug.assert_eq(
    settings.mcp_internal_url,
    Some("http://limes-console:18991"),
  )
  @debug.assert_eq(settings.mcp_internal_token, Some(prepared.mcp_token))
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
    Some("http://limes-console:18991"),
  )
  @debug.assert_eq(
    gateway_value(gateway, "LIMES_CONSOLE_INTERNAL_TOKEN"),
    Some(prepared.mcp_token),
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
    rendered.contains("LIMES_CONSOLE_INTERNAL_TOKEN=" + prepared.mcp_token),
    "gateway -e renders the service token",
  )
  check(
    !rendered.contains("LIMES_API_KEY"),
    "gateway -e carries no provider key under leasing",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}
