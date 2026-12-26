///|
/// The socket launcher: one agent container and one gateway sidecar per session,
/// created and started through the Docker-compatible Engine API on a Unix socket
/// (Kiri, Docker or Podman, selected by `LIMES_LAUNCHER_PROFILE`). The console image
/// carries `curl` for the HTTP transport; no runtime CLI is involved. The socket gives
/// the console effective control of the local runtime (the documented single-operator
/// trust model).

///|
/// One Docker Engine API request. `body` is sent on stdin to curl, never on argv,
/// so a provider key inside a container-create body cannot appear in `ps`.
pub(all) struct SocketRequest {
  verb : String
  path : String
  body : String?
}

///|
pub(all) struct SocketResponse {
  status : Int32
  body : String
}

///|
/// The Docker API transport seam. `new` installs the curl transport over the
/// configured Unix socket; tests inject a fake exchange to exercise the complete
/// lifecycle offline.
pub(all) struct SocketLauncher {
  settings : LauncherSettings
  home : String
  audit_file : String
  exchange : async (SocketRequest) -> Result[SocketResponse, String]
}

///|
fn socket_backend_path(settings : LauncherSettings) -> Result[String, String] {
  match settings.socket_path {
    Some(raw) => {
      let path = raw.trim().to_owned()
      if path.length() == 0 {
        Err(
          "\{launcher_socket_var} is empty: point it at the Docker Engine API Unix socket (usually /var/run/docker.sock)",
        )
      } else {
        Ok(path)
      }
    }
    None => Ok(default_socket_path)
  }
}

///|
/// The host-visible directory that the console sees as `home`. All bind sources are
/// derived from it: the daemon resolves bind source paths on its own host filesystem,
/// where the container's `/state` does not exist.
fn socket_host_home(settings : LauncherSettings) -> Result[String, String] {
  let raw = match settings.host_home {
    Some(value) => value.trim().to_owned()
    None => ""
  }
  if raw.length() == 0 {
    return Err(
      "\{launcher_host_home_var} is required for the socket launcher: set it to the host-visible directory that this console sees as \{state_root_in_container}",
    )
  }
  let platform = host_platform()
  if !is_absolute_path(raw, platform) || is_root_path(raw, platform) {
    return Err(
      "\{launcher_host_home_var} must be an absolute, non-root host directory, got \{debug_quote(raw)}",
    )
  }
  let mut clean = raw
  while clean.length() > 1 && (clean.has_suffix("/") || clean.has_suffix("\\")) {
    clean = clean[0:clean.length() - 1].to_owned()
  }
  Ok(clean)
}

///|
/// Map one console-visible state path to the daemon-visible host path.
fn socket_map_host_path(
  path : String,
  home_real : String,
  host_home : String,
) -> Result[String, String] {
  if path == home_real {
    Ok(host_home)
  } else if path.has_prefix(home_real + "/") {
    Ok(host_home + path[home_real.length():].to_owned())
  } else {
    Err(
      "the socket launcher can only map paths under the console state root (\{debug_quote(home_real)}); got \{debug_quote(path)}. Set \{audit_file_var} under <home>/audit or use a session workspace under the state root.",
    )
  }
}

///|
fn socket_percent_char(c : Char) -> String {
  match c {
    'A'..<='Z' | 'a'..<='z' | '0'..<='9' | '-' | '_' | '.' | '~' =>
      c.to_string()
    '/' => "%2F"
    ':' => "%3A"
    '@' => "%40"
    ' ' => "%20"
    '+' => "%2B"
    '?' => "%3F"
    '#' => "%23"
    '&' => "%26"
    '%' => "%25"
    _ => "%25"
  }
}

///|
/// Percent-encode a Docker API path segment or query value. Unreserved ASCII stays
/// literal; the Docker-relevant reserved characters are spelled out.
pub fn socket_percent_encode(value : String) -> String {
  let buf = StringBuilder()
  for c in value.iter() {
    buf.write_string(socket_percent_char(c))
  }
  buf.to_string()
}

///|
fn socket_env_json(entries : Array[(String, String)]) -> Json {
  let arr : Array[Json] = []
  for entry in entries {
    let (name, value) = entry
    arr.push(Json::string(name + "=" + value))
  }
  Json::array(arr)
}

///|
fn socket_gateway_env_json(entries : Array[Env]) -> Json {
  let pairs : Array[(String, String)] = []
  for entry in entries {
    match entry.value {
      EnvValue::Literal(value) => pairs.push((entry.name, value))
      EnvValue::Inherited | EnvValue::Secret(_) => ()
    }
  }
  socket_env_json(pairs)
}

///|
fn socket_labels_json(label_value : String) -> Json {
  let labels : Map[String, Json] = Map([])
  labels.set(app_name_label, Json::string(app_name))
  labels.set(session_label, Json::string(label_value))
  labels.set(managed_by_label, Json::string(managed_by))
  Json::object(labels)
}

