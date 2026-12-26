///|
/// The console-managed local toolhost container (ADR 0035 §6).
///
/// The separate `limes-toolhost` process boundary is unchanged: it has no DB, compiler,
/// provider/Git/MCP key and verifies manifest/Wasm digests; it reads only the
/// materialized `<home>/tools/active` directory. The console's local launcher manages one
/// container named `limes-toolhost` on `limes-console-net`, from the dedicated toolhost
/// image (`limes-toolhost:dev` by default), with a read-only bind of
/// `<host_home>/tools/active` at `/tools`, no host port, and labels owned by the console.
///
/// `LIMES_TOOLHOST_URL` remains only as an external override: when set, start/stop/status
/// report mode `external` and never touch a container. K8s toolhost lifecycle is out of
/// scope and reports `unsupported`. A missing image is a soft failure: start returns a
/// `failed` status with the runtime detail (and a build hint) instead of throwing, so the
/// console can still run and report real state.

///|
/// The managed toolhost container's name.
pub let toolhost_container_name : String = "limes-toolhost"

///|
/// Environment variable selecting the toolhost image (`limes-toolhost:dev` by default).
pub let toolhost_image_var : String = "LIMES_TOOLHOST_IMAGE"

///|
/// The default local-development toolhost image.
pub let default_toolhost_image : String = "limes-toolhost:dev"

///|
/// External override variable; when set the managed lifecycle is not used.
pub let toolhost_url_var : String = "LIMES_TOOLHOST_URL"

///|
/// The address the managed toolhost answers on `limes-console-net`.
pub let managed_toolhost_url : String = "http://limes-toolhost:19876"

///|
/// The network the console and its managed containers share.
pub let toolhost_network_name : String = "limes-console-net"

///|
/// The container-side tools directory.
pub let toolhost_tools_target : String = "/tools"

///|
/// The address the toolhost listens on inside its container.
pub let toolhost_listen_address : String = "0.0.0.0:19876"

///|
/// The fixed arguments that run the toolhost in `--tools-dir` mode.
pub let toolhost_command_args : Array[String] = [
  "serve", "--tools-dir", "/tools", "--listen", "0.0.0.0:19876",
]

///|
/// The container-side mount point for the toolhost's durable idempotency state.
let toolhost_state_target : String = "/state"

///|
/// Environment variable naming the persistent toolhost idempotency state file.
let toolhost_state_var : String = "LIMES_TOOLHOST_STATE"

///|
/// The idempotency state file inside the managed toolhost container. The toolhost records
/// started/finished facts here and never retries a call itself.
let toolhost_state_path : String = "/state/idempotency.json"

// --- ownership labels -----------------------------------------------------------------

///|
pub let toolhost_app_label : String = "app.kubernetes.io/name"

///|
pub let toolhost_app_value : String = "limes"

///|
pub let toolhost_role_label : String = "limes/console-role"

///|
pub let toolhost_role_value : String = "toolhost"

///|
pub let toolhost_managed_by_label : String = "limes/console-managed-by"

///|
pub let toolhost_managed_by_value : String = "limes-console"

///|
/// The three ownership labels the managed toolhost container carries, in stable order.
pub fn toolhost_labels() -> Array[(String, String)] {
  [
    (toolhost_app_label, toolhost_app_value),
    (toolhost_role_label, toolhost_role_value),
    (toolhost_managed_by_label, toolhost_managed_by_value),
  ]
}

///|
/// True when every ownership label matches. Anything else is a foreign container and is
/// never replaced, stopped or adopted.
pub fn toolhost_labels_owned(labels : Map[String, String]) -> Bool {
  for pair in toolhost_labels() {
    if labels.get(pair.0) != Some(pair.1) {
      return false
    }
  }
  true
}

///|
fn toolhost_label_problem(labels : Map[String, String]) -> String {
  let missing : Array[String] = []
  for pair in toolhost_labels() {
    if labels.get(pair.0) != Some(pair.1) {
      missing.push("\{pair.0}=\{pair.1}")
    }
  }
  "it does not carry this console's toolhost labels (missing \{missing.join(", ")}); a container this console did not start is not ours to stop"
}

// --- the status shape -----------------------------------------------------------------

///|
/// What the console reports about the toolhost: how it is reached (`managed` or
/// `external`), the effective base URL, the image, the state string and a human detail.
/// `status` is one of `running`, `stopped`, `failed`, `external` or `unsupported`.
#derive(Eq, Debug)
pub(all) struct ToolhostStatus {
  mode : String
  url : String
  image : String
  status : String
  detail : String
}

///|
pub impl Show for ToolhostStatus with fn to_string(self : ToolhostStatus) -> String {
  "ToolhostStatus { mode: \{debug_quote(self.mode)}, url: \{debug_quote(self.url)}, image: \{debug_quote(self.image)}, status: \{debug_quote(self.status)}, detail: \{debug_quote(self.detail)} }"
}

