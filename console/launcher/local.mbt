///|
/// The local backend: one agent container and one gateway sidecar per session through
/// the operator's own runtime command (podman by default; docker/kiri profiles use
/// that CLI's argv shape). The provider key reaches the gateway's runtime environment
/// only; the agent never sees it.

///|
pub(all) struct LocalLauncher {
  settings : LauncherSettings
  home : String
}

///|
pub fn LocalLauncher::new(
  settings : LauncherSettings,
  home : String,
) -> LocalLauncher {
  { settings, home, }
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
/// Read the provider key for the gateway. Its value never appears in an error.
async fn gateway_key(settings : LauncherSettings) -> Result[String, String] {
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
  // 2b. Ownership metadata, written before anything runs and never overwritten.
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
    label_value,
  )
  let gateway_output = match
    local_run(self.settings.command, gateway_args, env_with_key(key), None) {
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
