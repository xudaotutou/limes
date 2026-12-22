///|
/// The Linux host entry for the containerized console: pure builders for the
/// `limes-console` container's argv/env/mounts/labels, the runtime-command layer
/// (injectable for tests), and the `start`/`down` orchestration. `start` never serves
/// the console itself; it bootstraps the container and blocks until it exits or a
/// signal arrives. No token or provider key is ever written to disk or argv; the
/// console token and the internal MCP token travel only in the container environment.

///|
/// Identity of the process running the host entry. `socket_gid` is the runtime socket's
/// numeric group, read only when the console container runs as a non-root user on a
/// profile that does not use Podman's `keep-id`.
#derive(Eq, Debug)
pub(all) struct ConsoleIdentity {
  uid : String
  gid : String
  socket_gid : String?
}

///|
pub let default_console_identity : ConsoleIdentity = {
  uid: "1000",
  gid: "1000",
  socket_gid: None,
}

///|
pub fn ConsoleIdentity::root() -> ConsoleIdentity {
  { uid: "0", gid: "0", socket_gid: None, }
}

///|
pub fn ConsoleIdentity::nonroot_default() -> ConsoleIdentity {
  default_console_identity
}

///|
pub fn ConsoleIdentity::is_root(self : ConsoleIdentity) -> Bool {
  self.uid == "0"
}

///|
pub fn ConsoleIdentity::uid_gid(self : ConsoleIdentity) -> String {
  self.uid + ":" + self.gid
}

///|
pub fn ConsoleIdentity::with_socket_gid(
  self : ConsoleIdentity,
  gid : String,
) -> ConsoleIdentity {
  { uid: self.uid, gid: self.gid, socket_gid: Some(gid), }
}

///|
/// The names, labels, mounts and container paths the Linux host entry pins. They match
/// the Windows entry's container contract (`limes-console` on `limes-console-net`), with
/// `limes/console-managed-by=limes-console` marking what this host entry owns.
pub let console_container_name : String = "limes-console"

///|
pub let console_network_name : String = "limes-console-net"

///|
pub let console_network_alias : String = "limes-console"

///|
pub let console_app_label : String = "app.kubernetes.io/name"

///|
pub let console_app_value : String = "limes"

///|
pub let console_role_label : String = "limes/console-role"

///|
pub let console_role_value : String = "console"

///|
pub let console_managed_by_label : String = "limes/console-managed-by"

///|
pub let console_managed_by_value : String = "limes-console"

///|
pub let console_internal_port : Int32 = 18991

///|
pub let console_internal_listen : String = "0.0.0.0:18991"

///|
pub let console_internal_url : String = "http://limes-console:18991"

///|
pub let console_state_target : String = "/state"

///|
pub let console_config_target : String = "/config"

///|
pub let console_socket_target : String = "/run/runtime.sock"

///|
pub let console_provider_key_target : String = "/config/provider.key"

///|
pub let console_ui_target : String = "/ui"

///|
pub let console_audit_target : String = "/state/audit/usage.jsonl"

///|
pub let console_mcp_registry_target : String = "/mcp/registry.json"

///|
pub let console_mcp_secrets_target : String = "/mcp/secrets"

///|
pub let console_mcp_config_file_var : String = "LIMES_MCP_CONFIG_FILE"

///|
pub let console_mcp_secrets_dir_var : String = "LIMES_MCP_SECRETS_DIR"

///|
/// How long `start` waits for `/api/health` before giving up and removing the container.
pub let start_health_timeout_ms : Int32 = 30_000

///|
/// How often the blocking `start` loop checks the container and the shutdown flag.
pub let start_poll_interval_ms : Int32 = 500

///|
/// Exit status of a runtime/browser command. Matches the launcher's process result so
/// the runtime layer can reuse the same seam. `env` is the complete child environment
/// (never inherited), so the two secrets can be forwarded to the runtime CLI without
/// appearing in its argv.
pub type ProgramRunner = async (
  String,
  Array[String],
  Map[String, String],
  Int32?,
) -> Result[@launcher.CommandOutput, String]

///|
/// The production runner: run the runtime CLI with the given environment (callers pass
/// `filtered_env`, plus only the console/MCP tokens for the `run` command) and a hard
/// timeout.
pub async fn run_program_default(
  program : String,
  args : Array[String],
  env : Map[String, String],
  timeout_ms : Int32?,
) -> Result[@launcher.CommandOutput, String] {
  @launcher.run_program(program, args, env, None, timeout_ms)
}

///|
/// The two values `start` never puts in the runtime CLI's argv: they are forwarded with
/// `-e NAME` only, from the runner's child environment (which `filtered_env` does not
/// inherit from this process).
pub fn console_secret_env_names() -> Array[String] {
  ["LIMES_CONSOLE_TOKEN", "LIMES_MCP_INTERNAL_TOKEN", "LIMES_HOST_BRIDGE_TOKEN"]
}

///|
fn console_env_is_secret(name : String) -> Bool {
  console_secret_env_names().contains(name)
}

///|
/// The child environment for the `run` command: the filtered host environment plus the
/// minted console token and internal MCP token, which `-e NAME` forwards into the
/// container.
pub fn console_run_process_env(spec : ConsoleRunSpec) -> Map[String, String] {
  let env = @launcher.filtered_env()
  for pair in spec.env {
    if console_env_is_secret(pair.0) {
      env.set(pair.0, pair.1)
    }
  }
  env
}

///|
fn digits_only(text : String) -> Bool {
  if text.length() == 0 {
    return false
  }
  for char in text {
    if char < '0' || char > '9' {
      return false
    }
  }
  true
}

///|
fn command_detail(output : @launcher.CommandOutput) -> String {
  let stderr = output.stderr.trim().to_owned()
  if stderr.length() > 0 {
    stderr
  } else {
    output.stdout.trim().to_owned()
  }
}