///|
pub extend ToolhostStatus with Show::{to_string}

///|
fn strip_trailing_slashes(value : String) -> String {
  let mut text = value.trim().to_owned()
  while text.length() > 1 && text.has_suffix("/") {
    text = text[:text.length() - 1].to_owned()
  }
  text
}

///|
fn non_blank(value : String?) -> String? {
  match value {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() == 0 {
        None
      } else {
        Some(trimmed)
      }
    }
    None => None
  }
}

///|
fn toolhost_external_status(
  url : String,
  image : String,
  detail : String,
) -> ToolhostStatus {
  ToolhostStatus::{
    mode: "external",
    url: strip_trailing_slashes(url),
    image,
    status: "external",
    detail,
  }
}

///|
fn toolhost_unsupported_status(
  image : String,
  detail : String,
) -> ToolhostStatus {
  ToolhostStatus::{
    mode: "managed",
    url: managed_toolhost_url,
    image,
    status: "unsupported",
    detail,
  }
}

///|
fn toolhost_failed_status(image : String, detail : String) -> ToolhostStatus {
  ToolhostStatus::{
    mode: "managed",
    url: managed_toolhost_url,
    image,
    status: "failed",
    detail,
  }
}

///|
fn toolhost_running_status(image : String, detail : String) -> ToolhostStatus {
  ToolhostStatus::{
    mode: "managed",
    url: managed_toolhost_url,
    image,
    status: "running",
    detail,
  }
}

///|
fn toolhost_stopped_status(image : String, detail : String) -> ToolhostStatus {
  ToolhostStatus::{
    mode: "managed",
    url: managed_toolhost_url,
    image,
    status: "stopped",
    detail,
  }
}

// --- shared preparation ---------------------------------------------------------------

///|
/// Create `<home>/tools/active` (0755 so the toolhost image user can read it) and
/// `<home>/tools/state` (0700, durable idempotency state) and return their resolved paths.
/// A root-run console hands the state directory (and an existing state file) to
/// `settings.user` — the launcher user the toolhost runs as — so the toolhost can write its
/// started/finished facts; a non-root console already owns what it creates.
async fn prepare_toolhost_tools_dir(
  settings : LauncherSettings,
  home : String,
) -> Result[(String, String), String] {
  let tools = join_path(home, "tools")
  let active = join_path(tools, "active")
  let state = join_path(tools, "state")
  for dir in [tools, active] {
    @fs.mkdir(dir, permission=0o755, recursive=true, allow_existing=true) catch {
      error =>
        return Err(
          "could not create the toolhost tools directory \{debug_quote(dir)}: \{error.to_string()}",
        )
    }
    @fs.chmod(dir, 0o755) catch {
      _ => ()
    }
  }
  @fs.mkdir(state, permission=0o700, recursive=true, allow_existing=true) catch {
    error =>
      return Err(
        "could not create the toolhost state directory \{debug_quote(state)}: \{error.to_string()}",
      )
  }
  @fs.chmod(state, 0o700) catch {
    _ => ()
  }
  let active_real = @fs.realpath(active) catch {
    error =>
      return Err(
        "could not resolve the toolhost tools directory \{debug_quote(active)}: \{error.to_string()}",
      )
  }
  let state_real = @fs.realpath(state) catch {
    error =>
      return Err(
        "could not resolve the toolhost state directory \{debug_quote(state)}: \{error.to_string()}",
      )
  }
  if host_is_root() {
    let (agent_owner, _) = match root_ownership(settings.user) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    let state_paths : Array[String] = [state_real]
    let state_file = join_path(state_real, "idempotency.json")
    let state_file_is_regular = try (
      @fs.kind(state_file, follow_symlink=false) is Regular
    ) catch {
      _ => false
    }
    if state_file_is_regular {
      state_paths.push(state_file)
    }
    match
      chown_paths(
        agent_owner,
        state_paths,
        "the toolhost container runs as \{agent_owner} and writes its durable idempotency state",
        false,
      ) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
  }
  Ok((active_real, state_real))
}

///|
async fn toolhost_selinux(settings : LauncherSettings) -> Bool {
  let profile = settings.profile
  let host_selinux = if settings.selinux is SelinuxMode::Auto &&
    profile != RuntimeProfile::Podman {
    detect_host_selinux()
  } else {
    false
  }
  resolve_selinux(profile, settings.selinux, host_platform(), host_selinux)
}

///|
fn toolhost_network(settings : LauncherSettings) -> String {
  match settings.network {
    Some(network) if network.trim().length() > 0 => network.trim().to_owned()
    _ => toolhost_network_name
  }
}

///|
fn toolhost_image_or_default(image : String) -> String {
  let trimmed = image.trim().to_owned()
  if trimmed.length() == 0 {
    default_toolhost_image
  } else {
    trimmed
  }
}

