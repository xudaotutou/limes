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
fn check(cond : Bool, message : String) -> Unit {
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
      @debug.assert_eq(options.listen, "127.0.0.1:18991")
      @debug.assert_eq(options.ui_dist, None)
      @debug.assert_eq(options.key_file, None)
      @debug.assert_eq(options.config_dir, None)
      @debug.assert_eq(options.no_pull, false)
      @debug.assert_eq(options.force, false)
    }
    _ => fail("setup must parse")
  }
  match
    parse_cli([
      "limes-console", "setup", "--runtime", "docker", "--image", "limes:custom",
      "--ui-dist", "/srv/ui", "--listen", "[::1]:0", "--key-file", "/tmp/key", "--config-dir",
      "/tmp/config", "--no-pull", "--force",
    ]) {
    CliAction::Setup(options) => {
      @debug.assert_eq(options.runtime, Some(@launcher.RuntimeProfile::Docker))
      @debug.assert_eq(options.image, "limes:custom")
      @debug.assert_eq(options.ui_dist, Some("/srv/ui"))
      @debug.assert_eq(options.listen, "[::1]:0")
      @debug.assert_eq(options.key_file, Some("/tmp/key"))
      @debug.assert_eq(options.config_dir, Some("/tmp/config"))
      @debug.assert_eq(options.no_pull, true)
      @debug.assert_eq(options.force, true)
    }
    _ => fail("setup flags must parse")
  }
  match
    parse_cli([
      "limes-console", "setup", "--runtime=kiri", "--listen=127.0.0.1:18992", "--key-file=/k",
      "--config-dir=/c", "--ui-dist=/u",
    ]) {
    CliAction::Setup(options) => {
      @debug.assert_eq(options.runtime, Some(@launcher.RuntimeProfile::Kiri))
      @debug.assert_eq(options.listen, "127.0.0.1:18992")
      @debug.assert_eq(options.key_file, Some("/k"))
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
    ["limes-console", "setup", "--listen", "localhost:18991"],
    ["limes-console", "setup", "--listen", "127.0.0.1"],
    ["limes-console", "setup", "--no-pull=1"],
    ["limes-console", "setup", "--force", "yes"],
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
    }
    _ => fail("start must parse")
  }
  match
    parse_cli([
      "limes-console", "start", "--config-dir=/tmp/config", "--no-open",
    ]) {
    CliAction::Start(options) => {
      @debug.assert_eq(options.config_dir, Some("/tmp/config"))
      @debug.assert_eq(options.no_open, true)
    }
    _ => fail("start flags must parse")
  }
  let bad : Array[Array[String]] = [
    ["limes-console", "start", "--no-open=1"],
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
      "LIMES_CONSOLE_TOKEN", "LIMES_CONSOLE_LISTEN", "LIMES_UI_DIST", "LIMES_HOME",
    ] {
    check(help.contains(name), "general help names \{name}")
  }
  for command in ["serve", "setup", "start", "version", "help"] {
    check(help.contains(command), "general help lists \{command}")
  }
  check(help.contains("--config-dir"), "general help documents --config-dir")
}

///|
test "cli: per-command help documents the flags" {
  let setup_help = usage_text(HelpTopic::Setup)
  for
    flag in [
      "--runtime", "--image", "--ui-dist", "--listen", "--key-file", "--config-dir",
      "--no-pull", "--force",
    ] {
    check(setup_help.contains(flag), "setup help names \{flag}")
  }
  let start_help = usage_text(HelpTopic::Start)
  for flag in ["--config-dir", "--no-open"] {
    check(start_help.contains(flag), "start help names \{flag}")
  }
  check(
    start_help.contains("LIMES_NO_BROWSER"),
    "start help names LIMES_NO_BROWSER",
  )
  check(
    usage_text(HelpTopic::Serve).contains("LIMES_CONSOLE_TOKEN"),
    "serve help names LIMES_CONSOLE_TOKEN",
  )
}
