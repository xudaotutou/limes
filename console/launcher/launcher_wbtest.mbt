///|
/// Launcher seam tests: the read-only Noop backend, the 501 message, and
/// launcher_from_config selecting Local/K8s and refusing a k8s deployment without
/// kubectl at startup.

///|
async test "launcher: Noop refuses starts, knows nothing, and stops nothing" {
  let settings = LauncherSettings::new()
  @debug.assert_eq(settings.backend, LauncherBackend::Disabled)
  let home = "/nonexistent/home"
  let launcher = match launcher_from_config(settings, home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let error = match launcher.start(SessionSpec::new("tidy the build")) {
    Ok(_) => fail("Noop must refuse to start")
    Err(error) => error
  }
  @debug.assert_eq(error, noop_refusal)
  let handle = match handle_for_session("demo") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  match launcher.status(handle) {
    Ok(SessionStatus::Unknown) => ()
    Ok(_) => fail("Noop status must be Unknown")
    Err(error) => fail(error)
  }
  match launcher.stop(handle) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match launcher.diagnose(handle) {
    Ok(None) => ()
    Ok(Some(_)) => fail("Noop has no diagnostics")
    Err(error) => fail(error)
  }
  let message = no_launcher_message()
  check(
    message.has_prefix(noop_refusal),
    "message starts with the refusal: \{message}",
  )
  check(message.contains("LIMES_LAUNCHER=none"), "message names the default")
  check(message.contains("LIMES_LAUNCHER=local"), "message names local")
  check(message.contains("LIMES_LAUNCHER=k8s"), "message names k8s")
}

///|
#cfg(not(platform="windows"))
async test "launcher: from_config selects Local and starts/stops through the fake runtime" {
  let fake = install_local("limes-launcher-config-local", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = match launcher_from_config(settings, home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  check(
    launcher is Launcher::Local(_),
    "local settings select the local backend",
  )
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("config-local-1")
  let handle = match launcher.start(spec) {
    Ok(value) => value
    Err(error) => fail("start via seam failed: \{error}")
  }
  @debug.assert_eq(handle.backend, "local")
  match launcher.stop(handle) {
    Ok(_) => ()
    Err(error) => fail("stop via seam failed: \{error}")
  }
  check(
    !@fs.exists(join_path(fake.state, "containers/limes-config-local-1.json")),
    "container stopped",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "launcher: from_config validates kubectl for k8s at startup" {
  let fake = install_kubectl("limes-launcher-config-k8s")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = k8s_settings(fake)
  let launcher = match launcher_from_config(settings, home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  check(launcher is Launcher::K8s(_), "k8s settings select the k8s backend")
  let missing = k8s_settings(fake)
  missing.command = "/nonexistent/kubectl"
  match launcher_from_config(missing, home) {
    Ok(_) => fail("k8s without kubectl must fail at startup")
    Err(error) =>
      check(error.contains("kubectl"), "error names kubectl: \{error}")
  }
  cleanup(fake.root)
}