///|
fn toolhost_image_missing_hint(image : String, detail : String) -> String {
  let hint = if image == default_toolhost_image {
    "Build the toolhost image with `just image-toolhost` (or pull it with `<runtime> pull \{image}`)."
  } else {
    "Build or pull the toolhost image with `just image-toolhost` (for \{default_toolhost_image}) or `<runtime> pull \{image}`."
  }
  "\{detail}\n\nThe managed toolhost image \{debug_quote(image)} is not available. \{hint} The console keeps running; active DB tools stay unserved until the toolhost starts."
}

///|
fn looks_like_missing_image(detail : String) -> Bool {
  let lower = detail.to_lower()
  lower.contains("no such image") ||
  lower.contains("image not found") ||
  lower.contains("not found: image") ||
  lower.contains("unable to find image") ||
  lower.contains("no such container image")
}

// --- Engine API (socket) path ---------------------------------------------------------

///|
/// One Engine API exchange for the managed toolhost. Whitebox tests inject a fake;
/// production uses `default_toolhost_exchange` over the configured runtime socket.
pub type ToolhostExchange = async (LauncherSettings, SocketRequest) -> Result[
  SocketResponse,
  String,
]

///|
async fn default_toolhost_exchange(
  settings : LauncherSettings,
  request : SocketRequest,
) -> Result[SocketResponse, String] {
  let socket = match socket_backend_path(settings) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  socket_curl_exchange(socket, request)
}

///|
async fn engine_api(
  exchange : ToolhostExchange,
  settings : LauncherSettings,
  verb : String,
  path : String,
  body : String?,
) -> Result[SocketResponse, String] {
  exchange(settings, SocketRequest::{ verb, path, body, })
}