///|
fn tail_text(text : String, limit : Int32) -> String {
  if text.length() <= limit.to_int() {
    text
  } else {
    text[text.length() - limit.to_int():].to_owned()
  }
}

///|
/// Replace every occurrence of each secret in `text` with `[redacted]`. Used on
/// container logs and runtime errors before anything is printed or returned.
pub fn redact_secrets(text : String, secrets : Array[String]) -> String {
  let mut result = text
  for secret in secrets {
    if secret.length() > 0 {
      result = result.replace_all(old=secret, new="[redacted]")
    }
  }
  result
}

///|
/// Read the current uid/gid with `id -u`/`id -g` through the injected runner. Root is
/// uid 0. A missing or failing `id` is a clear error, never a silent default.
pub async fn detect_console_identity(
  runner : ProgramRunner,
) -> Result[ConsoleIdentity, String] {
  let uid_output = match
    runner("id", ["-u"], @launcher.filtered_env(), Some(5000)) {
    Ok(value) => value
    Err(error) =>
      return Err("could not determine the current user with `id -u`: \{error}")
  }
  let uid = uid_output.stdout.trim().to_owned()
  if uid_output.exit_code != 0 || !digits_only(uid) {
    return Err(
      "could not determine the current user with `id -u` (exit \{uid_output.exit_code}\{if command_detail(uid_output).length() > 0 { ": " + tail_text(command_detail(uid_output), 300) } else { "" }}); the Linux host entry needs a POSIX `id`",
    )
  }
  let gid_output = match
    runner("id", ["-g"], @launcher.filtered_env(), Some(5000)) {
    Ok(value) => value
    Err(error) =>
      return Err("could not determine the current group with `id -g`: \{error}")
  }
  let gid = gid_output.stdout.trim().to_owned()
  if gid_output.exit_code != 0 || !digits_only(gid) {
    return Err(
      "could not determine the current group with `id -g` (exit \{gid_output.exit_code}\{if command_detail(gid_output).length() > 0 { ": " + tail_text(command_detail(gid_output), 300) } else { "" }})",
    )
  }
  Ok(ConsoleIdentity::{ uid, gid, socket_gid: None, })
}

///|
/// Read the numeric group of the runtime socket with `stat -c %g`. Only called for a
/// non-root console container on a profile that does not use Podman `keep-id`.
pub async fn read_socket_gid(
  socket : String,
  runner : ProgramRunner,
) -> Result[String, String] {
  let output = match
    runner("stat", ["-c", "%g", socket], @launcher.filtered_env(), Some(5000)) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "could not read the runtime socket's group id with `stat -c %g \{socket}`: \{error}. The non-root console container needs that group to open the socket; or run the bootstrap as root.",
      )
  }
  let gid = output.stdout.trim().to_owned()
  if output.exit_code != 0 || !digits_only(gid) {
    let detail = tail_text(command_detail(output), 300)
    return Err(
      "could not read the runtime socket's group id with `stat -c %g \{socket}` (exit \{output.exit_code}\{if detail.length() > 0 { ": " + detail } else { "" }}). The non-root console container needs that group to open the socket; or run the bootstrap as root.",
    )
  }
  Ok(gid)
}

///|
/// Inputs for the console container's environment. Every secret here is minted for
/// this `start` and only ever enters the container environment.
#derive(Eq, Debug)
pub(all) struct ConsoleEnvInput {
  token : String
  mcp_token : String
  profile : @launcher.RuntimeProfile
  session_image : String
  launcher_user : String
  selinux : Bool
  host_home : String
  mcp_registry_mounted : Bool
  mcp_secrets_mounted : Bool
  api_base : String?
  api_style : String?
  /// The local host bridge URL/token; both `None` unless the bridge started. The
  /// token is forwarded by name (never argv) like the console/MCP tokens.
  host_bridge_url : String?
  host_bridge_token : String?
}

///|
/// The exact environment of the `limes-console` container: `serve` with the socket
/// launcher over the mounted socket, the host-visible state root for session binds, the
/// console's internal URL/token for the gateway lease, the provider key path and the
/// audit ledger under `/state`. No `LIMES_LAUNCHER_CMD` (the socket launcher is not a
/// CLI launcher).
pub fn console_container_env(
  input : ConsoleEnvInput,
) -> Array[(String, String)] {
  let env : Array[(String, String)] = [
    ("LIMES_HOME", console_state_target),
    ("LIMES_UI_DIST", console_ui_target),
    ("LIMES_CONSOLE_LISTEN", console_internal_listen),
    ("LIMES_CONSOLE_TOKEN", input.token),
    ("LIMES_LAUNCHER", "socket"),
    ("LIMES_LAUNCHER_PROFILE", input.profile.as_str()),
    ("LIMES_LAUNCHER_SOCKET", console_socket_target),
    ("LIMES_LAUNCHER_HOST_HOME", input.host_home),
    ("LIMES_LAUNCHER_IMAGE", input.session_image),
    ("LIMES_LAUNCHER_NETWORK", console_network_name),
    ("LIMES_LAUNCHER_MCP_INTERNAL_URL", console_internal_url),
    ("LIMES_MCP_INTERNAL_TOKEN", input.mcp_token),
    ("LIMES_PROVIDER_KEY_FILE", console_provider_key_target),
    ("LIMES_AUDIT_FILE", console_audit_target),
    ("LIMES_LAUNCHER_USER", input.launcher_user),
    ("LIMES_LAUNCHER_SELINUX", if input.selinux { "on" } else { "off" }),
  ]
  match input.api_base {
    Some(value) => env.push(("LIMES_LAUNCHER_API_BASE", value))
    None => ()
  }
  match input.api_style {
    Some(value) => env.push(("LIMES_LAUNCHER_API_STYLE", value))
    None => ()
  }
  if input.mcp_registry_mounted {
    env.push((console_mcp_config_file_var, console_mcp_registry_target))
  }
  if input.mcp_secrets_mounted {
    env.push((console_mcp_secrets_dir_var, console_mcp_secrets_target))
  }
  // The local-only host bridge reaches the console container only when `start`
  // actually brought the bridge up; both halves are required.
  match (input.host_bridge_url, input.host_bridge_token) {
    (Some(url), Some(token)) =>
      for pair in bridge_container_env_pairs(url, token) {
        env.push(pair)
      }
    _ => ()
  }
  env
}