///|
fn socket_binds_json(binds : Array[String]) -> Json {
  let arr : Array[Json] = []
  for bind in binds {
    arr.push(Json::string(bind))
  }
  Json::array(arr)
}

///|
fn socket_json_string_array(values : Array[String]) -> Json {
  let arr : Array[Json] = []
  for value in values {
    arr.push(Json::string(value))
  }
  Json::array(arr)
}

///|
/// Agent container create body. The provider key is not an argument here at all.
/// `userns_keep_id` is true only for a rootless Podman console (profile Podman and the
/// console process non-root); rootful Podman rejects `keep-id`, and Docker/Kiri never use it.
fn socket_agent_create_body(
  settings : LauncherSettings,
  session : String,
  spec : SessionSpec,
  host_home : String,
  workspace : String,
  human : String,
  state_dir : String,
  ephemeral : String,
  label_value : String,
  selinux : Bool,
  userns_keep_id : Bool,
) -> Json {
  let binds : Array[String] = [
    bind_mount(workspace, workdir_in_container, true, selinux),
    bind_mount(host_home, state_root_in_container, true, selinux),
    bind_mount(
      state_dir,
      "\{state_root_in_container}/sessions/\{session}",
      false,
      selinux,
    ),
    bind_mount(
      ephemeral,
      "\{state_root_in_container}/ephemeral/\{session}",
      false,
      selinux,
    ),
    bind_mount(human, human_root_in_container, true, selinux),
    bind_mount(
      join_path(host_home, "skills"),
      skills_root_in_container,
      true,
      selinux,
    ),
  ]
  let host_config : Map[String, Json] = {
    "Binds": socket_binds_json(binds),
    "ReadonlyRootfs": Json::boolean(true),
    "CapDrop": Json::array([Json::string("ALL")]),
    "SecurityOpt": Json::array([Json::string("no-new-privileges:true")]),
    "PidsLimit": json_int(256),
    "Memory": json_int(1073741824),
    "NanoCpus": json_int(1000000000),
    "Tmpfs": Json::object({ "/tmp": Json::string("rw,size=64m") }),
  }
  // Rootless Podman keeps the invoking user's uid/gid inside the container (the same
  // `--userns=keep-id` the legacy local argv adds); Docker/Kiri and rootful Podman omit
  // the field. The agent keeps `User: settings.user` either way.
  if userns_keep_id {
    host_config["UsernsMode"] = Json::string("keep-id")
  }
  match settings.network {
    Some(network) if network.trim().length() > 0 =>
      host_config["NetworkMode"] = Json::string(network.trim().to_owned())
    _ => ()
  }
  let command : Array[String] = ["run", "--session", session]
  // Person-initiated continuation only: `--resume` makes the host add the factual
  // recovery briefing for this session and include the new task. Never set automatically.
  if spec.resume {
    command.push("--resume")
  }
  command.push(spec.task)
  Json::object({
    "Image": Json::string(settings.image),
    "User": Json::string(settings.user),
    "Cmd": socket_json_string_array(command),
    "Env": socket_env_json(agent_environment(spec, session)),
    "Labels": socket_labels_json(label_value),
    "HostConfig": Json::object(host_config),
  })
}

///|
fn socket_gateway_create_body(
  settings : LauncherSettings,
  spec : SessionSpec,
  key : String,
  label_value : String,
  agent_name : String,
  audit_host_dir : String,
  audit_container_file : String,
  selinux : Bool,
  userns_keep_id : Bool,
) -> Json {
  let env = gateway_environment(
    settings,
    spec,
    EnvValue::Literal(key),
    spec.session.unwrap_or(""),
  )
  env.push(Env::{
    name: audit_file_var,
    value: EnvValue::Literal(audit_container_file),
  })
  let binds : Array[String] = [
    bind_mount(audit_host_dir, audit_root_in_container, false, selinux),
  ]
  let host_config : Map[String, Json] = {
    "Binds": socket_binds_json(binds),
    "NetworkMode": Json::string("container:\{agent_name}"),
    "ReadonlyRootfs": Json::boolean(true),
    "CapDrop": Json::array([Json::string("ALL")]),
    "SecurityOpt": Json::array([Json::string("no-new-privileges:true")]),
    "PidsLimit": json_int(256),
    "Memory": json_int(1073741824),
    "NanoCpus": json_int(1000000000),
    "Tmpfs": Json::object({ "/tmp": Json::string("rw,size=64m") }),
  }
  // Rootless Podman maps the gateway to the host user too, so the gateway can write the
  // host-owned `/audit` ledger; rootful Podman, Docker and Kiri omit the field.
  if userns_keep_id {
    host_config["UsernsMode"] = Json::string("keep-id")
  }
  Json::object({
    "Image": Json::string(settings.image),
    "Entrypoint": socket_json_string_array([gateway_entrypoint]),
    "Env": socket_gateway_env_json(env),
    "Labels": socket_labels_json(label_value),
    "HostConfig": Json::object(host_config),
  })
}

