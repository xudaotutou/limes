///|
/// The local backend: one agent container and one gateway sidecar per session through
/// the operator's own runtime command (podman by default; docker/kiri profiles use
/// that CLI's argv shape). The provider key reaches the gateway's runtime environment
/// only; the agent never sees it.

///|
pub(all) struct LocalLauncher {
  settings : LauncherSettings
  home : String
  audit_file : String
}

///|
/// The default host audit ledger: \`<home>/audit/usage.jsonl\`. It is the same file the
/// console's spend quota reads when \`LIMES_AUDIT_FILE\` is unset, and the local launcher
/// mounts its directory at /audit in the gateway container.
pub fn default_audit_file(home : String) -> String {
  join_path(join_path(home, "audit"), "usage.jsonl")
}

///|
/// Resolve the console's audit ledger host path: \`LIMES_AUDIT_FILE\` when set and
/// non-blank, otherwise \`<home>/audit/usage.jsonl\`. Mirrors \`console/core\`'s
/// \`Config.audit_file\` rule so the gateway writes the file the spend quota reads.
pub fn resolve_local_audit_file(home : String, configured : String?) -> String {
  match configured {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() > 0 {
        trimmed
      } else {
        default_audit_file(home)
      }
    }
    None => default_audit_file(home)
  }
}

///|
/// Turn the configured audit ledger path into an absolute host path. A relative
/// \`LIMES_AUDIT_FILE\` is resolved against the console's working directory, which is how
/// the console itself reads it; the gateway container needs an absolute bind-mount source.
pub fn resolve_local_audit_path(
  configured : String,
  cwd : String?,
  platform : String,
) -> Result[String, String] {
  let clean = strip_windows_extended_prefix(configured.trim().to_owned())
  if clean.length() == 0 {
    return Err(
      "the local audit ledger path is empty; set \{audit_file_var} to an absolute host path or leave it unset for <home>/audit/usage.jsonl",
    )
  }
  if is_absolute_path(clean, platform) {
    Ok(clean)
  } else {
    match cwd {
      Some(dir) => Ok(join_path_for(dir, clean, platform))
      None =>
        Err(
          "\{audit_file_var} is relative (\{debug_quote(clean)}) and the current working directory is unknown; use an absolute host path for a local launch",
        )
    }
  }
}

///|
pub fn LocalLauncher::new(
  settings : LauncherSettings,
  home : String,
) -> LocalLauncher {
  let audit_file = resolve_local_audit_file(
    home,
    @env.get_env_var(audit_file_var),
  )
  { settings, home, audit_file, }
}

///|
/// Construct a local launcher with an explicit host audit ledger path. \`new\` resolves
/// \`LIMES_AUDIT_FILE\` (or the default under \`home\`) like \`serve\` does; this constructor
/// is for callers that already have the path, and for tests that must not depend on the
/// process environment.
pub fn LocalLauncher::new_with_audit_file(
  settings : LauncherSettings,
  home : String,
  audit_file : String,
) -> LocalLauncher {
  { settings, home, audit_file, }
}

///|
fn command_error(command : String, error : String) -> String {
  "could not run \{debug_quote(command)} (set \{launcher_cmd_var} if the container runtime is not on PATH): \{error}"
}

///|
async fn ensure_dir(path : String) -> Result[Unit, String] {
  let created = try {
    @fs.mkdir(path, recursive=true, allow_existing=true)
    true
  } catch {
    error => return Err("could not create \{path}: \{error}")
  }
  if created {
    Ok(())
  } else {
    Err("could not create \{path}")
  }
}

///|
async fn realpath(path : String) -> Result[String, String] {
  Ok(@fs.realpath(path)) catch {
    error => Err("could not resolve \{path}: \{error}")
  }
}

