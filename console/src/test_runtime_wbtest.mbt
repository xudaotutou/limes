///|
/// Fake container runtimes for the setup/start tests: shell scripts driven by marker files
/// under <root>/state-<name>/. They use only shell builtins, record their argv, and never
/// touch the network. Unix only; the tests are gated accordingly.

///|
/// Values only reached after fail() has already aborted the test; they satisfy the type
/// checker in Err arms.
#cfg(not(platform="windows"))
fn empty_setup_summary() -> SetupSummary {
  SetupSummary::{
    runtime: @launcher.RuntimeProfile::Podman,
    version: "",
    image: "",
    console_image: "",
    toolhost_image: "",
    toolhost_present: false,
    socket: "",
    command: "",
    ui_dist: "",
    home: "",
    config_dir: "",
    config_path: "",
    pulled: false,
    console_pulled: false,
  }
}

///|
#cfg(not(platform="windows"))
fn empty_start_prepared() -> StartPrepared {
  let spec = ConsoleRunSpec::{
    command: "",
    name: "",
    image: "",
    network: "",
    network_alias: "",
    port: 0,
    user: "",
    group_add: [],
    userns_keep_id: false,
    selinux: false,
    home: "",
    config_dir: "",
    secrets_dir: None,
    socket: "",
    env: [],
  }
  StartPrepared::{
    config: ConsoleConfig::{
      runtime: @launcher.RuntimeProfile::Podman,
      command: "",
      image: "",
      console_image: "",
      ui_dist: "",
      listen: "",
      socket: None,
    },
    home: "",
    config_dir: "",
    secrets_dir: "",
    socket: "",
    identity: ConsoleIdentity::nonroot_default(),
    selinux: false,
    token: "",
    mcp_token: "",
    run_spec: spec,
    env: [],
  }
}

///|
#cfg(not(platform="windows"))
fn fake_kiri_version_output() -> String {
  // The real 'kiri version' output on alma9 (Kiri 0.3.3): a Docker-style Client/Server
  // report whose trailing 'Kiri:' block carries Kiri's own version.
  (
    #|    printf '%s\n' \
    #|      'Client:' \
    #|      ' Version:           29.9.2' \
    #|      ' API version:       1.47 (downgraded from 1.56)' \
    #|      ' Go version:        go1.26.10' \
    #|      ' Git commit:        a82e528' \
    #|      ' Built:             Tue Oct 20 18:44:02 2026' \
    #|      ' OS/Arch:           linux/amd64' \
    #|      ' Context:           default' \
    #|      '' \
    #|      'Server: Kiri' \
    #|      ' Engine:' \
    #|      '  Version:          27.5.1' \
    #|      '  API version:      1.47 (minimum version 1.24)' \
    #|      '  Go version:       n/a (Rust)' \
    #|      '  Git commit:       ' \
    #|      '  Built:            ' \
    #|      '  OS/Arch:          linux/amd64' \
    #|      '  Experimental:     ' \
    #|      ' Kiri:' \
    #|      '  Version:          0.3.3'
  ) +
  "\n"
}

///|
#cfg(not(platform="windows"))
fn fake_version_output(name : String) -> String {
  if name == "kiri" {
    fake_kiri_version_output()
  } else {
    // podman/docker stay single-line; setup must keep showing them as before.
    "    printf '%s\\n' '9.9.9'\n"
  }
}