///|
fn socket_parse_curl_output(raw : String) -> Result[SocketResponse, String] {
  match raw.rev_find("\n") {
    Some(index) => {
      let status_text = raw[index + 1:].trim()
      let status = @string.parse_int(status_text.to_owned()) catch {
        _ => return Err("curl returned no readable HTTP status")
      }
      Ok(SocketResponse::{ status, body: raw[0:index].to_owned(), })
    }
    None => Err("curl returned no HTTP status")
  }
}

///|
async fn socket_curl_exchange(
  socket_path : String,
  request : SocketRequest,
) -> Result[SocketResponse, String] {
  let timeout_ms = if request.path.has_prefix("/images/create") {
    300000
  } else {
    35000
  }
  let max_time = (timeout_ms / 1000).to_string()
  let args : Array[String] = [
    "-q",
    "-sS",
    "--max-time",
    max_time,
    "--unix-socket",
    socket_path,
    "-X",
    request.verb,
    "-H",
    "Content-Type: application/json",
  ]
  match request.body {
    Some(_) => {
      args.push("--data-binary")
      args.push("@-")
    }
    None => ()
  }
  args.push("-w")
  args.push("\n%{http_code}")
  args.push("http://localhost" + request.path)
  let output = match
    run_program("curl", args, filtered_env(), request.body, Some(timeout_ms)) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "could not call the Docker Engine API on \{socket_path}: \{error}",
      )
  }
  if output.exit_code != 0 {
    let detail = output.stderr.trim().to_owned()
    let shown = if detail.length() == 0 {
      "curl exited \{output.exit_code}"
    } else {
      tail(detail, 500)
    }
    return Err(
      "Docker Engine API request \{request.verb} \{request.path} failed: \{shown}",
    )
  }
  socket_parse_curl_output(output.stdout)
}

///|
pub fn SocketLauncher::new(
  settings : LauncherSettings,
  home : String,
) -> SocketLauncher {
  let audit_file = resolve_local_audit_file(
    home,
    @env.get_env_var(audit_file_var),
  )
  let socket = match socket_backend_path(settings) {
    Ok(path) => path
    Err(_) => default_socket_path
  }
  {
    settings,
    home,
    audit_file,
    exchange: async fn(request) { socket_curl_exchange(socket, request) },
  }
}

///|
/// Construct with an injected exchange and audit path, for offline lifecycle tests.
pub fn SocketLauncher::with_exchange(
  settings : LauncherSettings,
  home : String,
  audit_file : String,
  exchange : async (SocketRequest) -> Result[SocketResponse, String],
) -> SocketLauncher {
  { settings, home, audit_file, exchange, }
}

///|
async fn SocketLauncher::socket_api(
  self : SocketLauncher,
  verb : String,
  path : String,
  body : String?,
) -> Result[SocketResponse, String] {
  (self.exchange)(SocketRequest::{ verb, path, body, })
}

///|
fn socket_has_labels(info : InspectInfo, label_value : String) -> Bool {
  info.labels.get(app_name_label) == Some(app_name) &&
  info.labels.get(session_label) == Some(label_value) &&
  info.labels.get(managed_by_label) == Some(managed_by)
}

///|
fn socket_detail(reply : SocketResponse, secret : String?) -> String {
  let raw = reply.body.trim().to_owned()
  let text = if raw.length() == 0 { "(empty response)" } else { tail(raw, 500) }
  match secret {
    Some(key) if key.length() > 0 => text.replace_all(old=key, new="<redacted>")
    _ => text
  }
}

///|
async fn SocketLauncher::socket_cleanup_ids(
  self : SocketLauncher,
  ids : Array[String],
) -> Unit {
  for id in ids {
    let _ = (self.exchange)(SocketRequest::{
      verb: "DELETE",
      path: "/containers/" + socket_percent_encode(id) + "?force=1",
      body: None,
    })
  }
}