///|
/// The owner specs a root-run console hands to the container-writable host directories:
/// the agent's configured user spec for the session/ephemeral dirs, and the image's
/// default user for the audit dir (the gateway sidecar never takes \`--user\`). The
/// console runs as root in this path, so chown is permitted; both specs are passed to
/// chown, never to a shell.
fn root_ownership(user : String) -> Result[(String, String), String] {
  let spec = user.trim().to_owned()
  if spec.length() == 0 ||
    spec.has_prefix("-") ||
    contains_control(spec) ||
    contains_whitespace(spec) {
    return Err(
      "running limes-console as root cannot hand the session directories to \{launcher_user_var}=\{debug_quote(user)}: chown needs a user spec such as 1000:1000 or 0:0. Use a numeric uid:gid, or run the console as the same non-root user.",
    )
  }
  Ok((spec, gateway_default_user))
}

///|
/// Whether the console process is root on Linux. A root-run console creates host
/// directories owned by root; container processes may run as another user (for example
/// 1000), so the launcher hands the writable directories to the container users. Other
/// platforms keep their existing behavior.
async fn host_is_root() -> Bool {
  if host_platform() != "linux" {
    return false
  }
  match run_program("id", ["-u"], filtered_env(), None, None) {
    Ok(output) => output.exit_code == 0 && output.stdout.trim() == "0"
    Err(_) => false
  }
}

///|
/// chown one or more host paths to \`owner\`. Never invoked for a non-root console. The
/// error names the paths and owner (never a secret) and tells the operator how to fix it.
/// With \`recursive\` the tree is walked without dereferencing symlinks (\`-R -h\`): a
/// symlink inside the agent-writable ephemeral workspace must never make a root chown
/// touch a path outside that workspace.
async fn chown_paths(
  owner : String,
  paths : Array[String],
  reason : String,
  recursive : Bool,
) -> Result[Unit, String] {
  if paths.length() == 0 {
    return Ok(())
  }
  let args : Array[String] = []
  if recursive {
    args.push("-R")
    args.push("-h")
  }
  args.push(owner)
  for path in paths {
    args.push(path)
  }
  let output = match run_program("chown", args, filtered_env(), None, None) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "could not run chown to give \{paths.join(", ")} to \{owner} (\{reason}): \{error}. Use a LIMES_LAUNCHER_USER the host understands (for example 1000:1000), or run the console as that user instead of root.",
      )
  }
  if output.exit_code == 0 {
    return Ok(())
  }
  let stderr = output.stderr.trim().to_owned()
  let stdout = output.stdout.trim().to_owned()
  let detail = if stderr.length() > 0 {
    tail(stderr, 500)
  } else {
    tail(stdout, 500)
  }
  Err(
    "could not give \{paths.join(", ")} to \{owner} (\{reason}): chown exited \{output.exit_code}: \{detail}. Use a LIMES_LAUNCHER_USER the host understands (for example 1000:1000), or run the console as that user instead of root.",
  )
}

///|
/// When the console runs as root (Linux), give the directories a container writes to the
/// users those containers run as: the session directory and the ephemeral tree to the
/// agent's \`LIMES_LAUNCHER_USER\`, and the audit directory (plus an existing ledger file)
/// to the image's default user, which is what the gateway sidecar keeps. This makes a
/// root-run console provision the same ownership as a console run by that non-root user.
/// The ephemeral tree is chowned recursively because the socket launcher seeds
/// \`ephemeral/<session>/work\` from the workspace as root before this runs; the agent
/// (usually uid 1000) must be able to write in its working copy. The session directory
/// stays non-recursive: the agent owns the files it creates there, and only the directory
/// has to be writable by it. Non-root consoles do nothing here: their uid already owns the
/// directories.
async fn apply_root_ownership(
  settings : LauncherSettings,
  state_dir : String,
  ephemeral : String,
  audit : AuditMount,
) -> Result[Unit, String] {
  if !host_is_root() {
    return Ok(())
  }
  let (agent_owner, gateway_owner) = match root_ownership(settings.user) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match
    chown_paths(
      agent_owner,
      [state_dir],
      "the agent container runs as \{agent_owner} and writes the session record and ephemeral workspace",
      false,
    ) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match
    chown_paths(
      agent_owner,
      [ephemeral],
      "the agent container runs as \{agent_owner} and writes the ephemeral workspace; the socket launcher seeds ephemeral/<session>/work from the workspace",
      true,
    ) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let audit_paths : Array[String] = [audit.host_dir]
  let audit_file_is_regular = try (@fs.kind(audit.host_file) is Regular) catch {
    _ => false
  }
  if audit_file_is_regular {
    audit_paths.push(audit.host_file)
  }
  chown_paths(
    gateway_owner,
    audit_paths,
    "the gateway container runs as the image default user \{gateway_owner} and writes the usage ledger",
    false,
  )
}

