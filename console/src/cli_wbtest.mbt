///|
/// CLI parsing and help text tests: pure, no process or filesystem.

///|
fn env_map(pairs : Array[(String, String)]) -> Map[String, String] {
  let map : Map[String, String] = Map([])
  for pair in pairs {
    map.set(pair.0, pair.1)
  }
  map
}

///|
fn env_get(env : Map[String, String]) -> (String) -> String? {
  fn(name : String) -> String? { env.get(name) }
}

///|
fn check(cond : Bool, message : String) -> Unit raise {
  if !cond {
    fail(message)
  }
}

///|
test "cli: no args and serve are the env-driven mode" {
  @debug.assert_eq(parse_cli(["limes-console"]) is CliAction::Serve, true)
  @debug.assert_eq(
    parse_cli(["limes-console", "serve"]) is CliAction::Serve,
    true,
  )
  @debug.assert_eq(
    parse_cli(["limes-console", "serve", "--help"])
    is CliAction::Help(HelpTopic::Serve),
    true,
  )
  match parse_cli(["limes-console", "serve", "--bogus"]) {
    CliAction::UsageError(topic, message) => {
      @debug.assert_eq(topic, HelpTopic::Serve)
      check(message.contains("takes no arguments"), message)
    }
    _ => fail("serve with an argument must be a usage error")
  }
}

///|
test "cli: help, version and the help subcommand" {
  @debug.assert_eq(
    parse_cli(["limes-console", "--help"])
    is CliAction::Help(HelpTopic::General),
    true,
  )
  @debug.assert_eq(
    parse_cli(["limes-console", "-h"]) is CliAction::Help(HelpTopic::General),
    true,
  )
  @debug.assert_eq(
    parse_cli(["limes-console", "help"]) is CliAction::Help(HelpTopic::General),
    true,
  )
  @debug.assert_eq(
    parse_cli(["limes-console", "help", "setup"])
    is CliAction::Help(HelpTopic::Setup),
    true,
  )
  @debug.assert_eq(
    parse_cli(["limes-console", "help", "start"])
    is CliAction::Help(HelpTopic::Start),
    true,
  )
  @debug.assert_eq(
    parse_cli(["limes-console", "help", "serve"])
    is CliAction::Help(HelpTopic::Serve),
    true,
  )
  @debug.assert_eq(
    parse_cli(["limes-console", "version"]) is CliAction::Version,
    true,
  )
  @debug.assert_eq(
    parse_cli(["limes-console", "--version"]) is CliAction::Version,
    true,
  )
  @debug.assert_eq(version_text(), "limes-console 0.1.0")
  match parse_cli(["limes-console", "help", "nope"]) {
    CliAction::UsageError(topic, message) => {
      @debug.assert_eq(topic, HelpTopic::General)
      check(message.contains("unknown help topic"), message)
    }
    _ => fail("help with an unknown topic must be a usage error")
  }
  match parse_cli(["limes-console", "help", "setup", "extra"]) {
    CliAction::UsageError(_, message) =>
      check(message.contains("at most one"), message)
    _ => fail("help with too many arguments must be a usage error")
  }
}

///|
test "cli: unknown command is a usage error" {
  match parse_cli(["limes-console", "frobnicate"]) {
    CliAction::UsageError(topic, message) => {
      @debug.assert_eq(topic, HelpTopic::General)
      check(message.contains("unknown command"), message)
      check(message.contains("frobnicate"), message)
    }
    _ => fail("unknown command must be a usage error")
  }
}