///|
/// Inspect `limes-toolhost` through the Engine API: `Ok(None)` when it does not exist.
async fn engine_inspect_toolhost(
  settings : LauncherSettings,
  exchange : ToolhostExchange,
) -> Result[InspectInfo?, String] {
  let reply = match
    engine_api(
      exchange,
      settings,
      "GET",
      "/containers/" + socket_percent_encode(toolhost_container_name) + "/json",
      None,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if reply.status == 404 {
    return Ok(None)
  }
  if reply.status != 200 {
    return Err(
      "could not inspect container \{debug_quote(toolhost_container_name)}: Docker API returned \{reply.status}: \{socket_detail(reply, None)}",
    )
  }
  match parse_inspect(reply.body) {
    Some(info) => Ok(Some(info))
    None =>
      Err(
        "could not read container \{debug_quote(toolhost_container_name)} state from the Docker API",
      )
  }
}

///|
async fn engine_ensure_network(
  settings : LauncherSettings,
  network : String,
  exchange : ToolhostExchange,
) -> Result[Unit, String] {
  let existing = match
    engine_api(
      exchange,
      settings,
      "GET",
      "/networks/" + socket_percent_encode(network),
      None,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if existing.status == 200 {
    return Ok(())
  }
  if existing.status != 404 {
    return Err(
      "could not inspect network \{debug_quote(network)}: Docker API returned \{existing.status}: \{socket_detail(existing, None)}",
    )
  }
  let body = Json::object({ "Name": Json::string(network) }).stringify()
  let created = match
    engine_api(exchange, settings, "POST", "/networks/create", Some(body)) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if created.status >= 200 && created.status < 300 {
    return Ok(())
  }
  if created.status == 409 {
    return Ok(())
  }
  // A concurrent creator may have won; re-inspect before failing.
  let again = match
    engine_api(
      exchange,
      settings,
      "GET",
      "/networks/" + socket_percent_encode(network),
      None,
    ) {
    Ok(value) => value
    Err(_) => created
  }
  if again.status == 200 {
    Ok(())
  } else {
    Err(
      "could not create network \{debug_quote(network)}: Docker API returned \{created.status}: \{socket_detail(created, None)}",
    )
  }
}

///|
fn toolhost_labels_json() -> Json {
  let labels : Map[String, Json] = Map([])
  for pair in toolhost_labels() {
    labels.set(pair.0, Json::string(pair.1))
  }
  Json::object(labels)
}

///|
/// Whether a running container already has the durable state bind, env and user the
/// managed toolhost needs. A container created before durable idempotency existed lacks
/// them and is replaced rather than reused, otherwise the state would stay ephemeral.
fn toolhost_durable_config_matches(
  info : InspectInfo,
  host_state_dir : String,
  user : String,
) -> Bool {
  let mut has_state_mount = false
  for mount in info.mounts {
    if mount.destination == toolhost_state_target &&
      mount.source == host_state_dir &&
      mount.rw {
      has_state_mount = true
    }
  }
  let state_env = info.env.get(toolhost_state_var) == Some(toolhost_state_path)
  let user_matches = match info.user {
    Some(actual) => actual == user
    None => false
  }
  has_state_mount && state_env && user_matches
}

///|
/// Rootless Podman maps the launcher user with `keep-id`; rootful Podman rejects it and
/// Docker/Kiri never use it. Mirrors the agent/gateway rule in `socket.mbt`.
async fn toolhost_userns_keep_id(settings : LauncherSettings) -> Bool {
  settings.profile is RuntimeProfile::Podman && !host_is_root()
}

///|
/// The Engine API create body for the managed toolhost: no host port, read-only rootfs,
/// the tools directory read-only at `/tools`, the durable idempotency state directory
/// read-write at `/state` with `LIMES_TOOLHOST_STATE` naming the state file inside it, the
/// container running as the launcher user, on the console network, no provider key.
pub fn toolhost_create_body(
  settings : LauncherSettings,
  host_tools_active : String,
  host_state_dir : String,
  image : String,
  network : String,
  selinux : Bool,
  userns_keep_id : Bool,
) -> Json {
  let host_config : Map[String, Json] = {
    "Binds": socket_binds_json([
      bind_mount(host_tools_active, toolhost_tools_target, true, selinux),
      bind_mount(host_state_dir, toolhost_state_target, false, selinux),
    ]),
    "NetworkMode": Json::string(network),
    "ReadonlyRootfs": Json::boolean(true),
    "CapDrop": Json::array([Json::string("ALL")]),
    "SecurityOpt": Json::array([Json::string("no-new-privileges:true")]),
    "PidsLimit": json_int(256),
    "Memory": json_int(1073741824),
    "NanoCpus": json_int(1000000000),
    "Tmpfs": Json::object({ "/tmp": Json::string("rw,size=64m") }),
  }
  // Rootless Podman keeps the launcher user mapped inside the container (like the agent
  // and gateway); rootful Podman, Docker and Kiri omit the field.
  if userns_keep_id {
    host_config["UsernsMode"] = Json::string("keep-id")
  }
  let env : Array[(String, String)] = [
    (toolhost_state_var, toolhost_state_path),
  ]
  Json::object({
    "Image": Json::string(image),
    "User": Json::string(settings.user),
    "Cmd": socket_json_string_array(toolhost_command_args),
    "Env": socket_env_json(env),
    "Labels": toolhost_labels_json(),
    "HostConfig": Json::object(host_config),
  })
}

///|
async fn engine_remove_toolhost(
  settings : LauncherSettings,
  id : String,
  exchange : ToolhostExchange,
) -> Result[Unit, String] {
  let reply = match
    engine_api(
      exchange,
      settings,
      "DELETE",
      "/containers/" + socket_percent_encode(id) + "?force=1",
      None,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if reply.status == 200 || reply.status == 204 || reply.status == 404 {
    Ok(())
  } else {
    Err(
      "could not remove the toolhost container: Docker API returned \{reply.status}: \{socket_detail(reply, None)}",
    )
  }
}

///|
async fn engine_start_toolhost(
  settings : LauncherSettings,
  home : String,
  image : String,
  exchange : ToolhostExchange,
) -> Result[ToolhostStatus, String] {
  let (active, state) = match prepare_toolhost_tools_dir(settings, home) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  let host_home = match socket_host_home(settings) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  let home_real = @fs.realpath(home) catch {
    error =>
      return Ok(
        toolhost_failed_status(
          image,
          "could not resolve the console home \{debug_quote(home)}: \{error.to_string()}",
        ),
      )
  }
  let host_tools = match socket_map_host_path(active, home_real, host_home) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  let host_state = match socket_map_host_path(state, home_real, host_home) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  let network = toolhost_network(settings)
  match engine_ensure_network(settings, network, exchange) {
    Ok(_) => ()
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  let existing = match engine_inspect_toolhost(settings, exchange) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  match existing {
    Some(info) => {
      if !toolhost_labels_owned(info.labels) {
        return Ok(
          toolhost_failed_status(
            image,
            "refusing to replace container \{debug_quote(toolhost_container_name)}: \{toolhost_label_problem(info.labels)}. Remove it manually or choose an external toolhost with LIMES_TOOLHOST_URL.",
          ),
        )
      }
      // Reuse only a container matching the requested image, network and durable-state
      // configuration (bind, env and user). A stale console-managed container from an
      // earlier start — including one created before durable state existed — is replaced
      // instead of silently serving the old image or keeping idempotency ephemeral.
      let image_matches = match info.image {
        Some(value) => value == image
        None => true
      }
      let network_matches = match info.network {
        Some(value) =>
          strip_trailing_slashes(value) == strip_trailing_slashes(network)
        None => true
      }
      let durable_matches = toolhost_durable_config_matches(
        info,
        host_state,
        settings.user,
      )
      if info.running == Some(true) &&
        image_matches &&
        network_matches &&
        durable_matches {
        return Ok(
          toolhost_running_status(
            image, "reused the running managed toolhost container",
          ),
        )
      }
      let id = match info.id {
        Some(value) if value.length() > 0 => value
        _ =>
          return Ok(
            toolhost_failed_status(
              image, "could not replace the toolhost container: inspect reported no container ID",
            ),
          )
      }
      match engine_remove_toolhost(settings, id, exchange) {
        Ok(_) => ()
        Err(error) => return Ok(toolhost_failed_status(image, error))
      }
    }
    None => ()
  }
  let selinux = toolhost_selinux(settings)
  let userns_keep_id = toolhost_userns_keep_id(settings)
  let body = toolhost_create_body(
    settings, host_tools, host_state, image, network, selinux, userns_keep_id,
  ).stringify()
  let created = match
    engine_api(
      exchange,
      settings,
      "POST",
      "/containers/create?name=" +
      socket_percent_encode(toolhost_container_name),
      Some(body),
    ) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  if created.status != 201 && created.status != 200 {
    let detail = socket_detail(created, None)
    let detail = if looks_like_missing_image(detail) {
      toolhost_image_missing_hint(image, detail)
    } else {
      "could not create the toolhost container (Docker API returned \{created.status}): \{detail}"
    }
    return Ok(toolhost_failed_status(image, detail))
  }
  let parsed = @json.parse(created.body) catch {
    _ =>
      return Ok(
        toolhost_failed_status(
          image, "the Docker API created the toolhost container but returned no readable container ID",
        ),
      )
  }
  let id = match json_path_string(parsed, ["Id"]) {
    Some(value) if value.length() > 0 => value
    _ =>
      return Ok(
        toolhost_failed_status(
          image, "the Docker API created the toolhost container but returned no container ID",
        ),
      )
  }
  let started = match
    engine_api(
      exchange,
      settings,
      "POST",
      "/containers/" + socket_percent_encode(id) + "/start",
      None,
    ) {
    Ok(value) => value
    Err(error) => {
      let _ = engine_remove_toolhost(settings, id, exchange)
      return Ok(toolhost_failed_status(image, error))
    }
  }
  if started.status != 204 && started.status != 200 && started.status != 304 {
    let detail = socket_detail(started, None)
    let _ = engine_remove_toolhost(settings, id, exchange)
    return Ok(
      toolhost_failed_status(
        image,
        "could not start the toolhost container (Docker API returned \{started.status}): \{detail}",
      ),
    )
  }
  Ok(
    toolhost_running_status(
      image,
      "started the managed toolhost container on \{network} (tools: \{toolhost_tools_target} read-only, state: \{toolhost_state_target})",
    ),
  )
}

///|
async fn engine_stop_toolhost(
  settings : LauncherSettings,
  exchange : ToolhostExchange,
) -> Result[ToolhostStatus, String] {
  let existing = match engine_inspect_toolhost(settings, exchange) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status("", error))
  }
  match existing {
    None =>
      Ok(
        toolhost_stopped_status(
          "", "the managed toolhost container is not present",
        ),
      )
    Some(info) => {
      if !toolhost_labels_owned(info.labels) {
        return Ok(
          toolhost_failed_status(
            "",
            "refusing to remove container \{debug_quote(toolhost_container_name)}: \{toolhost_label_problem(info.labels)}",
          ),
        )
      }
      let id = match info.id {
        Some(value) if value.length() > 0 => value
        _ =>
          return Ok(
            toolhost_failed_status(
              "", "could not remove the toolhost container: inspect reported no container ID",
            ),
          )
      }
      match engine_remove_toolhost(settings, id, exchange) {
        Ok(_) =>
          Ok(
            toolhost_stopped_status(
              "", "removed the managed toolhost container",
            ),
          )
        Err(error) => Ok(toolhost_failed_status("", error))
      }
    }
  }
}

///|
async fn engine_status_toolhost(
  settings : LauncherSettings,
  exchange : ToolhostExchange,
) -> Result[ToolhostStatus, String] {
  let existing = match engine_inspect_toolhost(settings, exchange) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status("", error))
  }
  match existing {
    None =>
      Ok(
        toolhost_stopped_status(
          "", "the managed toolhost container is not present; start it with POST /api/toolhost/start",
        ),
      )
    Some(info) =>
      if !toolhost_labels_owned(info.labels) {
        Ok(
          toolhost_failed_status(
            "",
            "container \{debug_quote(toolhost_container_name)} exists but \{toolhost_label_problem(info.labels)}",
          ),
        )
      } else if info.running == Some(true) {
        Ok(
          toolhost_running_status(
            "",
            "the managed toolhost container is running on \{toolhost_network_name}",
          ),
        )
      } else {
        let exit = match info.exit_code {
          Some(code) => ", exit code \{code}"
          None => ""
        }
        Ok(
          toolhost_stopped_status(
            "",
            "the managed toolhost container is not running\{exit}",
          ),
        )
      }
  }
}

