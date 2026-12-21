///|
/// Command-line parsing and help for `limes-console`.
///
/// No arguments (or `serve`) keeps the environment-driven console exactly as before;
/// `setup`, `start` and `down` are the Linux host entry that bootstraps the console
/// container. Parsing is pure so the command surface is tested without a process or a
/// filesystem.

///|
pub let cli_version : String = "0.1.0"

///|
pub let default_image : String = "limes:dev"

///|
pub let default_console_image : String = "limes-console:dev"

///|
pub let default_listen : String = "127.0.0.1:18991"

///|
pub let config_dir_var : String = "LIMES_CONSOLE_CONFIG_DIR"

///|
pub let console_socket_var : String = "LIMES_CONSOLE_SOCKET"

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
  Down
}

///|
#derive(Eq, Debug)
pub(all) struct SetupOptions {
  mut runtime : @launcher.RuntimeProfile?
  mut image : String
  mut console_image : String
  mut socket : String?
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
    console_image: default_console_image,
    socket: None,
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
  mut detach : Bool
}

///|
pub fn StartOptions::default() -> StartOptions {
  { config_dir: None, no_open: false, detach: false, }
}

///|
#derive(Eq, Debug)
pub(all) struct DownOptions {
  mut config_dir : String?
}

///|
pub fn DownOptions::default() -> DownOptions {
  { config_dir: None, }
}

