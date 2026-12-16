///|
/// Command-line parsing and help for `limes-console`.
///
/// No arguments (or `serve`) keeps the environment-driven console exactly as before;
/// `setup` and `start` are the local-first path. Parsing is pure so the command surface
/// is tested without a process or a filesystem.

///|
pub let cli_version : String = "0.1.0"

///|
pub let default_image : String = "limes:dev"

///|
pub let default_listen : String = "127.0.0.1:18991"

///|
pub let config_dir_var : String = "LIMES_CONSOLE_CONFIG_DIR"

///|
pub let no_browser_var : String = "LIMES_NO_BROWSER"

///|
pub let runtime_order : Array[String] = ["kiri", "docker", "podman"]

///|
#derive(Eq, Debug)
pub(all) enum HelpTopic {
  General
  Serve
  Setup
  Start
}

///|
#derive(Eq, Debug)
pub(all) struct SetupOptions {
  mut runtime : @launcher.RuntimeProfile?
  mut image : String
  mut ui_dist : String?
  mut listen : String
  mut key_file : String?
  mut config_dir : String?
  mut no_pull : Bool
  mut force : Bool
}

///|
pub fn SetupOptions::default() -> SetupOptions {
  {
    runtime: None,
    image: default_image,
    ui_dist: None,
    listen: default_listen,
    key_file: None,
    config_dir: None,
    no_pull: false,
    force: false,
  }
}

///|
#derive(Eq, Debug)
pub(all) struct StartOptions {
  mut config_dir : String?
  mut no_open : Bool
}

///|
pub fn StartOptions::default() -> StartOptions {
  { config_dir: None, no_open: false, }
}

///|
#derive(Eq, Debug)
pub(all) enum CliAction {
  Serve
  Setup(SetupOptions)
  Start(StartOptions)
  Help(HelpTopic)
  Version
  UsageError(HelpTopic, String)
}

///|
fn trim_owned(text : String) -> String {
  text.trim().to_owned()
}

///|
fn runtime_flag(value : String) -> Result[@launcher.RuntimeProfile, String] {
  match @launcher.RuntimeProfile::from_name(value) {
    Some(profile) => Ok(profile)
    None =>
      Err(
        "--runtime must be kiri, docker or podman, got \{@core.debug_quote(value)}",
      )
  }
}

///|
fn parse_setup(args : Array[String]) -> CliAction {
  let options = SetupOptions::default()
  let value_flags = [
    "--runtime", "--image", "--ui-dist", "--listen", "--key-file", "--config-dir",
  ]
  let bool_flags = ["--no-pull", "--force"]
  let mut index = 2
  while index < args.length() {
    let arg = args[index]
    if arg == "--help" || arg == "-h" {
      return Help(HelpTopic::Setup)
    }
    let mut flag = arg
    let mut inline_value : String? = None
    if arg.has_prefix("--") {
      match arg.split_once("=") {
        Some((name, value)) => {
          flag = name.to_owned()
          inline_value = Some(value.to_owned())
        }
        None => ()
      }
    }
    let is_value_flag = value_flags.contains(flag)
    let is_bool_flag = bool_flags.contains(flag)
    if is_value_flag {
      let mut value : String? = None
      match inline_value {
        Some(inline) => value = Some(inline)
        None => {
          if index + 1 >= args.length() || args[index + 1].has_prefix("-") {
            return UsageError(HelpTopic::Setup, "option \{flag} needs a value")
          }
          index += 1
          value = Some(args[index])
        }
      }
      let raw = match value {
        Some(text) => trim_owned(text)
        None => ""
      }
      if raw.length() == 0 {
        return UsageError(
          HelpTopic::Setup,
          "option \{flag} needs a non-empty value",
        )
      }
      match flag {
        "--runtime" =>
          match runtime_flag(raw) {
            Ok(profile) => options.runtime = Some(profile)
            Err(error) => return UsageError(HelpTopic::Setup, error)
          }
        "--image" => options.image = raw
        "--ui-dist" => options.ui_dist = Some(raw)
        "--listen" =>
          match @core.ListenAddr::parse(raw) {
            Ok(parsed) => options.listen = parsed.to_string()
            Err(_) =>
              return UsageError(
                HelpTopic::Setup,
                "--listen is not a socket address: \{@core.debug_quote(raw)} (expected IP:port, e.g. 127.0.0.1:18991)",
              )
          }
        "--key-file" => options.key_file = Some(raw)
        "--config-dir" => options.config_dir = Some(raw)
        _ => ()
      }
    } else if is_bool_flag {
      match inline_value {
        Some(_) =>
          return UsageError(
            HelpTopic::Setup,
            "option \{flag} does not take a value",
          )
        None => ()
      }
      match flag {
        "--no-pull" => options.no_pull = true
        "--force" => options.force = true
        _ => ()
      }
    } else if flag.has_prefix("-") {
      return UsageError(
        HelpTopic::Setup,
        "unknown option \{@core.debug_quote(flag)}",
      )
    } else {
      return UsageError(
        HelpTopic::Setup,
        "unexpected argument \{@core.debug_quote(arg)}",
      )
    }
    index += 1
  }
  Setup(options)
}

