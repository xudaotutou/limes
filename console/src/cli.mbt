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
  Bridge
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
  mut config_dir : String?
  mut no_pull : Bool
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
    config_dir: None,
    no_pull: false,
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
pub(all) struct BridgeOptions {
  mut listen : String
  mut allow_origins : Array[String]?
  mut picker : String?
  mut state_file : String?
}

///|
pub fn BridgeOptions::default() -> BridgeOptions {
  {
    listen: "127.0.0.1:0",
    allow_origins: None,
    picker: None,
    state_file: None,
  }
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
  Bridge(BridgeOptions)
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
    "--config-dir",
  ]
  let bool_flags = ["--no-pull"]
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
/// Parse `bridge [--listen ADDR] [--allow-origin URL[,URL...]] [--picker CMD]
/// [--state-file FILE]`. The token comes only from LIMES_HOST_BRIDGE_TOKEN; it is
/// never a flag and never in argv.
fn parse_bridge(args : Array[String]) -> CliAction {
  let options = BridgeOptions::default()
  let mut index = 2
  while index < args.length() {
    let arg = args[index]
    if arg == "--help" || arg == "-h" {
      return Help(HelpTopic::Bridge)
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
    if flag == "--listen" ||
      flag == "--allow-origin" ||
      flag == "--picker" ||
      flag == "--state-file" {
      let value = match inline_value {
        Some(inline) => trim_owned(inline)
        None => {
          if index + 1 >= args.length() || args[index + 1].has_prefix("-") {
            return UsageError(HelpTopic::Bridge, "option \{flag} needs a value")
          }
          index += 1
          trim_owned(args[index])
        }
      }
      if value.length() == 0 {
        return UsageError(
          HelpTopic::Bridge,
          "option \{flag} needs a non-empty value",
        )
      }
      match flag {
        "--listen" =>
          match @core.ListenAddr::parse(value) {
            Ok(parsed) =>
              if parsed.host == "127.0.0.1" {
                options.listen = parsed.to_string()
              } else {
                return UsageError(
                  HelpTopic::Bridge,
                  "--listen must bind loopback 127.0.0.1 (for example 127.0.0.1:0); got \{@core.debug_quote(value)}",
                )
              }
            Err(_) =>
              return UsageError(
                HelpTopic::Bridge,
                "--listen is not a socket address: \{@core.debug_quote(value)} (expected 127.0.0.1:0)",
              )
          }
        "--allow-origin" =>
          match parse_origin_list(value) {
            Ok(list) =>
              match options.allow_origins {
                Some(existing) => {
                  for item in list {
                    if !existing.contains(item) {
                      existing.push(item)
                    }
                  }
                  options.allow_origins = Some(existing)
                }
                None => options.allow_origins = Some(list)
              }
            Err(error) => return UsageError(HelpTopic::Bridge, error)
          }
        "--picker" => options.picker = Some(value)
        "--state-file" => options.state_file = Some(value)
        _ => ()
      }
    } else if flag.has_prefix("-") {
      return UsageError(
        HelpTopic::Bridge,
        "unknown option \{@core.debug_quote(flag)}",
      )
    } else {
      return UsageError(
        HelpTopic::Bridge,
        "unexpected argument \{@core.debug_quote(arg)}",
      )
    }
    index += 1
  }
  Bridge(options)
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
      "bridge" => Help(HelpTopic::Bridge)
      other =>
        UsageError(
          HelpTopic::General,
          "unknown help topic \{@core.debug_quote(other)} (try serve, setup, start, down or bridge)",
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
    "bridge" => parse_bridge(args)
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
      "limes-console \{cli_version}: serve needs LIMES_CONSOLE_TOKEN; setup/start/down bootstrap the console container and bridge runs the local host bridge\n\nusage: limes-console [COMMAND] [OPTIONS]\n\nWith no command (or `serve`), run the console from LIMES_* environment variables (the in-container and K8s mode; this is the console image entrypoint). `setup`, `start`, `down` and `bridge` are the Linux host entry that configures and runs the `limes-console` container and its local-only host bridge. The console is single-person: LIMES_PERSON_LABEL (default person) labels the one authenticated principal, and providers, MCP servers, secrets, skills and the toolhost are configured in the console.\n\ncommands:\n  (none), serve      run from the environment (default); requires LIMES_CONSOLE_TOKEN\n  setup              detect a runtime and socket, check/pull the session and console images, create the config dir and 0700 secrets store, write config.json\n  start              start the limes-console container, wait for /api/health, print URL/token, open the browser and block (or --detach); also starts the local host bridge\n  down               stop the local host bridge, stop/remove the owned limes-console container and best-effort stop the owned limes-toolhost container (session containers and state stay)\n  bridge             run the local-only host bridge for folder snapshot and save-to-folder (normally started by `start`)\n  version            print the version (also --version)\n  help [COMMAND]     this help (also --help, -h; COMMAND is serve, setup, start, down or bridge)\n\nserve environment:\n  LIMES_CONSOLE_TOKEN       required bearer token for `serve` (no token, no process; never printed or saved)\n  LIMES_PERSON_LABEL        person label used in owner/audit/ledger fields (default person)\n  LIMES_CONSOLE_LISTEN      listen address (default 127.0.0.1:18991)\n  LIMES_UI_DIST             built UI directory (default build/ui)\n  LIMES_HOME                console home (default ~/.limes)\n  LIMES_CONSOLE_SECRETS_DIR directory holding the console-owned secret files (0600); local container default /config/secrets\n  LIMES_LAUNCHER            none|socket|k8s (default none); legacy local|kiri|docker|podman aliases remain for compatibility\n  LIMES_LAUNCHER_PROFILE    kiri|docker|podman runtime profile for the socket launcher\n  LIMES_LAUNCHER_SOCKET     Docker Engine API socket inside the console (default /var/run/docker.sock)\n  LIMES_LAUNCHER_HOST_HOME  host-visible path of the state root mounted at /state\n  LIMES_GIT_TOKEN           Git token for repository sources and skill import (console-side only; prefer LIMES_GIT_TOKEN_FILE)\n  LIMES_GIT_TOKEN_FILE      file holding the Git token (read by the launcher, never logged)\n  LIMES_GIT_USERNAME        HTTPS username paired with the Git token (default x-access-token)\n  LIMES_LAUNCHER_MCP_INTERNAL_URL  console self URL for the control MCP server and leases (e.g. http://limes-console:18991)\n  LIMES_TOOLHOST_URL        external toolhost base URL override; empty = managed local limes-toolhost container (http://limes-toolhost:19876)\n  LIMES_TOOLHOST_IMAGE      image for the managed local toolhost container (default limes-toolhost:dev)\n  LIMES_TOOL_AUTO_GLOBAL    1|true|yes|on: auto-activate empty-permission tools as shared (default session)\n  LIMES_TOOL_PROPOSALS      0|false|no|off disables the model-facing tool.propose server (default on)\n\nconfiguration (setup/start/down):\n  config dir         --config-dir DIR or LIMES_CONSOLE_CONFIG_DIR; default $HOME/.config/limes\n                     (Windows %APPDATA%/limes, fallback %USERPROFILE%/.config/limes); it must stay outside LIMES_HOME\n  home               LIMES_HOME, default ~/.limes; it must not contain the config dir; Linux start refuses $HOME itself, /, /root and /tmp as the state home\n  secrets            <config>/secrets (0700), created by setup/start and mounted read-write at /config/secrets in the console container only\n  git.token          optional Git token file in the config dir (mounted at /config/git.token for repository sources and skill import);\n                     start does not forward LIMES_GIT_TOKEN[_FILE] or LIMES_GIT_USERNAME\n  images             session image --image (default limes:dev) and console image --console-image (default limes-console:dev);\n                     the toolhost image (LIMES_TOOLHOST_IMAGE, default limes-toolhost:dev) is only checked by setup (never pulled, never fatal)\n  socket             --socket PATH or LIMES_CONSOLE_SOCKET; else docker /var/run/docker.sock, podman\n                     $XDG_RUNTIME_DIR/podman/podman.sock (root: /run/podman/podman.sock); kiri needs it explicitly\n  UI                 --ui-dist DIR, LIMES_UI_DIST, or build/ui, <exe>/ui, <exe>/../share/limes/ui, <exe>/../ui;\n                     when no host UI is found, setup records /ui (the console image's UI)\n\nlocal host bridge (start/down/bridge):\n  LIMES_HOST_BRIDGE_PICKER      host-owned picker command for tests/headless (default: zenity, then kdialog); its stdout's\n                                first line is the chosen folder; `cancelled` on non-zero exit or empty output\n  LIMES_HOST_BRIDGE_MAX_FILES   snapshot file limit forwarded to the bridge (default 200)\n  LIMES_HOST_BRIDGE_MAX_BYTES   snapshot total-byte limit forwarded to the bridge (default 134217728)\n  LIMES_HOST_BRIDGE_MAX_FILE_BYTES  per-file limit forwarded to the bridge (default 33554432)\n  The bridge binds 127.0.0.1:<ephemeral> only; its token is minted by `start`, passed to the console container as\n  LIMES_HOST_BRIDGE_TOKEN/LIMES_HOST_BRIDGE_URL and never printed, persisted or put in argv; `down` stops the bridge\n  recorded in <home>/host-bridge.json even when the console container is absent.\n\nRun `limes-console help setup`, `limes-console help start`, `limes-console help down` or `limes-console help bridge` for command options."
    HelpTopic::Serve =>
      "usage: limes-console serve\n\nRun the console from LIMES_* environment variables. This is the default when no command is given, and the behavior is unchanged from the env-driven console. LIMES_CONSOLE_TOKEN is required (no token, no process). No provider key is required: the console starts without providers and provider lease requests fail clearly until the person configures one in the console (legacy LIMES_PROVIDER_KEY_FILE remains only for K8s/legacy deployments).\n\nThis is the entrypoint of the console container (`limes-console:dev`). On a Linux host use `setup` and `start` to bootstrap that container; the deprecated host-native path is the legacy `LIMES_LAUNCHER=local|kiri|docker|podman` alias.\n\nsecrets/registries: providers, MCP servers, skills and secrets are records in <home>/console.db and secret values are files under LIMES_CONSOLE_SECRETS_DIR (default <home>/secrets unless the legacy provider-key dir supplies one); config-dir git.token is the config-dir git.token beside LIMES_CONSOLE_SECRETS_DIR or in LIMES_CONSOLE_CONFIG_DIR.\n\nrepository sources and skill import (Git): read LIMES_GIT_TOKEN, LIMES_GIT_TOKEN_FILE (or config-dir git.token) and LIMES_GIT_USERNAME (default x-access-token); the token is console-side only."
    HelpTopic::Setup =>
      "usage: limes-console setup [OPTIONS]\n\nDetect or select a local container runtime, resolve the runtime socket, check/pull the session image and the console image, discover the built UI, create the config directory and its 0700 `secrets` store, and write config.json. No provider key is read or written: providers and secrets are configured in the console after `start`. The toolhost image (LIMES_TOOLHOST_IMAGE, default limes-toolhost:dev) is checked for presence only; setup never pulls it and only warns when it is missing (`just image-toolhost` builds it). The console runs in the `limes-console` container, so this host does not serve it.\n\noptions:\n  --runtime kiri|docker|podman  explicit runtime; never falls back (default: auto-detect kiri, docker, podman; kiri needs a socket)\n  --image IMG                   session container image (default limes:dev)\n  --console-image IMG           console container image (default limes-console:dev)\n  --socket PATH                 Docker-compatible runtime socket (default: docker /var/run/docker.sock; podman\n                                $XDG_RUNTIME_DIR/podman/podman.sock or /run/podman/podman.sock; kiri: required)\n  --ui-dist DIR                 built UI directory recorded in config.json (optional; defaults to the image's /ui)\n  --listen ADDR                 host listen address for the published console port (default 127.0.0.1:18991)\n  --config-dir DIR              config directory (default LIMES_CONSOLE_CONFIG_DIR or ~/.config/limes)\n  --no-pull                     do not pull missing images; fail and suggest `just image` / `just console-image`\n  --help, -h                    show this help\n\nenvironment:\n  LIMES_HOME                    console state home, mounted at /state (default ~/.limes)\n  LIMES_UI_DIST                 UI directory fallback\n  LIMES_CONSOLE_CONFIG_DIR      config directory override\n  LIMES_CONSOLE_SOCKET          runtime socket fallback (required for Kiri on Linux)\n  LIMES_TOOLHOST_IMAGE          toolhost image checked for presence (default limes-toolhost:dev)"
    HelpTopic::Start =>
      "usage: limes-console start [OPTIONS]\n\nBootstrap the console container: read config.json, verify the config directory is outside the console state home (and on Linux that the state home is not $HOME, /, /root or /tmp), ensure the 0700 secret store, preflight the configured runtime, the session and console images and the runtime socket (no fallback, no pull), create the limes-console-net network with label limes/console-network=limes-launcher or reuse an owned network (a foreign same-named network is refused), replace an owned limes-console container (never a foreign one), run it with the state/config/secrets/socket mounts, wait for /api/health (up to 30s), print URL and token once, open the browser and block until the container exits or SIGINT/SIGTERM (which stops and removes the container it started). With --detach it returns after printing and the container keeps running.\n\nNo provider.key is required or read: the console starts with provider leasing enabled (LIMES_LAUNCHER_PROVIDER_LEASE=1 plus the internal console URL/token) and the person configures providers, MCP servers, secrets, skills and the toolhost in the console. The managed `limes-toolhost` container is started by the console itself; if its image is missing, start still succeeds and the console reports the toolhost as failed with a build hint. The console container mounts the state home at /state (rw), the config dir at /config (ro), <config>/secrets at /config/secrets (rw) and the runtime socket at /run/runtime.sock (ro).\n\nBefore the container starts, `start` also mints a fresh host-bridge token, stops any bridge recorded in <home>/host-bridge.json (SIGTERM, then SIGKILL after a short wait; the state file is removed only when the process is gone, and a surviving bridge keeps it and prevents a replacement) and spawns the local host bridge (`bridge`) as a detached/orphan child (127.0.0.1:<ephemeral>, state file <home>/host-bridge.json 0600, origins from the console URL). If the bridge does not become ready within 5s, `start` warns and continues without it (`/api/host` reports host_bridge:null). LIMES_HOST_BRIDGE_URL/TOKEN reach the container only when the bridge started; the token is never printed, logged or written to disk. Without --detach, the bridge is stopped on exit/SIGINT/SIGTERM; with --detach it keeps running for `down`.\n\noptions:\n  --config-dir DIR  config directory (default LIMES_CONSOLE_CONFIG_DIR or ~/.config/limes)\n  --no-open         do not open the browser (also LIMES_NO_BROWSER=1)\n  --detach          return after printing URL/token; the container keeps running (`limes-console down` removes it)\n  --help, -h        show this help\n\nenvironment:\n  LIMES_HOME                  console state home, mounted at /state; the config dir must stay outside it; Linux start refuses $HOME itself, /, /root and /tmp\n  LIMES_NO_BROWSER            set to 1/true/yes/on to skip opening the browser\n  LIMES_CONSOLE_SOCKET        runtime socket when config.json has none (Kiri needs it)\n  LIMES_LAUNCHER_USER         user sessions run as (default: 1000:1000 as root, else the host uid:gid)\n  LIMES_LAUNCHER_SELINUX      auto|on|off; resolved on the host and passed to the console for :z mounts\n  LIMES_LAUNCHER_API_BASE     optional provider base passed to launched sessions\n  LIMES_LAUNCHER_API_STYLE    optional provider wire style (openai|anthropic|auto)\n  LIMES_PERSON_LABEL          person label forwarded to the console (default person)\n  LIMES_CONSOLE_SECRETS_DIR   always set to /config/secrets in the console container (the mounted secret store)\n  LIMES_MAX_SESSIONS_PER_OWNER / LIMES_MAX_SPEND_USD_PER_OWNER  quotas forwarded to the console\n  LIMES_RETENTION_DAYS        retention window forwarded to the console\n  LIMES_MAX_UPLOAD_BYTES      per-file upload/preview limit forwarded to the console (default 33554432)\n  LIMES_MAX_SESSION_SOURCE_BYTES  per-session attached-source total forwarded (default 134217728)\n  LIMES_MAX_SOURCES           attached-source count limit forwarded (default 200)\n  LIMES_MAX_ARTIFACT_BYTES    per-artifact snapshot limit forwarded (default 33554432)\n  LIMES_MAX_ARTIFACTS         artifact count limit forwarded (default 200)\n  LIMES_UPLOAD_TTL_SECONDS    staging-upload time-to-live forwarded (default 3600)\n  LIMES_MAX_PREVIEW_BYTES     inline text/image preview cap forwarded (default 2097152)\n  LIMES_MAX_TREE_ENTRIES / LIMES_MAX_TREE_DEPTH  workspace tree bounds forwarded (2000 / 8)\n  LIMES_TOOLHOST_IMAGE        managed toolhost image forwarded (default limes-toolhost:dev)\n  LIMES_TOOLHOST_URL          external toolhost base URL override forwarded (empty = managed local toolhost)\n  LIMES_TOOL_AUTO_GLOBAL      1|true|yes|on allows shared auto-activation of pure-compute tools (default off)\n  LIMES_TOOL_PROPOSALS        0|false|no|off disables tool.propose (default on)\n  git.token                   optional Git token file in the config dir (mounted at /config/git.token) for\n                              repository sources and skill import; start does not forward LIMES_GIT_TOKEN[_FILE]/LIMES_GIT_USERNAME\n  LIMES_HOST_BRIDGE_PICKER    host-owned folder picker command forwarded to the bridge (default: zenity, then kdialog)\n  LIMES_HOST_BRIDGE_MAX_FILES / LIMES_HOST_BRIDGE_MAX_BYTES / LIMES_HOST_BRIDGE_MAX_FILE_BYTES\n                              snapshot limits forwarded to the bridge (200 / 134217728 / 33554432)\n\nThe console container joins limes-console-net as limes-console and publishes 127.0.0.1:<listen port>:18991. Sessions mount <home>/skills read-only at /skills and get LIMES_SKILLS=/skills; the managed limes-toolhost container mounts <host_home>/tools/active read-only at /tools and <host_home>/tools/state read-write at /state with LIMES_TOOLHOST_STATE=/state/idempotency.json, and runs as LIMES_LAUNCHER_USER (rootless Podman keep-id).\n"
    HelpTopic::Down =>
      "usage: limes-console down [OPTIONS]\n\nStop the local host bridge recorded in <home>/host-bridge.json (best effort: SIGTERM, a short wait, then SIGKILL; remove the state file only when the process is gone, otherwise keep it and warn; a dead or missing bridge is fine), stop and remove the owned limes-console container (labels app.kubernetes.io/name=limes, limes/console-role=console and limes/console-managed-by=limes-console), and best-effort stop/remove the owned managed limes-toolhost container (labels app.kubernetes.io/name=limes, limes/console-role=toolhost, limes/console-managed-by=limes-console). The bridge and toolhost are handled even when the console container is absent. A same-named container without the expected labels is refused and not touched; when no such container exists, down succeeds. Session containers and state files are left untouched.\n\noptions:\n  --config-dir DIR  config directory holding config.json (default LIMES_CONSOLE_CONFIG_DIR or ~/.config/limes)\n  --help, -h        show this help\n\nenvironment:\n  LIMES_HOME        console state home; the bridge state is <home>/host-bridge.json (default ~/.limes)\n"
    HelpTopic::Bridge =>
      "usage: limes-console bridge [OPTIONS]\n\nRun the local-only host bridge for folder snapshot and save-to-folder (ADR 0034). Normally started and stopped by `start`/`down`; this command is the host-owned entry the host entry spawns. It binds loopback 127.0.0.1 only, requires a bearer token from the environment on every route except GET /health, restricts CORS to the allowed origins, checks the Host header, and exposes a host-owned native folder picker (the browser never names a path). Grants live in memory; snapshots hash and verify files; exports require explicit confirmation for overwrites.\n\noptions:\n  --listen ADDR              listen address, loopback only (default 127.0.0.1:0 = ephemeral port)\n  --allow-origin URL[,URL...]  comma-separated browser origins allowed by CORS (default http://127.0.0.1:<port>,http://localhost:<port>)\n  --picker CMD               host-owned shell command (via /bin/sh -c) whose stdout's first line is the chosen folder;\n                             overrides LIMES_HOST_BRIDGE_PICKER; default auto-detects zenity then kdialog\n  --state-file FILE          write {pid,url,origins,started_at} atomically 0600 after bind and remove it on clean SIGTERM\n  --help, -h                 show this help\n\nenvironment:\n  LIMES_HOST_BRIDGE_TOKEN    required; 64 lower-case hex characters (never a flag, never printed or persisted)\n  LIMES_HOST_BRIDGE_PICKER   host-owned picker command fallback for --picker\n  LIMES_HOST_BRIDGE_MAX_FILES / LIMES_HOST_BRIDGE_MAX_BYTES / LIMES_HOST_BRIDGE_MAX_FILE_BYTES\n                             limits (default 200 files / 134217728 bytes / 33554432 per file); an invalid value is a startup error\n\nThe picker child sees the filtered host environment plus LIMES_HOST_BRIDGE_PURPOSE (snapshot|save). Cancellation (non-zero exit or empty output) answers {\"cancelled\":true}; no picker is 503. The listening line is printed once to stdout without the token."
  }
}
