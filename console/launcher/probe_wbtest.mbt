///|
/// Probe matrix tests: podman/docker version+info+image inspect, Kiri info ->
/// engine status fallback, explicit runtime reporting, missing command and the
/// 10-second timeout bound (exercised with a shorter timeout). Unix only.

///|
#cfg(not(platform="windows"))
async test "probe: podman version, info and image presence, with no key in the environment" {
  let fake = install_local("limes-launcher-probe-podman", "podman")
  let _ = write_key(fake)
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let result = probe(settings)
  @debug.assert_eq(result.ok, true)
  @debug.assert_eq(result.profile, RuntimeProfile::Podman)
  @debug.assert_eq(result.version, "fake-version 1.0")
  @debug.assert_eq(result.engine_ready, true)
  @debug.assert_eq(result.image_present, Some(true))
  check(result.message.contains("ready"), "ready message: \{result.message}")
  check(
    result.message.contains("limes:test"),
    "message names the image: \{result.message}",
  )
  let all = invocations(fake)
  @debug.assert_eq(all.length(), 3)
  check(is_subcommand(all[0], "version"), "version first")
  check(is_subcommand(all[1], "info"), "info second")
  check(is_subcommand(all[2], "image"), "image inspect third")
  for call in all {
    check(!call.key_in_env, "probe never carries the key")
    check(!call.forbidden_in_env, "probe strips console secrets")
  }
  // A bare runtime probe without an image does not inspect one.
  let no_image = probe_runtime(RuntimeProfile::Podman, fake.command, None)
  @debug.assert_eq(no_image.ok, true)
  @debug.assert_eq(no_image.image_present, None)
  @debug.assert_eq(invocations(fake).length(), 5)
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "probe: missing image is reported and fails ok; Docker auto-detect never swaps runtime" {
  let fake = install_local("limes-launcher-probe-image", "docker")
  write_state(fake, "image-missing", "")
  let result = probe_runtime(
    RuntimeProfile::Docker,
    fake.command,
    Some("limes:test"),
  )
  @debug.assert_eq(result.ok, false)
  @debug.assert_eq(result.profile, RuntimeProfile::Docker)
  @debug.assert_eq(result.engine_ready, true)
  @debug.assert_eq(result.image_present, Some(false))
  check(
    result.message.contains("not present"),
    "missing image message: \{result.message}",
  )
  // Explicit profile is reported as given; no fallback runtime is probed.
  @debug.assert_eq(result.profile.as_str(), "docker")
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "probe: Kiri falls back from info to engine status, and reports engine failure" {
  let fake = install_local("limes-launcher-probe-kiri", "kiri")
  write_state(fake, "info-fails", "")
  let result = probe_runtime(RuntimeProfile::Kiri, fake.command, None)
  @debug.assert_eq(result.ok, true)
  @debug.assert_eq(result.profile, RuntimeProfile::Kiri)
  @debug.assert_eq(result.version, "fake-version 1.0")
  @debug.assert_eq(result.engine_ready, true)
  @debug.assert_eq(result.image_present, None)
  let all = invocations(fake)
  @debug.assert_eq(all.length(), 3)
  check(is_subcommand(all[0], "version"), "version first")
  check(is_subcommand(all[1], "info"), "info tried before fallback")
  @debug.assert_eq(all[2].args, ["engine", "status"])
  check(
    result.message.contains("ready"),
    "ready after fallback: \{result.message}",
  )
  // Both info and engine status failing -> not ok, error text carried.
  write_state(fake, "engine-status-fails", "")
  let failed = probe_runtime(RuntimeProfile::Kiri, fake.command, None)
  @debug.assert_eq(failed.ok, false)
  @debug.assert_eq(failed.engine_ready, false)
  check(
    failed.message.contains("engine is not ready"),
    "engine error message: \{failed.message}",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "probe: version failure, missing command and timeout are structured failures" {
  let fake = install_local("limes-launcher-probe-fail", "podman")
  write_state(fake, "version-fails", "")
  let failed = probe_runtime(RuntimeProfile::Podman, fake.command, None)
  @debug.assert_eq(failed.ok, false)
  @debug.assert_eq(failed.version, "")
  @debug.assert_eq(failed.engine_ready, true)
  check(
    failed.message.contains("version"),
    "version failure message: \{failed.message}",
  )
  // Missing runtime: ok false and an actionable message, no exception.
  let missing = probe_runtime(
    RuntimeProfile::Podman,
    "/nonexistent/container-runtime",
    None,
  )
  @debug.assert_eq(missing.ok, false)
  check(
    missing.message.contains("could not run"),
    "missing runtime message: \{missing.message}",
  )
  // Timeout: a hung version command is killed and reported within the bound.
  let slow = install_local("limes-launcher-probe-timeout", "podman")
  write_state(slow, "sleep-version", "")
  let started = @env.now()
  let timed = probe_runtime(
    RuntimeProfile::Podman,
    slow.command,
    None,
    timeout_ms=300,
  )
  let elapsed = @env.now() - started
  @debug.assert_eq(timed.ok, false)
  check(
    timed.message.contains("timed out"),
    "timeout message: \{timed.message}",
  )
  check(elapsed < 5000, "the probe timeout must cancel the child promptly")
  cleanup(fake.root)
  cleanup(slow.root)
}

///|
#cfg(not(platform="windows"))
async test "probe: pull_runtime_image pulls on request and reports runtime failure" {
  let fake = install_local("limes-launcher-probe-pull", "podman")
  write_state(fake, "image-missing", "")
  let missing = probe_runtime(
    RuntimeProfile::Podman,
    fake.command,
    Some("limes:test"),
  )
  @debug.assert_eq(missing.image_present, Some(false))
  match pull_runtime_image(RuntimeProfile::Podman, fake.command, "limes:test") {
    Ok(_) => ()
    Err(error) => fail("pull should succeed: \{error}")
  }
  let after = probe_runtime(
    RuntimeProfile::Podman,
    fake.command,
    Some("limes:test"),
  )
  @debug.assert_eq(after.image_present, Some(true))
  @debug.assert_eq(after.ok, true)
  // A failing pull names the runtime and image and carries the runtime's message.
  write_state(fake, "image-missing", "")
  write_state(fake, "pull-fails", "")
  let error = match
    pull_runtime_image(RuntimeProfile::Podman, fake.command, "limes:test") {
    Ok(_) => fail("pull failure must be reported")
    Err(error) => error
  }
  check(error.contains("could not pull image"), "pull error context: \{error}")
  check(error.contains("podman"), "pull error names the runtime: \{error}")
  check(
    error.contains("pull denied"),
    "pull error carries runtime stderr: \{error}",
  )
  check(error.contains("limes:test"), "pull error names the image: \{error}")
  cleanup(fake.root)
}