///|
fn parse_start(args : Array[String]) -> CliAction {
  let options = StartOptions::default()
  let mut index = 2
  while index < args.length() {
    let arg = args[index]
    if arg == "--help" || arg == "-h" {
      return Help(HelpTopic::Start)
    }
    let mut flag = arg
    let mut inline_value : String? = None
    if arg.has_prefix("--") {
      match arg.split_once("=") {
        Some((name, value)) => {
          flag = name.to_owned()
          inline_value = Some(value.to_owned())
        }
        None => ()
      }
    }
    match flag {
      "--config-dir" => {
        let raw = match inline_value {
          Some(inline) => trim_owned(inline)
          None => {
            if index + 1 >= args.length() || args[index + 1].has_prefix("-") {
              return UsageError(
                HelpTopic::Start,
                "option --config-dir needs a value",
              )
            }
            index += 1
            trim_owned(args[index])
          }
        }
        if raw.length() == 0 {
          return UsageError(
            HelpTopic::Start,
            "option --config-dir needs a non-empty value",
          )
        }
        options.config_dir = Some(raw)
      }
      "--no-open" =>
        match inline_value {
          Some(_) =>
            return UsageError(
              HelpTopic::Start,
              "option --no-open does not take a value",
            )
          None => options.no_open = true
        }
      _ =>
        if flag.has_prefix("-") {
          return UsageError(
            HelpTopic::Start,
            "unknown option \{@core.debug_quote(flag)}",
          )
        } else {
          return UsageError(
            HelpTopic::Start,
            "unexpected argument \{@core.debug_quote(arg)}",
          )
        }
    }
    index += 1
  }
  Start(options)
}

///|
fn parse_serve(args : Array[String]) -> CliAction {
  if args.length() == 2 {
    return Serve
  }
  if args.length() == 3 && (args[2] == "--help" || args[2] == "-h") {
    return Help(HelpTopic::Serve)
  }
  UsageError(
    HelpTopic::Serve,
    "serve takes no arguments (the environment configures it; use setup/start for the local-first path)",
  )
}

///|
/// Parse `@@env.args()` (including the program at index 0) into a command.
fn parse_help(args : Array[String]) -> CliAction {
  if args.length() == 2 {
    return Help(HelpTopic::General)
  }
  if args.length() == 3 {
    return match args[2] {
      "serve" => Help(HelpTopic::Serve)
      "setup" => Help(HelpTopic::Setup)
      "start" => Help(HelpTopic::Start)
      other =>
        UsageError(
          HelpTopic::General,
          "unknown help topic \{@core.debug_quote(other)} (try serve, setup or start)",
        )
    }
  }
  UsageError(HelpTopic::General, "help takes at most one command name")
}

///|
pub fn parse_cli(args : Array[String]) -> CliAction {
  if args.length() <= 1 {
    return Serve
  }
  let command = args[1]
  match command {
    "--help" | "-h" => Help(HelpTopic::General)
    "help" => parse_help(args)
    "version" | "--version" => Version
    "serve" => parse_serve(args)
    "setup" => parse_setup(args)
    "start" => parse_start(args)
    other =>
      UsageError(
        HelpTopic::General,
        "unknown command \{@core.debug_quote(other)}",
      )
  }
}

///|
pub fn version_text() -> String {
  "limes-console \{cli_version}"
}