///|
/// Read the provider key for the gateway. Its value never appears in an error.
async fn gateway_key(settings : LauncherSettings) -> Result[String, String] {
  if settings.provider_lease {
    return Ok("")
  }
  match settings.provider_key_file {
    None =>
      Err(
        "no provider key file is configured; set \{provider_key_file_var} (the gateway container needs it, the agent container never receives it)",
      )
    Some(path) => {
      let text = @fs.read_text(path) catch {
        error =>
          return Err(
            "could not read the provider key file \{path} (set \{provider_key_file_var}): \{rust_io_detail(error.to_string())}",
          )
      }
      let key = text.trim().to_owned()
      if key.length() == 0 {
        Err(
          "the provider key file \{path} is empty (set \{provider_key_file_var} or remove LIMES_LAUNCHER=local)",
        )
      } else {
        Ok(key)
      }
    }
  }
}

///|
async fn local_run(
  command : String,
  args : Array[String],
  env : Map[String, String],
  stdin_data : String?,
) -> Result[CommandOutput, String] {
  match run_program(command, args, env, stdin_data, None) {
    Ok(output) => Ok(output)
    Err(error) => Err(command_error(command, error))
  }
}

///|
fn first_runtime_id(stdout : String, fallback_name : String) -> String {
  let trimmed = stdout.trim().to_owned()
  let first = match trimmed.find("\n") {
    Some(index) => trimmed[0:index].trim().to_owned()
    None => trimmed
  }
  if first.length() == 0 {
    fallback_name
  } else {
    first
  }
}

///|
async fn remove_started(command : String, ids : Array[String]) -> Unit {
  if ids.length() == 0 {
    return
  }
  match local_run(command, remove_arguments(ids), filtered_env(), None) {
    Ok(_) => ()
    Err(_) => ()
  }
}

///|
/// True when a container with this name already exists. An inspect that exits
/// non-zero (the runtime's "no such object") is "absent"; a runtime that cannot be
/// executed is an error, not "absent".
async fn container_exists(
  command : String,
  name : String,
) -> Result[Bool, String] {
  let output = match
    local_run(command, inspect_arguments(name), filtered_env(), None) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  Ok(output.exit_code == 0)
}

///|
/// Preflight the image: inspect first and pull only when missing (default), always
/// pull, or never inspect/pull. A present image is never pulled again on start.
async fn ensure_image(settings : LauncherSettings) -> Result[Unit, String] {
  match settings.pull {
    PullPolicy::Never => Ok(())
    PullPolicy::Always => pull_image(settings)
    PullPolicy::IfMissing => {
      let inspect = match
        local_run(
          settings.command,
          image_inspect_arguments(settings.image),
          filtered_env(),
          None,
        ) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      if inspect.exit_code == 0 {
        Ok(())
      } else {
        pull_image(settings)
      }
    }
  }
}

