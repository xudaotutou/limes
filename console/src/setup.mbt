///|
/// `limes-console setup`: detect/select a local runtime, check or pull the image,
/// discover the built UI, pick the provider key, and write config.json + provider.key
/// into the config directory. It never starts the server and never prints the key.

///|
/// How long setup waits for an image pull. Probing keeps the launcher's 10-second bound;
/// a real pull can legitimately take minutes.
const PULL_TIMEOUT_MS : Int32 = 300_000

///|
/// One line of a runtime version report, stripped of a trailing CR and surrounding
/// whitespace. Returns "" for a blank line.
fn version_report_line(part : String) -> String {
  let line = match part.strip_suffix("\r") {
    Some(value) => value.to_owned()
    None => part
  }
  line.trim().to_owned()
}

///|
/// Compact version text for Kiri. `kiri version` prints a Docker-style multi-line
/// report: the Client and Engine blocks carry Docker/engine versions while the trailing
/// `Kiri:` block holds Kiri's own version. Pick that block so the setup summary is a
/// stable `kiri 0.3.3`, and keep single-line (`kiri 0.3.3`, `kiri --version`) or
/// unrecognised reports on one line too.
fn compact_kiri_version(raw : String) -> String {
  let text = raw.trim().to_owned()
  if text.length() == 0 {
    return ""
  }
  let mut in_kiri = false
  for part in text.split("\n") {
    let line = version_report_line(part.to_owned())
    if line.length() == 0 {
      continue
    }
    let lower = line.to_lower()
    if !in_kiri {
      if lower == "kiri:" {
        in_kiri = true
      } else if lower.has_prefix("kiri:") {
        let rest = line[5:].trim().to_owned()
        if rest.length() > 0 {
          return rest
        }
        in_kiri = true
      }
    } else if lower.has_prefix("version:") {
      let value = line[8:].trim().to_owned()
      if value.length() > 0 {
        return value
      }
    }
  }
  let mut fallback = ""
  for part in text.split("\n") {
    let line = version_report_line(part.to_owned())
    if line.length() == 0 {
      continue
    }
    if fallback.length() == 0 {
      fallback = line
    }
    let lower = line.to_lower()
    if lower == "kiri" {
      continue
    }
    if lower.has_prefix("kiri ") {
      let rest = line[5:].trim().to_owned()
      let rest_lower = rest.to_lower()
      let value = if rest_lower == "version" {
        ""
      } else if rest_lower.has_prefix("version ") {
        rest[8:].trim().to_owned()
      } else {
        rest
      }
      if value.length() > 0 {
        return value
      }
    }
  }
  fallback
}

///|
/// The version string the setup summary shows for a runtime. Kiri's multi-line report
/// is compacted to its own version; docker and podman keep their previous value (their
/// probe version is already a single line).
fn compact_runtime_version(
  profile : @launcher.RuntimeProfile,
  raw : String,
) -> String {
  match profile {
    @launcher.RuntimeProfile::Kiri => compact_kiri_version(raw)
    _ => raw
  }
}

///|
/// Probe diagnostics for setup errors: keep every problem the probe reported but replace
/// the raw version block in its prefix with the compact runtime version, so a Kiri
/// failure does not dump the whole `kiri version` report while still naming the error
/// (engine not ready, image missing, version check failure, ...).
fn compact_probe_message(probe : @launcher.ProbeResult) -> String {
  let raw = probe.version
  if raw.length() == 0 {
    return probe.message
  }
  let compact = compact_runtime_version(probe.profile, raw)
  if compact == raw {
    return probe.message
  }
  let runtime = probe.profile.as_str()
  let prefix = runtime + " " + raw
  match probe.message.find(prefix) {
    Some(index) => {
      let shown = if compact.length() == 0 {
        runtime
      } else {
        "\{runtime} \{compact}"
      }
      let before = probe.message[0:index].to_owned()
      let after = probe.message[index + prefix.length():].to_owned()
      before + shown + after
    }
    None => probe.message
  }
}

///|
/// What setup found and wrote. Printed as the summary after the files are in place;
/// never contains the provider key.
#derive(Eq, Debug)
pub(all) struct SetupSummary {
  runtime : @launcher.RuntimeProfile
  version : String
  image : String
  console_image : String
  socket : String
  command : String
  ui_dist : String
  home : String
  config_dir : String
  config_path : String
  key_path : String
  key_source : KeySource
  force : Bool
  pulled : Bool
  console_pulled : Bool
}