///|
pub fn usage_text(topic : HelpTopic) -> String {
  match topic {
    HelpTopic::General =>
      "limes-console \{cli_version}: serve needs LIMES_CONSOLE_TOKEN; setup/start configure a local console\n\nusage: limes-console [COMMAND] [OPTIONS]\n\nWith no command (or `serve`), run the console from LIMES_* environment variables (the container/K8s mode). `setup` and `start` are the local-first path.\n\ncommands:\n  (none), serve      run from the environment (default); requires LIMES_CONSOLE_TOKEN\n  setup              detect a runtime, check/pull the image, discover the UI, write config.json and provider.key\n  start              read config.json, preflight the runtime, print the token once and serve\n  version            print the version (also --version)\n  help [COMMAND]     this help (also --help, -h; COMMAND is serve, setup or start)\n\nserve environment:\n  LIMES_CONSOLE_TOKEN       required bearer token for `serve` (no token, no process; never printed or saved)\n  LIMES_CONSOLE_TOKEN_USER  operator label used in owner/audit fields (default operator)\n  LIMES_CONSOLE_LISTEN      listen address (default 127.0.0.1:18991)\n  LIMES_UI_DIST             built UI directory (default build/ui)\n  LIMES_HOME                console home (default ~/.limes)\n  LIMES_LAUNCHER            none|local|kiri|docker|k8s (default none; `start` sets it from config.json)\n\nconfiguration (setup/start):\n  config dir         --config-dir DIR or LIMES_CONSOLE_CONFIG_DIR; default $HOME/.config/limes\n                     (Windows %APPDATA%/limes, fallback %USERPROFILE%/.config/limes)\n  home               LIMES_HOME, default ~/.limes; it must not contain the config dir or provider.key\n  UI                 --ui-dist DIR, LIMES_UI_DIST, or build/ui, <exe>/ui, <exe>/../share/limes/ui, <exe>/../ui\n\nRun `limes-console help setup` or `limes-console help start` for command options."
    HelpTopic::Serve =>
      "usage: limes-console serve\n\nRun the console from LIMES_* environment variables. This is the default when no command is given, and the behavior is unchanged from the env-driven console. LIMES_CONSOLE_TOKEN is required (no token, no process).\n\nUse `setup` and `start` for the local-first path."
    HelpTopic::Setup =>
      "usage: limes-console setup [OPTIONS]\n\nDetect or select a local container runtime, check/pull the image, discover the built UI, pick the provider key and write config.json + provider.key (never the key itself into config.json).\n\noptions:\n  --runtime kiri|docker|podman  explicit runtime; never falls back (default: auto-detect kiri, docker, podman)\n  --image IMG                   container image (default limes:dev)\n  --ui-dist DIR                 built UI directory containing index.html\n  --listen ADDR                 listen address (default 127.0.0.1:18991)\n  --key-file FILE               read the provider key from FILE (never printed)\n  --config-dir DIR              config directory (default LIMES_CONSOLE_CONFIG_DIR or ~/.config/limes)\n  --no-pull                     do not pull a missing image; fail and suggest `just image`\n  --force                       replace an existing provider.key\n  --help, -h                    show this help\n\nenvironment:\n  LIMES_API_KEY                 provider key fallback (used when no provider.key exists)\n  LIMES_HOME                    console home (default ~/.limes)\n  LIMES_UI_DIST                 UI directory fallback\n  LIMES_CONSOLE_CONFIG_DIR      config directory override"
    HelpTopic::Start =>
      "usage: limes-console start [OPTIONS]\n\nRead config.json, verify the config directory and provider.key are outside the console home, require the provider key, preflight the configured runtime and image (no fallback, no pull), generate a one-time console token (never saved), print the URL and token once, then serve.\n\noptions:\n  --config-dir DIR  config directory (default LIMES_CONSOLE_CONFIG_DIR or ~/.config/limes)\n  --no-open         do not open the browser (also LIMES_NO_BROWSER=1)\n  --help, -h        show this help\n\nenvironment:\n  LIMES_HOME        console home (default ~/.limes); the key and config dir must stay outside it\n  LIMES_NO_BROWSER  set to 1/true/yes/on to skip opening the browser\n\n"
  }
}