// --- local CLI path -------------------------------------------------------------------

///|
async fn local_runtime_run(
  settings : LauncherSettings,
  args : Array[String],
) -> Result[CommandOutput, String] {
  match run_program(settings.command, args, filtered_env(), None, None) {
    Ok(output) => Ok(output)
    Err(error) =>
      Err("could not run \{debug_quote(settings.command)}: \{error}")
  }
}

///|
async fn local_inspect_toolhost(
  settings : LauncherSettings,
) -> Result[InspectInfo?, String] {
  let output = match
    local_runtime_run(settings, inspect_arguments(toolhost_container_name)) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if output.exit_code != 0 {
    return Ok(None)
  }
  match parse_inspect(output.stdout) {
    Some(info) => Ok(Some(info))
    None =>
      Err(
        "could not read container \{debug_quote(toolhost_container_name)} state from the runtime inspect output",
      )
  }
}

///|
async fn local_ensure_toolhost_network(
  settings : LauncherSettings,
  network : String,
) -> Result[Unit, String] {
  let inspect = match
    local_runtime_run(settings, ["network", "inspect", network]) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if inspect.exit_code == 0 {
    return Ok(())
  }
  let created = match
    local_runtime_run(settings, ["network", "create", network]) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if created.exit_code == 0 {
    return Ok(())
  }
  let again = match
    local_runtime_run(settings, ["network", "inspect", network]) {
    Ok(value) => value
    Err(_) => created
  }
  if again.exit_code == 0 {
    Ok(())
  } else {
    let detail = if created.stderr.trim().length() > 0 {
      created.stderr.trim().to_owned()
    } else {
      created.stdout.trim().to_owned()
    }
    Err(
      "could not create network \{debug_quote(network)} with \{debug_quote(settings.command)} (exit \{created.exit_code}\{if detail.length() > 0 { ": " + tail(detail, 500) } else { "" }})",
    )
  }
}