///|
test "cli: setup defaults and every flag" {
  match parse_cli(["limes-console", "setup"]) {
    CliAction::Setup(options) => {
      @debug.assert_eq(options.runtime, None)
      @debug.assert_eq(options.image, "limes:dev")
      @debug.assert_eq(options.console_image, "limes-console:dev")
      @debug.assert_eq(options.socket, None)
      @debug.assert_eq(options.listen, "127.0.0.1:18991")
      @debug.assert_eq(options.ui_dist, None)
      @debug.assert_eq(options.config_dir, None)
      @debug.assert_eq(options.no_pull, false)
    }
    _ => fail("setup must parse")
  }
  match
    parse_cli([
      "limes-console", "setup", "--runtime", "docker", "--image", "limes:custom",
      "--console-image", "limes-console:custom", "--socket", "/tmp/rt.sock", "--ui-dist",
      "/srv/ui", "--listen", "[::1]:0", "--config-dir", "/tmp/config", "--no-pull",
    ]) {
    CliAction::Setup(options) => {
      @debug.assert_eq(options.runtime, Some(@launcher.RuntimeProfile::Docker))
      @debug.assert_eq(options.image, "limes:custom")
      @debug.assert_eq(options.console_image, "limes-console:custom")
      @debug.assert_eq(options.socket, Some("/tmp/rt.sock"))
      @debug.assert_eq(options.ui_dist, Some("/srv/ui"))
      @debug.assert_eq(options.listen, "[::1]:0")
      @debug.assert_eq(options.config_dir, Some("/tmp/config"))
      @debug.assert_eq(options.no_pull, true)
    }
    _ => fail("setup flags must parse")
  }
  match
    parse_cli([
      "limes-console", "setup", "--runtime=kiri", "--listen=127.0.0.1:18992", "--config-dir=/c",
      "--ui-dist=/u", "--console-image=limes-console:x", "--socket=/s.sock",
    ]) {
    CliAction::Setup(options) => {
      @debug.assert_eq(options.runtime, Some(@launcher.RuntimeProfile::Kiri))
      @debug.assert_eq(options.console_image, "limes-console:x")
      @debug.assert_eq(options.socket, Some("/s.sock"))
      @debug.assert_eq(options.listen, "127.0.0.1:18992")
      @debug.assert_eq(options.config_dir, Some("/c"))
      @debug.assert_eq(options.ui_dist, Some("/u"))
    }
    _ => fail("inline setup flags must parse")
  }
  for profile in ["kiri", "docker", "podman"] {
    match parse_cli(["limes-console", "setup", "--runtime", profile]) {
      CliAction::Setup(options) =>
        @debug.assert_eq(options.runtime is Some(_), true)
      _ => fail("runtime \{profile} must parse")
    }
  }
}

///|
test "cli: setup rejects bad options with a usage error" {
  let bad : Array[Array[String]] = [
    ["limes-console", "setup", "--runtime", "nope"],
    ["limes-console", "setup", "--runtime"],
    ["limes-console", "setup", "--runtime="],
    ["limes-console", "setup", "--image"],
    ["limes-console", "setup", "--image", "  "],
    ["limes-console", "setup", "--console-image"],
    ["limes-console", "setup", "--console-image", "  "],
    ["limes-console", "setup", "--socket"],
    ["limes-console", "setup", "--socket", "  "],
    ["limes-console", "setup", "--listen", "localhost:18991"],
    ["limes-console", "setup", "--listen", "127.0.0.1"],
    ["limes-console", "setup", "--no-pull=1"],
    ["limes-console", "setup", "--force", "yes"],
    ["limes-console", "setup", "--key-file", "/tmp/key"],
    ["limes-console", "setup", "--bogus"],
    ["limes-console", "setup", "extra"],
    ["limes-console", "setup", "--config-dir"],
  ]
  for args in bad {
    match parse_cli(args) {
      CliAction::UsageError(topic, message) => {
        @debug.assert_eq(topic, HelpTopic::Setup)
        check(message.length() > 0, "usage error has a message")
      }
      _ => fail("expected a setup usage error for \{args.join(" ")}")
    }
  }
}

