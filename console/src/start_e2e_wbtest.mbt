///|
/// End-to-end `start` preflight against fake runtimes: setup writes config.json and the
/// 0700 secrets store (no provider.key), `start` re-validates the layout without a key,
/// preflights both images and the socket, mints fresh tokens, and the container
/// environment it builds is the exact environment the in-container `serve` reads into
/// `core.Config`.

///|
#cfg(not(platform="windows"))
async fn setup_once(
  root : String,
  runtime : @launcher.RuntimeProfile,
) -> SetupSummary {
  let options = setup_options(root, Some(runtime))
  let env = runtime_env(root, [])
  put_ui(@launcher.join_path(root, "ui")) catch {
    _ => ()
  }
  match
    run_setup_with(
      options,
      env_get(env),
      root,
      @launcher.join_path(root, "exe"),
      "linux",
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_setup_summary()
    }
  }
}

///|
#cfg(not(platform="windows"))
async test "start preflight: missing config and bad layout are clear errors; no provider key is required" {
  // Missing config.json.
  let bare = @fs.tmpdir(prefix="limes-cli-start-bare-")
  let bare_env = runtime_env(bare, [])
  match
    prepare_start_with(
      start_options(bare),
      env_get(bare_env),
      bare,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("start without config.json must fail")
    Err(error) => {
      check(error.contains("no config.json at"), error)
      check(error.contains("limes-console setup"), error)
    }
  }
  @fs.remove(bare, recursive=true, allow_missing=true)

  let root = @fs.tmpdir(prefix="limes-cli-start-errors-")
  install_fake(root, "kiri")
  fake_mark(root, "kiri", "has-image")
  let _ = create_socket_placeholder(root)
  let _summary = setup_once(root, @launcher.RuntimeProfile::Kiri)
  let env = runtime_env(root, [])
  // No provider.key exists (or is needed): start preflight succeeds and ensures the
  // 0700 secrets directory exists. A stale provider.key is ignored if present.
  let stale_key = @launcher.join_path(config_dir(root), "provider.key")
  check(
    !(@fs.exists(stale_key) catch { _ => false }),
    "setup writes no provider.key",
  )
  @fs.write_text(stale_key, "")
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
      fail("start must not require provider.key: " + error)
      empty_start_prepared()
    }
  }
  @debug.assert_eq(
    prepared.secrets_dir,
    @launcher.join_path(config_dir(root), "secrets"),
  )
  check(
    @fs.kind(prepared.secrets_dir, follow_symlink=false)
    is @fs.FileKind::Directory,
    "start ensures <config>/secrets exists",
  )
  @fs.remove(stale_key, allow_missing=true)
  // Layout is re-validated on start: config dir inside home.
  let inside = start_options(root)
  inside.config_dir = Some(@launcher.join_path(root, "home/config"))
  match
    prepare_start_with(
      inside,
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("start with a config dir inside home must fail")
    Err(error) => check(error.contains("inside the console home"), error)
  }
  // Same directory as home.
  let same = start_options(root)
  same.config_dir = Some(@launcher.join_path(root, "home"))
  match
    prepare_start_with(
      same,
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("start with config dir == home must fail")
    Err(error) => check(error.contains("same directory"), error)
  }
  // Home inside the config dir.
  let env_nested = runtime_env(root, [
    ("LIMES_HOME", @launcher.join_path(root, "config/home")),
  ])
  match
    prepare_start_with(
      start_options(root),
      env_get(env_nested),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("start with home inside the config dir must fail")
    Err(error) => check(error.contains("inside the config directory"), error)
  }
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: each runtime's container env is a socket-launcher core.Config" {
  for
    runtime in [
      @launcher.RuntimeProfile::Kiri,
      @launcher.RuntimeProfile::Docker,
      @launcher.RuntimeProfile::Podman,
    ] {
    let root = @fs.tmpdir(
      prefix="limes-cli-start-env-" + runtime.as_str() + "-",
    )
    install_fake(root, runtime.as_str())
    fake_mark(root, runtime.as_str(), "has-image")
    let _ = create_socket_placeholder(root)
    let _ = setup_once(root, runtime)
    let env = runtime_env(root, [
      ("LIMES_LAUNCHER_SELINUX", "off"),
      ("LIMES_LAUNCHER_USER", "1000:1000"),
    ])
    let prepared = match
      prepare_start_with(
        start_options(root),
        env_get(env),
        root,
        "linux",
        unexpected_runner,
        identity=ConsoleIdentity::root(),
        host_selinux=false,
      ) {
      Ok(value) => value
      Err(error) => {
        fail(error)
        empty_start_prepared()
      }
    }
    // Tokens are fresh and never stored.
    @debug.assert_eq(prepared.token.length(), 64)
    @debug.assert_eq(prepared.mcp_token.length(), 64)
    @debug.assert_eq(prepared.run_spec.image, "limes-console:dev")
    @debug.assert_eq(prepared.run_spec.user, "0:0")
    // Feed the container environment to the same parser the container's `serve` uses.
    let container_env = env_map_of(prepared.env)
    match @core.Config::from_source(env_get(container_env), None) {
      Ok(config) => {
        @debug.assert_eq(config.home, "/state")
        @debug.assert_eq(config.listen.to_string(), "0.0.0.0:18991")
        @debug.assert_eq(config.ui_dist, "/ui")
        @debug.assert_eq(config.auth.token, prepared.token)
        @debug.assert_eq(config.launcher.backend, @core.LauncherBackend::Socket)
        @debug.assert_eq(config.launcher.profile.as_str(), runtime.as_str())
        @debug.assert_eq(config.launcher.socket_path, Some("/run/runtime.sock"))
        @debug.assert_eq(config.launcher.host_home, Some(prepared.home))
        @debug.assert_eq(config.launcher.provider_key_file, None)
        @debug.assert_eq(config.secrets_dir, "/config/secrets")
        @debug.assert_eq(config.toolhost_image, "limes-toolhost:dev")
        @debug.assert_eq(config.toolhost_url, "")
        @debug.assert_eq(
          config.toolhost_effective_url(),
          "http://limes-toolhost:19876",
        )
        @debug.assert_eq(config.auth.token_user, "person")
        @debug.assert_eq(config.launcher.image, "limes:test")
        @debug.assert_eq(
          config.launcher.mcp_internal_url,
          Some("http://limes-console:18991"),
        )
        @debug.assert_eq(
          config.launcher.mcp_internal_token,
          Some(prepared.mcp_token),
        )
        @debug.assert_eq(config.launcher.provider_lease, true)
        @debug.assert_eq(config.launcher.network, Some("limes-console-net"))
        @debug.assert_eq(config.launcher.user, "1000:1000")
        @debug.assert_eq(config.audit_file, "/state/audit/usage.jsonl")
      }
      Err(error) =>
        fail("container env must be a valid console config: " + error)
    }
    // No token is persisted in the config dir.
    for name in @fs.readdir(config_dir(root), sort=true) {
      let content = read_text_or_empty(
        @launcher.join_path(config_dir(root), name),
      )
      check(
        !content.contains(prepared.token),
        "no file holds the console token",
      )
      check(
        !content.contains(prepared.mcp_token),
        "no file holds the MCP token",
      )
    }
    @fs.remove(root, recursive=true, allow_missing=true)
  }
}