///|
pub fn SetupSummary::to_text(self : SetupSummary) -> String {
  let version = compact_runtime_version(self.runtime, self.version)
  let runtime = if version.length() == 0 {
    self.runtime.as_str()
  } else if version.to_lower().has_prefix(self.runtime.as_str()) {
    version
  } else {
    "\{self.runtime.as_str()} \{version}"
  }
  let pulled = if self.pulled { " (pulled)" } else { "" }
  let console_pulled = if self.console_pulled { " (pulled)" } else { "" }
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
  "limes-console setup: wrote \{self.config_path}\n\n  runtime:    \{runtime}\n  image:      \{self.image}\{pulled}\n  console:    \{self.console_image}\{console_pulled}\n  socket:     \{self.socket}\n  command:    \{self.command}\n  ui_dist:    \{self.ui_dist}\n  home:       \{self.home}\n  config dir: \{self.config_dir}\n  key:        \{self.key_path} (\{key_note})\n\nnext: run `limes-console start`"
}

///|
#derive(Eq, Debug)
struct RuntimeChoice {
  profile : @launcher.RuntimeProfile
  command : String
  socket : String
  version : String
  pulled : Bool
  console_pulled : Bool
}

///|
fn image_hint(
  image : String,
  profile : @launcher.RuntimeProfile,
  console : Bool,
) -> String {
  let runtime = profile.as_str()
  let (default, recipe, recipe_both) = if console {
    (
      default_console_image, "just console-image", "just console-images (builds both the console and the session image from one static console build)",
    )
  } else {
    (default_image, "just image", "just image")
  }
  if image == default {
    "Build the local \{if console { "console " } else { "" }}image first with `\{recipe}`\{if console { " (or `\{recipe_both}`)" } else { "" }}, then rerun `limes-console setup`."
  } else {
    "Build or pull this image with `\{recipe}` (for \{default}) or `\{runtime} pull \{image}`, then rerun `limes-console setup`."
  }
}

///|
fn image_missing_error(
  profile : @launcher.RuntimeProfile,
  image : String,
  console : Bool,
  probe : @launcher.ProbeResult,
  no_pull : Bool,
) -> String {
  let runtime = profile.as_str()
  let role = if console { "console image" } else { "image" }
  let reason = if no_pull {
    "--no-pull was given, so setup did not pull it."
  } else {
    "it is still not present after pulling."
  }
  "\{role} \{@core.debug_quote(image)} is not available for \{runtime} (\{compact_probe_message(probe)}).\n\n\{reason} \{image_hint(image, profile, console)}"
}

///|
fn explicit_runtime_error(
  profile : @launcher.RuntimeProfile,
  command : String,
  probe : @launcher.ProbeResult,
) -> String {
  let runtime = profile.as_str()
  "runtime \{@core.debug_quote(runtime)} is not ready (command \{@core.debug_quote(command)}): \{compact_probe_message(probe)}\n\n--runtime \{runtime} never falls back to another runtime. Start the runtime and its engine, or rerun setup without --runtime (it tries kiri, docker, podman in that order) or with a different --runtime."
}

///|
/// The Docker Engine API socket a runtime uses by default, or a clear error for Kiri
/// (whose socket is host-specific). `--socket` and LIMES_CONSOLE_SOCKET override this.
fn default_runtime_socket(
  profile : @launcher.RuntimeProfile,
  get : (String) -> String?,
  is_root : Bool,
) -> Result[String, String] {
  match profile {
    @launcher.RuntimeProfile::Docker => Ok("/var/run/docker.sock")
    @launcher.RuntimeProfile::Podman =>
      if is_root {
        Ok("/run/podman/podman.sock")
      } else {
        match non_empty(get, "XDG_RUNTIME_DIR") {
          Some(dir) => Ok(join_path_for(dir, "podman/podman.sock", "linux"))
          None => Ok("/run/podman/podman.sock")
        }
      }
    @launcher.RuntimeProfile::Kiri =>
      Err(
        "Kiri on Linux needs a Docker-compatible socket: pass --socket PATH or set LIMES_CONSOLE_SOCKET to Kiri's Docker API Unix socket (or choose docker/podman with --runtime). On Windows/Kiri use tools/limes-launcher, which starts the console container and maps WSL paths itself.",
      )
  }
}

///|
/// Make a socket path absolute and lexically normalized without following symlinks:
/// `/var/run/docker.sock` must stay the documented default rather than becoming
/// `/run/docker.sock` through the `/var/run` symlink, while a relative path still
/// resolves against `cwd`.
pub fn normalize_socket_path(
  cwd : String,
  raw : String,
  platform : String,
) -> String {
  let absolute = if is_absolute_path(raw, platform) {
    raw
  } else {
    join_path_for(cwd, raw, platform)
  }
  lexical_normalize(absolute, platform)
}

