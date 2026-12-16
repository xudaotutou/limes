///|
/// config.json schema, round trip and file persistence tests.

///|
fn sample_config(
  runtime : @launcher.RuntimeProfile,
  ui_dist : String,
) -> ConsoleConfig {
  ConsoleConfig::{
    runtime,
    command: "/usr/local/bin/" + runtime.as_str(),
    image: "limes:dev",
    ui_dist,
    listen: "127.0.0.1:18991",
  }
}

///|
fn parse_ok(text : String, platform : String) -> ConsoleConfig {
  match parse_config_json(text, platform) {
    Ok(config) => config
    Err(error) => {
      fail("expected a valid config, got: \{error}")
      sample_config(@launcher.RuntimeProfile::Podman, "/ui")
    }
  }
}

///|
fn parse_err(text : String, platform : String, needle : String) -> Unit {
  match parse_config_json(text, platform) {
    Ok(_) => fail("expected an error containing \"\{needle}\"")
    Err(error) =>
      check(
        error.contains(needle),
        "error should contain \"\{needle}\": \{error}",
      )
  }
}

///|
test "config: JSON round trip for every runtime and no secrets in the file" {
  for
    runtime in [
      @launcher.RuntimeProfile::Kiri,
      @launcher.RuntimeProfile::Docker,
      @launcher.RuntimeProfile::Podman,
    ] {
    let config = sample_config(runtime, "/srv/limes/ui")
    let text = config.to_json_string()
    check(text.has_suffix("\n"), "config.json ends with a newline")
    check(text.contains("\"version\": 1"), "version is 1: \{text}")
    check(
      text.contains("\"runtime\": \"\{runtime.as_str()}\""),
      "runtime is written",
    )
    // The file must never carry a token, a provider key or a path to one.
    for forbidden in ["token", "provider", "api_key", "LIMES_API_KEY", "sk-"] {
      check(
        !text.contains(forbidden),
        "config.json must not contain \{forbidden}: \{text}",
      )
    }
    @debug.assert_eq(parse_ok(text, "linux"), config)
  }
}

///|
test "config: Windows absolute ui_dist round trips" {
  let config = sample_config(@launcher.RuntimeProfile::Docker, "C:\\limes\\ui")
  let text = config.to_json_string()
  @debug.assert_eq(parse_ok(text, "windows"), config)
  // The same JSON is refused on Unix, where a drive path is not absolute.
  parse_err(text, "linux", "absolute path")
}

///|
test "config: schema validation errors name the field" {
  parse_err("not json", "linux", "not valid JSON")
  parse_err("[]", "linux", "must be a JSON object")
  parse_err(
    "{\"runtime\":\"kiri\",\"command\":\"kiri\",\"image\":\"limes:dev\",\"ui_dist\":\"/ui\",\"listen\":\"127.0.0.1:18991\"}",
    "linux", "version",
  )
  parse_err(
    "{\"version\":2,\"runtime\":\"kiri\",\"command\":\"kiri\",\"image\":\"limes:dev\",\"ui_dist\":\"/ui\",\"listen\":\"127.0.0.1:18991\"}",
    "linux", "version 2",
  )
  parse_err(
    "{\"version\":\"1\",\"runtime\":\"kiri\",\"command\":\"kiri\",\"image\":\"limes:dev\",\"ui_dist\":\"/ui\",\"listen\":\"127.0.0.1:18991\"}",
    "linux", "number 1",
  )
  parse_err(
    "{\"version\":1,\"runtime\":\"nope\",\"command\":\"kiri\",\"image\":\"limes:dev\",\"ui_dist\":\"/ui\",\"listen\":\"127.0.0.1:18991\"}",
    "linux", "kiri, docker or podman",
  )
  parse_err(
    "{\"version\":1,\"runtime\":\"kiri\",\"image\":\"limes:dev\",\"ui_dist\":\"/ui\",\"listen\":\"127.0.0.1:18991\"}",
    "linux", "command",
  )
  parse_err(
    "{\"version\":1,\"runtime\":\"kiri\",\"command\":\"kiri\",\"image\":\" \",\"ui_dist\":\"/ui\",\"listen\":\"127.0.0.1:18991\"}",
    "linux", "image",
  )
  parse_err(
    "{\"version\":1,\"runtime\":\"kiri\",\"command\":\"kiri\",\"image\":\"limes:dev\",\"ui_dist\":\"build/ui\",\"listen\":\"127.0.0.1:18991\"}",
    "linux", "absolute path",
  )
  parse_err(
    "{\"version\":1,\"runtime\":\"kiri\",\"command\":\"kiri\",\"image\":\"limes:dev\",\"ui_dist\":\"/ui\",\"listen\":\"localhost:18991\"}",
    "linux", "socket address",
  )
  // A well-formed file with an extra unknown field is accepted (forward compatibility).
  let extra = "{\"version\":1,\"runtime\":\"kiri\",\"command\":\"kiri\",\"image\":\"limes:dev\",\"ui_dist\":\"/ui\",\"listen\":\"127.0.0.1:18991\",\"future\":true}"
  @debug.assert_eq(
    parse_ok(extra, "linux").runtime,
    @launcher.RuntimeProfile::Kiri,
  )
}