///|
/// The console container's three ownership labels, in a stable order.
pub fn console_container_labels() -> Array[(String, String)] {
  [
    (console_app_label, console_app_value),
    (console_role_label, console_role_value),
    (console_managed_by_label, console_managed_by_value),
  ]
}

///|
fn owned_labels_problem(labels : Map[String, String]) -> String? {
  let missing : Array[String] = []
  for pair in console_container_labels() {
    if labels.get(pair.0) != Some(pair.1) {
      missing.push("\{pair.0}=\{pair.1}")
    }
  }
  if missing.length() == 0 {
    None
  } else {
    Some(
      "it does not carry this entry's labels (missing \{missing.join(", ")})",
    )
  }
}

///|
pub fn console_labels_owned(labels : Map[String, String]) -> Bool {
  owned_labels_problem(labels) is None
}

///|
/// Everything `start` needs to run the console container, built from config.json and
/// the preflight checks (socket, images, key, tokens).
#derive(Eq, Debug)
pub(all) struct ConsoleRunSpec {
  command : String
  name : String
  image : String
  network : String
  network_alias : String
  port : Int32
  user : String
  group_add : String?
  userns_keep_id : Bool
  selinux : Bool
  home : String
  config_dir : String
  socket : String
  mcp_registry_source : String?
  mcp_secrets_source : String?
  env : Array[(String, String)]
}

///|
/// Mount a host path at a container path with the launcher's `bind_mount` rules
/// (`read_only`, SELinux `:z`).
pub fn console_bind(
  source : String,
  target : String,
  read_only : Bool,
  selinux : Bool,
) -> String {
  @launcher.bind_mount(source, target, read_only, selinux)
}

///|
/// The complete `run` argument vector (without the runtime command itself, which is
/// `spec.command`): name, three labels, network/alias, loopback port publishing, user
/// and group/namespace options, the state/config/socket mounts, optional MCP mounts,
/// `-e NAME=VALUE` for every env entry, and the image last.
pub fn console_run_argv(spec : ConsoleRunSpec) -> Array[String] {
  let args : Array[String] = ["run", "-d", "--name", spec.name]
  for pair in console_container_labels() {
    args.push("--label")
    args.push(pair.0 + "=" + pair.1)
  }
  args.push("--network")
  args.push(spec.network)
  args.push("--network-alias")
  args.push(spec.network_alias)
  args.push("-p")
  args.push("127.0.0.1:\{spec.port}:\{console_internal_port}")
  args.push("--user")
  args.push(spec.user)
  match spec.group_add {
    Some(gid) => {
      args.push("--group-add")
      args.push(gid)
    }
    None => ()
  }
  if spec.userns_keep_id {
    args.push("--userns=keep-id")
  }
  args.push("-v")
  args.push(console_bind(spec.home, console_state_target, false, spec.selinux))
  args.push("-v")
  args.push(
    console_bind(spec.config_dir, console_config_target, true, spec.selinux),
  )
  args.push("-v")
  args.push(console_bind(spec.socket, console_socket_target, true, false))
  match spec.mcp_registry_source {
    Some(source) => {
      args.push("-v")
      args.push(
        console_bind(source, console_mcp_registry_target, true, spec.selinux),
      )
    }
    None => ()
  }
  match spec.mcp_secrets_source {
    Some(source) => {
      args.push("-v")
      args.push(
        console_bind(source, console_mcp_secrets_target, true, spec.selinux),
      )
    }
    None => ()
  }
  for pair in spec.env {
    args.push("-e")
    if console_env_is_secret(pair.0) {
      // Forwarded from the runtime CLI's child environment, never argv.
      args.push(pair.0)
    } else {
      args.push(pair.0 + "=" + pair.1)
    }
  }
  args.push(spec.image)
  args
}

///|
fn inspect_absent_detail(detail : String) -> Bool {
  let lower = detail.to_lower()
  lower.contains("no such") ||
  lower.contains("not found") ||
  lower.contains("does not exist") ||
  lower.contains("no container with")
}

///|
/// Look up the named container: `Ok(None)` when the runtime reports that no such
/// container exists (or it disappeared), `Ok(Some(info))` when inspect succeeded, and
/// `Err` for any other failure (daemon unreachable, unreadable output, ...).
pub async fn lookup_console_container(
  runner : ProgramRunner,
  command : String,
  name : String,
) -> Result[@launcher.InspectInfo?, String] {
  let output = match
    runner(command, ["inspect", name], @launcher.filtered_env(), Some(15000)) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "could not inspect container \{@core.debug_quote(name)} with \{@core.debug_quote(command)}: \{error}",
      )
  }
  if output.exit_code == 0 {
    match @launcher.parse_inspect(output.stdout) {
      Some(info) => Ok(Some(info))
      None =>
        Err(
          "could not parse `\{command} inspect \{name}` output; expected Docker-style container inspect JSON",
        )
    }
  } else {
    let detail = command_detail(output)
    if inspect_absent_detail(detail) {
      Ok(None)
    } else {
      Err(
        "could not inspect container \{@core.debug_quote(name)} with \{@core.debug_quote(command)} (exit \{output.exit_code}\{if detail.length() > 0 { ": " + tail_text(detail, 500) } else { "" }})",
      )
    }
  }
}