///|
/// The `run` argv for the managed toolhost through the legacy local CLI runtime. Runs as
/// `settings.user` (so it can write the durable state bind), adds `--userns=keep-id` only
/// for rootless Podman, no host port, read-only rootfs, tools read-only at `/tools`, state
/// read-write at `/state` with `LIMES_TOOLHOST_STATE`, fixed
/// `serve --tools-dir /tools --listen 0.0.0.0:19876`.
pub fn toolhost_local_run_arguments(
  settings : LauncherSettings,
  host_tools_active : String,
  host_state_dir : String,
  image : String,
  network : String,
  selinux : Bool,
  userns_keep_id : Bool,
) -> Array[String] {
  let args : Array[String] = [
    "run", "-d", "--name", toolhost_container_name, "--network", network,
  ]
  if userns_keep_id {
    args.push("--userns=keep-id")
  }
  if profile_supports_user(settings.profile) {
    args.push("--user")
    args.push(settings.user)
  }
  for pair in toolhost_labels() {
    args.push("--label")
    args.push("\{pair.0}=\{pair.1}")
  }
  args.push("--cap-drop=ALL")
  args.push("--security-opt")
  args.push(
    if settings.profile is RuntimeProfile::Podman {
      "no-new-privileges"
    } else {
      "no-new-privileges:true"
    },
  )
  args.push("--pids-limit=256")
  args.push("--memory=1g")
  args.push("--cpus=1")
  args.push("--read-only")
  args.push("--tmpfs")
  args.push("/tmp:rw,size=64m")
  args.push("-v")
  args.push(bind_mount(host_tools_active, toolhost_tools_target, true, selinux))
  args.push("-v")
  args.push(bind_mount(host_state_dir, toolhost_state_target, false, selinux))
  args.push("-e")
  args.push("\{toolhost_state_var}=\{toolhost_state_path}")
  args.push(image)
  for item in toolhost_command_args {
    args.push(item)
  }
  args
}