///|
async fn pull_image(settings : LauncherSettings) -> Result[Unit, String] {
  let output = match
    local_run(
      settings.command,
      image_pull_arguments(settings.image),
      filtered_env(),
      None,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if output.exit_code == 0 {
    Ok(())
  } else {
    Err(
      "could not pull image \{debug_quote(settings.image)}: \{failure_message(settings.command, "pull", output)}",
    )
  }
}

///|
/// The ownership labels every managed local container carries; `label_value` is
/// the DNS-safe session label value (`session_label_value(session)`).
fn expected_labels(label_value : String) -> Array[(String, String)] {
  [
    (app_name_label, app_name),
    (managed_by_label, managed_by),
    (session_label, label_value),
  ]
}

///|
/// Refuse to remove a container that does not carry all three of this console's
/// labels. The message names the manual escape hatch for an old or foreign container.
fn validate_local_labels(
  info : InspectInfo,
  name : String,
  command : String,
  label_value : String,
) -> Result[Unit, String] {
  let labels = expected_labels(label_value)
  let missing : Array[String] = []
  for pair in labels {
    let (key, expected) = pair
    match info.labels.get(key) {
      Some(actual) if actual == expected => ()
      _ => missing.push("\{key}=\{expected}")
    }
  }
  if missing.length() == 0 {
    return Ok(())
  }
  let expected_text = labels
    .map(pair => {
      let (key, expected) = pair
      "\{key}=\{expected}"
    })
    .join(", ")
  let kind = if info.labels.length() == 0 {
    "an old container without this console's labels"
  } else {
    "a container another controller owns that does not carry this console's labels"
  }
  Err(
    "refusing to remove \{debug_quote(name)}: it is \{kind} (expected \{expected_text}); a container this console did not start is not ours to stop. If you are sure it is stale, remove it manually with `\{command} rm -f \{name}`.",
  )
}

///|
async fn inspect_for_stop(
  command : String,
  name : String,
) -> Result[InspectInfo?, String] {
  let output = match
    local_run(command, inspect_arguments(name), filtered_env(), None) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if output.exit_code != 0 {
    let stderr = output.stderr.trim().to_owned()
    let lower = stderr.to_lower()
    if stderr.length() == 0 ||
      lower.contains("no such") ||
      lower.contains("not found") ||
      lower.contains("no container") ||
      lower.contains("does not exist") {
      return Ok(None)
    }
    return Err(
      "could not inspect container \{debug_quote(name)}: \{tail(stderr, 2000)}",
    )
  }
  match parse_inspect(output.stdout) {
    Some(info) => Ok(Some(info))
    None =>
      Err(
        "could not verify container \{debug_quote(name)}: inspect returned no readable container state; refusing to remove it. Remove it manually with `\{command} rm -f \{name}` if it is stale.",
      )
  }
}

///|
/// Start one agent container and its gateway sidecar. Returns once the runtime
/// accepted both containers and the launch was recorded; a partial start is removed
/// by the captured container ID before the error is returned.
pub async fn LocalLauncher::start(
  self : LocalLauncher,
  spec : SessionSpec,
) -> Result[SessionHandle, String] {
  // 1. Decide and validate the id first: nothing on disk, no command, until the name
  //    is known to be one ordinary path component.
  let session = match spec.session {
    Some(id) =>
      match validate_session_id(id) {
        Ok(_) => id
        Err(error) => return Err("invalid session id: \{error}")
      }
    None => generate_session_id()
  }
  match validate_session_id(session) {
    Err(error) =>
      return Err(
        "generated session id \{debug_quote(session)} is invalid: \{error}",
      )
    Ok(_) => ()
  }
  if spec.task.trim().length() == 0 {
    return Err("a session needs a non-blank task")
  }
  // 2. Host directories: the workspace seed and the session record, outside it.
  match ensure_dir(self.home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let home = match realpath(self.home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // Skills live host-owned under <home>/skills and are mounted read-only at /skills.
  let skills = join_path(home, "skills")
  match ensure_dir(skills) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let sessions_root = join_path(home, "sessions")
  match ensure_dir(sessions_root) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let state_dir = join_path(sessions_root, session)
  match ensure_dir(state_dir) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let workspace = match spec.workspace {
    Some(path) => {
      match ensure_dir(path) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      path
    }
    None => {
      let path = join_path(join_path(home, "workspaces"), session)
      match ensure_dir(path) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      path
    }
  }
  let workspace = match realpath(workspace) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let state_dir = match realpath(state_dir) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let human = join_path(join_path(home, human_root_dir), session)
  match ensure_dir(human) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let ephemeral = join_path(join_path(home, "ephemeral"), session)
  match ensure_dir(ephemeral) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // 2a. The audit ledger: the console reads <home>/audit/usage.jsonl (or a custom
  //     LIMES_AUDIT_FILE), so the gateway must write that exact file. Its directory is
  //     mounted read-write at /audit in the gateway container only; the mount must not
  //     expose the console home (the gateway never receives the state volume).
  let platform = host_platform()
  let audit_host_file = match
    resolve_local_audit_path(self.audit_file, @env.current_dir(), platform) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let audit_plan = match audit_mount(audit_host_file, platform) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match ensure_dir(audit_plan.host_dir) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let audit_dir = match realpath(audit_plan.host_dir) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if !audit_dir_allowed(audit_dir, home, platform) {
    let audit_root = join_path(home, "audit")
    // A directory strictly inside the home (but not under <home>/audit) is the
    // dangerous case: mounting <home>/sessions or <home>/ephemeral rw at /audit would
    // hand the gateway session records or workspaces. Name that rule separately from
    // the home/ancestor case.
    let inside_home = path_is_same_or_ancestor(home, audit_dir, platform) &&
      !path_is_same_or_ancestor(audit_dir, home, platform)
    if inside_home {
      return Err(
        "the local audit ledger directory \{debug_quote(audit_dir)} is inside LIMES_HOME (\{debug_quote(home)}) but is not under \{debug_quote(audit_root)}; the gateway container mounts that directory read-write at \{audit_root_in_container}, which would expose console state (session records, ephemeral workspaces, human channels) to the gateway. Keep \{audit_file_var} under \{debug_quote(join_path(audit_root, "usage.jsonl"))} or a subdirectory of \{debug_quote(audit_root)}, or in a directory outside LIMES_HOME. Only LIMES_HOME/audit and its subdirectories are allowed inside the home.",
      )
    }
    return Err(
      "the local audit ledger directory \{debug_quote(audit_dir)} is or contains LIMES_HOME (\{debug_quote(home)}); the gateway container mounts that directory read-write at \{audit_root_in_container}, which would expose the console home and session records to the gateway. Keep \{audit_file_var} in a dedicated directory below LIMES_HOME (the default is \{debug_quote(default_audit_file(home))}) or in its own directory outside the home, and not in an ancestor of LIMES_HOME.",
    )
  }
  let audit = AuditMount::{
    host_file: join_path(
      audit_dir,
      path_basename(audit_plan.host_file, platform),
    ),
    host_dir: audit_dir,
    container_file: audit_plan.container_file,
  }
  // 2b. A root-run console creates root-owned directories; hand the writable ones to
  //     the users the containers run as. A non-root console does nothing here.
  match apply_root_ownership(self.settings, state_dir, ephemeral, audit) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // 2c. Ownership metadata, written before anything runs and never overwritten.
  match spec.owner {
    Some(owner) =>
      match write_owner_if_absent(state_dir, owner) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
    None => ()
  }
  // 3. The gateway's key, read at launch time. Only the runtime child's environment
  //    for the gateway invocation carries it; no argv ever does.
  let key = match gateway_key(self.settings) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let (agent, gateway) = match container_names(session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let label_value = match session_label_value(session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // 4. Resolve SELinux for bind mounts only. auto: Podman always, Docker/Kiri by host.
  let host_selinux = if self.settings.selinux is SelinuxMode::Auto &&
    self.settings.profile != RuntimeProfile::Podman {
    detect_host_selinux()
  } else {
    false
  }
  let selinux = resolve_selinux(
    self.settings.profile,
    self.settings.selinux,
    host_platform(),
    host_selinux,
  )
  // 5. Inspect BOTH container names before starting or pulling anything; either
  //    existing means refuse rather than adopt or overwrite an external container.
  let existing : Array[String] = []
  for candidate in [agent, gateway] {
    let exists = match container_exists(self.settings.command, candidate) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    if exists {
      existing.push(candidate)
    }
  }
  if existing.length() > 0 {
    let existing_name = existing[0]
    return Err(
      "container \{debug_quote(existing_name)} already exists; refusing to adopt a container this console did not start for session \{debug_quote(session)}. If it is stale, remove it manually with `\{self.settings.command} rm -f \{existing_name}`.",
    )
  }
  // 6. Image policy: inspect and pull only when missing, or always/never.
  match ensure_image(self.settings) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // 7. Agent first, then the gateway in its network namespace.
  let agent_args = local_agent_arguments(
    self.settings,
    session,
    workspace,
    home,
    state_dir,
    human,
    ephemeral,
    spec,
    agent,
    label_value,
    selinux,
  )
  let agent_output = match
    local_run(self.settings.command, agent_args, filtered_env(), None) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if agent_output.exit_code != 0 {
    return Err(
      "could not start the agent container: \{failure_message(self.settings.command, "run", agent_output)}",
    )
  }
  let agent_id = first_runtime_id(agent_output.stdout, agent)
  let gateway_args = local_gateway_arguments(
    self.settings,
    gateway,
    agent,
    spec,
    session,
    label_value,
    audit,
    selinux,
  )
  let gateway_env = if self.settings.provider_lease {
    filtered_env()
  } else {
    env_with_key(key)
  }
  let gateway_output = match
    local_run(self.settings.command, gateway_args, gateway_env, None) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if gateway_output.exit_code != 0 {
    // Never leave half a session running, and never touch an external same-name
    // container: rollback removes only the IDs this run captured.
    remove_started(self.settings.command, [agent_id])
    return Err(
      "could not start the gateway container: \{failure_message(self.settings.command, "run", gateway_output)}",
    )
  }
  let gateway_id = first_runtime_id(gateway_output.stdout, gateway)
  // 8. Record the launch before returning. The record is the console's evidence of
  //    who started what; a running session with no record would be an orphan.
  let record = LaunchRecord::{
    ts: now_seconds(),
    session,
    backend: backend_local,
    task: spec.task,
    containers: [agent, gateway],
    owner: spec.owner,
    model_endpoint: Some(model_endpoint_from_settings(self.settings)),
    human_claim: None,
    // The on-disk launch record keeps the Rust serde shape (no runtime field);
    // the profile is carried in the in-memory handle returned to the caller.
    stopped_at: None,
    runtime: None,
    request_id: spec.request_id,
    project_id: spec.project_id,
  }
  match append_launch(self.home, record) {
    Err(error) => {
      remove_started(self.settings.command, [agent_id, gateway_id])
      Err("could not record the launch; the containers were removed: \{error}")
    }
    Ok(_) =>
      Ok(SessionHandle::{
        session,
        backend: backend_local,
        containers: [agent, gateway],
        runtime: Some(self.settings.profile.as_str()),
      })
  }
}

///|
/// Read a local container's state: Running, Exited with its runtime exit code, or
/// Unknown. A runtime that cannot be run or cannot describe the container is Unknown,
/// never a guess. Plain `true`/`false` answers from older inspect formats are
/// accepted as a compatibility fallback.
pub async fn LocalLauncher::status(
  self : LocalLauncher,
  handle : SessionHandle,
) -> Result[SessionStatus, String] {
  if handle.containers.length() == 0 {
    return Ok(SessionStatus::Unknown)
  }
  let name = handle.containers[0]
  let output = match
    run_program(
      self.settings.command,
      inspect_arguments(name),
      filtered_env(),
      None,
      None,
    ) {
    Ok(output) => output
    Err(_) => return Ok(SessionStatus::Unknown)
  }
  if output.exit_code != 0 {
    return Ok(SessionStatus::Unknown)
  }
  match parse_inspect(output.stdout) {
    Some(info) =>
      match info.running {
        Some(true) => Ok(SessionStatus::Running)
        Some(false) =>
          match info.exit_code {
            Some(code) => Ok(SessionStatus::Exited(code))
            None => Ok(SessionStatus::Unknown)
          }
        None => Ok(SessionStatus::Unknown)
      }
    None => {
      let trimmed = output.stdout.trim().to_owned()
      if trimmed == "true" {
        return Ok(SessionStatus::Running)
      }
      if trimmed == "false" {
        let exit_output = match
          run_program(
            self.settings.command,
            inspect_exit_code_arguments(name),
            filtered_env(),
            None,
            None,
          ) {
          Ok(value) => value
          Err(_) => return Ok(SessionStatus::Unknown)
        }
        if exit_output.exit_code != 0 {
          return Ok(SessionStatus::Unknown)
        }
        let parsed_code = @string.parse_int(
          exit_output.stdout.trim().to_owned(),
        ) catch {
          _ => return Ok(SessionStatus::Unknown)
        }
        return Ok(SessionStatus::Exited(parsed_code))
      }
      Ok(SessionStatus::Unknown)
    }
  }
}

///|
/// Stop a local session: inspect each container, verify this console's labels, then
/// remove by the captured container ID. A missing container is already stopped, not
/// an error; a container without the labels is refused with a manual rm -f hint and
/// is never removed.
pub async fn LocalLauncher::stop(
  self : LocalLauncher,
  handle : SessionHandle,
) -> Result[Unit, String] {
  if handle.containers.length() == 0 {
    return Err(
      "session \{debug_quote(handle.session)} has no containers to stop",
    )
  }
  let label_value = match session_label_value(handle.session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let ids : Array[String] = []
  for name in handle.containers {
    match
      (match inspect_for_stop(self.settings.command, name) {
        Ok(value) => value
        Err(error) => return Err(error)
      }) {
      None => () // missing: already gone
      Some(info) => {
        match
          validate_local_labels(info, name, self.settings.command, label_value) {
          Ok(value) => value
          Err(error) => return Err(error)
        }
        match info.id {
          Some(id) if id.length() > 0 => ids.push(id)
          _ =>
            return Err(
              "could not remove \{debug_quote(name)}: inspect reported no container ID; refusing to address it by name. Remove it manually with `\{self.settings.command} rm -f \{name}` if it is stale.",
            )
        }
      }
    }
  }
  if ids.length() == 0 {
    return Ok(())
  }
  let output = match
    local_run(
      self.settings.command,
      remove_arguments(ids),
      filtered_env(),
      None,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if output.exit_code == 0 {
    return Ok(())
  }
  let stderr = output.stderr.trim().to_owned()
  let lower = stderr.to_lower()
  // Stopping a session twice is not an error: the outcome the caller asked for
  // already holds. A real runtime failure is still an error.
  if lower.contains("no such") || lower.contains("not found") {
    return Ok(())
  }
  Err(
    "could not remove the containers for session \{debug_quote(handle.session)}: \{tail(stderr, 2000)}",
  )
}

///|
/// Best-effort local diagnostics: only a non-zero exited code (container logs and
/// runtime diagnostics are not part of this contract; Kubernetes is where kubelet
/// evidence is surfaced).
pub async fn LocalLauncher::diagnose(
  self : LocalLauncher,
  handle : SessionHandle,
) -> Result[SessionDiagnostics?, String] {
  match self.status(handle) {
    Ok(SessionStatus::Exited(code)) =>
      if code != 0 {
        Ok(
          Some(SessionDiagnostics::{
            phase: None,
            exit_code: Some(code),
            containers: [],
            events: [],
          }),
        )
      } else {
        Ok(None)
      }
    Ok(_) => Ok(None)
    Err(_) => Ok(None)
  }
}

///|
/// The session label value: a DNS-1123-safe form of the session id, shared by local
/// container labels and Kubernetes session Pod labels. Defined here (and re-exported
/// against the Pod-name scheme below) so both backends carry the same ownership mark.
pub fn local_session_label_value(session : String) -> Result[String, String] {
  session_label_value(session)
}
