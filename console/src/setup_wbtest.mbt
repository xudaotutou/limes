///|
/// End-to-end setup orchestration against fake runtimes: runtime auto-detection and
/// explicit no-fallback, image pull/re-probe, no provider key, the 0700 secrets store,
/// toolhost image presence, layout refusal, UI requirement, file modes and summary
/// redaction. No real runtime, network or root.

///|
#cfg(not(platform="windows"))
async test "setup: pulls a missing image, writes 0600 config and 0700 secrets, and never writes a provider key" {
  let root = @fs.tmpdir(prefix="limes-cli-setup-")
  install_fake(root, "kiri")
  put_ui(@launcher.join_path(root, "ui"))
  let options = setup_options(root, Some(@launcher.RuntimeProfile::Kiri))
  let env = runtime_env(root, [])
  let summary = match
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
  let expected_command = fake_command(root, "kiri")
  let expected_ui = @fs.realpath(@launcher.join_path(root, "ui")) catch {
    _ => @launcher.join_path(root, "ui")
  }
  @debug.assert_eq(summary.runtime, @launcher.RuntimeProfile::Kiri)
  @debug.assert_eq(summary.version, "0.3.3")
  @debug.assert_eq(summary.image, "limes:test")
  @debug.assert_eq(summary.console_image, "limes-console:dev")
  @debug.assert_eq(summary.socket, resolved_console_socket(root))
  @debug.assert_eq(summary.command, expected_command)
  @debug.assert_eq(summary.ui_dist, expected_ui)
  @debug.assert_eq(summary.home, @launcher.join_path(root, "home"))
  @debug.assert_eq(summary.config_dir, config_dir(root))
  @debug.assert_eq(
    summary.config_path,
    @launcher.join_path(config_dir(root), "config.json"),
  )
  @debug.assert_eq(summary.toolhost_image, "limes-toolhost:dev")
  @debug.assert_eq(summary.toolhost_present, false)
  @debug.assert_eq(summary.pulled, true)
  @debug.assert_eq(summary.console_pulled, true)
  // Files and modes: config.json (0600) + secrets/ (0700); no provider.key.
  @debug.assert_eq(file_mode(config_dir(root)), "700")
  @debug.assert_eq(file_mode(summary.config_path), "600")
  let secrets_dir = @launcher.join_path(config_dir(root), "secrets")
  @debug.assert_eq(file_mode(secrets_dir), "700")
  let files = @fs.readdir(config_dir(root), sort=true)
  @debug.assert_eq(files.length(), 2)
  check(files.contains("config.json"), "config.json written")
  check(files.contains("secrets"), "secrets dir written")
  check(!files.contains("provider.key"), "no provider.key is written")
  // config.json content: exactly the schema, no key.
  let loaded = match load_config_file(summary.config_path, "linux") {
    Ok(value) => value
    Err(error) => {
      fail(error)
      sample_config(@launcher.RuntimeProfile::Podman, "/ui")
    }
  }
  let expected_socket = resolved_console_socket(root)
  @debug.assert_eq(loaded, ConsoleConfig::{
    runtime: @launcher.RuntimeProfile::Kiri,
    command: expected_command,
    image: "limes:test",
    console_image: "limes-console:dev",
    ui_dist: expected_ui,
    listen: "127.0.0.1:18991",
    socket: Some(expected_socket),
  })
  let config_text = read_text_or_empty(summary.config_path)
  check(!config_text.contains("sk-cli-test-secret"), "config.json has no key")
  check(!config_text.contains("token"), "config.json has no token")
  // The env key is never written anywhere by setup; the summary and runtime log never
  // see it either.
  let text = summary.to_text()
  check(text.contains("runtime:    kiri 0.3.3\n"), text)
  check(
    !text.contains("Client:"),
    "the summary must not dump the raw kiri version report",
  )
  check(
    !text.contains("Server: Kiri"),
    "the summary must not dump the raw kiri version report",
  )
  check(text.contains("image:      limes:test (pulled)"), text)
  check(text.contains("console:    limes-console:dev (pulled)"), text)
  check(text.contains("socket:     \{expected_socket}"), text)
  check(text.contains("secrets:    \{config_dir(root)}/secrets (0700)"), text)
  check(
    text.contains("toolhost:   limes-toolhost:dev (not found"),
    "the summary warns when the toolhost image is missing",
  )
  check(text.contains("just image-toolhost"), text)
  check(text.contains("next: run"), text)
  check(text.contains("limes-console start"), text)
  check(!text.contains("sk-cli-test-secret"), "summary must not print the key")
  let log = fake_log(root, "kiri")
  check(
    !log.contains("sk-cli-test-secret"),
    "runtime argv must not carry the key",
  )
  check(log.contains("version"), log)
  check(log.contains("image inspect limes:test"), log)
  check(log.contains("pull limes:test"), log)
  check(log.contains("image inspect limes-console:dev"), log)
  check(log.contains("pull limes-console:dev"), log)
  check(!log.contains("engine status"), "info succeeded, no fallback probe")
  // Once before the pull and once after, for each image.
  @debug.assert_eq(log.split("image inspect limes:test").to_array().length(), 3)
  @debug.assert_eq(
    log.split("image inspect limes-console:dev").to_array().length(),
    3,
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "setup: --no-pull refuses a missing image with the just image hint and writes nothing" {
  let root = @fs.tmpdir(prefix="limes-cli-nopull-")
  install_fake(root, "kiri")
  put_ui(@launcher.join_path(root, "ui"))
  let options = setup_options(root, Some(@launcher.RuntimeProfile::Kiri))
  options.no_pull = true
  let env = runtime_env(root, [])
  match
    run_setup_with(
      options,
      env_get(env),
      root,
      @launcher.join_path(root, "exe"),
      "linux",
    ) {
    Ok(_) => fail("setup with --no-pull must fail when the image is missing")
    Err(error) => {
      check(error.contains("not available for kiri"), error)
      check(error.contains("--no-pull"), error)
      check(error.contains("just image"), error)
      check(error.contains("limes:test"), error)
      check(error.contains("kiri 0.3.3: image"), error)
      check(error.contains("not present"), error)
      check(
        !error.contains("Client:"),
        "the error keeps diagnostics without the raw version report",
      )
      check(
        !error.contains("Server: Kiri"),
        "the error keeps diagnostics without the raw version report",
      )
    }
  }
  let exists = @fs.exists(config_dir(root)) catch { _ => false }
  check(!exists, "no config dir should be created on failure")
  check(
    !fake_log(root, "kiri").contains("pull"),
    "no pull may run with --no-pull",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "setup: pull failure and pull-not-enough both name the runtime and just image" {
  let root = @fs.tmpdir(prefix="limes-cli-pullfail-")
  install_fake(root, "kiri")
  fake_mark(root, "kiri", "pull-fails")
  put_ui(@launcher.join_path(root, "ui"))
  let options = setup_options(root, Some(@launcher.RuntimeProfile::Kiri))
  let env = runtime_env(root, [])
  match
    run_setup_with(
      options,
      env_get(env),
      root,
      @launcher.join_path(root, "exe"),
      "linux",
    ) {
    Ok(_) => fail("a failed pull must fail setup")
    Err(error) => {
      check(error.contains("could not pull image"), error)
      check(error.contains("pull refused"), error)
      check(error.contains("kiri"), error)
      check(error.contains("just image"), error)
    }
  }
  let exists = @fs.exists(config_dir(root)) catch { _ => false }
  check(!exists, "no config dir after a failed pull")
  // A pull that exits 0 without making the image present still fails after re-probe.
  @fs.remove(
    @launcher.join_path(root, "state-kiri/pull-fails"),
    allow_missing=true,
  )
  fake_mark(root, "kiri", "pull-noop")
  match
    run_setup_with(
      options,
      env_get(env),
      root,
      @launcher.join_path(root, "exe"),
      "linux",
    ) {
    Ok(_) => fail("a pull that leaves the image missing must fail setup")
    Err(error) => {
      check(error.contains("still not present after pulling"), error)
      check(error.contains("kiri"), error)
      check(error.contains("just image"), error)
    }
  }
  let exists2 = @fs.exists(config_dir(root)) catch { _ => false }
  check(!exists2, "no config dir when the image is still missing")
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "setup: no provider.key is written, LIMES_API_KEY is ignored, and an existing secrets dir is kept and tightened to 0700" {
  let root = @fs.tmpdir(prefix="limes-cli-nokey-")
  install_fake(root, "kiri")
  fake_mark(root, "kiri", "has-image")
  put_ui(@launcher.join_path(root, "ui"))
  let dir = config_dir(root)
  @fs.mkdir(dir, recursive=true, allow_existing=true)
  let secrets_dir = @launcher.join_path(dir, "secrets")
  @fs.mkdir(secrets_dir, recursive=true, allow_existing=true)
  @fs.chmod(secrets_dir, 0o755)
  // A stale provider.key from the old operator path is left untouched, never read.
  let stale_key = @launcher.join_path(dir, "provider.key")
  @fs.write_text(stale_key, "sk-stale-operator-key\n")
  let options = setup_options(root, Some(@launcher.RuntimeProfile::Kiri))
  let env = runtime_env(root, [("LIMES_API_KEY", "sk-env-candidate")])
  let summary = match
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
  @debug.assert_eq(summary.pulled, false)
  @debug.assert_eq(file_mode(secrets_dir), "700")
  // Setup writes no key file and never copies the env key into one.
  check(
    read_text_or_empty(stale_key).trim().to_owned() == "sk-stale-operator-key",
    "setup must not read or rewrite a stale provider.key",
  )
  let files = @fs.readdir(dir, sort=true)
  check(files.contains("config.json"), "config.json written")
  check(files.contains("secrets"), "secrets dir kept")
  let text = summary.to_text()
  check(!text.contains("sk-env-candidate"), "summary never prints a key")
  check(!text.contains("sk-stale-operator-key"), "summary never prints a key")
  check(!text.contains("key:"), "summary has no provider key line")
  check(!fake_log(root, "kiri").contains("pull"), "image was present, no pull")
  // Nothing in config.json mentions a key value or the old provider-key path.
  let config_text = read_text_or_empty(@launcher.join_path(dir, "config.json"))
  check(!config_text.contains("sk-"), "config.json has no key")
  check(!config_text.contains("provider.key"), "config.json has no key path")
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "setup: refuses a config dir inside the home, the same dir, or a home inside the config dir" {
  let root = @fs.tmpdir(prefix="limes-cli-layout-")
  install_fake(root, "kiri")
  fake_mark(root, "kiri", "has-image")
  put_ui(@launcher.join_path(root, "ui"))
  let home = @launcher.join_path(root, "home")
  // Config dir inside home.
  let inside = setup_options(root, Some(@launcher.RuntimeProfile::Kiri))
  inside.config_dir = Some(@launcher.join_path(home, "config"))
  let env = runtime_env(root, [])
  match
    run_setup_with(
      inside,
      env_get(env),
      root,
      @launcher.join_path(root, "exe"),
      "linux",
    ) {
    Ok(_) => fail("a config dir inside home must be refused")
    Err(error) => {
      check(error.contains("inside the console home"), error)
      check(error.contains("console secret store"), error)
    }
  }
  let exists = @fs.exists(@launcher.join_path(home, "config")) catch {
    _ => false
  }
  check(!exists, "the refused config dir must not be created")
  check(
    fake_log(root, "kiri").length() == 0,
    "layout is checked before probing",
  )
  // Same directory as home.
  let same = setup_options(root, Some(@launcher.RuntimeProfile::Kiri))
  same.config_dir = Some(home)
  let env_same = runtime_env(root, [("LIMES_HOME", home)])
  match
    run_setup_with(
      same,
      env_get(env_same),
      root,
      @launcher.join_path(root, "exe"),
      "linux",
    ) {
    Ok(_) => fail("config dir == home must be refused")
    Err(error) => check(error.contains("same directory"), error)
  }
  // Home inside the config dir.
  let nested_home = setup_options(root, Some(@launcher.RuntimeProfile::Kiri))
  let env_nested = runtime_env(root, [
    ("LIMES_HOME", @launcher.join_path(root, "config/home")),
  ])
  match
    run_setup_with(
      nested_home,
      env_get(env_nested),
      root,
      @launcher.join_path(root, "exe"),
      "linux",
    ) {
    Ok(_) => fail("home inside the config dir must be refused")
    Err(error) => check(error.contains("inside the config directory"), error)
  }
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "setup: no host UI falls back to /ui; an explicit bad --ui-dist still fails" {
  let root = @fs.tmpdir(prefix="limes-cli-noui-")
  install_fake(root, "kiri")
  fake_mark(root, "kiri", "has-image")
  // No build/ui, no --ui-dist, no LIMES_UI_DIST: setup still works and records the
  // console image's own /ui path.
  let options = setup_options(root, Some(@launcher.RuntimeProfile::Kiri))
  options.ui_dist = None
  let env = runtime_env(root, [])
  let summary = match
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
  @debug.assert_eq(summary.ui_dist, "/ui")
  check(summary.to_text().contains("ui_dist:    /ui"), summary.to_text())
  let loaded = match
    load_config_file(
      @launcher.join_path(config_dir(root), "config.json"),
      "linux",
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      sample_config(@launcher.RuntimeProfile::Podman, "/ui")
    }
  }
  @debug.assert_eq(loaded.ui_dist, "/ui")

  // An explicit --ui-dist is still validated and never silently falls back.
  let root2 = @fs.tmpdir(prefix="limes-cli-badui-")
  install_fake(root2, "kiri")
  fake_mark(root2, "kiri", "has-image")
  let options2 = setup_options(root2, Some(@launcher.RuntimeProfile::Kiri))
  options2.ui_dist = Some(@launcher.join_path(root2, "no-ui"))
  match
    run_setup_with(
      options2,
      env_get(runtime_env(root2, [])),
      root2,
      @launcher.join_path(root2, "exe"),
      "linux",
    ) {
    Ok(_) => fail("an explicit bad --ui-dist must fail")
    Err(error) => {
      check(error.contains("--ui-dist"), error)
      check(error.contains("index.html"), error)
      check(error.contains("just ui"), error)
    }
  }
  check(
    fake_log(root2, "kiri").length() == 0,
    "no runtime probe when the explicit UI is missing",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
  @fs.remove(root2, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "setup: auto-detect picks kiri, then docker, then podman" {
  let root = @fs.tmpdir(prefix="limes-cli-auto-")
  install_fake(root, "kiri")
  install_fake(root, "docker")
  install_fake(root, "podman")
  for name in ["kiri", "docker", "podman"] {
    fake_mark(root, name, "has-image")
  }
  put_ui(@launcher.join_path(root, "ui"))
  let env = runtime_env(root, [])
  let options = setup_options(root, None)
  let first = match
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
  @debug.assert_eq(first.runtime, @launcher.RuntimeProfile::Kiri)
  @debug.assert_eq(first.command, fake_command(root, "kiri"))
  @debug.assert_eq(first.version, "0.3.3")
  @debug.assert_eq(first.pulled, false)
  check(first.to_text().contains("runtime:    kiri 0.3.3\n"), first.to_text())
  @fs.remove(@launcher.join_path(root, "bin/kiri"), allow_missing=true)
  let second = match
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
  @debug.assert_eq(second.runtime, @launcher.RuntimeProfile::Docker)
  @debug.assert_eq(second.command, fake_command(root, "docker"))
  @debug.assert_eq(second.version, "9.9.9")
  check(
    second.to_text().contains("runtime:    docker 9.9.9\n"),
    second.to_text(),
  )
  @fs.remove(@launcher.join_path(root, "bin/docker"), allow_missing=true)
  let third = match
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
  @debug.assert_eq(third.runtime, @launcher.RuntimeProfile::Podman)
  @debug.assert_eq(third.command, fake_command(root, "podman"))
  @debug.assert_eq(third.version, "9.9.9")
  check(third.to_text().contains("runtime:    podman 9.9.9\n"), third.to_text())
  let loaded = match
    load_config_file(
      @launcher.join_path(config_dir(root), "config.json"),
      "linux",
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      sample_config(@launcher.RuntimeProfile::Podman, "/ui")
    }
  }
  @debug.assert_eq(loaded.runtime, @launcher.RuntimeProfile::Podman)
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "setup: an explicit --runtime never falls back" {
  let root = @fs.tmpdir(prefix="limes-cli-explicit-")
  install_fake(root, "kiri")
  fake_mark(root, "kiri", "has-image")
  put_ui(@launcher.join_path(root, "ui"))
  let env = runtime_env(root, [])
  // --runtime docker when only kiri is installed: fail, do not use kiri.
  let options = setup_options(root, Some(@launcher.RuntimeProfile::Docker))
  match
    run_setup_with(
      options,
      env_get(env),
      root,
      @launcher.join_path(root, "exe"),
      "linux",
    ) {
    Ok(_) => fail("--runtime docker must not fall back to kiri")
    Err(error) => {
      check(error.contains("--runtime"), error)
      check(error.contains("no docker executable"), error)
    }
  }
  check(
    fake_log(root, "kiri").length() == 0,
    "kiri must not be probed for --runtime docker",
  )
  // --runtime kiri with an unready engine: fail even though docker is installed and ready.
  let root2 = @fs.tmpdir(prefix="limes-cli-explicit2-")
  install_fake(root2, "kiri")
  install_fake(root2, "docker")
  fake_mark(root2, "kiri", "not-ready")
  fake_mark(root2, "docker", "has-image")
  put_ui(@launcher.join_path(root2, "ui"))
  let options2 = setup_options(root2, Some(@launcher.RuntimeProfile::Kiri))
  let env2 = runtime_env(root2, [])
  match
    run_setup_with(
      options2,
      env_get(env2),
      root2,
      @launcher.join_path(root2, "exe"),
      "linux",
    ) {
    Ok(_) =>
      fail("--runtime kiri with an unready engine must not fall back to docker")
    Err(error) => {
      check(error.contains("is not ready"), error)
      check(error.contains("never falls back"), error)
      check(error.contains("kiri"), error)
      check(error.contains("kiri 0.3.3: engine is not ready"), error)
      check(error.contains("engine is not running"), error)
      check(!error.contains("Client:"), error)
      check(!error.contains("Server: Kiri"), error)
    }
  }
  check(
    fake_log(root2, "docker").length() == 0,
    "docker must not be probed for --runtime kiri",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
  @fs.remove(root2, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "setup: auto-detect skips an unready runtime and reports when none is usable" {
  let root = @fs.tmpdir(prefix="limes-cli-fallback-")
  install_fake(root, "kiri")
  install_fake(root, "docker")
  fake_mark(root, "kiri", "not-ready")
  fake_mark(root, "docker", "has-image")
  put_ui(@launcher.join_path(root, "ui"))
  let env = runtime_env(root, [])
  let options = setup_options(root, None)
  let summary = match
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
  @debug.assert_eq(summary.runtime, @launcher.RuntimeProfile::Docker)
  @debug.assert_eq(summary.version, "9.9.9")
  check(
    summary.to_text().contains("runtime:    docker 9.9.9\n"),
    summary.to_text(),
  )
  // None usable: the error lists what was tried.
  let root2 = @fs.tmpdir(prefix="limes-cli-noruntime-")
  install_fake(root2, "kiri")
  fake_mark(root2, "kiri", "not-ready")
  put_ui(@launcher.join_path(root2, "ui"))
  let options2 = setup_options(root2, None)
  let env2 = runtime_env(root2, [])
  match
    run_setup_with(
      options2,
      env_get(env2),
      root2,
      @launcher.join_path(root2, "exe"),
      "linux",
    ) {
    Ok(_) => fail("setup without any usable runtime must fail")
    Err(error) => {
      check(error.contains("no usable container runtime found"), error)
      check(error.contains("kiri"), error)
      check(error.contains("kiri 0.3.3: engine is not ready"), error)
      check(error.contains("engine is not running"), error)
      check(error.contains("docker: not found"), error)
      check(error.contains("podman: not found"), error)
      check(!error.contains("Client:"), error)
      check(!error.contains("Server: Kiri"), error)
    }
  }
  @fs.remove(root, recursive=true, allow_missing=true)
  @fs.remove(root2, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "setup: a selected runtime without the image does not fall back when --no-pull" {
  let root = @fs.tmpdir(prefix="limes-cli-imgfallback-")
  install_fake(root, "kiri")
  install_fake(root, "docker")
  fake_mark(root, "docker", "has-image")
  put_ui(@launcher.join_path(root, "ui"))
  let options = setup_options(root, None)
  options.no_pull = true
  let env = runtime_env(root, [])
  match
    run_setup_with(
      options,
      env_get(env),
      root,
      @launcher.join_path(root, "exe"),
      "linux",
    ) {
    Ok(_) => fail("kiri without the image and --no-pull must fail")
    Err(error) => {
      check(error.contains("not available for kiri"), error)
      check(error.contains("limes:test"), error)
      check(error.contains("just image"), error)
    }
  }
  check(
    fake_log(root, "docker").length() == 0,
    "docker must not be probed after kiri was chosen",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
/// The real multi-line 'kiri version' report (Kiri 0.3.3 on alma9): the Client and
/// Engine blocks name Docker/engine versions; the trailing Kiri block names Kiri's own.
fn realistic_kiri_version_report() -> String {
  "Client:\n" +
  " Version:           29.9.2\n" +
  " API version:       1.47 (downgraded from 1.56)\n" +
  " Go version:        go1.26.10\n" +
  " Git commit:        a82e528\n" +
  " Built:             Tue Oct 20 18:44:02 2026\n" +
  " OS/Arch:           linux/amd64\n" +
  " Context:           default\n" +
  "\n" +
  "Server: Kiri\n" +
  " Engine:\n" +
  "  Version:          27.5.1\n" +
  "  API version:      1.47 (minimum version 1.24)\n" +
  "  Go version:       n/a (Rust)\n" +
  "  Git commit:       \n" +
  "  Built:            \n" +
  "  OS/Arch:          linux/amd64\n" +
  "  Experimental:     \n" +
  " Kiri:\n" +
  "  Version:          0.3.3"
}

///|
test "setup: compact runtime versions pick Kiri's own version and leave podman/docker unchanged" {
  let report = realistic_kiri_version_report()
  @debug.assert_eq(
    compact_runtime_version(@launcher.RuntimeProfile::Kiri, report),
    "0.3.3",
  )
  // Single-line and CRLF forms compact to the same stable value.
  @debug.assert_eq(
    compact_runtime_version(@launcher.RuntimeProfile::Kiri, "kiri 0.3.3"),
    "0.3.3",
  )
  @debug.assert_eq(
    compact_runtime_version(
      @launcher.RuntimeProfile::Kiri,
      "kiri version 0.3.3",
    ),
    "0.3.3",
  )
  @debug.assert_eq(
    compact_runtime_version(@launcher.RuntimeProfile::Kiri, "0.3.3"),
    "0.3.3",
  )
  @debug.assert_eq(
    compact_runtime_version(
      @launcher.RuntimeProfile::Kiri,
      "Server: Kiri\r\n Kiri:\r\n  Version: 0.3.3\r\n",
    ),
    "0.3.3",
  )
  // An unrecognised multi-line report is still reduced to one line.
  @debug.assert_eq(
    compact_runtime_version(
      @launcher.RuntimeProfile::Kiri,
      "Client:\n Version: 1.2.3\n",
    ),
    "Client:",
  )
  // podman and docker keep their single-line version exactly as before.
  @debug.assert_eq(
    compact_runtime_version(@launcher.RuntimeProfile::Podman, "9.9.9"),
    "9.9.9",
  )
  @debug.assert_eq(
    compact_runtime_version(@launcher.RuntimeProfile::Docker, "9.9.9"),
    "9.9.9",
  )
  @debug.assert_eq(
    compact_runtime_version(
      @launcher.RuntimeProfile::Docker,
      "Docker version 27.5.1, build abcdef",
    ),
    "Docker version 27.5.1, build abcdef",
  )
}

///|
test "setup: to_text compacts a raw Kiri version and probe errors keep their diagnostics" {
  let report = realistic_kiri_version_report()
  let summary = SetupSummary::{
    runtime: @launcher.RuntimeProfile::Kiri,
    version: report,
    image: "limes:dev",
    console_image: "limes-console:dev",
    toolhost_image: "limes-toolhost:dev",
    toolhost_present: true,
    socket: "/run/runtime.sock",
    command: "/usr/bin/kiri",
    ui_dist: "/srv/ui",
    home: "/home/alice/.limes",
    config_dir: "/home/alice/.config/limes",
    config_path: "/home/alice/.config/limes/config.json",
    pulled: false,
    console_pulled: false,
  }
  let text = summary.to_text()
  check(text.contains("  runtime:    kiri 0.3.3\n"), text)
  check(text.contains("  console:    limes-console:dev\n"), text)
  check(text.contains("  socket:     /run/runtime.sock\n"), text)
  check(!text.contains("Client:"), "summary must not print the raw report")
  check(!text.contains("Server: Kiri"), "summary must not print the raw report")
  // A raw Kiri version in a probe message is compacted in the prefix while the
  // actual problems (engine not ready, image missing) stay in the diagnostic.
  let probe = @launcher.ProbeResult::{
    ok: false,
    profile: @launcher.RuntimeProfile::Kiri,
    version: report,
    engine_ready: false,
    image_present: Some(false),
    message: "kiri " +
    report +
    ": engine is not ready: engine is not running; image \"limes:dev\" is not present",
  }
  let message = compact_probe_message(probe)
  check(
    message.contains("kiri 0.3.3: engine is not ready: engine is not running"),
    message,
  )
  check(message.contains("image \"limes:dev\" is not present"), message)
  check(!message.contains("Client:"), message)
  check(!message.contains("Server: Kiri"), message)
  // Non-Kiri probe messages are untouched.
  let podman = @launcher.ProbeResult::{
    ok: false,
    profile: @launcher.RuntimeProfile::Podman,
    version: "9.9.9",
    engine_ready: true,
    image_present: Some(false),
    message: "podman 9.9.9: image \"limes:dev\" is not present",
  }
  @debug.assert_eq(compact_probe_message(podman), podman.message)
}