///|
/// Resolve the container runtime's Docker-compatible socket: `--socket` wins, then
/// LIMES_CONSOLE_SOCKET, then the profile default (Kiri has none). The path is resolved
/// to an absolute, symlink-free form; it does not have to exist yet at setup time.
pub fn resolve_container_socket(
  profile : @launcher.RuntimeProfile,
  explicit : String?,
  get : (String) -> String?,
  cwd : String,
  is_root : Bool,
  platform : String,
) -> Result[String, String] {
  let raw = match explicit {
    Some(value) => {
      let trimmed = value.trim().to_owned()
      if trimmed.length() == 0 {
        return Err("--socket must not be empty")
      }
      trimmed
    }
    None =>
      match non_empty(get, console_socket_var) {
        Some(value) => value
        None =>
          match default_runtime_socket(profile, get, is_root) {
            Ok(value) => value
            Err(error) => return Err(error)
          }
      }
  }
  Ok(normalize_socket_path(cwd, raw, platform))
}

///|
/// Given a runtime whose engine is ready, make sure one image is present: pull it
/// unless `no_pull`, then re-probe. `pre_probed` is the probe that already checked this
/// image (the session-image probe); the console image probes fresh.
async fn ensure_one_image(
  profile : @launcher.RuntimeProfile,
  command : String,
  image : String,
  console : Bool,
  pre_probed : @launcher.ProbeResult?,
  no_pull : Bool,
) -> Result[Bool, String] {
  let probe = match pre_probed {
    Some(value) => value
    None =>
      @launcher.probe_runtime(
        profile,
        command,
        Some(image),
        timeout_ms=@launcher.probe_timeout_ms,
      )
  }
  if probe.version.length() == 0 || !probe.engine_ready {
    return Err(explicit_runtime_error(profile, command, probe))
  }
  if probe.image_present is Some(true) {
    return Ok(false)
  }
  if no_pull {
    return Err(image_missing_error(profile, image, console, probe, true))
  }
  match
    @launcher.pull_runtime_image(
      profile,
      command,
      image,
      timeout_ms=PULL_TIMEOUT_MS,
    ) {
    Err(error) =>
      return Err("\{error}\n\n\{image_hint(image, profile, console)}")
    Ok(_) => ()
  }
  let again = @launcher.probe_runtime(
    profile,
    command,
    Some(image),
    timeout_ms=@launcher.probe_timeout_ms,
  )
  if again.ok && again.image_present is Some(true) {
    Ok(true)
  } else {
    Err(image_missing_error(profile, image, console, again, false))
  }
}