///|
#cfg(not(platform="windows"))
fn fake_script(root : String, name : String) -> String {
  let state = @launcher.join_path(root, "state-" + name)
  let log = @launcher.join_path(root, name + ".log")
  "#!/bin/sh\n" +
  "log='" +
  log +
  "'\n" +
  "state='" +
  state +
  "'\n" +
  "echo \"$@\" >> \"$log\"\n" +
  "sanitize() { printf '%s' \"$1\" | tr ':/.' '___'; }\n" +
  "case \"$1\" in\n" +
  "  version)\n" +
  "    if [ -f \"$state/version-fails\" ]; then echo 'not installed' >&2; exit 1; fi\n" +
  fake_version_output(name) +
  "    exit 0 ;;\n" +
  "  info)\n" +
  "    if [ -f \"$state/not-ready\" ]; then echo 'engine is not running' >&2; exit 1; fi\n" +
  "    echo 'engine ready'\n" +
  "    exit 0 ;;\n" +
  "  engine)\n" +
  "    if [ \"$2\" = \"status\" ]; then\n" +
  "      if [ -f \"$state/not-ready\" ]; then echo 'engine is not running' >&2; exit 1; fi\n" +
  "      echo 'engine ready'\n" +
  "      exit 0\n" +
  "    fi\n" +
  "    exit 1 ;;\n" +
  "  image)\n" +
  "    if [ \"$2\" = \"inspect\" ]; then\n" +
  "      img=$(sanitize \"$3\")\n" +
  "      if [ -f \"$state/has-image\" ] || [ -f \"$state/has-image-$img\" ]; then echo 'image present'; exit 0; fi\n" +
  "      echo 'image not found' >&2\n" +
  "      exit 1\n" +
  "    fi\n" +
  "    exit 1 ;;\n" +
  "  pull)\n" +
  "    if [ -f \"$state/pull-fails\" ]; then echo 'pull refused' >&2; exit 1; fi\n" +
  "    if [ -f \"$state/pull-noop\" ]; then echo 'pulled, but the image is still absent'; exit 0; fi\n" +
  "    img=$(sanitize \"$2\")\n" +
  "    : > \"$state/has-image-$img\"\n" +
  "    echo \"pulled $2\"\n" +
  "    exit 0 ;;\n" +
  "  *) exit 1 ;;\n" +
  "esac\n"
}

///|
#cfg(not(platform="windows"))
async fn install_fake(root : String, name : String) -> Unit {
  let bin = @launcher.join_path(root, "bin")
  let state = @launcher.join_path(root, "state-" + name)
  @fs.mkdir(bin, recursive=true, allow_existing=true)
  @fs.mkdir(state, recursive=true, allow_existing=true)
  let command = @launcher.join_path(bin, name)
  @fs.write_text(command, fake_script(root, name))
  @fs.chmod(command, 0o755)
}

///|
#cfg(not(platform="windows"))
async fn fake_mark(root : String, name : String, marker : String) -> Unit {
  let state = @launcher.join_path(root, "state-" + name)
  @fs.mkdir(state, recursive=true, allow_existing=true)
  @fs.write_text(@launcher.join_path(state, marker), "")
}

///|
#cfg(not(platform="windows"))
async fn fake_mark_image(root : String, name : String, image : String) -> Unit {
  let state = @launcher.join_path(root, "state-" + name)
  @fs.mkdir(state, recursive=true, allow_existing=true)
  let safe = image
    .replace_all(old=":", new="_")
    .replace_all(old="/", new="_")
    .replace_all(old=".", new="_")
  @fs.write_text(@launcher.join_path(state, "has-image-" + safe), "")
}

///|
#cfg(not(platform="windows"))
async fn fake_command(root : String, name : String) -> String {
  let path = @launcher.join_path(root, "bin/" + name)
  @fs.realpath(path) catch {
    _ => path
  }
}

///|
#cfg(not(platform="windows"))
async fn fake_log(root : String, name : String) -> String {
  @fs.read_text(@launcher.join_path(root, name + ".log")) catch {
    _ => ""
  }
}

///|
#cfg(not(platform="windows"))
fn setup_options(
  root : String,
  runtime : @launcher.RuntimeProfile?,
) -> SetupOptions {
  let options = SetupOptions::default()
  options.runtime = runtime
  options.image = "limes:test"
  options.ui_dist = Some(@launcher.join_path(root, "ui"))
  options.config_dir = Some(@launcher.join_path(root, "config"))
  options
}

///|
#cfg(not(platform="windows"))
fn start_options(root : String) -> StartOptions {
  let options = StartOptions::default()
  options.config_dir = Some(@launcher.join_path(root, "config"))
  options.no_open = true
  options
}

///|
#cfg(not(platform="windows"))
fn console_socket_path(root : String) -> String {
  @launcher.join_path(root, "run/runtime.sock")
}

///|
#cfg(not(platform="windows"))
async fn resolved_console_socket(root : String) -> String {
  let real = @fs.realpath(root) catch { _ => root }
  @launcher.join_path(real, "run/runtime.sock")
}