///|
async fn local_start_toolhost(
  settings : LauncherSettings,
  home : String,
  image : String,
) -> Result[ToolhostStatus, String] {
  let (active, state) = match prepare_toolhost_tools_dir(settings, home) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  let network = toolhost_network(settings)
  match local_ensure_toolhost_network(settings, network) {
    Ok(_) => ()
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  let existing = match local_inspect_toolhost(settings) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  match existing {
    Some(info) => {
      if !toolhost_labels_owned(info.labels) {
        return Ok(
          toolhost_failed_status(
            image,
            "refusing to replace container \{debug_quote(toolhost_container_name)}: \{toolhost_label_problem(info.labels)}. Remove it manually or choose an external toolhost with LIMES_TOOLHOST_URL.",
          ),
        )
      }
      // Reuse only a container matching the requested image, network and durable-state
      // configuration; see the Engine API path above. A stale owned container is replaced,
      // a foreign one was refused above.
      let image_matches = match info.image {
        Some(value) => value == image
        None => true
      }
      let network_matches = match info.network {
        Some(value) =>
          strip_trailing_slashes(value) == strip_trailing_slashes(network)
        None => true
      }
      let durable_matches = toolhost_durable_config_matches(
        info,
        state,
        settings.user,
      )
      if info.running == Some(true) &&
        image_matches &&
        network_matches &&
        durable_matches {
        return Ok(
          toolhost_running_status(
            image, "reused the running managed toolhost container",
          ),
        )
      }
      let id = match info.id {
        Some(value) if value.length() > 0 => value
        _ =>
          return Ok(
            toolhost_failed_status(
              image, "could not replace the toolhost container: inspect reported no container ID",
            ),
          )
      }
      let removed = match local_runtime_run(settings, remove_arguments([id])) {
        Ok(value) => value
        Err(error) => return Ok(toolhost_failed_status(image, error))
      }
      if removed.exit_code != 0 {
        return Ok(
          toolhost_failed_status(
            image,
            "could not remove the stale toolhost container (exit \{removed.exit_code})",
          ),
        )
      }
    }
    None => ()
  }
  let selinux = toolhost_selinux(settings)
  let userns_keep_id = toolhost_userns_keep_id(settings)
  let args = toolhost_local_run_arguments(
    settings, active, state, image, network, selinux, userns_keep_id,
  )
  let run = match local_runtime_run(settings, args) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status(image, error))
  }
  if run.exit_code != 0 {
    let raw = if run.stderr.trim().length() > 0 {
      run.stderr.trim().to_owned()
    } else {
      run.stdout.trim().to_owned()
    }
    let detail = tail(raw, 500)
    let detail = if looks_like_missing_image(detail) {
      toolhost_image_missing_hint(image, detail)
    } else {
      "could not start the toolhost container (exit \{run.exit_code}): \{detail}"
    }
    return Ok(toolhost_failed_status(image, detail))
  }
  Ok(
    toolhost_running_status(
      image,
      "started the managed toolhost container on \{network} (tools: \{toolhost_tools_target} read-only, state: \{toolhost_state_target})",
    ),
  )
}

///|
async fn local_stop_toolhost(
  settings : LauncherSettings,
) -> Result[ToolhostStatus, String] {
  let existing = match local_inspect_toolhost(settings) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status("", error))
  }
  match existing {
    None =>
      Ok(
        toolhost_stopped_status(
          "", "the managed toolhost container is not present",
        ),
      )
    Some(info) => {
      if !toolhost_labels_owned(info.labels) {
        return Ok(
          toolhost_failed_status(
            "",
            "refusing to remove container \{debug_quote(toolhost_container_name)}: \{toolhost_label_problem(info.labels)}",
          ),
        )
      }
      let id = match info.id {
        Some(value) if value.length() > 0 => value
        _ =>
          return Ok(
            toolhost_failed_status(
              "", "could not remove the toolhost container: inspect reported no container ID",
            ),
          )
      }
      let removed = match local_runtime_run(settings, remove_arguments([id])) {
        Ok(value) => value
        Err(error) => return Ok(toolhost_failed_status("", error))
      }
      if removed.exit_code != 0 {
        return Ok(
          toolhost_failed_status(
            "",
            "could not remove the toolhost container (exit \{removed.exit_code})",
          ),
        )
      }
      Ok(toolhost_stopped_status("", "removed the managed toolhost container"))
    }
  }
}

///|
async fn local_status_toolhost(
  settings : LauncherSettings,
) -> Result[ToolhostStatus, String] {
  let existing = match local_inspect_toolhost(settings) {
    Ok(value) => value
    Err(error) => return Ok(toolhost_failed_status("", error))
  }
  match existing {
    None =>
      Ok(
        toolhost_stopped_status(
          "", "the managed toolhost container is not present; start it with POST /api/toolhost/start",
        ),
      )
    Some(info) =>
      if !toolhost_labels_owned(info.labels) {
        Ok(
          toolhost_failed_status(
            "",
            "container \{debug_quote(toolhost_container_name)} exists but \{toolhost_label_problem(info.labels)}",
          ),
        )
      } else if info.running == Some(true) {
        Ok(
          toolhost_running_status(
            "",
            "the managed toolhost container is running on \{toolhost_network_name}",
          ),
        )
      } else {
        let exit = match info.exit_code {
          Some(code) => ", exit code \{code}"
          None => ""
        }
        Ok(
          toolhost_stopped_status(
            "",
            "the managed toolhost container is not running\{exit}",
          ),
        )
      }
  }
}

// --- public lifecycle API -------------------------------------------------------------

///|
/// The URL override currently configured in the process environment (`LIMES_TOOLHOST_URL`),
/// used by stop/status where the caller passes only the launcher settings.
fn env_toolhost_override() -> String? {
  match @env.get_env_var(toolhost_url_var) {
    Some(raw) => non_blank(Some(raw))
    None => None
  }
}