///|
#derive(Eq, Debug)
pub(all) enum CliAction {
  Serve
  Setup(SetupOptions)
  Start(StartOptions)
  Down(DownOptions)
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
    "--runtime", "--image", "--console-image", "--socket", "--ui-dist", "--listen",
    "--key-file", "--config-dir",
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
        "--console-image" => options.console_image = raw
        "--socket" => options.socket = Some(raw)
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
      "--detach" =>
        match inline_value {
          Some(_) =>
            return UsageError(
              HelpTopic::Start,
              "option --detach does not take a value",
            )
          None => options.detach = true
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
fn parse_down(args : Array[String]) -> CliAction {
  let options = DownOptions::default()
  let mut index = 2
  while index < args.length() {
    let arg = args[index]
    if arg == "--help" || arg == "-h" {
      return Help(HelpTopic::Down)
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
                HelpTopic::Down,
                "option --config-dir needs a value",
              )
            }
            index += 1
            trim_owned(args[index])
          }
        }
        if raw.length() == 0 {
          return UsageError(
            HelpTopic::Down,
            "option --config-dir needs a non-empty value",
          )
        }
        options.config_dir = Some(raw)
      }
      _ =>
        if flag.has_prefix("-") {
          return UsageError(
            HelpTopic::Down,
            "unknown option \{@core.debug_quote(flag)}",
          )
        } else {
          return UsageError(
            HelpTopic::Down,
            "unexpected argument \{@core.debug_quote(arg)}",
          )
        }
    }
    index += 1
  }
  Down(options)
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
      "down" => Help(HelpTopic::Down)
      other =>
        UsageError(
          HelpTopic::General,
          "unknown help topic \{@core.debug_quote(other)} (try serve, setup, start or down)",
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
    "down" => parse_down(args)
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
      "limes-console \{cli_version}: serve needs LIMES_CONSOLE_TOKEN; setup/start/down bootstrap the console container\n\nusage: limes-console [COMMAND] [OPTIONS]\n\nWith no command (or `serve`), run the console from LIMES_* environment variables (the in-container and K8s mode; this is the console image entrypoint). `setup`, `start` and `down` are the Linux host entry that configures and runs the `limes-console` container.\n\ncommands:\n  (none), serve      run from the environment (default); requires LIMES_CONSOLE_TOKEN\n  setup              detect a runtime and socket, check/pull the session and console images, write config.json and provider.key\n  start              start the limes-console container, wait for /api/health, print URL/token, open the browser and block (or --detach)\n  down               stop and remove the owned limes-console container (session containers and state stay)\n  version            print the version (also --version)\n  help [COMMAND]     this help (also --help, -h; COMMAND is serve, setup, start or down)\n\nserve environment:\n  LIMES_CONSOLE_TOKEN       required bearer token for `serve` (no token, no process; never printed or saved)\n  LIMES_CONSOLE_TOKEN_USER  operator label used in owner/audit fields (default operator)\n  LIMES_CONSOLE_LISTEN      listen address (default 127.0.0.1:18991)\n  LIMES_UI_DIST             built UI directory (default build/ui)\n  LIMES_HOME                console home (default ~/.limes)\n  LIMES_LAUNCHER            none|socket|k8s (default none); legacy local|kiri|docker|podman aliases remain for compatibility\n  LIMES_LAUNCHER_PROFILE    kiri|docker|podman runtime profile for the socket launcher\n  LIMES_LAUNCHER_SOCKET     Docker Engine API socket inside the console (default /var/run/docker.sock)\n  LIMES_LAUNCHER_HOST_HOME  host-visible path of the state root mounted at /state\n  LIMES_GIT_TOKEN           Git token for repository sources (console-side only; prefer LIMES_GIT_TOKEN_FILE)\n  LIMES_GIT_TOKEN_FILE      file holding the Git token (read by the launcher, never logged)\n  LIMES_GIT_USERNAME        HTTPS username paired with the Git token (default x-access-token)\n  LIMES_LAUNCHER_MCP_INTERNAL_URL  console self URL for the control MCP server (e.g. http://limes-console:18991)\n  LIMES_TOOLHOST_URL        base URL of the operator toolhost for active DB tools (empty = not served)\n  LIMES_TOOL_AUTO_GLOBAL    1|true|yes|on: auto-activate empty-permission tools as shared (default session)\n  LIMES_TOOL_PROPOSALS      0|false|no|off disables the model-facing tool.propose server (default on)\n\nconfiguration (setup/start/down):\n  config dir         --config-dir DIR or LIMES_CONSOLE_CONFIG_DIR; default $HOME/.config/limes\n                     (Windows %APPDATA%/limes, fallback %USERPROFILE%/.config/limes)\n  home               LIMES_HOME, default ~/.limes; it must not contain the config dir or provider.key\n  git.token          optional Git token file in the config dir (mounted at /config/git.token for repository\n                     sources); start does not forward LIMES_GIT_TOKEN[_FILE] or LIMES_GIT_USERNAME\n  images             session image --image (default limes:dev) and console image --console-image (default limes-console:dev)\n  socket             --socket PATH or LIMES_CONSOLE_SOCKET; else docker /var/run/docker.sock, podman\n                     $XDG_RUNTIME_DIR/podman/podman.sock (root: /run/podman/podman.sock); kiri needs it explicitly\n  UI                 --ui-dist DIR, LIMES_UI_DIST, or build/ui, <exe>/ui, <exe>/../share/limes/ui, <exe>/../ui;\n                     when no host UI is found, setup records /ui (the console image's UI)\n\nRun `limes-console help setup`, `limes-console help start` or `limes-console help down` for command options."
    HelpTopic::Serve =>
      "usage: limes-console serve\n\nRun the console from LIMES_* environment variables. This is the default when no command is given, and the behavior is unchanged from the env-driven console. LIMES_CONSOLE_TOKEN is required (no token, no process).\n\nThis is the entrypoint of the console container (`limes-console:dev`). On a Linux host use `setup` and `start` to bootstrap that container; the deprecated host-native path is the legacy `LIMES_LAUNCHER=local|kiri|docker|podman` alias.\n\nrepository sources (Git): read LIMES_GIT_TOKEN, LIMES_GIT_TOKEN_FILE (or config-dir git.token beside provider.key) and LIMES_GIT_USERNAME (default x-access-token); the token is console-side only."
    HelpTopic::Setup =>
      "usage: limes-console setup [OPTIONS]\n\nDetect or select a local container runtime, resolve the runtime socket, check/pull the session image and the console image, discover the built UI, pick the provider key and write config.json + provider.key (never the key itself into config.json). The console runs in the `limes-console` container, so this host does not serve it.\n\noptions:\n  --runtime kiri|docker|podman  explicit runtime; never falls back (default: auto-detect kiri, docker, podman; kiri needs a socket)\n  --image IMG                   session container image (default limes:dev)\n  --console-image IMG           console container image (default limes-console:dev)\n  --socket PATH                 Docker-compatible runtime socket (default: docker /var/run/docker.sock; podman\n                                $XDG_RUNTIME_DIR/podman/podman.sock or /run/podman/podman.sock; kiri: required)\n  --ui-dist DIR                 built UI directory recorded in config.json (optional; defaults to the image's /ui)\n  --listen ADDR                 host listen address for the published console port (default 127.0.0.1:18991)\n  --key-file FILE               read the provider key from FILE (never printed)\n  --config-dir DIR              config directory (default LIMES_CONSOLE_CONFIG_DIR or ~/.config/limes)\n  --no-pull                     do not pull missing images; fail and suggest `just image` / `just console-image`\n  --force                       replace an existing provider.key\n  --help, -h                    show this help\n\nenvironment:\n  LIMES_API_KEY                 provider key fallback (used when no provider.key exists)\n  LIMES_HOME                    console state home, mounted at /state (default ~/.limes)\n  LIMES_UI_DIST                 UI directory fallback\n  LIMES_CONSOLE_CONFIG_DIR      config directory override\n  LIMES_CONSOLE_SOCKET          runtime socket fallback (required for Kiri on Linux)"
    HelpTopic::Start =>
      "usage: limes-console start [OPTIONS]\n\nBootstrap the console container: read config.json, verify the config directory and provider.key are outside the console state home, require the provider key, preflight the configured runtime, both images and the runtime socket (no fallback, no pull), create or reuse the limes-console-net network, replace an owned limes-console container (never a foreign one), run it with the state/config/socket mounts, wait for /api/health (up to 30s), print URL and token once, open the browser and block until the container exits or SIGINT/SIGTERM (which stops and removes the container it started). With --detach it returns after printing and the container keeps running.\n\noptions:\n  --config-dir DIR  config directory (default LIMES_CONSOLE_CONFIG_DIR or ~/.config/limes)\n  --no-open         do not open the browser (also LIMES_NO_BROWSER=1)\n  --detach          return after printing URL/token; the container keeps running (`limes-console down` removes it)\n  --help, -h        show this help\n\nenvironment:\n  LIMES_HOME                  console state home, mounted at /state; the key and config dir must stay outside it\n  LIMES_NO_BROWSER            set to 1/true/yes/on to skip opening the browser\n  LIMES_CONSOLE_SOCKET        runtime socket when config.json has none (Kiri needs it)\n  LIMES_LAUNCHER_USER         user sessions run as (default: 1000:1000 as root, else the host uid:gid)\n  LIMES_LAUNCHER_SELINUX      auto|on|off; resolved on the host and passed to the console for :z mounts\n  LIMES_LAUNCHER_API_BASE     optional provider base passed to launched sessions\n  LIMES_LAUNCHER_API_STYLE    optional provider wire style (openai|anthropic|auto)\n  LIMES_CONSOLE_TOKEN_USER    operator label forwarded to the console (default operator)\n  LIMES_MAX_SESSIONS_PER_OWNER / LIMES_MAX_SPEND_USD_PER_OWNER  quotas forwarded to the console\n  LIMES_RETENTION_DAYS        retention window forwarded to the console\n  LIMES_MAX_UPLOAD_BYTES      per-file upload/preview limit forwarded to the console (default 33554432)\n  LIMES_MAX_SESSION_SOURCE_BYTES  per-session attached-source total forwarded (default 134217728)\n  LIMES_MAX_SOURCES           attached-source count limit forwarded (default 200)\n  LIMES_MAX_ARTIFACT_BYTES    per-artifact snapshot limit forwarded (default 33554432)\n  LIMES_MAX_ARTIFACTS         artifact count limit forwarded (default 200)\n  LIMES_UPLOAD_TTL_SECONDS    staging-upload time-to-live forwarded (default 3600)\n  LIMES_MAX_PREVIEW_BYTES     inline text/image preview cap forwarded (default 2097152)\n  LIMES_MAX_TREE_ENTRIES / LIMES_MAX_TREE_DEPTH  workspace tree bounds forwarded (2000 / 8)\n  LIMES_MCP_CONFIG_FILE       absolute host path of the MCP registry file, mounted at /mcp/registry.json\n  LIMES_MCP_SECRETS_DIR       host path of the MCP secrets directory, mounted at /mcp/secrets\n  LIMES_TOOLHOST_URL          toolhost base URL forwarded to the console (active DB tools; empty = not served)\n  LIMES_TOOL_AUTO_GLOBAL      1|true|yes|on allows shared auto-activation of pure-compute tools (default off)\n  LIMES_TOOL_PROPOSALS        0|false|no|off disables tool.propose (default on)\n  git.token                   optional Git token file in the config dir (mounted at /config/git.token) for\n                              repository sources; start does not forward LIMES_GIT_TOKEN[_FILE]/LIMES_GIT_USERNAME\n\nThe console container mounts the state home at /state (rw), the config dir at /config (ro) and the runtime socket at /run/runtime.sock (ro); it joins limes-console-net as limes-console and publishes 127.0.0.1:<listen port>:18991.\n"
    HelpTopic::Down =>
      "usage: limes-console down [OPTIONS]\n\nStop and remove the owned limes-console container (labels app.kubernetes.io/name=limes, limes/console-role=console and limes/console-managed-by=limes-console). A same-named container without those labels is refused and not touched; when no such container exists, down succeeds. Session containers and state files are left untouched.\n\noptions:\n  --config-dir DIR  config directory holding config.json (default LIMES_CONSOLE_CONFIG_DIR or ~/.config/limes)\n  --help, -h        show this help\n"
  }
}