///|
/// Stop (when running) and force-remove the named container. A `stop` failure is not
/// fatal because `rm -f` follows; a failed `rm` is reported. Tokens are redacted from
/// any runtime error text.
pub async fn remove_console_container(
  runner : ProgramRunner,
  command : String,
  name : String,
  running : Bool,
  secrets : Array[String],
) -> Result[Unit, String] {
  if running {
    let _ = runner(
      command,
      ["stop", name],
      @launcher.filtered_env(),
      Some(25000),
    )
  }
  let output = match
    runner(command, ["rm", "-f", name], @launcher.filtered_env(), Some(25000)) {
    Ok(value) => value
    Err(error) =>
      return Err(
        redact_secrets(
          "could not remove container \{@core.debug_quote(name)}: \{error}",
          secrets,
        ),
      )
  }
  if output.exit_code != 0 {
    return Err(
      redact_secrets(
        "could not remove container \{@core.debug_quote(name)} (exit \{output.exit_code}\{if command_detail(output).length() > 0 { ": " + tail_text(command_detail(output), 500) } else { "" }})",
        secrets,
      ),
    )
  }
  Ok(())
}

///|
/// Read the tail of the container's logs (stdout + stderr), with every secret redacted.
/// Best effort: failures return an empty string, never an error.
pub async fn container_logs_tail(
  runner : ProgramRunner,
  command : String,
  name : String,
  secrets : Array[String],
) -> String {
  let output = match
    runner(
      command,
      ["logs", "--tail", "60", name],
      @launcher.filtered_env(),
      Some(15000),
    ) {
    Ok(value) => value
    Err(_) => return ""
  }
  let combined = output.stdout + output.stderr
  let clean = redact_secrets(combined, secrets).trim().to_owned()
  tail_text(clean, 4000)
}

///|
/// Create the network if `network inspect` does not find it; an existing network is
/// reused. A create that races with another creator is accepted when the follow-up
/// inspect succeeds.
pub async fn ensure_console_network(
  runner : ProgramRunner,
  command : String,
  network : String,
) -> Result[Unit, String] {
  let existing = match
    runner(
      command,
      ["network", "inspect", network],
      @launcher.filtered_env(),
      Some(15000),
    ) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "could not inspect network \{@core.debug_quote(network)} with \{@core.debug_quote(command)}: \{error}",
      )
  }
  if existing.exit_code == 0 {
    return Ok(())
  }
  let created = match
    runner(
      command,
      ["network", "create", network],
      @launcher.filtered_env(),
      Some(30000),
    ) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "could not create network \{@core.debug_quote(network)} with \{@core.debug_quote(command)}: \{error}",
      )
  }
  if created.exit_code == 0 {
    return Ok(())
  }
  // Another creator may have won the race; re-inspect before failing.
  let again = match
    runner(
      command,
      ["network", "inspect", network],
      @launcher.filtered_env(),
      Some(15000),
    ) {
    Ok(value) => value
    Err(_) => created
  }
  if again.exit_code == 0 {
    Ok(())
  } else {
    let detail = command_detail(created)
    Err(
      "could not create network \{@core.debug_quote(network)} with \{@core.debug_quote(command)} (exit \{created.exit_code}\{if detail.length() > 0 { ": " + tail_text(detail, 500) } else { "" }})",
    )
  }
}

///|
/// Whether the console's `/api/health` body reports `{"ok":true}`.
pub fn health_body_ok(body : String) -> Bool {
  let value = @json.parse(body) catch { _ => return false }
  match value {
    @json.Json::Object(map) =>
      match map.get("ok") {
        Some(@json.Json::True) => true
        _ => false
      }
    _ => false
  }
}

///|
/// The production health probe: `curl -fsS --max-time 2 http://127.0.0.1:<port>/api/health`
/// and a check for `{"ok":true}`. Every failure (curl missing, connection refused,
/// non-2xx) is a `false` so the wait loop keeps polling until its deadline.
pub async fn probe_health_curl(port : Int32) -> Bool {
  let url = "http://127.0.0.1:\{port}/api/health"
  match
    @launcher.run_program(
      "curl",
      ["-fsS", "--max-time", "2", url],
      @launcher.filtered_env(),
      None,
      Some(2500),
    ) {
    Ok(output) => output.exit_code == 0 && health_body_ok(output.stdout)
    Err(_) => false
  }
}

///|
/// The preflight result of `start`: validated config/layout/key, both images, the
/// runtime socket, host identity and SELinux decision, the two fresh tokens, and the
/// exact container run spec.
#derive(Eq, Debug)
pub(all) struct StartPrepared {
  config : ConsoleConfig
  home : String
  config_dir : String
  key_path : String
  socket : String
  identity : ConsoleIdentity
  selinux : Bool
  token : String
  mcp_token : String
  run_spec : ConsoleRunSpec
  env : Array[(String, String)]
}

///|
/// The result of a successful `start` bootstrap.
#derive(Eq, Debug)
pub(all) struct RunningConsole {
  name : String
  port : Int32
  url : String
}

///|
/// How `down` left the console container.
#derive(Eq, Debug)
pub(all) enum DownOutcome {
  Absent
  Removed
}

