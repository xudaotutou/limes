///|
/// End-to-end start preflight against fake runtimes: config/key checks, layout refusal,
/// runtime preflight with no fallback/pull, token generation, env overrides and the
/// resulting core.Config. Serving itself is covered by the manual loopback smoke.

///|
#cfg(not(platform="windows"))
async fn setup_once(
  root : String,
  runtime : @launcher.RuntimeProfile,
) -> SetupSummary {
  let options = setup_options(root, Some(runtime))
  let env = runtime_env(root, [])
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
async fn prepare_once(root : String) -> Result[StartPrepared, String] {
  prepare_start_with(
    start_options(root),
    env_get(runtime_env(root, [])),
    root,
    "linux",
  )
}

///|
#cfg(not(platform="windows"))
test "start: token is 64 lower-case hex chars" {
  // Guarded here so the shape is pinned even if prepare is refactored.
  match generate_console_token() {
    Ok(token) => {
      @debug.assert_eq(token.length(), 64)
      for char in token {
        check(
          (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f'),
          "lower-case hex only",
        )
      }
    }
    Err(error) => fail(error)
  }
}

///|
#cfg(not(platform="windows"))
async test "start: preflight produces fresh tokens, env overrides and no persisted token" {
  let root = @fs.tmpdir(prefix="limes-cli-start-")
  install_fake(root, "kiri")
  fake_mark(root, "kiri", "has-image")
  put_ui(@launcher.join_path(root, "ui"))
  let setup_summary = setup_once(root, @launcher.RuntimeProfile::Kiri)
  let prepared = match prepare_once(root) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  let expected_command = fake_command(root, "kiri")
  let home = @launcher.join_path(root, "home")
  let config_path = @launcher.join_path(config_dir(root), "config.json")
  let key_path = @launcher.join_path(config_dir(root), "provider.key")
  @debug.assert_eq(prepared.home, home)
  @debug.assert_eq(prepared.config_dir, config_dir(root))
  @debug.assert_eq(prepared.key_path, key_path)
  @debug.assert_eq(prepared.config.runtime, @launcher.RuntimeProfile::Kiri)
  @debug.assert_eq(prepared.config.command, expected_command)
  @debug.assert_eq(prepared.config.image, "limes:test")
  @debug.assert_eq(prepared.config.ui_dist, setup_summary.ui_dist)
  @debug.assert_eq(prepared.config.listen, "127.0.0.1:18991")
  @debug.assert_eq(prepared.token.length(), 64)
  for char in prepared.token {
    check(
      (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f'),
      "token is lower-case hex",
    )
  }
  // Token is fresh per start and never written into the config directory.
  let second = match prepare_once(root) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  check(prepared.token != second.token, "each start generates a fresh token")
  let config_text = read_text_or_empty(config_path)
  let key_text = read_text_or_empty(key_path)
  check(
    !config_text.contains(prepared.token),
    "config.json must not contain the token",
  )
  check(
    !key_text.contains(prepared.token),
    "provider.key must not contain the token",
  )
  for name in @fs.readdir(config_dir(root), sort=true) {
    let content = read_text_or_empty(
      @launcher.join_path(config_dir(root), name),
    )
    check(
      !content.contains(prepared.token),
      "no file in the config dir may hold the token",
    )
  }
  // Env overrides: exact keys and values, no token in argv/URL fields.
  let overrides = env_map(prepared.env)
  @debug.assert_eq(prepared.env.length(), 8)
  @debug.assert_eq(overrides.get("LIMES_CONSOLE_TOKEN"), Some(prepared.token))
  @debug.assert_eq(overrides.get("LIMES_HOME"), Some(home))
  @debug.assert_eq(overrides.get("LIMES_LAUNCHER"), Some("kiri"))
  @debug.assert_eq(overrides.get("LIMES_LAUNCHER_CMD"), Some(expected_command))
  @debug.assert_eq(overrides.get("LIMES_LAUNCHER_IMAGE"), Some("limes:test"))
  @debug.assert_eq(overrides.get("LIMES_UI_DIST"), Some(setup_summary.ui_dist))
  @debug.assert_eq(overrides.get("LIMES_PROVIDER_KEY_FILE"), Some(key_path))
  @debug.assert_eq(
    overrides.get("LIMES_CONSOLE_LISTEN"),
    Some("127.0.0.1:18991"),
  )
  // Applying those overrides is exactly what core.Config::from_env consumes.
  let env = runtime_env(root, [])
  for pair in prepared.env {
    env.set(pair.0, pair.1)
  }
  match @core.Config::from_source(env_get(env), None) {
    Ok(config) => {
      @debug.assert_eq(config.home, home)
      @debug.assert_eq(config.listen.to_string(), "127.0.0.1:18991")
      @debug.assert_eq(config.ui_dist, setup_summary.ui_dist)
      @debug.assert_eq(config.launcher.backend, @core.LauncherBackend::Local)
      @debug.assert_eq(config.launcher.profile, @core.RuntimeProfile::Kiri)
      @debug.assert_eq(config.launcher.command, expected_command)
      @debug.assert_eq(config.launcher.image, "limes:test")
      @debug.assert_eq(config.launcher.provider_key_file, Some(key_path))
      @debug.assert_eq(config.auth.token, prepared.token)
    }
    Err(error) => fail(error)
  }
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start: podman uses the local alias while the stored command keeps its profile" {
  let root = @fs.tmpdir(prefix="limes-cli-start-podman-")
  install_fake(root, "podman")
  fake_mark(root, "podman", "has-image")
  put_ui(@launcher.join_path(root, "ui"))
  let setup_summary = setup_once(root, @launcher.RuntimeProfile::Podman)
  let prepared = match prepare_once(root) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  let overrides = env_map(prepared.env)
  @debug.assert_eq(overrides.get("LIMES_LAUNCHER"), Some("local"))
  @debug.assert_eq(
    overrides.get("LIMES_LAUNCHER_CMD"),
    Some(fake_command(root, "podman")),
  )
  let env = runtime_env(root, [])
  for pair in prepared.env {
    env.set(pair.0, pair.1)
  }
  match @core.Config::from_source(env_get(env), None) {
    Ok(config) => {
      @debug.assert_eq(config.launcher.backend, @core.LauncherBackend::Local)
      @debug.assert_eq(config.launcher.profile, @core.RuntimeProfile::Podman)
      @debug.assert_eq(config.launcher.command, setup_summary.command)
      @debug.assert_eq(
        config.launcher.provider_key_file,
        Some(prepared.key_path),
      )
    }
    Err(error) => fail(error)
  }
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start: missing config, missing key, empty key and bad layout are clear errors" {
  // Missing config.json.
  let bare = @fs.tmpdir(prefix="limes-cli-start-bare-")
  match prepare_once(bare) {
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
  put_ui(@launcher.join_path(root, "ui"))
  let summary = setup_once(root, @launcher.RuntimeProfile::Kiri)
  let key_path = summary.key_path
  // Missing provider.key.
  @fs.remove(key_path, allow_missing=true)
  match prepare_once(root) {
    Ok(_) => fail("start without provider.key must fail")
    Err(error) => {
      check(error.contains("no provider key at"), error)
      check(error.contains("limes-console setup"), error)
    }
  }
  // Empty provider.key.
  @fs.write_text(key_path, "  \n")
  match prepare_once(root) {
    Ok(_) => fail("start with an empty provider.key must fail")
    Err(error) => {
      check(error.contains("is empty"), error)
      check(error.contains("limes-console setup"), error)
    }
  }
  @fs.write_text(key_path, "sk-restored\n")
  // Layout is re-validated on start: config dir inside home.
  let inside = start_options(root)
  inside.config_dir = Some(@launcher.join_path(root, "home/config"))
  match
    prepare_start_with(inside, env_get(runtime_env(root, [])), root, "linux") {
    Ok(_) => fail("start with a config dir inside home must fail")
    Err(error) => check(error.contains("inside the console home"), error)
  }
  // Same directory as home.
  let same = start_options(root)
  same.config_dir = Some(@launcher.join_path(root, "home"))
  match
    prepare_start_with(
      same,
      env_get(
        runtime_env(root, [("LIMES_HOME", @launcher.join_path(root, "home"))]),
      ),
      root,
      "linux",
    ) {
    Ok(_) => fail("start with config dir == home must fail")
    Err(error) => check(error.contains("same directory"), error)
  }
  // Home inside the config dir.
  match
    prepare_start_with(
      start_options(root),
      env_get(
        runtime_env(root, [
          ("LIMES_HOME", @launcher.join_path(root, "config/home")),
        ]),
      ),
      root,
      "linux",
    ) {
    Ok(_) => fail("start with home inside the config dir must fail")
    Err(error) => check(error.contains("inside the config directory"), error)
  }
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start: preflight failure names the runtime, never falls back and never pulls" {
  let root = @fs.tmpdir(prefix="limes-cli-start-preflight-")
  install_fake(root, "kiri")
  install_fake(root, "docker")
  fake_mark(root, "kiri", "has-image")
  fake_mark(root, "docker", "has-image")
  put_ui(@launcher.join_path(root, "ui"))
  let _ = setup_once(root, @launcher.RuntimeProfile::Kiri)
  // The kiri engine goes down; docker is ready on PATH, but start must not use it.
  fake_mark(root, "kiri", "not-ready")
  match prepare_once(root) {
    Ok(_) => fail("start must fail when the configured runtime is not ready")
    Err(error) => {
      check(error.contains("runtime preflight failed"), error)
      check(error.contains("kiri"), error)
      check(error.contains("does not fall back"), error)
      check(error.contains("just image"), error)
      check(error.contains("limes:test"), error)
    }
  }
  check(
    fake_log(root, "docker").length() == 0,
    "start must not probe another runtime",
  )
  let kiri_log = fake_log(root, "kiri")
  check(!kiri_log.contains("pull"), "start never pulls images")
  // The image disappears; start still does not pull or fall back.
  @fs.remove(
    @launcher.join_path(root, "state-kiri/not-ready"),
    allow_missing=true,
  )
  @fs.remove(
    @launcher.join_path(root, "state-kiri/has-image"),
    allow_missing=true,
  )
  match prepare_once(root) {
    Ok(_) => fail("start must fail when the image is missing")
    Err(error) => {
      check(error.contains("runtime preflight failed"), error)
      check(error.contains("not present"), error)
      check(error.contains("does not fall back"), error)
      check(error.contains("just image"), error)
    }
  }
  check(!fake_log(root, "kiri").contains("pull"), "start never pulls images")
  check(
    fake_log(root, "docker").length() == 0,
    "start must not probe another runtime",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}
