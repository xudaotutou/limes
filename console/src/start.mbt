///|
/// `limes-console start`: read the setup config, re-validate the layout, require the
/// provider key, preflight the configured runtime (no fallback, no pull), generate a
/// one-time console token and hand everything to the same serving path `serve` uses.

///|
/// What `start` prints once the listener is bound: the base URL and the one-time token.
#derive(Eq, Debug)
pub(all) struct StartAnnouncement {
  token : String
  open_browser : Bool
}

///|
/// The result of start's preflight. `env` is the exact set of LIMES_* overrides the
/// serving path needs; everything else in the environment is left untouched.
#derive(Eq, Debug)
pub(all) struct StartPrepared {
  config : ConsoleConfig
  home : String
  config_dir : String
  key_path : String
  token : String
  env : Array[(String, String)]
}

///|
/// Lower-case hex, two characters per byte (leading zeros kept, never upper case).
pub fn hex_lowercase_bytes(bytes : Bytes) -> String {
  let buf = StringBuilder()
  for byte in bytes {
    buf.write_string(byte.to_hex())
  }
  buf.to_string()
}

///|
/// A fresh console token: 32 random bytes as 64 lower-case hex characters. It exists only
/// in this process's memory and environment; it is never persisted, logged or put in a
/// URL/argv. A platform random failure is fatal rather than falling back to a weak source.
pub fn generate_console_token() -> Result[String, String] {
  match @env.rand(32) {
    Some(bytes) =>
      if bytes.length() == 32 {
        Ok(hex_lowercase_bytes(bytes))
      } else {
        Err(
          "could not read 32 random bytes for the console token (got \{bytes.length()}); refusing to start without a fresh token",
        )
      }
    None =>
      Err(
        "could not read 32 random bytes for the console token; refusing to start. The platform random source is unavailable.",
      )
  }
}

///|
/// How the stored runtime is expressed for `core.Config::from_env`. kiri and docker keep
/// their own alias so the profile survives a custom command path; podman uses "local" and
/// lets the stored command path identify the runtime.
pub fn launcher_env_value(profile : @launcher.RuntimeProfile) -> String {
  match profile {
    @launcher.RuntimeProfile::Kiri => "kiri"
    @launcher.RuntimeProfile::Docker => "docker"
    @launcher.RuntimeProfile::Podman => "local"
  }
}

///|
/// The environment overrides `start` applies before `Config::from_env`. The token is
/// passed only in the process environment; the provider key is passed as its file path.
pub fn serve_env_overrides(
  config : ConsoleConfig,
  home : String,
  config_dir : String,
  token : String,
  platform : String,
) -> Array[(String, String)] {
  [
    ("LIMES_CONSOLE_TOKEN", token),
    ("LIMES_HOME", home),
    ("LIMES_LAUNCHER", launcher_env_value(config.runtime)),
    ("LIMES_LAUNCHER_CMD", config.command),
    ("LIMES_LAUNCHER_IMAGE", config.image),
    ("LIMES_UI_DIST", config.ui_dist),
    ("LIMES_PROVIDER_KEY_FILE", provider_key_path(config_dir, platform)),
    ("LIMES_CONSOLE_LISTEN", config.listen),
  ]
}

///|
fn preflight_error(
  config : ConsoleConfig,
  probe : @launcher.ProbeResult,
) -> String {
  let runtime = config.runtime.as_str()
  "runtime preflight failed for the configured \{runtime} runtime (command \{@core.debug_quote(config.command)}, image \{@core.debug_quote(config.image)}): \{compact_probe_message(probe)}\n\nlimes-console start does not fall back to another runtime and does not pull images. Start the runtime and its engine, build the image with `just image` (or pull it with `\{runtime} pull \{config.image}`), or rerun `limes-console setup` to choose another runtime."
}

///|
/// The testable core of start: resolves the layout and config, checks the key and the
/// runtime, generates the token, and computes the env overrides. It does not mutate the
/// process environment and does not serve.
async fn prepare_start_with(
  options : StartOptions,
  get : (String) -> String?,
  cwd : String,
  platform : String,
) -> Result[StartPrepared, String] {
  let config_dir_raw = match
    resolve_config_dir_raw(get, options.config_dir, platform) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let config_dir = resolve_path_for(cwd, config_dir_raw, platform)
  let home_raw = resolve_home_raw(get, platform)
  let home = resolve_path_for(cwd, home_raw, platform)
  let key_path = provider_key_path(config_dir, platform)
  let key_path_resolved = resolve_path_for(cwd, key_path, platform)
  match validate_config_layout(home, config_dir, key_path_resolved, platform) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let config_path = config_file_path(config_dir, platform)
  let config = match load_config_file(config_path, platform) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let key_exists = @fs.exists(key_path) catch { _ => false }
  if !key_exists {
    return Err(
      "no provider key at \{@core.debug_quote(key_path)}; run `limes-console setup` to write it",
    )
  }
  let key_text = @fs.read_text(key_path) catch {
    error =>
      return Err(
        "could not read provider key file \{@core.debug_quote(key_path)}: \{error.to_string()}",
      )
  }
  if key_text.trim().length() == 0 {
    return Err(
      "provider key file \{@core.debug_quote(key_path)} is empty; run `limes-console setup` to write it",
    )
  }
  let probe = @launcher.probe_runtime(
    config.runtime,
    config.command,
    Some(config.image),
    timeout_ms=@launcher.probe_timeout_ms,
  )
  if !probe.ok {
    return Err(preflight_error(config, probe))
  }
  let token = match generate_console_token() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let env = serve_env_overrides(config, home, config_dir, token, platform)
  Ok(StartPrepared::{ config, home, config_dir, key_path, token, env, })
}

///|
async fn prepare_start(options : StartOptions) -> Result[StartPrepared, String] {
  let get = fn(name : String) -> String? { @env.get_env_var(name) }
  prepare_start_with(
    options,
    get,
    current_working_dir(),
    @launcher.host_platform(),
  )
}

///|
/// Preflight, apply the computed overrides, build the same config `serve` builds, and
/// serve on the same path (banner, retention task, SIGTERM drain).
async fn run_start(options : StartOptions) -> Result[Unit, String] {
  let no_open = options.no_open
  let no_browser_env = @env.get_env_var(no_browser_var)
  let open_browser = should_open_browser(no_open, no_browser_env)
  let prepared = match prepare_start(options) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  for pair in prepared.env {
    @env.set_env_var(pair.0, pair.1)
  }
  let config = match @core.Config::from_env() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  serve_config(
    config,
    Some(StartAnnouncement::{ token: prepared.token, open_browser, }),
  )
  Ok(())
}