///|
test "cli: start defaults and flags" {
  match parse_cli(["limes-console", "start"]) {
    CliAction::Start(options) => {
      @debug.assert_eq(options.config_dir, None)
      @debug.assert_eq(options.no_open, false)
      @debug.assert_eq(options.detach, false)
    }
    _ => fail("start must parse")
  }
  match
    parse_cli([
      "limes-console", "start", "--config-dir=/tmp/config", "--no-open", "--detach",
    ]) {
    CliAction::Start(options) => {
      @debug.assert_eq(options.config_dir, Some("/tmp/config"))
      @debug.assert_eq(options.no_open, true)
      @debug.assert_eq(options.detach, true)
    }
    _ => fail("start flags must parse")
  }
  let bad : Array[Array[String]] = [
    ["limes-console", "start", "--no-open=1"],
    ["limes-console", "start", "--detach=1"],
    ["limes-console", "start", "--config-dir"],
    ["limes-console", "start", "--config-dir="],
    ["limes-console", "start", "--force"],
    ["limes-console", "start", "extra"],
  ]
  for args in bad {
    match parse_cli(args) {
      CliAction::UsageError(topic, _) =>
        @debug.assert_eq(topic, HelpTopic::Start)
      _ => fail("expected a start usage error for \{args.join(" ")}")
    }
  }
}

///|
test "cli: down defaults, config-dir and bad options" {
  match parse_cli(["limes-console", "down"]) {
    CliAction::Down(options) => @debug.assert_eq(options.config_dir, None)
    _ => fail("down must parse")
  }
  match parse_cli(["limes-console", "down", "--config-dir=/tmp/config"]) {
    CliAction::Down(options) =>
      @debug.assert_eq(options.config_dir, Some("/tmp/config"))
    _ => fail("down --config-dir must parse")
  }
  match parse_cli(["limes-console", "down", "--help"]) {
    CliAction::Help(topic) => @debug.assert_eq(topic, HelpTopic::Down)
    _ => fail("down --help must show down help")
  }
  let bad : Array[Array[String]] = [
    ["limes-console", "down", "--config-dir"],
    ["limes-console", "down", "--config-dir="],
    ["limes-console", "down", "--detach"],
    ["limes-console", "down", "extra"],
  ]
  for args in bad {
    match parse_cli(args) {
      CliAction::UsageError(topic, _) =>
        @debug.assert_eq(topic, HelpTopic::Down)
      _ => fail("expected a down usage error for \{args.join(" ")}")
    }
  }
  match parse_cli(["limes-console", "help", "down"]) {
    CliAction::Help(topic) => @debug.assert_eq(topic, HelpTopic::Down)
    _ => fail("help down must show down help")
  }
}

///|
test "cli: general help names the serve environment and lists every command" {
  let help = usage_text(HelpTopic::General)
  let lines = help.split("\n").to_array()
  let first_line = if lines.length() > 0 { lines[0].to_owned() } else { "" }
  // The image self-check (scripts/kiri-deploy-console.ps1) greps the first help line for
  // LIMES_CONSOLE_TOKEN; keep it there as well as in the serve environment section.
  check(
    first_line.contains("LIMES_CONSOLE_TOKEN"),
    "first help line must name LIMES_CONSOLE_TOKEN: \{first_line}",
  )
  check(
    help.contains("serve environment:"),
    "help has a serve environment section",
  )
  for
    name in [
      "LIMES_CONSOLE_TOKEN", "LIMES_PERSON_LABEL", "LIMES_CONSOLE_LISTEN", "LIMES_UI_DIST",
      "LIMES_HOME", "LIMES_CONSOLE_SECRETS_DIR", "LIMES_TOOLHOST_IMAGE", "LIMES_TOOLHOST_URL",
      "LIMES_GIT_TOKEN", "LIMES_GIT_TOKEN_FILE", "LIMES_GIT_USERNAME",
    ] {
    check(help.contains(name), "general help names \{name}")
  }
  for command in ["serve", "setup", "start", "down", "version", "help"] {
    check(help.contains(command), "general help lists \{command}")
  }
  check(help.contains("--config-dir"), "general help documents --config-dir")
  check(
    help.contains("git.token"),
    "general help documents the config-dir git.token file",
  )
  check(
    help.contains("--console-image"),
    "general help documents --console-image",
  )
  check(help.contains("--socket"), "general help documents --socket")
  check(
    help.contains("LIMES_CONSOLE_SOCKET"),
    "general help names LIMES_CONSOLE_SOCKET",
  )
  check(
    help.contains("LIMES_LAUNCHER_SOCKET"),
    "general help names LIMES_LAUNCHER_SOCKET",
  )
}

