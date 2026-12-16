///|
/// `limes-console setup`: detect/select a local runtime, check or pull the image,
/// discover the built UI, pick the provider key, and write config.json + provider.key
/// into the config directory. It never starts the server and never prints the key.

///|
/// How long setup waits for an image pull. Probing keeps the launcher's 10-second bound;
/// a real pull can legitimately take minutes.
const PULL_TIMEOUT_MS : Int32 = 300_000

///|
/// What setup found and wrote. Printed as the summary after the files are in place;
/// never contains the provider key.
#derive(Eq, Debug)
pub(all) struct SetupSummary {
  runtime : @launcher.RuntimeProfile
  version : String
  image : String
  command : String
  ui_dist : String
  home : String
  config_dir : String
  config_path : String
  key_path : String
  key_source : KeySource
  force : Bool
  pulled : Bool
}

///|
pub fn SetupSummary::to_text(self : SetupSummary) -> String {
  let runtime = if self.version.length() == 0 {
    self.runtime.as_str()
  } else if self.version.to_lower().has_prefix(self.runtime.as_str()) {
    self.version
  } else {
    "\{self.runtime.as_str()} \{self.version}"
  }
  let pulled = if self.pulled { " (pulled)" } else { "" }
  let key_note = match self.key_source {
    KeySource::KeyFile => "written from --key-file"
    KeySource::Env => "written from LIMES_API_KEY"
    KeySource::Existing =>
      if self.force {
        "kept existing; pass --key-file or set LIMES_API_KEY to replace it"
      } else {
        "kept existing; pass --force to replace it"
      }
  }
  "limes-console setup: wrote \{self.config_path}\n\n  runtime:    \{runtime}\n  image:      \{self.image}\{pulled}\n  command:    \{self.command}\n  ui_dist:    \{self.ui_dist}\n  home:       \{self.home}\n  config dir: \{self.config_dir}\n  key:        \{self.key_path} (\{key_note})\n\nnext: run `limes-console start`"
}

///|
#derive(Eq, Debug)
struct RuntimeChoice {
  profile : @launcher.RuntimeProfile
  command : String
  version : String
  pulled : Bool
}

///|
fn image_hint(image : String, profile : @launcher.RuntimeProfile) -> String {
  let runtime = profile.as_str()
  if image == default_image {
    "Build the local image first with `just image`, then rerun `limes-console setup`."
  } else {
    "Build the local image with `just image` (for \{default_image}) or pull this one with `\{runtime} pull \{image}`, then rerun `limes-console setup`."
  }
}

///|
fn image_missing_error(
  profile : @launcher.RuntimeProfile,
  image : String,
  probe : @launcher.ProbeResult,
  no_pull : Bool,
) -> String {
  let runtime = profile.as_str()
  let reason = if no_pull {
    "--no-pull was given, so setup did not pull it."
  } else {
    "it is still not present after pulling."
  }
  "image \{@core.debug_quote(image)} is not available for \{runtime} (\{probe.message}).\n\n\{reason} \{image_hint(image, profile)}"
}

///|
fn explicit_runtime_error(
  profile : @launcher.RuntimeProfile,
  command : String,
  probe : @launcher.ProbeResult,
) -> String {
  let runtime = profile.as_str()
  "runtime \{@core.debug_quote(runtime)} is not ready (command \{@core.debug_quote(command)}): \{probe.message}\n\n--runtime \{runtime} never falls back to another runtime. Start the runtime and its engine, or rerun setup without --runtime (it tries kiri, docker, podman in that order) or with a different --runtime."
}