///|
#cfg(not(platform="windows"))
async fn create_socket_placeholder(root : String) -> String {
  let path = console_socket_path(root)
  let dir = @launcher.join_path(root, "run")
  @fs.mkdir(dir, recursive=true, allow_existing=true)
  @fs.write_text(path, "")
  path
}

///|
#cfg(not(platform="windows"))
fn runtime_env(
  root : String,
  extra : Array[(String, String)],
) -> Map[String, String] {
  let pairs : Array[(String, String)] = [
    // HOME is the user's home (not the state home): Linux `start` refuses LIMES_HOME=$HOME
    // itself. The fixture keeps its state under <root>/home, a dedicated directory.
    ("HOME", @launcher.join_path(root, "user-home")),
    ("LIMES_HOME", @launcher.join_path(root, "home")),
    ("PATH", @launcher.join_path(root, "bin")),
    ("LIMES_API_KEY", "sk-cli-test-secret-7c31"),
    ("LIMES_CONSOLE_SOCKET", console_socket_path(root)),
  ]
  for pair in extra {
    pairs.push(pair)
  }
  env_map(pairs)
}

///|
#cfg(not(platform="windows"))
fn config_dir(root : String) -> String {
  @launcher.join_path(root, "config")
}

///|
#cfg(not(platform="windows"))
fn env_without(
  env : Map[String, String],
  names : Array[String],
) -> Map[String, String] {
  let result : Map[String, String] = Map([])
  for key, value in env {
    if !names.contains(key) {
      result.set(key, value)
    }
  }
  result
}

///|
/// Write config.json for `start`/`down` tests, returning the base environment. No
/// provider.key is written: `start` no longer requires or reads one. `socket` is what
/// config.json stores (None simulates an old v1 file).
#cfg(not(platform="windows"))
async fn write_start_fixture(
  root : String,
  runtime : @launcher.RuntimeProfile,
  socket : String?,
  listen~ : String = "127.0.0.1:18991",
) -> Map[String, String] {
  let env = runtime_env(root, [])
  let command = match
    find_command_path(
      runtime.as_str(),
      root,
      @launcher.join_path(root, "exe"),
      env_get(env),
      "linux",
    ) {
    Some(path) => path
    None => ""
  }
  let config = ConsoleConfig::{
    runtime,
    command,
    image: "limes:test",
    console_image: "limes-console:dev",
    ui_dist: "/ui",
    listen,
    socket,
  }
  match ensure_config_dir(config_dir(root)) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match save_config_file(config_file_path(config_dir(root), "linux"), config) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match ensure_secrets_dir(@launcher.join_path(config_dir(root), "secrets")) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  env
}

///|
/// A runner that fails the test if `prepare_start_with` unexpectedly shells out (tests
/// inject identity/socket_gid so only `stat` could reach it).
#cfg(not(platform="windows"))
async fn unexpected_runner(
  program : String,
  args : Array[String],
  _env : Map[String, String],
  _timeout : Int32?,
) -> Result[@launcher.CommandOutput, String] {
  let _ = @async.sleep(0)
  Err("unexpected runtime command: \{program} \{args.join(" ")}")
}

///|
#cfg(not(platform="windows"))
fn inspect_json_body(
  labels : Array[(String, String)],
  running : Bool,
  exit_code : Int32,
) -> String {
  let label_map : Map[String, @json.Json] = Map([])
  for pair in labels {
    label_map.set(pair.0, @json.Json::string(pair.1))
  }
  @json.Json::object({
    "Id": @json.Json::string("console-container-id"),
    "Config": @json.Json::object({ "Labels": @json.Json::object(label_map) }),
    "State": @json.Json::object({
      "Running": @json.Json::boolean(running),
      "ExitCode": @json.Json::number(
        exit_code.to_double(),
        repr=exit_code.to_string(),
      ),
    }),
  }).stringify()
}

///|
#cfg(not(platform="windows"))
fn owned_inspect_body(running : Bool, exit_code : Int32) -> String {
  inspect_json_body(console_container_labels(), running, exit_code)
}

///|
#cfg(not(platform="windows"))
async fn read_text_or_empty(path : String) -> String {
  @fs.read_text(path) catch {
    _ => ""
  }
}