///|
test "cli: per-command help documents the flags" {
  let setup_help = usage_text(HelpTopic::Setup)
  check(
    !setup_help.contains("--key-file") && !setup_help.contains("--force"),
    "setup help no longer documents provider-key flags",
  )
  for
    flag in [
      "--runtime", "--image", "--console-image", "--socket", "--ui-dist", "--listen",
      "--config-dir", "--no-pull",
    ] {
    check(setup_help.contains(flag), "setup help names \{flag}")
  }
  check(
    setup_help.contains("limes-console:dev"),
    "setup help names the default console image",
  )
  check(
    setup_help.contains("LIMES_CONSOLE_SOCKET"),
    "setup help names LIMES_CONSOLE_SOCKET",
  )
  let start_help = usage_text(HelpTopic::Start)
  for flag in ["--config-dir", "--no-open", "--detach"] {
    check(start_help.contains(flag), "start help names \{flag}")
  }
  for
    name in [
      "LIMES_PERSON_LABEL", "LIMES_CONSOLE_SECRETS_DIR", "LIMES_TOOLHOST_IMAGE",
      "LIMES_TOOLHOST_URL", "LIMES_LAUNCHER_USER", "LIMES_LAUNCHER_SELINUX", "limes-console-net",
      "/run/runtime.sock", "git.token", "limes-toolhost",
    ] {
    check(start_help.contains(name), "start help names \{name}")
  }
  check(
    !start_help.contains("LIMES_MCP_CONFIG_FILE") &&
    !start_help.contains("LIMES_MCP_SECRETS_DIR") &&
    !start_help.contains("require the provider key") &&
    !start_help.contains("--key-file"),
    "start help drops the removed operator MCP/key files",
  )
  let down_help = usage_text(HelpTopic::Down)
  check(down_help.contains("--config-dir"), "down help names --config-dir")
  check(
    down_help.contains("limes/console-managed-by=limes-console"),
    "down help names the ownership label",
  )
  check(
    start_help.contains("LIMES_NO_BROWSER"),
    "start help names LIMES_NO_BROWSER",
  )
  check(
    usage_text(HelpTopic::Serve).contains("LIMES_CONSOLE_TOKEN"),
    "serve help names LIMES_CONSOLE_TOKEN",
  )
  check(
    usage_text(HelpTopic::Serve).contains("LIMES_GIT_TOKEN"),
    "serve help names LIMES_GIT_TOKEN",
  )
}