///|
/// Copy the entries of one workspace directory into an already-created destination
/// directory, recursing into subdirectories. Symlinks and special files are skipped so a
/// seed can never pull a host path into the ephemeral copy.
async fn socket_copy_workspace_entries(
  workspace : String,
  workdir : String,
) -> Result[Unit, String] {
  let entries = @fs.readdir(workspace, sort=true) catch {
    error =>
      return Err(
        "could not read the workspace seed \{debug_quote(workspace)}: \{error}",
      )
  }
  for name in entries {
    let src = join_path(workspace, name)
    let dst = join_path(workdir, name)
    let kind = @fs.kind(src, follow_symlink=false) catch {
      error =>
        return Err(
          "could not inspect workspace entry \{debug_quote(src)}: \{error}",
        )
    }
    match kind {
      Directory => {
        match ensure_dir(dst) {
          Ok(_) => ()
          Err(error) => return Err(error)
        }
        match socket_copy_workspace_entries(src, dst) {
          Ok(_) => ()
          Err(error) => return Err(error)
        }
      }
      Regular => {
        let bytes = @fs.read_binary(src) catch {
          error =>
            return Err(
              "could not read workspace file \{debug_quote(src)}: \{error}",
            )
        }
        @fs.write_binary(dst, bytes) catch {
          error =>
            return Err(
              "could not copy workspace file to \{debug_quote(dst)}: \{error}",
            )
        }
      }
      _ => ()
    }
  }
  Ok(())
}

///|
/// The host treats an existing `ephemeral/<session>` as a resumed run and returns
/// `ephemeral/<session>/work` without creating it. The launcher pre-creates that
/// directory for the bind mount, so seed it here from the read-only workspace.
/// This mirrors `workspace::prepare`'s fresh-copy path; without it the agent's
/// first `bash -lc` fails with ENOENT on the missing workdir. Subdirectories are
/// copied recursively; an existing `work` directory means a resumed session and is
/// left as the agent left it.
async fn socket_seed_ephemeral_workspace(
  workspace : String,
  workdir : String,
) -> Result[Unit, String] {
  let already_a_copy = try (@fs.kind(workdir) is Directory) catch {
    _ => false
  }
  if already_a_copy {
    return Ok(())
  }
  match ensure_dir(workdir) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  socket_copy_workspace_entries(workspace, workdir)
}