///|
/// Start the managed `limes-toolhost` container idempotently: reuse a running owned
/// container, replace a stopped owned one, refuse a foreign same-named container, and
/// create it when absent. A non-empty `url` means `LIMES_TOOLHOST_URL` is an external
/// override: report `external` and touch no container. Missing image or runtime errors
/// are reported as a `failed` status with detail, never thrown, so the console keeps
/// running and `GET /api/toolhost` can show real state.
pub async fn toolhost_start(
  settings : LauncherSettings,
  home : String,
  image : String,
  url : String?,
) -> Result[ToolhostStatus, String] {
  let image = toolhost_image_or_default(image)
  match non_blank(url) {
    Some(override_url) =>
      return Ok(
        toolhost_external_status(
          override_url, image, "LIMES_TOOLHOST_URL is set; the console uses the external toolhost and manages no container",
        ),
      )
    None => ()
  }
  match settings.backend {
    LauncherBackend::Socket =>
      engine_start_toolhost(settings, home, image, default_toolhost_exchange)
    LauncherBackend::Local => local_start_toolhost(settings, home, image)
    LauncherBackend::Disabled =>
      Ok(
        toolhost_unsupported_status(
          image, "no local launcher is configured (LIMES_LAUNCHER is none); start the toolhost externally or configure the socket/local launcher",
        ),
      )
    LauncherBackend::K8s =>
      Ok(
        toolhost_unsupported_status(
          image, "managed toolhost lifecycle is not available with LIMES_LAUNCHER=k8s; set LIMES_TOOLHOST_URL or manage the toolhost externally",
        ),
      )
  }
}

///|
/// Stop and remove the managed `limes-toolhost` container when this console owns it.
/// Missing is success; a foreign same-named container is refused (reported `failed`);
/// an external override (`LIMES_TOOLHOST_URL`) touches no container and reports
/// `external`.
pub async fn toolhost_stop(
  settings : LauncherSettings,
) -> Result[ToolhostStatus, String] {
  match env_toolhost_override() {
    Some(override_url) =>
      return Ok(
        toolhost_external_status(
          override_url, "", "LIMES_TOOLHOST_URL is set; the console manages no container to stop",
        ),
      )
    None => ()
  }
  match settings.backend {
    LauncherBackend::Socket =>
      engine_stop_toolhost(settings, default_toolhost_exchange)
    LauncherBackend::Local => local_stop_toolhost(settings)
    LauncherBackend::Disabled =>
      Ok(
        toolhost_unsupported_status(
          "", "no local launcher is configured (LIMES_LAUNCHER is none); nothing to stop",
        ),
      )
    LauncherBackend::K8s =>
      Ok(
        toolhost_unsupported_status(
          "", "managed toolhost lifecycle is not available with LIMES_LAUNCHER=k8s; nothing to stop",
        ),
      )
  }
}

///|
/// Restart the managed toolhost: stop any owned container, then start it idempotently.
/// An external override reports `external` and touches no container.
pub async fn toolhost_restart(
  settings : LauncherSettings,
  home : String,
  image : String,
  url : String?,
) -> Result[ToolhostStatus, String] {
  let image = toolhost_image_or_default(image)
  match non_blank(url) {
    Some(override_url) =>
      return Ok(
        toolhost_external_status(
          override_url, image, "LIMES_TOOLHOST_URL is set; the console uses the external toolhost and manages no container",
        ),
      )
    None => ()
  }
  if settings.backend is LauncherBackend::Socket ||
    settings.backend is LauncherBackend::Local {
    match toolhost_stop(settings) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
    toolhost_start(settings, home, image, None)
  } else {
    toolhost_start(settings, home, image, None)
  }
}

///|
/// Report the managed toolhost's current state without changing anything: `running`,
/// `stopped`, `failed`, `unsupported` or (with `LIMES_TOOLHOST_URL`) `external`.
pub async fn toolhost_status(
  settings : LauncherSettings,
) -> Result[ToolhostStatus, String] {
  match env_toolhost_override() {
    Some(override_url) =>
      return Ok(
        toolhost_external_status(
          override_url, "", "LIMES_TOOLHOST_URL is set; the console uses the external toolhost",
        ),
      )
    None => ()
  }
  match settings.backend {
    LauncherBackend::Socket =>
      engine_status_toolhost(settings, default_toolhost_exchange)
    LauncherBackend::Local => local_status_toolhost(settings)
    LauncherBackend::Disabled =>
      Ok(
        toolhost_unsupported_status(
          "", "no local launcher is configured (LIMES_LAUNCHER is none); the managed toolhost is not available",
        ),
      )
    LauncherBackend::K8s =>
      Ok(
        toolhost_unsupported_status(
          "", "managed toolhost lifecycle is not available with LIMES_LAUNCHER=k8s",
        ),
      )
  }
}
