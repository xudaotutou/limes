///|
/// Start-path pure pieces: token format, runtime env mapping and the exact env overrides
/// handed to core.Config::from_env.

///|
test "start: hex encoding is lower case, two chars per byte, leading zeros kept" {
  @debug.assert_eq(hex_lowercase_bytes(b""), "")
  @debug.assert_eq(hex_lowercase_bytes(b"\x00"), "00")
  @debug.assert_eq(hex_lowercase_bytes(b"\x0f\xa5\xff"), "0fa5ff")
  @debug.assert_eq(
    hex_lowercase_bytes(b"\x00\x01\x09\x0a\x0f\x10\x7f\x80\xfe\xff"),
    "0001090a0f107f80feff",
  )
}

///|
test "start: generated token is 64 lower-case hex chars and fresh per call" {
  let first = match generate_console_token() {
    Ok(token) => token
    Err(error) => {
      fail("token generation failed: \{error}")
      ""
    }
  }
  @debug.assert_eq(first.length(), 64)
  for char in first {
    let ok = (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f')
    check(ok, "token character \{char} must be lower-case hex")
  }
  let second = match generate_console_token() {
    Ok(token) => token
    Err(_) => ""
  }
  @debug.assert_eq(second.length(), 64)
  check(first != second, "two generated tokens must differ")
}

///|
test "start: env overrides keep the profile and point at the stored config" {
  let config = ConsoleConfig::{
    runtime: @launcher.RuntimeProfile::Kiri,
    command: "/opt/kiri/bin/kiri",
    image: "limes:custom",
    ui_dist: "/srv/ui",
    listen: "127.0.0.1:19000",
  }
  let overrides = serve_env_overrides(
    config, "/home/alice/.limes", "/home/alice/.config/limes", "deadbeef", "linux",
  )
  let env = env_map(overrides)
  @debug.assert_eq(overrides.length(), 8)
  @debug.assert_eq(env.get("LIMES_CONSOLE_TOKEN"), Some("deadbeef"))
  @debug.assert_eq(env.get("LIMES_HOME"), Some("/home/alice/.limes"))
  @debug.assert_eq(env.get("LIMES_LAUNCHER"), Some("kiri"))
  @debug.assert_eq(env.get("LIMES_LAUNCHER_CMD"), Some("/opt/kiri/bin/kiri"))
  @debug.assert_eq(env.get("LIMES_LAUNCHER_IMAGE"), Some("limes:custom"))
  @debug.assert_eq(env.get("LIMES_UI_DIST"), Some("/srv/ui"))
  @debug.assert_eq(env.get("LIMES_CONSOLE_LISTEN"), Some("127.0.0.1:19000"))
  @debug.assert_eq(
    env.get("LIMES_PROVIDER_KEY_FILE"),
    Some("/home/alice/.config/limes/provider.key"),
  )
  // kiri/docker keep their alias; podman rides "local" with the stored command path so
  // the profile and the custom command path both survive Config::from_env.
  @debug.assert_eq(launcher_env_value(@launcher.RuntimeProfile::Kiri), "kiri")
  @debug.assert_eq(
    launcher_env_value(@launcher.RuntimeProfile::Docker),
    "docker",
  )
  @debug.assert_eq(
    launcher_env_value(@launcher.RuntimeProfile::Podman),
    "local",
  )
  let podman = ConsoleConfig::{
    runtime: @launcher.RuntimeProfile::Podman,
    command: "/usr/local/bin/podman",
    image: "limes:dev",
    ui_dist: "/srv/ui",
    listen: "127.0.0.1:19000",
  }
  let podman_env = env_map(
    serve_env_overrides(podman, "/h/.limes", "/h/.config/limes", "t", "linux"),
  )
  @debug.assert_eq(podman_env.get("LIMES_LAUNCHER"), Some("local"))
  @debug.assert_eq(
    podman_env.get("LIMES_LAUNCHER_CMD"),
    Some("/usr/local/bin/podman"),
  )
  // The runtime alias survives a custom command path for kiri and docker too.
  let docker = ConsoleConfig::{
    runtime: @launcher.RuntimeProfile::Docker,
    command: "/opt/custom/bin/my-docker",
    image: "limes:dev",
    ui_dist: "/srv/ui",
    listen: "127.0.0.1:19000",
  }
  let docker_env = env_map(
    serve_env_overrides(docker, "/h/.limes", "/h/.config/limes", "t", "linux"),
  )
  @debug.assert_eq(docker_env.get("LIMES_LAUNCHER"), Some("docker"))
  @debug.assert_eq(
    docker_env.get("LIMES_LAUNCHER_CMD"),
    Some("/opt/custom/bin/my-docker"),
  )
}