///|
fn start_preflight_error(
  config : ConsoleConfig,
  image : String,
  console : Bool,
  probe : @launcher.ProbeResult,
) -> String {
  let runtime = config.runtime.as_str()
  let role = if console { "console image" } else { "session image" }
  let image_hint = if console {
    if image == default_console_image {
      "Build the console image with `just console-image` (or `just console-images` for both)."
    } else {
      "Build or pull the console image with `just console-image` (for \{default_console_image}) or `\{runtime} pull \{image}`."
    }
  } else if image == default_image {
    "Build the session image with `just image`."
  } else {
    "Build or pull the session image with `just image` (for \{default_image}) or `\{runtime} pull \{image}`."
  }
  "runtime preflight failed for the configured \{runtime} runtime (command \{@core.debug_quote(config.command)}, \{role} \{@core.debug_quote(image)}): \{compact_probe_message(probe)}\n\nlimes-console start does not fall back to another runtime and does not pull images. Start the runtime and its engine, \{if console { "build the console image with `just console-image` or pull it with `\{runtime} pull \{config.console_image}`" } else { "build the session image with `just image` or pull it with `\{runtime} pull \{config.image}`" }}, or rerun `limes-console setup` to choose another runtime.\n\n\{image_hint}"
}

///|
fn validate_launcher_user_value(value : String) -> Result[Unit, String] {
  if value.length() == 0 {
    return Err("LIMES_LAUNCHER_USER must not be empty")
  }
  for char in value {
    if char == ' ' ||
      char == '\t' ||
      char == '\n' ||
      char == '\r' ||
      char.to_int() < 0x20 ||
      char.to_int() == 0x7f {
      return Err(
        "LIMES_LAUNCHER_USER must be one user spec without spaces or control characters (e.g. `1000:1000`), got \{@core.debug_quote(value)}",
      )
    }
  }
  if value.length() > 128 {
    return Err("LIMES_LAUNCHER_USER is too long: at most 128 bytes")
  }
  Ok(())
}

///|
async fn resolve_mcp_file_source(
  name : String,
  get : (String) -> String?,
  cwd : String,
  platform : String,
) -> Result[String?, String] {
  match non_empty(get, name) {
    None => Ok(None)
    Some(raw) => {
      if !is_absolute_path(raw, platform) {
        return Err(
          "\{name} must be an absolute host path (got \{@core.debug_quote(raw)}); it is mounted read-only into the console container at \{console_mcp_registry_target}",
        )
      }
      let resolved = resolve_path_for(cwd, raw, platform)
      let exists = @fs.exists(resolved) catch { _ => false }
      if !exists {
        return Err(
          "\{name} \{@core.debug_quote(raw)} does not exist (resolved \{resolved})",
        )
      }
      let kind = @fs.kind(resolved) catch { _ => @fs.FileKind::Unknown }
      if kind is @fs.FileKind::Directory {
        return Err(
          "\{name} \{@core.debug_quote(raw)} is a directory, not a registry file",
        )
      }
      Ok(Some(resolved))
    }
  }
}

///|
async fn resolve_mcp_dir_source(
  name : String,
  get : (String) -> String?,
  cwd : String,
  platform : String,
) -> Result[String?, String] {
  match non_empty(get, name) {
    None => Ok(None)
    Some(raw) => {
      if !is_absolute_path(raw, platform) {
        return Err(
          "\{name} must be an absolute host path (got \{@core.debug_quote(raw)}); it is mounted read-only into the console container at \{console_mcp_secrets_target}",
        )
      }
      let resolved = resolve_path_for(cwd, raw, platform)
      let kind = @fs.kind(resolved) catch { _ => @fs.FileKind::Unknown }
      if !(kind is @fs.FileKind::Directory) {
        return Err(
          "\{name} \{@core.debug_quote(raw)} is not a directory (resolved \{resolved})",
        )
      }
      Ok(Some(resolved))
    }
  }
}