///|
test "cli: bridge defaults, flags and bad options" {
  match parse_cli(["limes-console", "bridge"]) {
    CliAction::Bridge(options) => {
      @debug.assert_eq(options.listen, "127.0.0.1:0")
      @debug.assert_eq(options.allow_origins, None)
      @debug.assert_eq(options.picker, None)
      @debug.assert_eq(options.state_file, None)
    }
    _ => fail("bridge must parse")
  }
  match
    parse_cli([
      "limes-console", "bridge", "--listen=127.0.0.1:0", "--allow-origin", "http://127.0.0.1:18991, http://localhost:18991",
      "--allow-origin=http://127.0.0.1:18991/", "--picker", "zenity --file-selection --directory",
      "--state-file", "/tmp/home/host-bridge.json",
    ]) {
    CliAction::Bridge(options) => {
      @debug.assert_eq(options.listen, "127.0.0.1:0")
      @debug.assert_eq(
        options.allow_origins,
        Some(["http://127.0.0.1:18991", "http://localhost:18991"]),
      )
      @debug.assert_eq(
        options.picker,
        Some("zenity --file-selection --directory"),
      )
      @debug.assert_eq(options.state_file, Some("/tmp/home/host-bridge.json"))
    }
    _ => fail("bridge flags must parse")
  }
  match parse_cli(["limes-console", "bridge", "--help"]) {
    CliAction::Help(topic) => @debug.assert_eq(topic, HelpTopic::Bridge)
    _ => fail("bridge --help must show bridge help")
  }
  match parse_cli(["limes-console", "help", "bridge"]) {
    CliAction::Help(topic) => @debug.assert_eq(topic, HelpTopic::Bridge)
    _ => fail("help bridge must show bridge help")
  }
  let bad : Array[Array[String]] = [
    ["limes-console", "bridge", "--listen", "0.0.0.0:0"],
    ["limes-console", "bridge", "--listen", "localhost:0"],
    ["limes-console", "bridge", "--listen", "nope"],
    ["limes-console", "bridge", "--listen"],
    ["limes-console", "bridge", "--listen="],
    ["limes-console", "bridge", "--allow-origin"],
    ["limes-console", "bridge", "--allow-origin", "ws://host:1"],
    ["limes-console", "bridge", "--allow-origin", "http://host:1/path"],
    ["limes-console", "bridge", "--picker"],
    ["limes-console", "bridge", "--picker="],
    ["limes-console", "bridge", "--state-file"],
    ["limes-console", "bridge", "--state-file="],
    ["limes-console", "bridge", "--bogus"],
    ["limes-console", "bridge", "extra"],
  ]
  for args in bad {
    match parse_cli(args) {
      CliAction::UsageError(topic, _) =>
        @debug.assert_eq(topic, HelpTopic::Bridge)
      _ => fail("expected a bridge usage error for " + args.join(" "))
    }
  }
}

///|
test "cli: help and usage name the local host bridge and its environment" {
  let general = usage_text(HelpTopic::General)
  bridge_check_cli(general.contains("bridge"), "general help lists bridge")
  for
    name in [
      "LIMES_HOST_BRIDGE_PICKER", "LIMES_HOST_BRIDGE_MAX_FILES", "LIMES_HOST_BRIDGE_MAX_BYTES",
      "LIMES_HOST_BRIDGE_MAX_FILE_BYTES", "host-bridge.json",
    ] {
    bridge_check_cli(general.contains(name), "general help names " + name)
  }
  let bridge_help = usage_text(HelpTopic::Bridge)
  for
    flag in ["--listen", "--allow-origin", "--picker", "--state-file", "--help"] {
    bridge_check_cli(bridge_help.contains(flag), "bridge help names " + flag)
  }
  for
    name in [
      "LIMES_HOST_BRIDGE_TOKEN", "LIMES_HOST_BRIDGE_PICKER", "LIMES_HOST_BRIDGE_PURPOSE",
      "LIMES_HOST_BRIDGE_MAX_FILES", "LIMES_HOST_BRIDGE_MAX_BYTES", "LIMES_HOST_BRIDGE_MAX_FILE_BYTES",
      "127.0.0.1",
    ] {
    bridge_check_cli(bridge_help.contains(name), "bridge help names " + name)
  }
  bridge_check_cli(
    bridge_help.contains("never printed") &&
    bridge_help.contains("never a flag"),
    "bridge help says the token is never printed or in argv",
  )
  let start_help = usage_text(HelpTopic::Start)
  for name in ["host bridge", "LIMES_HOST_BRIDGE_PICKER", "host-bridge.json"] {
    bridge_check_cli(start_help.contains(name), "start help names " + name)
  }
  let down_help = usage_text(HelpTopic::Down)
  bridge_check_cli(
    down_help.contains("host-bridge.json") && down_help.contains("bridge"),
    "down help says it stops the bridge",
  )
}

///|
fn bridge_check_cli(cond : Bool, message : String) -> Unit raise {
  if !cond {
    fail(message)
  }
}