///|
/// Given a runtime whose engine is ready, make sure `image` is present: pull it unless
/// `no_pull`, then re-probe. A pull that cannot make the image present is a failure
/// naming the runtime and pointing at `just image`.
async fn ensure_image(
  profile : @launcher.RuntimeProfile,
  command : String,
  image : String,
  probe : @launcher.ProbeResult,
  no_pull : Bool,
) -> Result[RuntimeChoice, String] {
  let base_version = if probe.version.length() > 0 { probe.version } else { "" }
  if probe.image_present is Some(true) {
    return Ok(RuntimeChoice::{
      profile,
      command,
      version: base_version,
      pulled: false,
    })
  }
  if no_pull {
    return Err(image_missing_error(profile, image, probe, true))
  }
  match
    @launcher.pull_runtime_image(
      profile,
      command,
      image,
      timeout_ms=PULL_TIMEOUT_MS,
    ) {
    Err(error) => return Err("\{error}\n\n\{image_hint(image, profile)}")
    Ok(_) => ()
  }
  let again = @launcher.probe_runtime(
    profile,
    command,
    Some(image),
    timeout_ms=@launcher.probe_timeout_ms,
  )
  if again.ok && again.image_present is Some(true) {
    let version = if again.version.length() > 0 {
      again.version
    } else {
      base_version
    }
    Ok(RuntimeChoice::{ profile, command, version, pulled: true, })
  } else {
    Err(image_missing_error(profile, image, again, false))
  }
}

///|
async fn resolve_explicit_runtime(
  profile : @launcher.RuntimeProfile,
  image : String,
  no_pull : Bool,
  cwd : String,
  exe_dir : String,
  get : (String) -> String?,
  platform : String,
) -> Result[RuntimeChoice, String] {
  let runtime = profile.as_str()
  let command = match find_command_path(runtime, cwd, exe_dir, get, platform) {
    Some(path) => path
    None =>
      return Err(
        "runtime \{@core.debug_quote(runtime)} was selected with --runtime, but no \{runtime} executable was found on PATH (or beside limes-console). Install \{runtime}, or rerun setup with another --runtime or without --runtime to auto-detect.",
      )
  }
  let probe = @launcher.probe_runtime(
    profile,
    command,
    Some(image),
    timeout_ms=@launcher.probe_timeout_ms,
  )
  if probe.version.length() == 0 || !probe.engine_ready {
    return Err(explicit_runtime_error(profile, command, probe))
  }
  ensure_image(profile, command, image, probe, no_pull)
}

///|
async fn resolve_auto_runtime(
  image : String,
  no_pull : Bool,
  cwd : String,
  exe_dir : String,
  get : (String) -> String?,
  platform : String,
) -> Result[RuntimeChoice, String] {
  let profiles : Array[@launcher.RuntimeProfile] = [
    @launcher.RuntimeProfile::Kiri,
    @launcher.RuntimeProfile::Docker,
    @launcher.RuntimeProfile::Podman,
  ]
  let failures : Array[String] = []
  for profile in profiles {
    let runtime = profile.as_str()
    let command = match
      find_command_path(runtime, cwd, exe_dir, get, platform) {
      Some(path) => path
      None => {
        failures.push(
          "\{runtime}: not found on PATH or beside the console binary",
        )
        continue
      }
    }
    let probe = @launcher.probe_runtime(
      profile,
      command,
      Some(image),
      timeout_ms=@launcher.probe_timeout_ms,
    )
    if probe.version.length() == 0 || !probe.engine_ready {
      failures.push(probe.message)
      continue
    }
    return ensure_image(profile, command, image, probe, no_pull)
  }
  let detail = "  - " + failures.join("\n  - ")
  Err(
    "no usable container runtime found (auto-detect tried kiri, docker, podman in that order):\n\{detail}\n\nInstall and start one of kiri, docker or podman, then rerun setup; or pass --runtime explicitly (an explicit --runtime never falls back).",
  )
}

///|
async fn select_runtime(
  explicit : @launcher.RuntimeProfile?,
  image : String,
  no_pull : Bool,
  cwd : String,
  exe_dir : String,
  get : (String) -> String?,
  platform : String,
) -> Result[RuntimeChoice, String] {
  match explicit {
    Some(profile) =>
      resolve_explicit_runtime(
        profile, image, no_pull, cwd, exe_dir, get, platform,
      )
    None => resolve_auto_runtime(image, no_pull, cwd, exe_dir, get, platform)
  }
}