///|
/// The testable core of `start` preflight: read config.json, re-validate the layout,
/// require the provider key, resolve and check the runtime socket, probe the runtime
/// with both images (no fallback, no pull), resolve SELinux and the user specs, validate
/// MCP mounts, mint fresh tokens and build the exact `run` spec. It starts nothing.
/// The runner is injected for the tests; `identity` supplies uid/gid/root; `host_selinux`
/// is the host SELinux probe result.
async fn prepare_start_with(
  options : StartOptions,
  get : (String) -> String?,
  cwd : String,
  platform : String,
  runner : ProgramRunner,
  identity~ : ConsoleIdentity = default_console_identity,
  host_selinux~ : Bool = false,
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
  let port = match @core.ListenAddr::parse(config.listen) {
    Ok(listen) => listen.port.to_int()
    Err(_) =>
      return Err(
        "config.json field \"listen\" is not a socket address: \{@core.debug_quote(config.listen)}; rerun `limes-console setup`",
      )
  }
  if port == 0 {
    return Err(
      "config.json listens on port 0, which cannot be published for the console container; rerun `limes-console setup --listen 127.0.0.1:<port>` with a fixed port",
    )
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
  // Resolve the runtime socket: the stored one, else derived from the runtime profile
  // (an older config.json has no socket field).
  let socket = match config.socket {
    Some(stored) => {
      let trimmed = stored.trim().to_owned()
      if trimmed.length() == 0 {
        return Err(
          "config.json field \"socket\" is empty; rerun `limes-console setup` to resolve the runtime socket",
        )
      }
      normalize_socket_path(cwd, trimmed, platform)
    }
    None =>
      match
        resolve_container_socket(
          config.runtime,
          None,
          get,
          cwd,
          identity.is_root(),
          platform,
        ) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
  }
  let socket_exists = @fs.exists(socket) catch { _ => false }
  if !socket_exists {
    return Err(
      "runtime socket \{@core.debug_quote(socket)} does not exist; start the \{config.runtime.as_str()} daemon (or its socket service), or rerun `limes-console setup --socket PATH` to point at the right socket",
    )
  }
  let socket_kind = @fs.kind(socket) catch { _ => @fs.FileKind::Unknown }
  if socket_kind is @fs.FileKind::Directory {
    return Err(
      "runtime socket \{@core.debug_quote(socket)} is a directory, not a Unix socket; point --socket / LIMES_CONSOLE_SOCKET at the runtime's Engine API socket",
    )
  }
  // Probe both images; no fallback, no pull.
  let session_probe = @launcher.probe_runtime(
    config.runtime,
    config.command,
    Some(config.image),
    timeout_ms=@launcher.probe_timeout_ms,
  )
  if !session_probe.ok {
    return Err(
      start_preflight_error(config, config.image, false, session_probe),
    )
  }
  let console_probe = @launcher.probe_runtime(
    config.runtime,
    config.command,
    Some(config.console_image),
    timeout_ms=@launcher.probe_timeout_ms,
  )
  if !console_probe.ok {
    return Err(
      start_preflight_error(config, config.console_image, true, console_probe),
    )
  }
  // SELinux: resolve on the host (so the image needs no SELinux tools) and pass on/off.
  let selinux_mode = match non_empty(get, @launcher.launcher_selinux_var) {
    None => @launcher.SelinuxMode::Auto
    Some(raw) =>
      match @launcher.SelinuxMode::from_name(raw) {
        Some(mode) => mode
        None =>
          return Err(
            "\{@launcher.launcher_selinux_var} must be `auto`, `on` or `off`, got \{@core.debug_quote(raw)}",
          )
      }
  }
  let selinux = @launcher.resolve_selinux(
    config.runtime,
    selinux_mode,
    platform,
    host_selinux,
  )
  // Users. The console container runs as root when the bootstrap is root, else the host
  // uid:gid. Sessions run as LIMES_LAUNCHER_USER (root default 1000:1000).
  let console_user = if identity.is_root() { "0:0" } else { identity.uid_gid() }
  let launcher_user = match non_empty(get, @launcher.launcher_user_var) {
    Some(value) =>
      match validate_launcher_user_value(value) {
        Ok(_) => value
        Err(error) => return Err(error)
      }
    None => if identity.is_root() { "1000:1000" } else { identity.uid_gid() }
  }
  // A non-root console on Docker/Kiri needs the socket's group; Podman keep-id maps the
  // host user instead.
  let group_add : String? = if identity.is_root() ||
    config.runtime is @launcher.RuntimeProfile::Podman {
    None
  } else {
    match identity.socket_gid {
      Some(gid) => Some(gid)
      None =>
        match read_socket_gid(socket, runner) {
          Ok(gid) => Some(gid)
          Err(error) => return Err(error)
        }
    }
  }
  // MCP mounts: absolute host paths, mounted read-only at the container paths `serve`
  // reads from env.
  let mcp_registry = match
    resolve_mcp_file_source(console_mcp_config_file_var, get, cwd, platform) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let mcp_secrets = match
    resolve_mcp_dir_source(console_mcp_secrets_dir_var, get, cwd, platform) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let api_base = non_empty(get, @launcher.launcher_api_base_var)
  let api_style = match non_empty(get, @launcher.launcher_api_style_var) {
    None => None
    Some(style) =>
      if style == "openai" || style == "anthropic" || style == "auto" {
        Some(style)
      } else {
        return Err(
          "\{@launcher.launcher_api_style_var} must be one of `openai`, `anthropic` or `auto` (lower case), got \{@core.debug_quote(style)}",
        )
      }
  }
  // The state home is a bind source and the daemon sees host paths directly, so make
  // sure it exists and pass its real path as LIMES_LAUNCHER_HOST_HOME.
  @fs.mkdir(home, recursive=true, allow_existing=true) catch {
    error =>
      return Err(
        "could not create the console state home \{@core.debug_quote(home)}: \{error.to_string()}",
      )
  }
  let home_real = @fs.realpath(home) catch { _ => home }
  let token = match generate_console_token() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let mcp_token = match generate_console_token() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let env = console_container_env(ConsoleEnvInput::{
    token,
    mcp_token,
    profile: config.runtime,
    session_image: config.image,
    launcher_user,
    selinux,
    host_home: home_real,
    mcp_registry_mounted: mcp_registry is Some(_),
    mcp_secrets_mounted: mcp_secrets is Some(_),
    api_base,
    api_style,
    host_bridge_url: None,
    host_bridge_token: None,
  })
  // Operator labelling, quotas, retention and the file-I/O limits stay
  // environment-driven: the console container is a separate process, so the safe
  // non-secret settings are forwarded explicitly (never a provider key, token or audit
  // path; the audit file is fixed under /state so it stays on the mounted state root).
  for
    name in [
      "LIMES_CONSOLE_TOKEN_USER", "LIMES_MAX_SESSIONS_PER_OWNER", "LIMES_MAX_SPEND_USD_PER_OWNER",
      "LIMES_RETENTION_DAYS", "LIMES_MAX_UPLOAD_BYTES", "LIMES_MAX_SESSION_SOURCE_BYTES",
      "LIMES_MAX_SOURCES", "LIMES_MAX_ARTIFACT_BYTES", "LIMES_MAX_ARTIFACTS", "LIMES_UPLOAD_TTL_SECONDS",
      "LIMES_MAX_PREVIEW_BYTES", "LIMES_MAX_TREE_ENTRIES", "LIMES_MAX_TREE_DEPTH",
      "LIMES_TOOLHOST_URL", "LIMES_TOOL_AUTO_GLOBAL", "LIMES_TOOL_PROPOSALS",
    ] {
    match non_empty(get, name) {
      Some(value) => env.push((name, value))
      None => ()
    }
  }
  let run_spec = ConsoleRunSpec::{
    command: config.command,
    name: console_container_name,
    image: config.console_image,
    network: console_network_name,
    network_alias: console_network_alias,
    port,
    user: console_user,
    group_add,
    userns_keep_id: config.runtime is @launcher.RuntimeProfile::Podman,
    selinux,
    home: home_real,
    config_dir,
    socket,
    mcp_registry_source: mcp_registry,
    mcp_secrets_source: mcp_secrets,
    env,
  }
  Ok(StartPrepared::{
    config,
    home: home_real,
    config_dir,
    key_path,
    socket,
    identity,
    selinux,
    token,
    mcp_token,
    run_spec,
    env,
  })
}

///|
/// The outcome of `start_container_with`: the container is running and healthy.
/// Returns the port and URL; the caller prints the URL and the one-time token.
async fn start_container_with(
  prepared : StartPrepared,
  runner : ProgramRunner,
  probe_health : async (Int32) -> Bool,
  health_timeout_ms~ : Int32 = start_health_timeout_ms,
  health_poll_ms~ : Int32 = 250,
) -> Result[RunningConsole, String] {
  let spec = prepared.run_spec
  let command = spec.command
  let name = spec.name
  let secrets : Array[String] = [prepared.token, prepared.mcp_token]
  // Inspect first: a foreign same-named container is refused before anything is
  // created or removed (the network is not even created).
  let existing = match lookup_console_container(runner, command, name) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match existing {
    Some(info) => {
      let labels = info.labels
      match owned_labels_problem(labels) {
        Some(problem) =>
          return Err(
            "refusing to replace container \{@core.debug_quote(name)}: \{problem}. It is not managed by limes-console; choose another runtime or remove it yourself. Nothing was changed.",
          )
        None => {
          let running = info.running == Some(true)
          match
            remove_console_container(runner, command, name, running, secrets) {
            Ok(_) => ()
            Err(error) => return Err(error)
          }
        }
      }
    }
    None => ()
  }
  // Network: create if missing, reuse if it exists.
  match ensure_console_network(runner, command, spec.network) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  // Run the container.
  let argv = console_run_argv(spec)
  let run_env = console_run_process_env(spec)
  let run_output = match runner(command, argv, run_env, Some(120000)) {
    Ok(value) => value
    Err(error) =>
      return Err(
        redact_secrets(
          "could not start the console container \{@core.debug_quote(name)}: \{error}",
          secrets,
        ),
      )
  }
  if run_output.exit_code != 0 {
    let detail = command_detail(run_output)
    return Err(
      redact_secrets(
        "could not start the console container \{@core.debug_quote(name)} (exit \{run_output.exit_code}\{if detail.length() > 0 { ": " + tail_text(detail, 1000) } else { "" }})",
        secrets,
      ),
    )
  }
  // Wait for /api/health while watching the container.
  match
    wait_for_health_with(
      runner,
      command,
      name,
      spec.port,
      probe_health,
      health_timeout_ms~,
      health_poll_ms~,
    ) {
    Ok(_) => ()
    Err(error) => {
      let logs = container_logs_tail(runner, command, name, secrets)
      let _ = remove_console_container(runner, command, name, true, secrets)
      let with_logs = if logs.length() > 0 {
        error + "\n\n--- last container logs (token redacted) ---\n" + logs
      } else {
        error
      }
      return Err(redact_secrets(with_logs, secrets))
    }
  }
  let url = "http://127.0.0.1:\{spec.port}/"
  Ok(RunningConsole::{ name, port: spec.port, url, })
}

///|
async fn wait_for_health_with(
  runner : ProgramRunner,
  command : String,
  name : String,
  port : Int32,
  probe_health : async (Int32) -> Bool,
  health_timeout_ms~ : Int32 = start_health_timeout_ms,
  health_poll_ms~ : Int32 = 250,
) -> Result[Unit, String] {
  let deadline = @env.now() + health_timeout_ms.to_uint64()
  let mut last_error = "no response"
  while true {
    if probe_health(port) {
      return Ok(())
    }
    match lookup_console_container(runner, command, name) {
      Ok(Some(info)) =>
        if info.running != Some(true) {
          let exit = match info.exit_code {
            Some(code) if code != 0 => ", exit code \{code}"
            _ => ""
          }
          return Err(
            "the console container \{@core.debug_quote(name)} exited before /api/health became ready\{exit}",
          )
        }
      Ok(None) =>
        return Err(
          "the console container \{@core.debug_quote(name)} disappeared while waiting for /api/health",
        )
      Err(error) => last_error = error
    }
    let now = @env.now()
    if now >= deadline {
      break
    }
    let remaining = deadline - now
    let step = if remaining < health_poll_ms.to_uint64() {
      remaining
    } else {
      health_poll_ms.to_uint64()
    }
    if step > 0UL {
      @async.sleep(step.to_int())
    }
  }
  Err(
    "the console did not answer /api/health at http://127.0.0.1:\{port}/api/health within \{health_timeout_ms / 1000}s (last error: \{last_error}). The host needs `curl` for the health probe.",
  )
}

///|
/// The lines `start` prints once the console is healthy: the URL, the one-time token,
/// and the detach/block hint. The token appears exactly once.
pub fn start_success_lines(
  port : Int32,
  token : String,
  detached : Bool,
) -> Array[String] {
  let url = "http://127.0.0.1:\{port}/"
  [
    "URL: \{url}",
    "Token: \{token}",
    "The token is shown once and is not written to disk; paste it into the console page.",
    if detached {
      "limes-console: detached; the container keeps running. Stop and remove it with `limes-console down`."
    } else {
      "limes-console: blocking; press Ctrl-C to stop and remove the container."
    },
  ]
}

///|
/// Block until the console container exits on its own (an error) or a shutdown is
/// requested (stop and remove the container and return Ok). `shutdown_requested` and
/// `poll_interval_ms` are the test seams for SIGINT/SIGTERM and the poll cadence.
async fn wait_for_console_with(
  prepared : StartPrepared,
  runner : ProgramRunner,
  shutdown_requested : () -> Bool,
  poll_interval_ms~ : Int32 = start_poll_interval_ms,
) -> Result[Unit, String] {
  let command = prepared.config.command
  let name = console_container_name
  let secrets : Array[String] = [prepared.token, prepared.mcp_token]
  while true {
    if shutdown_requested() {
      let running = match lookup_console_container(runner, command, name) {
        Ok(Some(info)) => info.running == Some(true)
        _ => true
      }
      return remove_console_container(runner, command, name, running, secrets)
    }
    match lookup_console_container(runner, command, name) {
      Ok(Some(info)) =>
        if info.running != Some(true) {
          let exit = match info.exit_code {
            Some(code) if code != 0 => ", exit code \{code}"
            _ => ""
          }
          let logs = container_logs_tail(runner, command, name, secrets)
          let with_logs = if logs.length() > 0 {
            "\n\n--- last container logs (token redacted) ---\n" + logs
          } else {
            ""
          }
          return Err(
            "the limes-console container stopped before this process was signalled\{exit}; it is left in place for inspection (remove it with `limes-console down`).\{with_logs}",
          )
        }
      Ok(None) =>
        return Err(
          "the limes-console container disappeared before this process was signalled; nothing left to watch",
        )
      Err(error) => return Err(error)
    }
    @async.sleep(poll_interval_ms)
  }
  Err("unreachable")
}

///|
/// The testable core of `down`: read config.json for the runtime command, look up
/// `limes-console`, refuse a foreign same-named container, remove an owned one (stopping
/// it first when running), and treat an absent container as success.
async fn down_with(
  options : DownOptions,
  get : (String) -> String?,
  cwd : String,
  platform : String,
  runner : ProgramRunner,
) -> Result[DownOutcome, String] {
  let config_dir_raw = match
    resolve_config_dir_raw(get, options.config_dir, platform) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let config_dir = resolve_path_for(cwd, config_dir_raw, platform)
  let config_path = config_file_path(config_dir, platform)
  let config = match load_config_file(config_path, platform) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let command = config.command
  let name = console_container_name
  let existing = match lookup_console_container(runner, command, name) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match existing {
    None => Ok(DownOutcome::Absent)
    Some(info) =>
      match owned_labels_problem(info.labels) {
        Some(problem) =>
          Err(
            "refusing to remove container \{@core.debug_quote(name)}: \{problem}. Only a console container created by limes-console (labels app.kubernetes.io/name=limes, limes/console-role=console, limes/console-managed-by=limes-console) is removed; session containers and foreign containers are never touched.",
          )
        None => {
          let running = info.running == Some(true)
          match remove_console_container(runner, command, name, running, []) {
            Ok(_) => Ok(DownOutcome::Removed)
            Err(error) => Err(error)
          }
        }
      }
  }
}

///|
async fn run_down(options : DownOptions) -> Result[Unit, String] {
  let get = fn(name : String) -> String? { @env.get_env_var(name) }
  let platform = @launcher.host_platform()
  let cwd = current_working_dir()
  // Stop the local host bridge recorded in <home>/host-bridge.json first (best
  // effort, even when the console container is absent), then remove the container.
  let outcome = match
    down_all_with(
      options, get, cwd, platform, run_program_default, run_program_default,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match outcome {
    DownOutcome::Absent =>
      print_line("limes-console: not running (no such container)") catch {
        _ => ()
      }
    DownOutcome::Removed => {
      print_line("limes-console: removed") catch {
        _ => ()
      }
      print_line("Session containers and state files were left untouched.") catch {
        _ => ()
      }
    }
  }
  Ok(())
}

///|
async fn run_start(options : StartOptions) -> Result[Unit, String] {
  let get = fn(name : String) -> String? { @env.get_env_var(name) }
  let platform = @launcher.host_platform()
  let cwd = current_working_dir()
  let open_wanted = should_open_browser(
    options.no_open,
    @env.get_env_var(no_browser_var),
  )
  let identity = match detect_console_identity(run_program_default) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let host_selinux = @launcher.detect_host_selinux()
  let prepared = match
    prepare_start_with(
      options,
      get,
      cwd,
      platform,
      run_program_default,
      identity~,
      host_selinux~,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // Before the console container exists: mint a fresh bridge token and bring up
  // the local host bridge. A bridge failure is a warning and continuation without
  // it; the console container gets LIMES_HOST_BRIDGE_URL/TOKEN only when it started.
  let executable = current_executable_path(cwd, get, platform)
  let (prepared, bridge) = match
    start_bridge_for_start(
      prepared, get, executable, spawn_bridge_orphan, probe_bridge_health, run_program_default,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let started = match
    start_container_with(prepared, run_program_default, probe_health_curl) {
    Ok(value) => value
    Err(error) => {
      // A failed start must not leave its bridge behind (detach was never reached).
      stop_bridge_for_start(bridge, run_program_default)
      return Err(error)
    }
  }
  for line in start_success_lines(started.port, prepared.token, options.detach) {
    print_line(line) catch {
      _ => ()
    }
  }
  if options.detach {
    return Ok(())
  }
  if open_wanted {
    open_browser(started.url) catch {
      _ => ()
    }
  }
  let wait_result = wait_for_console_with(prepared, run_program_default, fn() -> Bool {
    limes_console_shutdown_requested() != 0
  })
  // Foreground start stops the bridge it started on exit/SIGINT/SIGTERM.
  finish_start_bridge(options.detach, bridge, run_program_default)
  match wait_result {
    Ok(_) => {
      print_line("limes-console: stopped") catch {
        _ => ()
      }
      Ok(())
    }
    Err(error) => Err(error)
  }
}
