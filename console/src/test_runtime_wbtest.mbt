///|
/// Fake container runtimes for the setup/start tests: shell scripts driven by marker files
/// under <root>/state-<name>/. They use only shell builtins, record their argv, and never
/// touch the network. Unix only; the tests are gated accordingly.

///|
/// Values only reached after fail() has already aborted the test; they satisfy the type
/// checker in Err arms.
fn empty_setup_summary() -> SetupSummary {
  SetupSummary::{
    runtime: @launcher.RuntimeProfile::Podman,
    version: "",
    image: "",
    command: "",
    ui_dist: "",
    home: "",
    config_dir: "",
    config_path: "",
    key_path: "",
    key_source: KeySource::Existing,
    force: false,
    pulled: false,
  }
}

///|
fn empty_start_prepared() -> StartPrepared {
  StartPrepared::{
    config: ConsoleConfig::{
      runtime: @launcher.RuntimeProfile::Podman,
      command: "",
      image: "",
      ui_dist: "",
      listen: "",
    },
    home: "",
    config_dir: "",
    key_path: "",
    token: "",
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
  "      if [ -f \"$state/has-image\" ]; then echo 'image present'; exit 0; fi\n" +
  "      echo 'image not found' >&2\n" +
  "      exit 1\n" +
  "    fi\n" +
  "    exit 1 ;;\n" +
  "  pull)\n" +
  "    if [ -f \"$state/pull-fails\" ]; then echo 'pull refused' >&2; exit 1; fi\n" +
  "    if [ -f \"$state/pull-noop\" ]; then echo 'pulled, but the image is still absent'; exit 0; fi\n" +
  "    : > \"$state/has-image\"\n" +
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
fn runtime_env(
  root : String,
  extra : Array[(String, String)],
) -> Map[String, String] {
  let pairs : Array[(String, String)] = [
    ("HOME", @launcher.join_path(root, "home")),
    ("LIMES_HOME", @launcher.join_path(root, "home")),
    ("PATH", @launcher.join_path(root, "bin")),
    ("LIMES_API_KEY", "sk-cli-test-secret-7c31"),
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
async fn read_text_or_empty(path : String) -> String {
  @fs.read_text(path) catch {
    _ => ""
  }
}