///|
/// Check/pull both images the deployment needs: the session image (`--image`) and the
/// console image (`--console-image`). `initial_probe` already checked the session image.
async fn ensure_images(
  profile : @launcher.RuntimeProfile,
  command : String,
  socket : String,
  session_image : String,
  console_image : String,
  initial_probe : @launcher.ProbeResult,
  no_pull : Bool,
) -> Result[RuntimeChoice, String] {
  let base_version = compact_runtime_version(profile, initial_probe.version)
  let session_pulled = match
    ensure_one_image(
      profile,
      command,
      session_image,
      false,
      Some(initial_probe),
      no_pull,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let console_probe = @launcher.probe_runtime(
    profile,
    command,
    Some(console_image),
    timeout_ms=@launcher.probe_timeout_ms,
  )
  let console_pulled = match
    ensure_one_image(
      profile,
      command,
      console_image,
      true,
      Some(console_probe),
      no_pull,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // A pull after the first probe can report a fresher version; prefer the console
  // probe's version when it carries one.
  let version = if console_probe.version.length() > 0 {
    compact_runtime_version(profile, console_probe.version)
  } else {
    base_version
  }
  Ok(RuntimeChoice::{
    profile,
    command,
    socket,
    version,
    pulled: session_pulled,
    console_pulled,
  })
}

///|
async fn resolve_explicit_runtime(
  profile : @launcher.RuntimeProfile,
  image : String,
  console_image : String,
  socket_flag : String?,
  no_pull : Bool,
  cwd : String,
  exe_dir : String,
  get : (String) -> String?,
  platform : String,
  identity : ConsoleIdentity,
) -> Result[RuntimeChoice, String] {
  let runtime = profile.as_str()
  let command = match find_command_path(runtime, cwd, exe_dir, get, platform) {
    Some(path) => path
    None =>
      return Err(
        "runtime \{@core.debug_quote(runtime)} was selected with --runtime, but no \{runtime} executable was found on PATH (or beside limes-console). Install \{runtime}, or rerun setup with another --runtime or without --runtime to auto-detect.",
      )
  }
  let socket = match
    resolve_container_socket(
      profile,
      socket_flag,
      get,
      cwd,
      identity.is_root(),
      platform,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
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
  ensure_images(profile, command, socket, image, console_image, probe, no_pull)
}

///|
async fn resolve_auto_runtime(
  image : String,
  console_image : String,
  socket_flag : String?,
  no_pull : Bool,
  cwd : String,
  exe_dir : String,
  get : (String) -> String?,
  platform : String,
  identity : ConsoleIdentity,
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
    let socket = match
      resolve_container_socket(
        profile,
        socket_flag,
        get,
        cwd,
        identity.is_root(),
        platform,
      ) {
      Ok(value) => value
      Err(error) => {
        failures.push("\{runtime}: \{error}")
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
      failures.push(compact_probe_message(probe))
      continue
    }
    return ensure_images(
      profile, command, socket, image, console_image, probe, no_pull,
    )
  }
  let detail = "  - " + failures.join("\n  - ")
  Err(
    "no usable container runtime found (auto-detect tried kiri, docker, podman in that order):\n\{detail}\n\nInstall and start one of kiri, docker or podman, then rerun setup; or pass --runtime explicitly (an explicit --runtime never falls back). Kiri on Linux also needs --socket PATH or LIMES_CONSOLE_SOCKET.",
  )
}

///|
async fn select_runtime(
  explicit : @launcher.RuntimeProfile?,
  image : String,
  console_image : String,
  socket_flag : String?,
  no_pull : Bool,
  cwd : String,
  exe_dir : String,
  get : (String) -> String?,
  platform : String,
  identity : ConsoleIdentity,
) -> Result[RuntimeChoice, String] {
  match explicit {
    Some(profile) =>
      resolve_explicit_runtime(
        profile, image, console_image, socket_flag, no_pull, cwd, exe_dir, get, platform,
        identity,
      )
    None =>
      resolve_auto_runtime(
        image, console_image, socket_flag, no_pull, cwd, exe_dir, get, platform,
        identity,
      )
  }
}

///|
/// The UI directory recorded in config.json. `--ui-dist` and LIMES_UI_DIST are still
/// validated and never silently fall back; when neither is given and no host build is
/// found, the value is `/ui`, the path the console image serves its bundled UI from.
async fn resolve_setup_ui_dist(
  cwd : String,
  exe_dir : String,
  explicit : String?,
  get : (String) -> String?,
  platform : String,
) -> Result[String, String] {
  match explicit {
    Some(value) => discover_ui_dist(cwd, exe_dir, Some(value), None, platform)
    None =>
      match non_empty(get, "LIMES_UI_DIST") {
        Some(value) =>
          discover_ui_dist(cwd, exe_dir, None, Some(value), platform)
        None =>
          match discover_ui_dist(cwd, exe_dir, None, None, platform) {
            Ok(path) => Ok(path)
            Err(_) => Ok("/ui")
          }
      }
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
/// resolve against `cwd` on `platform`. `identity` supplies the uid/gid and root check
/// for the Podman socket default; tests inject it.
async fn run_setup_with(
  options : SetupOptions,
  get : (String) -> String?,
  cwd : String,
  exe_dir : String,
  platform : String,
  identity~ : ConsoleIdentity = ConsoleIdentity::nonroot_default(),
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
    resolve_setup_ui_dist(cwd, exe_dir, options.ui_dist, get, platform) {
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
      options.console_image,
      options.socket,
      options.no_pull,
      cwd,
      exe_dir,
      get,
      platform,
      identity,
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
    console_image: options.console_image,
    ui_dist,
    listen: options.listen,
    socket: Some(choice.socket),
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
    console_image: options.console_image,
    socket: choice.socket,
    command: choice.command,
    ui_dist,
    home,
    config_dir,
    config_path,
    key_path,
    key_source: selected.source,
    force: options.force,
    pulled: choice.pulled,
    console_pulled: choice.console_pulled,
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
  let identity = match detect_console_identity(run_program_default) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let summary = match
    run_setup_with(options, get, cwd, exe_dir, platform, identity~) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  print_line(summary.to_text()) catch {
    _ => ()
  }
  Ok(())
}