///|
async fn SocketLauncher::socket_container_exists(
  self : SocketLauncher,
  name : String,
) -> Result[Bool, String] {
  let reply = match
    self.socket_api(
      "GET",
      "/containers/" + socket_percent_encode(name) + "/json",
      None,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if reply.status == 200 {
    Ok(true)
  } else if reply.status == 404 {
    Ok(false)
  } else {
    Err(
      "could not inspect container \{debug_quote(name)}: Docker API returned \{reply.status}: \{socket_detail(reply, None)}",
    )
  }
}

///|
async fn SocketLauncher::socket_ensure_image(
  self : SocketLauncher,
) -> Result[Unit, String] {
  match self.settings.pull {
    PullPolicy::Never => Ok(())
    PullPolicy::Always => self.socket_pull_image()
    PullPolicy::IfMissing => {
      let reply = match
        self.socket_api(
          "GET",
          "/images/" + socket_percent_encode(self.settings.image) + "/json",
          None,
        ) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      if reply.status == 200 {
        Ok(())
      } else if reply.status == 404 {
        self.socket_pull_image()
      } else {
        Err(
          "could not inspect image \{debug_quote(self.settings.image)}: Docker API returned \{reply.status}: \{socket_detail(reply, None)}",
        )
      }
    }
  }
}

///|
async fn SocketLauncher::socket_pull_image(
  self : SocketLauncher,
) -> Result[Unit, String] {
  let reply = match
    self.socket_api(
      "POST",
      "/images/create?fromImage=" + socket_percent_encode(self.settings.image),
      None,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if reply.status >= 200 && reply.status < 300 {
    Ok(())
  } else {
    Err(
      "could not pull image \{debug_quote(self.settings.image)}: Docker API returned \{reply.status}: \{socket_detail(reply, None)}",
    )
  }
}

///|
/// Start one agent container and its gateway sidecar through the socket API. The
/// agent is created and started first; the gateway joins its network namespace. Any
/// later failure removes only the container IDs captured from this run.
pub async fn SocketLauncher::start(
  self : SocketLauncher,
  spec : SessionSpec,
) -> Result[SessionHandle, String] {
  let spec = spec
  if spec.session_token.length() == 0 {
    match generate_session_token() {
      Ok(token) => spec.session_token = token
      Err(error) => return Err(error)
    }
  }
  let _socket = match socket_backend_path(self.settings) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let host_home = match socket_host_home(self.settings) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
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
  spec.session = Some(session)
  if spec.task.trim().length() == 0 {
    return Err("a session needs a non-blank task")
  }
  let platform = host_platform()
  match ensure_dir(self.home) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let home = match realpath(self.home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let sessions_root = join_path(home, "sessions")
  match ensure_dir(sessions_root) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let state_dir = join_path(sessions_root, session)
  match ensure_dir(state_dir) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let raw_workspace = match spec.workspace {
    Some(path) => {
      match ensure_dir(path) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
      path
    }
    None => {
      let path = join_path(join_path(home, "workspaces"), session)
      match ensure_dir(path) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
      path
    }
  }
  let workspace = match realpath(raw_workspace) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if workspace == home || !path_is_same_or_ancestor(home, workspace, platform) {
    return Err(
      "the socket launcher only mounts a workspace inside the console state root (\{debug_quote(home)}); got \{debug_quote(workspace)}. The host daemon cannot see arbitrary paths from inside this container.",
    )
  }
  let state_dir = match realpath(state_dir) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let human = join_path(join_path(home, human_root_dir), session)
  match ensure_dir(human) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let human = match realpath(human) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let ephemeral = join_path(join_path(home, "ephemeral"), session)
  match ensure_dir(ephemeral) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let ephemeral = match realpath(ephemeral) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // Skills are host-owned under <home>/skills; the agent sees them read-only at /skills.
  let skills = join_path(home, "skills")
  match ensure_dir(skills) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  // The launcher must pre-create the bind-mount source, but the host uses
  // `ephemeral/<session>` existence as the resumed-session marker and would
  // otherwise skip creating `work`. Seed the copy before the agent starts.
  let ephemeral_work = join_path(ephemeral, "work")
  match socket_seed_ephemeral_workspace(workspace, ephemeral_work) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  // Audit ledger: only the gateway gets it, and only its dedicated directory. The
  // host-visible mapping must stay under the state root because the daemon cannot
  // see this container's /audit path.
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
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let audit_dir = match realpath(audit_plan.host_dir) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if !audit_dir_allowed(audit_dir, home, platform) {
    return Err(
      "the audit ledger directory \{debug_quote(audit_dir)} is not allowed: inside the state root only <home>/audit and its subdirectories may be mounted read-write at /audit in the gateway container",
    )
  }
  let host_audit_dir = match socket_map_host_path(audit_dir, home, host_home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let audit_container = AuditMount::{
    host_file: join_path(
      audit_dir,
      path_basename(audit_plan.host_file, platform),
    ),
    host_dir: audit_dir,
    container_file: audit_plan.container_file,
  }
  let host_workspace = match socket_map_host_path(workspace, home, host_home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let host_state_dir = match socket_map_host_path(state_dir, home, host_home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let host_ephemeral = match socket_map_host_path(ephemeral, home, host_home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let host_human = match socket_map_host_path(human, home, host_home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match
    apply_root_ownership(self.settings, state_dir, ephemeral, audit_container) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match spec.owner {
    Some(owner) =>
      match write_owner_if_absent(state_dir, owner) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    None => ()
  }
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
  let host_selinux = if self.settings.selinux is SelinuxMode::Auto &&
    self.settings.profile != RuntimeProfile::Podman {
    detect_host_selinux()
  } else {
    false
  }
  let selinux = resolve_selinux(
    self.settings.profile,
    self.settings.selinux,
    platform,
    host_selinux,
  )
  // Rootless Podman only: a non-root console in its container maps the host user with
  // `keep-id` for both the agent and the gateway. Rootful Podman (console running as
  // root) rejects keep-id, so it and Docker/Kiri omit the field.
  let userns_keep_id = self.settings.profile is RuntimeProfile::Podman &&
    !host_is_root()
  // Check both names before pulling or creating anything: never adopt a container
  // this console did not start for this session.
  for candidate in [agent, gateway] {
    let exists = match self.socket_container_exists(candidate) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    if exists {
      return Err(
        "container \{debug_quote(candidate)} already exists; refusing to adopt a container this console did not start for session \{debug_quote(session)}. If it is stale, remove it manually with `docker rm -f \{candidate}`.",
      )
    }
  }
  match self.socket_ensure_image() {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let agent_body = socket_agent_create_body(
    self.settings,
    session,
    spec,
    host_home,
    host_workspace,
    host_human,
    host_state_dir,
    host_ephemeral,
    label_value,
    selinux,
    userns_keep_id,
  )
  let agent_reply = match
    self.socket_api(
      "POST",
      "/containers/create?name=" + socket_percent_encode(agent),
      Some(agent_body.stringify()),
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if agent_reply.status != 201 && agent_reply.status != 200 {
    return Err(
      "could not create the agent container (Docker API returned \{agent_reply.status}): \{socket_detail(agent_reply, None)}",
    )
  }
  let agent_parsed = @json.parse(agent_reply.body) catch {
    _ =>
      return Err(
        "the Docker API created the agent but returned no readable container ID; refusing to start it",
      )
  }
  let agent_id = match json_path_string(agent_parsed, ["Id"]) {
    Some(value) if value.length() > 0 => value
    _ =>
      return Err(
        "the Docker API created the agent but returned no container ID; refusing to start it",
      )
  }
  let start_agent = match
    self.socket_api(
      "POST",
      "/containers/" + socket_percent_encode(agent_id) + "/start",
      None,
    ) {
    Ok(value) => value
    Err(error) => {
      self.socket_cleanup_ids([agent_id])
      return Err(error)
    }
  }
  if start_agent.status != 204 &&
    start_agent.status != 200 &&
    start_agent.status != 304 {
    let detail = socket_detail(start_agent, None)
    self.socket_cleanup_ids([agent_id])
    return Err(
      "could not start the agent container (Docker API returned \{start_agent.status}): \{detail}",
    )
  }
  let gateway_body = socket_gateway_create_body(
    self.settings,
    spec,
    key,
    label_value,
    agent,
    host_audit_dir,
    audit_container.container_file,
    selinux,
    userns_keep_id,
  )
  let gateway_reply = match
    self.socket_api(
      "POST",
      "/containers/create?name=" + socket_percent_encode(gateway),
      Some(gateway_body.stringify()),
    ) {
    Ok(value) => value
    Err(error) => {
      self.socket_cleanup_ids([agent_id])
      return Err(error)
    }
  }
  if gateway_reply.status != 201 && gateway_reply.status != 200 {
    let detail = socket_detail(gateway_reply, Some(key))
    self.socket_cleanup_ids([agent_id])
    return Err(
      "could not create the gateway container (Docker API returned \{gateway_reply.status}): \{detail}",
    )
  }
  let gateway_parsed = @json.parse(gateway_reply.body) catch {
    _ => {
      self.socket_cleanup_ids([agent_id])
      return Err(
        "the Docker API created the gateway but returned no readable container ID; the agent was removed",
      )
    }
  }
  let gateway_id = match json_path_string(gateway_parsed, ["Id"]) {
    Some(value) if value.length() > 0 => value
    _ => {
      self.socket_cleanup_ids([agent_id])
      return Err(
        "the Docker API created the gateway but returned no container ID; the agent was removed",
      )
    }
  }
  let start_gateway = match
    self.socket_api(
      "POST",
      "/containers/" + socket_percent_encode(gateway_id) + "/start",
      None,
    ) {
    Ok(value) => value
    Err(error) => {
      self.socket_cleanup_ids([gateway_id, agent_id])
      return Err(error)
    }
  }
  if start_gateway.status != 204 &&
    start_gateway.status != 200 &&
    start_gateway.status != 304 {
    let detail = socket_detail(start_gateway, Some(key))
    self.socket_cleanup_ids([gateway_id, agent_id])
    return Err(
      "could not start the gateway container (Docker API returned \{start_gateway.status}): \{detail}",
    )
  }
  let record = LaunchRecord::{
    ts: now_seconds(),
    session,
    backend: backend_local,
    task: spec.task,
    containers: [agent, gateway],
    owner: spec.owner,
    model_endpoint: Some(model_endpoint_from_settings(self.settings)),
    human_claim: None,
    stopped_at: None,
    runtime: None,
    request_id: spec.request_id,
    project_id: spec.project_id,
  }
  match append_launch(self.home, record) {
    Err(error) => {
      self.socket_cleanup_ids([gateway_id, agent_id])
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
/// Read one `KEY=value` entry from the previous agent container's Config.Env.
fn socket_env_value_from_agent_json(body : String, prefix : String) -> String? {
  let parsed = @json.parse(body) catch { _ => return None }
  let env_value = match json_path(parsed, ["Config", "Env"]) {
    Some(value) => value
    None => return None
  }
  let entries = match env_value {
    Array(items) => items
    _ => return None
  }
  for item in entries {
    match item {
      String(line) =>
        if line.has_prefix(prefix) {
          let value = line[prefix.length():].trim().to_owned()
          if value.length() > 0 {
            return Some(value)
          }
        }
      _ => ()
    }
  }
  None
}

///|
/// Recover the capability grants the previous agent container ran with. A continuation
/// replaces the containers while keeping the session directory, so losing these would
/// silently turn a shell/file session into a tool-first one (LIMES_ALLOW_SHELL=0). The full
/// grant set is in `LIMES_TOOL_GRANTS`; containers from older builds fall back to the
/// individual LIMES_ALLOW_* flags. Absent or malformed values stay at the safe default.
fn socket_grants_from_agent_json(body : String) -> SessionGrants {
  let grants = SessionGrants::new()
  let fallback = fn() {
    let shell = match
      socket_env_value_from_agent_json(body, "LIMES_ALLOW_SHELL=") {
      Some(value) => value == "1"
      None => false
    }
    grants.shell = shell
    grants.fs_write = shell
    match socket_env_value_from_agent_json(body, "LIMES_ALLOW_FORGE=") {
      Some(value) => grants.forge = value == "1"
      None => ()
    }
    match socket_env_value_from_agent_json(body, "LIMES_ALLOW_NETWORK=") {
      Some(value) => grants.network = value == "1"
      None => ()
    }
  }
  match socket_env_value_from_agent_json(body, "LIMES_TOOL_GRANTS=") {
    Some(raw) => {
      let parsed = @json.parse(raw) catch {
        _ => {
          fallback()
          return grants
        }
      }
      match parsed {
        Object(fields) => {
          let apply = fn(key : String, set : (Bool) -> Unit) {
            match fields.get(key) {
              Some(value) =>
                match json_bool(value) {
                  Some(flag) => set(flag)
                  None => ()
                }
              None => ()
            }
          }
          apply("tools", fn(value) { grants.tools = value })
          apply("shell", fn(value) { grants.shell = value })
          apply("forge", fn(value) { grants.forge = value })
          apply("fsRead", fn(value) { grants.fs_read = value })
          apply("fsWrite", fn(value) { grants.fs_write = value })
          apply("network", fn(value) { grants.network = value })
          apply("subagents", fn(value) { grants.subagents = value })
        }
        _ => fallback()
      }
    }
    None => fallback()
  }
  grants
}

///|
/// Recover the previous container's LIMES_MAX_COST spend ceiling, when it had one.
fn socket_max_cost_from_agent_json(body : String) -> Double? {
  match socket_env_value_from_agent_json(body, "LIMES_MAX_COST=") {
    Some(raw) => {
      let parsed = @json.parse(raw) catch { _ => return None }
      match parsed {
        Number(value, ..) => Some(value)
        _ => None
      }
    }
    None => None
  }
}

///|
/// Pull the LIMES_MODEL value the previous agent container received. A resumed
/// `limes run --session <id> --resume <task>` appends its new task to the transcript, but
/// the model choice is only carried by that environment; recover it before removing the
/// container.
fn socket_model_from_agent_json(body : String) -> String? {
  let parsed = @json.parse(body) catch { _ => return None }
  let env_value = match json_path(parsed, ["Config", "Env"]) {
    Some(value) => value
    None => return None
  }
  let entries = match env_value {
    Array(items) => items
    _ => return None
  }
  for item in entries {
    match item {
      String(line) =>
        if line.has_prefix("LIMES_MODEL=") {
          let value = line[12:].trim().to_owned()
          if value.length() > 0 {
            return Some(value)
          }
        }
      _ => ()
    }
  }
  None
}

///|
/// Continue a finished socket session with one new task. The existing session
/// directory (transcript, counters, ephemeral work copy) is kept; only the exited
/// sibling containers are replaced. This is a person-triggered continuation: it is the
/// only caller that sets `SessionSpec.resume`, so the host builds the factual recovery
/// briefing and includes the new task (`--resume <task>`). Nothing resumes a session
/// automatically after a crash, restart or container exit. The previous model selection
/// is recovered from the old agent container so a follow-up does not fall back to the
/// provider default.
pub async fn SocketLauncher::continue_session(
  self : SocketLauncher,
  handle : SessionHandle,
  message : String,
  owner : String?,
  project_id~ : String? = None,
) -> Result[SessionHandle, String] {
  if message.trim().length() == 0 {
    return Err("a continuation message needs a non-blank task")
  }
  if handle.containers.length() == 0 {
    return Err(
      "session \{debug_quote(handle.session)} has no agent container to continue from",
    )
  }
  let name = handle.containers[0]
  let reply = match
    self.socket_api(
      "GET",
      "/containers/" + socket_percent_encode(name) + "/json",
      None,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if reply.status != 200 {
    return Err(
      "could not continue session \{debug_quote(handle.session)}: the previous agent container is unavailable (Docker API returned \{reply.status}): \{socket_detail(reply, None)}",
    )
  }
  let info = match parse_inspect(reply.body) {
    Some(value) => value
    None =>
      return Err(
        "could not continue session \{debug_quote(handle.session)}: the previous container state is unreadable",
      )
  }
  match info.running {
    Some(true) =>
      return Err(
        "session \{debug_quote(handle.session)} is still running; send a message to its inbox instead",
      )
    Some(false) => ()
    None =>
      return Err(
        "could not continue session \{debug_quote(handle.session)}: its running state is unknown",
      )
  }
  let model = socket_model_from_agent_json(reply.body)
  // A continuation keeps the session's grants and spend ceiling; otherwise a finished
  // shell/file session would silently resume tool-first and without its budget.
  let grants = socket_grants_from_agent_json(reply.body)
  let max_cost_usd = socket_max_cost_from_agent_json(reply.body)
  match self.stop(handle) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let spec = SessionSpec::{
    task: message,
    session: Some(handle.session),
    workspace: None,
    model,
    max_cost_usd,
    owner,
    session_token: "",
    grants,
    request_id: None,
    project_id,
    // Person-triggered continuation: ask the host for the durable recovery briefing.
    resume: true,
  }
  self.start(spec)
}

///|
/// Read the agent container's state through the Docker API. Missing/unreadable is
/// Unknown, exactly like the local CLI backend; only an explicit inspect state is
/// reported.
pub async fn SocketLauncher::status(
  self : SocketLauncher,
  handle : SessionHandle,
) -> Result[SessionStatus, String] {
  if handle.containers.length() == 0 {
    return Ok(SessionStatus::Unknown)
  }
  let name = handle.containers[0]
  let reply = match
    self.socket_api(
      "GET",
      "/containers/" + socket_percent_encode(name) + "/json",
      None,
    ) {
    Ok(value) => value
    Err(_) => return Ok(SessionStatus::Unknown)
  }
  if reply.status != 200 {
    return Ok(SessionStatus::Unknown)
  }
  match parse_inspect(reply.body) {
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
    None => Ok(SessionStatus::Unknown)
  }
}

///|
/// Stop both containers through the Docker API: inspect each name, verify this
/// console's three labels and captured full ID, then force-delete by that ID. The
/// gateway is removed before the agent because it shares the agent's network
/// namespace. Missing containers are already stopped; foreign containers are refused.
pub async fn SocketLauncher::stop(
  self : SocketLauncher,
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
    let reply = match
      self.socket_api(
        "GET",
        "/containers/" + socket_percent_encode(name) + "/json",
        None,
      ) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    if reply.status == 404 {
      continue
    }
    if reply.status != 200 {
      return Err(
        "could not inspect container \{debug_quote(name)}: Docker API returned \{reply.status}: \{socket_detail(reply, None)}",
      )
    }
    let info = match parse_inspect(reply.body) {
      Some(value) => value
      None =>
        return Err(
          "could not verify container \{debug_quote(name)}: inspect returned no readable container state; refusing to remove it",
        )
    }
    if !socket_has_labels(info, label_value) {
      return Err(
        "refusing to remove \{debug_quote(name)}: it does not carry this console's labels for session \{debug_quote(handle.session)}; a container this console did not start is not ours to stop",
      )
    }
    let id = match info.id {
      Some(value) if value.length() > 0 => value
      _ =>
        return Err(
          "could not remove \{debug_quote(name)}: inspect reported no container ID; refusing to address it by name",
        )
    }
    ids.push(id)
  }
  // Remove in reverse discovery order (gateway first): the gateway's network is the
  // agent's namespace, so the agent cannot be removed while the gateway still exists.
  for i in 0..<ids.length() {
    let id = ids[ids.length() - 1 - i]
    let reply = match
      self.socket_api(
        "DELETE",
        "/containers/" + socket_percent_encode(id) + "?force=1",
        None,
      ) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    if reply.status == 200 || reply.status == 204 || reply.status == 404 {
      continue
    }
    return Err(
      "could not remove the containers for session \{debug_quote(handle.session)}: Docker API returned \{reply.status}: \{socket_detail(reply, None)}",
    )
  }
  Ok(())
}

///|
/// Ask the agent container to stop the command in flight without stopping the session:
/// Engine API `POST /containers/<agent>/kill?signal=SIGUSR1`. `limes` is PID 1 in the
/// agent container (`entry.sh` ends with `exec limes`), so the host's human-stop listener
/// fires and the session finishes normally, leaving its record and containers for
/// inspection until `DELETE`. Kiri, Docker and Podman all implement `kill` on the Engine
/// API. 200/204/304 mean the signal was accepted (or the container had already exited);
/// 404/409 mean there is no running agent container to signal, which the caller reports
/// as a conflict pointing at DELETE. No provider key is ever part of this request.
pub async fn SocketLauncher::soft_stop(
  self : SocketLauncher,
  handle : SessionHandle,
) -> Result[Unit, String] {
  if handle.containers.length() == 0 {
    return Err(
      "session \{debug_quote(handle.session)} has no agent container to signal",
    )
  }
  let agent = handle.containers[0].trim().to_owned()
  if agent.length() == 0 {
    return Err(
      "session \{debug_quote(handle.session)} has an empty agent container name",
    )
  }
  let path = "/containers/" +
    socket_percent_encode(agent) +
    "/kill?signal=SIGUSR1"
  let reply = match self.socket_api("POST", path, None) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if reply.status == 204 || reply.status == 200 || reply.status == 304 {
    return Ok(())
  }
  let detail = socket_detail(reply, None)
  if reply.status == 404 || reply.status == 409 {
    return Err(
      "session \{debug_quote(handle.session)}: the agent container \{debug_quote(agent)} is not running (Docker API returned \{reply.status}: \{detail}). Use DELETE /api/sessions/\{handle.session} to stop the session itself.",
    )
  }
  Err(
    "could not send SIGUSR1 to the agent container \{debug_quote(agent)} (Docker API returned \{reply.status}: \{detail})",
  )
}

///|
/// Best-effort diagnostics: mirror the local backend and report only a non-zero
/// exit code. Runtime read errors become "no diagnostics".
pub async fn SocketLauncher::diagnose(
  self : SocketLauncher,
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