///|
#cfg(not(platform="windows"))
async test "config: save and load round trip with 0600 and missing-file guidance" {
  let root = @fs.tmpdir(prefix="limes-cli-config-")
  let path = @launcher.join_path(root, "config.json")
  match load_config_file(path, "linux") {
    Ok(_) => fail("loading a missing config must fail")
    Err(error) => {
      check(error.contains("no config.json at"), error)
      check(error.contains("limes-console setup"), error)
    }
  }
  let config = sample_config(@launcher.RuntimeProfile::Kiri, "/srv/ui")
  match save_config_file(path, config) {
    Ok(_) => ()
    Err(error) => fail("save failed: \{error}")
  }
  @debug.assert_eq(file_mode(path), "600")
  @debug.assert_eq(read_ok(path, "linux"), config)
  // No temp file is left behind.
  let siblings = @fs.readdir(root, sort=true)
  @debug.assert_eq(siblings.length(), 1)
  @debug.assert_eq(siblings[0], "config.json")
  // A corrupt file is reported with the path and the problem.
  @fs.write_text(path, "{\"version\":1")
  match load_config_file(path, "linux") {
    Ok(_) => fail("a corrupt config must fail")
    Err(error) => {
      check(error.contains(path), error)
      check(error.contains("not valid JSON"), error)
    }
  }
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async fn read_ok(path : String, platform : String) -> ConsoleConfig {
  match load_config_file(path, platform) {
    Ok(config) => config
    Err(error) => {
      fail("load failed: \{error}")
      sample_config(@launcher.RuntimeProfile::Podman, "/ui")
    }
  }
}

///|
#cfg(not(platform="windows"))
async test "config: ensure_config_dir creates 0700 and rejects a non-directory" {
  let root = @fs.tmpdir(prefix="limes-cli-dir-")
  let dir = @launcher.join_path(root, "limes")
  match ensure_config_dir(dir) {
    Ok(_) => ()
    Err(error) => fail("ensure_config_dir failed: \{error}")
  }
  @debug.assert_eq(file_mode(dir), "700")
  // Calling it again on the existing directory is fine.
  @debug.assert_eq(ensure_config_dir(dir) is Ok(_), true)
  // A regular file at the config dir path is a clear error.
  let file = @launcher.join_path(root, "not-a-dir")
  @fs.write_text(file, "x")
  match ensure_config_dir(file) {
    Ok(_) => fail("a file as config dir must be rejected")
    Err(error) => {
      check(error.contains("not a directory"), error)
      check(error.contains("not-a-dir"), error)
    }
  }
  @fs.remove(root, recursive=true, allow_missing=true)
}