///|
/// Read --key-file if this run needs it and choose the provider key. When an existing
/// non-empty provider.key is kept (no --force), --key-file is not read: the existing key
/// wins and the summary says how to replace it.
async fn resolve_setup_key(
  existing : String?,
  options : SetupOptions,
  cwd : String,
  get : (String) -> String?,
  platform : String,
) -> Result[SelectedKey, String] {
  let existing_nonempty = match existing {
    Some(text) => text.trim().length() > 0
    None => false
  }
  let mut file_content : String? = None
  match options.key_file {
    Some(requested) =>
      if !existing_nonempty || options.force {
        let resolved = resolve_path_for(cwd, requested, platform)
        let exists = @fs.exists(resolved) catch { _ => false }
        if !exists {
          return Err(
            "--key-file \{@core.debug_quote(requested)} does not exist (resolved \{resolved})",
          )
        }
        let is_dir = try (@fs.kind(resolved) is Directory) catch {
          _ => false
        }
        if is_dir {
          return Err(
            "--key-file \{@core.debug_quote(requested)} is a directory, not a key file",
          )
        }
        let text = @fs.read_text(resolved) catch {
          error =>
            return Err(
              "could not read --key-file \{@core.debug_quote(requested)}: \{error.to_string()}",
            )
        }
        if text.trim().length() == 0 {
          return Err("--key-file \{@core.debug_quote(requested)} is empty")
        }
        file_content = Some(text)
      }
    None => ()
  }
  choose_provider_key(
    existing,
    file_content,
    get("LIMES_API_KEY"),
    options.force,
  )
}

///|
/// The testable core of setup: every environment read goes through `get`, and paths
/// resolve against `cwd` on `platform`.
async fn run_setup_with(
  options : SetupOptions,
  get : (String) -> String?,
  cwd : String,
  exe_dir : String,
  platform : String,
) -> Result[SetupSummary, String] {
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
  let ui_dist = match
    discover_ui_dist(
      cwd,
      exe_dir,
      options.ui_dist,
      get("LIMES_UI_DIST"),
      platform,
    ) {
    Ok(path) => path
    Err(error) => return Err(error)
  }
  let existing_key = match read_existing_key(key_path) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let selected = match
    resolve_setup_key(existing_key, options, cwd, get, platform) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let choice = match
    select_runtime(
      options.runtime,
      options.image,
      options.no_pull,
      cwd,
      exe_dir,
      get,
      platform,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match ensure_config_dir(config_dir) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match selected.source {
    KeySource::Existing => {
      // The key is kept; make sure its mode is 0600 anyway (POSIX).
      let mut chmod_failed : String? = None
      @fs.chmod(key_path, 0o600) catch {
        error => chmod_failed = Some(error.to_string())
      }
      match chmod_failed {
        Some(detail) =>
          if platform != "windows" {
            return Err(
              "could not set permissions 0600 on \{@core.debug_quote(key_path)}: \{detail}",
            )
          }
        None => ()
      }
    }
    _ => {
      let content = selected.key + "\n"
      match write_private_file(key_path, content) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    }
  }
  let config = ConsoleConfig::{
    runtime: choice.profile,
    command: choice.command,
    image: options.image,
    ui_dist,
    listen: options.listen,
  }
  let config_path = config_file_path(config_dir, platform)
  match save_config_file(config_path, config) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  Ok(SetupSummary::{
    runtime: choice.profile,
    version: choice.version,
    image: options.image,
    command: choice.command,
    ui_dist,
    home,
    config_dir,
    config_path,
    key_path,
    key_source: selected.source,
    force: options.force,
    pulled: choice.pulled,
  })
}

///|
/// Run setup against the process environment, print the summary and return. Never starts
/// the server; the caller exits 0.
async fn run_setup(options : SetupOptions) -> Result[Unit, String] {
  let get = fn(name : String) -> String? { @env.get_env_var(name) }
  let platform = @launcher.host_platform()
  let cwd = current_working_dir()
  let all_args = @env.args()
  let self_name = if all_args.length() > 0 { all_args[0] } else { "" }
  let exe_dir = executable_dir(self_name, cwd, get, platform)
  let summary = match run_setup_with(options, get, cwd, exe_dir, platform) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  print_line(summary.to_text()) catch {
    _ => ()
  }
  Ok(())
}
