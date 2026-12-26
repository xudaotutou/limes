///|
/// Types, constants and JSON shapes for the console launcher: local container
/// runtimes (podman/docker/kiri), Kubernetes Pods, launch records and diagnostics.

// --- names the console contract pins ------------------------------------------------

///|
pub let owner_file : String = "owner"

///|
pub let gateway_entrypoint : String = "/usr/local/bin/limes-llm-gateway"

///|
pub let agent_entrypoint : String = "/usr/local/bin/limes-entrypoint"

///|
pub let gateway_port : Int32 = 18990

///|
pub let gateway_key_var : String = "LIMES_API_KEY"

///|
pub let ledger_owner_var : String = "LIMES_LEDGER_OWNER"

///|
pub let provider_key_file_var : String = "LIMES_PROVIDER_KEY_FILE"

///|
pub let launcher_var : String = "LIMES_LAUNCHER"

///|
pub let launcher_cmd_var : String = "LIMES_LAUNCHER_CMD"

///|
/// Docker Engine API Unix socket path used by the socket launcher.
pub let launcher_socket_var : String = "LIMES_LAUNCHER_SOCKET"

///|
/// The runtime profile the launcher speaks to (`kiri`, `docker` or `podman`). The
/// socket launcher defaults to kiri; the legacy local backend derives it from the
/// command unless this variable is set.
pub let launcher_profile_var : String = "LIMES_LAUNCHER_PROFILE"

///|
/// Host-visible path of the console's home directory (bind mount source root).
pub let launcher_host_home_var : String = "LIMES_LAUNCHER_HOST_HOME"

///|
pub let default_socket_path : String = "/var/run/docker.sock"

///|
pub let launcher_image_var : String = "LIMES_LAUNCHER_IMAGE"

///|
/// Console-internal MCP lease base passed to a session gateway.
pub let launcher_mcp_internal_url_var : String = "LIMES_LAUNCHER_MCP_INTERNAL_URL"

///|
/// Service token for the console-internal MCP/provider API.
pub let mcp_internal_token_var : String = "LIMES_MCP_INTERNAL_TOKEN"

///|
/// Lease the LLM provider from the console instead of receiving a key at launch.
pub let launcher_provider_lease_var : String = "LIMES_LAUNCHER_PROVIDER_LEASE"

///|
/// User-defined Docker network shared by the console and session containers.
pub let launcher_network_var : String = "LIMES_LAUNCHER_NETWORK"

///|
/// The read-only skills directory mounted into every local/socket agent container.
pub let skills_root_in_container : String = "/skills"

///|
pub let launcher_namespace_var : String = "LIMES_LAUNCHER_NAMESPACE"

///|
pub let launcher_key_secret_var : String = "LIMES_LAUNCHER_KEY_SECRET"

///|
pub let launcher_pull_policy_var : String = "LIMES_LAUNCHER_PULL_POLICY"

///|
pub let launcher_api_base_var : String = "LIMES_LAUNCHER_API_BASE"

///|
pub let launcher_api_style_var : String = "LIMES_LAUNCHER_API_STYLE"

///|
pub let launcher_cpu_request_var : String = "LIMES_LAUNCHER_CPU_REQUEST"

///|
pub let launcher_cpu_limit_var : String = "LIMES_LAUNCHER_CPU_LIMIT"

///|
pub let launcher_memory_request_var : String = "LIMES_LAUNCHER_MEMORY_REQUEST"

///|
pub let launcher_memory_limit_var : String = "LIMES_LAUNCHER_MEMORY_LIMIT"

///|
pub let launcher_skills_configmap_var : String = "LIMES_LAUNCHER_SKILLS_CONFIGMAP"

///|
pub let launcher_mcp_configmap_var : String = "LIMES_LAUNCHER_MCP_CONFIGMAP"

///|
pub let launcher_state_pvc_var : String = "LIMES_LAUNCHER_STATE_PVC"

///|
pub let launcher_audit_pvc_var : String = "LIMES_LAUNCHER_AUDIT_PVC"

///|
pub let launcher_human_pvc_var : String = "LIMES_LAUNCHER_HUMAN_PVC"

///|
pub let launcher_user_var : String = "LIMES_LAUNCHER_USER"

///|
pub let launcher_selinux_var : String = "LIMES_LAUNCHER_SELINUX"

///|
pub let launcher_pull_var : String = "LIMES_LAUNCHER_PULL"

///|
pub let default_launcher_cmd : String = "podman"

///|
pub let default_kubectl_cmd : String = "kubectl"

///|
pub let default_launcher_image : String = "limes:dev"

///|
pub let default_pull_policy : String = "IfNotPresent"

///|
pub let default_cpu_request : String = "250m"

///|
pub let default_cpu_limit : String = "2"

///|
pub let default_memory_request : String = "256Mi"

///|
pub let default_memory_limit : String = "2Gi"

///|
pub let default_user : String = "1000:1000"

///|
/// The user the shipped image runs as. The gateway sidecar keeps the image user (the
/// launcher never passes `--user` to it), so a root-run console gives the audit directory
/// to this uid:gid. The shipped `limes:dev` image runs as uid/gid 1000.
pub let gateway_default_user : String = "1000:1000"

///|
pub let container_prefix : String = "limes-"

///|
pub let backend_local : String = "local"

///|
pub let backend_k8s : String = "k8s"

///|
pub let pod_prefix : String = "limes-"

///|
pub let app_name_label : String = "app.kubernetes.io/name"

///|
pub let session_label : String = "limes/session"

///|
pub let managed_by_label : String = "limes/managed-by"

///|
pub let app_name : String = "limes"

///|
pub let managed_by : String = "console"

///|
pub let agent_container : String = "agent"

///|
pub let gateway_container : String = "gateway"

///|
pub let key_secret_field : String = "provider-key"

///|
pub let state_root_in_container : String = "/state"

///|
/// The gateway's usage ledger variable. The console reads the same file for the spend
/// quota; the local launcher mounts the host ledger directory at /audit in the gateway
/// container only and passes this variable consistently.
pub let audit_file_var : String = "LIMES_AUDIT_FILE"

///|
/// Where the gateway container sees the audit ledger directory. K8s already mounts the
/// audit volume here; the local launcher gives only the gateway container an rw bind mount
/// at this path.
pub let audit_root_in_container : String = "/audit"

///|
pub let workdir_in_container : String = "/work"

///|
pub let human_root_in_container : String = "/human"

///|
pub let human_root_dir : String = "human"

///|
pub let noop_refusal : String = "this deployment does not start sessions"

///|
pub let diagnostic_events_limit : Int32 = 10

///|
pub let diagnostic_event_timeout_secs : Int32 = 5

///|
pub let diagnostic_message_limit : Int32 = 2000

///|
pub let max_session_id_len : Int32 = 128

// --- runtime profiles ----------------------------------------------------------------

///|
/// Which container runtime a local launch speaks to. The runtime's CLI shape is the
/// only thing that differs; `SessionHandle.backend` and the launch record's `backend`
/// stay `"local"` for all three.
#derive(Eq, Debug)
pub(all) enum RuntimeProfile {
  Podman
  Docker
  Kiri
}

///|
pub fn RuntimeProfile::as_str(self : RuntimeProfile) -> String {
  match self {
    RuntimeProfile::Podman => "podman"
    RuntimeProfile::Docker => "docker"
    RuntimeProfile::Kiri => "kiri"
  }
}

///|
pub fn RuntimeProfile::from_name(name : String) -> RuntimeProfile? {
  match name.trim().to_owned().to_lower() {
    "podman" => Some(RuntimeProfile::Podman)
    "docker" => Some(RuntimeProfile::Docker)
    "kiri" => Some(RuntimeProfile::Kiri)
    _ => None
  }
}

///|
/// The runtime profile a command's basename selects. Path separators of both hosts are
/// understood and a trailing `.exe` is stripped, so `C:\\tools\\kiri.exe` is Kiri.
/// Unknown basenames use the podman argv shape.
pub fn profile_from_command(command : String) -> RuntimeProfile {
  let base = program_basename(command)
  let lower = base.to_lower()
  let stem = match lower.strip_suffix(".exe") {
    Some(value) => value.to_owned()
    None => lower
  }
  match stem {
    "kiri" => RuntimeProfile::Kiri
    "docker" => RuntimeProfile::Docker
    "podman" => RuntimeProfile::Podman
    _ => RuntimeProfile::Podman
  }
}

///|
/// The last path component of a command, splitting at either `/` or `\\`.
pub fn program_basename(command : String) -> String {
  let mut start = 0
  let chars = command.to_array()
  for i in 0..<chars.length() {
    if chars[i] == '/' || chars[i] == '\\' {
      start = i + 1
    }
  }
  if start >= chars.length() {
    return ""
  }
  let buf = StringBuilder()
  for i in start..<chars.length() {
    buf.write_char(chars[i])
  }
  buf.to_string()
}

///|
/// Strip a Windows extended-length path prefix: `\\\\?\\C:\\x` -> `C:\\x` and
/// `\\\\?\\UNC\\srv\\share` -> `\\\\srv\\share`.
pub fn strip_windows_extended_prefix(path : String) -> String {
  if path.has_prefix("\\\\?\\UNC\\") {
    "\\\\" + path[8:].to_owned()
  } else if path.has_prefix("\\\\?\\") {
    path[4:].to_owned()
  } else {
    path
  }
}

///|
/// Resolve how the runtime should be executed. On Windows a `.cmd` or `.bat`
/// command is run through `cmd.exe /C` instead of being executed directly (CreateProcess
/// cannot run a batch file). Returns (program, prefix_args).
pub fn program_for_command(
  command : String,
  platform : String,
) -> Result[(String, Array[String]), String] {
  let lower = program_basename(command).to_lower()
  if platform == "windows" &&
    (lower.has_suffix(".cmd") || lower.has_suffix(".bat")) {
    return Ok(("cmd.exe", ["/C", command]))
  }
  Ok((command, []))
}

///|
pub fn strip_executable_extension(command : String) -> String {
  match command.strip_suffix(".exe") {
    Some(value) => value.to_owned()
    None => command
  }
}

// --- SELinux --------------------------------------------------------------------------

///|
pub let selinux_var : String = "LIMES_LAUNCHER_SELINUX"

///|
/// `auto` (default), `on` or `off`.
#derive(Eq, Debug)
pub(all) enum SelinuxMode {
  Auto
  On
  Off
}

///|
pub fn SelinuxMode::as_str(self : SelinuxMode) -> String {
  match self {
    SelinuxMode::Auto => "auto"
    SelinuxMode::On => "on"
    SelinuxMode::Off => "off"
  }
}

///|
pub fn SelinuxMode::from_name(name : String) -> SelinuxMode? {
  match name.trim().to_owned().to_lower() {
    "auto" => Some(SelinuxMode::Auto)
    "on" => Some(SelinuxMode::On)
    "off" => Some(SelinuxMode::Off)
    _ => None
  }
}

///|
/// Whether bind mounts should carry the SELinux `:z` suffix, resolved purely from
/// the profile, mode, platform and whether the host has SELinux enabled. Windows and
/// macOS never get the suffix. On Linux, `on` always sets it, `off` never does, and
/// `auto` sets it for Podman and when the host reports SELinux for Docker/Kiri.
pub fn resolve_selinux(
  profile : RuntimeProfile,
  mode : SelinuxMode,
  platform : String,
  host_selinux : Bool,
) -> Bool {
  if platform != "linux" {
    return false
  }
  match mode {
    SelinuxMode::On => true
    SelinuxMode::Off => false
    SelinuxMode::Auto =>
      match profile {
        RuntimeProfile::Podman => true
        RuntimeProfile::Docker | RuntimeProfile::Kiri => host_selinux
      }
  }
}

///|
/// The bind-mount suffix for a resolved SELinux decision: `:z` or empty.
pub fn selinux_mount_suffix(enabled : Bool) -> String {
  if enabled {
    ":z"
  } else {
    ""
  }
}

///|
/// Render one bind mount: `source:target` with `ro` and/or `z` options.
pub fn bind_mount(
  source : String,
  target : String,
  read_only : Bool,
  selinux : Bool,
) -> String {
  let source = strip_windows_extended_prefix(source)
  let options : Array[String] = []
  if read_only {
    options.push("ro")
  }
  if selinux {
    options.push("z")
  }
  if options.length() == 0 {
    "\{source}:\{target}"
  } else {
    let buf = StringBuilder()
    buf.write_string(source)
    buf.write_string(":")
    buf.write_string(target)
    buf.write_string(":")
    for i in 0..<options.length() {
      if i > 0 {
        buf.write_string(",")
      }
      buf.write_string(options[i])
    }
    buf.to_string()
  }
}

///|
/// Probe the host for SELinux. On Linux this reads `/sys/fs/selinux/enforce`; when
/// the file is absent it falls back to `getenforce` and treats anything except
/// `Disabled` as enabled. Every failure is "no SELinux", never an error.
pub async fn detect_host_selinux() -> Bool {
  if host_platform() != "linux" {
    return false
  }
  if path_exists("/sys/fs/selinux/enforce") {
    return true
  }
  let result = match run_program("getenforce", [], filtered_env(), None, None) {
    Ok(result) => result
    Err(_) => return false
  }
  if result.exit_code != 0 {
    return false
  }
  let output = result.stdout.trim().to_owned()
  output.length() > 0 && output.to_lower() != "disabled"
}

// --- image pull policy ----------------------------------------------------------------

///|
/// Local image policy: inspect first and pull only when missing (the default), always
/// pull, or never inspect/pull. For Kubernetes the `imagePullPolicy` field is used.
#derive(Eq, Debug)
pub(all) enum PullPolicy {
  IfMissing
  Always
  Never
}

///|
pub fn PullPolicy::as_str(self : PullPolicy) -> String {
  match self {
    PullPolicy::IfMissing => "auto"
    PullPolicy::Always => "always"
    PullPolicy::Never => "never"
  }
}

///|
pub fn PullPolicy::from_name(name : String) -> PullPolicy? {
  match name.trim().to_owned().to_lower() {
    "auto" | "missing" | "if-missing" | "ifmissing" =>
      Some(PullPolicy::IfMissing)
    "always" => Some(PullPolicy::Always)
    "never" => Some(PullPolicy::Never)
    _ => None
  }
}

// --- settings -------------------------------------------------------------------------

///|
/// Which launcher backend the console was configured with.
#derive(Eq, Debug)
pub(all) enum LauncherBackend {
  Disabled
  Local
  Socket
  K8s
}

///|
pub fn LauncherBackend::as_str(self : LauncherBackend) -> String {
  match self {
    LauncherBackend::Disabled => "none"
    LauncherBackend::Local => "local"
    LauncherBackend::Socket => "socket"
    LauncherBackend::K8s => "k8s"
  }
}

///|
/// Launcher-local settings. Mirrors the fields of `crates/console/src/config.rs`'s
/// `LauncherSettings` (same names) and adds the local runtime profile and the new
/// `LIMES_LAUNCHER_USER` / `LIMES_LAUNCHER_SELINUX` / `LIMES_LAUNCHER_PULL` knobs.
/// The console's config adapter maps its Config into this value; see README.md.
#derive(Eq, Debug)
pub(all) struct LauncherSettings {
  mut backend : LauncherBackend
  mut profile : RuntimeProfile
  mut command : String
  mut image : String
  mut provider_key_file : String?
  mut kube_namespace : String?
  mut key_secret : String?
  mut image_pull_policy : String
  mut api_base : String?
  mut api_style : String?
  mut cpu_request : String
  mut cpu_limit : String
  mut memory_request : String
  mut memory_limit : String
  mut skills_config_map : String?
  mut mcp_config_map : String?
  mut state_pvc : String?
  mut audit_pvc : String?
  mut human_pvc : String?
  mut user : String
  mut selinux : SelinuxMode
  mut pull : PullPolicy
  /// Docker Engine API Unix socket path inside this process (default /var/run/docker.sock).
  mut socket_path : String?
  /// Host-visible path of this console's `home`, used for socket-backend bind sources.
  mut host_home : String?
  /// Console-internal MCP lease base passed to a session gateway.
  mut mcp_internal_url : String?
  /// Service token for the console-internal MCP/provider API.
  mut mcp_internal_token : String?
  /// Lease the LLM provider from the console instead of receiving a key at launch.
  mut provider_lease : Bool
  /// User-defined Docker network shared by the console and session containers.
  mut network : String?
}

///|
/// The default settings: no launcher, podman profile, Rust defaults for every knob.
pub fn LauncherSettings::default() -> LauncherSettings {
  {
    backend: LauncherBackend::Disabled,
    profile: RuntimeProfile::Podman,
    command: default_launcher_cmd,
    image: default_launcher_image,
    provider_key_file: None,
    kube_namespace: None,
    key_secret: None,
    image_pull_policy: default_pull_policy,
    api_base: None,
    api_style: None,
    cpu_request: default_cpu_request,
    cpu_limit: default_cpu_limit,
    memory_request: default_memory_request,
    memory_limit: default_memory_limit,
    skills_config_map: None,
    mcp_config_map: None,
    state_pvc: None,
    audit_pvc: None,
    human_pvc: None,
    user: default_user,
    selinux: SelinuxMode::Auto,
    pull: PullPolicy::IfMissing,
    socket_path: Some(default_socket_path),
    host_home: None,
    mcp_internal_url: None,
    mcp_internal_token: None,
    provider_lease: false,
    network: None,
  }
}

///|
pub impl Default for LauncherSettings with fn default() -> LauncherSettings {
  LauncherSettings::default()
}

///|
/// Alias of `LauncherSettings::default()`.
pub fn LauncherSettings::new() -> LauncherSettings {
  LauncherSettings::default()
}

///|
/// The profile a local backend should use for a configured command when no alias was
/// given. Exposed for config adapters that parse `LIMES_LAUNCHER` themselves.
pub fn resolve_local_profile(command : String) -> RuntimeProfile {
  profile_from_command(command)
}

// --- spec, handle, status -------------------------------------------------------------

///|
/// Operator-granted capabilities for one task boundary. The default is least
/// privilege: tools on, shell and forge off. The model may choose within this
/// set but cannot enlarge it; changing it is a launch-time operator decision.
#derive(Eq, Debug)
pub(all) struct SessionGrants {
  mut tools : Bool
  mut shell : Bool
  mut forge : Bool
  mut fs_read : Bool
  mut fs_write : Bool
  mut network : Bool
  mut subagents : Bool
}

///|
pub impl Default for SessionGrants with fn default() -> SessionGrants {
  SessionGrants::new()
}

///|
pub fn SessionGrants::new() -> SessionGrants {
  {
    tools: true,
    shell: false,
    forge: false,
    fs_read: true,
    fs_write: false,
    network: false,
    subagents: false,
  }
}

///|
pub fn SessionGrants::to_json(self : SessionGrants) -> Json {
  Json::object({
    "tools": Json::boolean(self.tools),
    "shell": Json::boolean(self.shell),
    "forge": Json::boolean(self.forge),
    "fsRead": Json::boolean(self.fs_read),
    "fsWrite": Json::boolean(self.fs_write),
    "network": Json::boolean(self.network),
    "subagents": Json::boolean(self.subagents),
  })
}

///|
/// What to start: the task and the few knobs a caller may vary.
pub(all) struct SessionSpec {
  mut task : String
  mut session : String?
  mut workspace : String?
  mut model : String?
  mut max_cost_usd : Double?
  mut owner : String?
  /// Opaque per-session capability token for the gateway's MCP routes. Empty means the
  /// launcher will generate one when the session starts.
  mut session_token : String
  /// Operator-granted capability set. Defaults to tools-only; shell must be
  /// explicitly enabled by the operator/user at launch.
  mut grants : SessionGrants
  /// Opaque client-supplied deduplication key for the launch request. `None` means
  /// no key was supplied; the value is recorded verbatim (never trimmed or judged)
  /// in the launch record so a repeated request can find its first result.
  mut request_id : String?
  /// The project a repo session is created from (P1b), when it uses one; carried into
  /// the launch record and omitted from JSON when None.
  mut project_id : String?
  /// Person-initiated continuation only: pass `--resume` to the host so it builds the
  /// durable recovery briefing for the existing session and includes the new task.
  /// Default false; never set automatically after a crash, restart or container exit.
  mut resume : Bool
}

///|
pub impl Default for SessionSpec with fn default() -> SessionSpec {
  {
    task: "",
    session: None,
    workspace: None,
    model: None,
    max_cost_usd: None,
    owner: None,
    session_token: "",
    grants: SessionGrants::new(),
    request_id: None,
    project_id: None,
    resume: false,
  }
}

///|
pub fn SessionSpec::new(task : String) -> SessionSpec {
  {
    task,
    session: None,
    workspace: None,
    model: None,
    max_cost_usd: None,
    owner: None,
    session_token: "",
    grants: SessionGrants::new(),
    request_id: None,
    project_id: None,
    resume: false,
  }
}

///|
/// A started (or startable) session. `backend` is exactly `"local"` or `"k8s"`;
/// `runtime` is the additive starting profile for a local session (`None` for k8s
/// and for handles rebuilt from records that predate it).
#derive(Eq, Debug)
pub(all) struct SessionHandle {
  session : String
  backend : String
  containers : Array[String]
  runtime : String?
}

///|
pub fn SessionHandle::to_json(self : SessionHandle) -> Json {
  let fields : Map[String, Json] = Map([])
  fields.set("session", Json::string(self.session))
  fields.set("backend", Json::string(self.backend))
  let containers : Array[Json] = []
  for name in self.containers {
    containers.push(Json::string(name))
  }
  fields.set("containers", Json::array(containers))
  // `runtime` is in-memory only; the HTTP handle keeps the Rust SessionHandle
  // shape ({session, backend, containers}) so the oracle and this console agree.
  Json::object(fields)
}

///|
/// What a backend can say about a handle.
#derive(Eq, Debug)
pub(all) enum SessionStatus {
  Running
  Exited(Int32)
  Unknown
}

// --- launch record --------------------------------------------------------------------

///|
/// The gateway's configured upstream recorded at launch time (userinfo redacted).
#derive(Eq, Debug)
pub(all) struct ModelEndpoint {
  api_base : String?
  api_style : String?
}

///|
pub fn ModelEndpoint::to_json(self : ModelEndpoint) -> Json {
  Json::object({
    "api_base": json_opt_string(self.api_base),
    "api_style": json_opt_string(self.api_style),
  })
}

///|
/// The Rust-serde field order for an endpoint object: `api_base` then `api_style`,
/// with nulls for unset halves. Used inside launch-record lines so the append-only
/// evidence is byte-stable for the Rust oracle and other readers.
pub fn ModelEndpoint::to_json_string(self : ModelEndpoint) -> String {
  "{\"api_base\":" +
  json_opt_string(self.api_base).stringify() +
  ",\"api_style\":" +
  json_opt_string(self.api_style).stringify() +
  "}"
}

///|
/// One launch record (`launches.record_json` in `$LIMES_HOME/console.db`): the console's
/// record that it started a session. Optional fields are omitted when None, matching the
/// Rust serde shape.
/// `runtime` is in-memory only and is never serialized.
#derive(Eq, Debug)
pub(all) struct LaunchRecord {
  ts : Int64
  session : String
  backend : String
  task : String
  containers : Array[String]
  owner : String?
  model_endpoint : ModelEndpoint?
  human_claim : String?
  stopped_at : Int64?
  runtime : String?
  /// The client's `request_id` for the launch, verbatim, when it supplied one. It is
  /// evidence for control-plane deduplication, not a judgment about the session.
  request_id : String?
  /// The project a repo session was created from (P1b), when it used one. Optional and
  /// omitted from the JSON when None so pre-P1b launch records stay identical.
  project_id : String?
}

///|
pub fn LaunchRecord::to_json(self : LaunchRecord) -> Json {
  let fields : Map[String, Json] = Map([])
  fields.set("ts", json_int(self.ts))
  fields.set("session", Json::string(self.session))
  fields.set("backend", Json::string(self.backend))
  fields.set("task", Json::string(self.task))
  let containers : Array[Json] = []
  for name in self.containers {
    containers.push(Json::string(name))
  }
  fields.set("containers", Json::array(containers))
  match self.owner {
    Some(owner) => fields.set("owner", Json::string(owner))
    None => ()
  }
  match self.model_endpoint {
    Some(endpoint) => fields.set("model_endpoint", endpoint.to_json())
    None => ()
  }
  match self.human_claim {
    Some(claim) => fields.set("human_claim", Json::string(claim))
    None => ()
  }
  match self.stopped_at {
    Some(stopped_at) => fields.set("stopped_at", json_int(stopped_at))
    None => ()
  }
  match self.request_id {
    Some(request_id) => fields.set("request_id", Json::string(request_id))
    None => ()
  }
  match self.project_id {
    Some(project_id) => fields.set("project_id", Json::string(project_id))
    None => ()
  }
  Json::object(fields)
}

///|
/// Serialize one launch record in the Rust serde field order (`ts`, `session`,
/// `backend`, `task`, `containers`, then the optional fields) and omit unset
/// optional fields. `append_launch` stores this exact JSON string as the row's
/// `record_json`, so the append-only evidence is stable regardless of HashMap iteration
/// order.
pub fn LaunchRecord::to_json_string(self : LaunchRecord) -> String {
  let buf = StringBuilder()
  buf.write_string("{\"ts\":")
  buf.write_string(self.ts.to_string())
  buf.write_string(",\"session\":")
  buf.write_string(Json::string(self.session).stringify())
  buf.write_string(",\"backend\":")
  buf.write_string(Json::string(self.backend).stringify())
  buf.write_string(",\"task\":")
  buf.write_string(Json::string(self.task).stringify())
  buf.write_string(",\"containers\":")
  let containers : Array[Json] = []
  for name in self.containers {
    containers.push(Json::string(name))
  }
  buf.write_string(Json::array(containers).stringify())
  match self.owner {
    Some(owner) => {
      buf.write_string(",\"owner\":")
      buf.write_string(Json::string(owner).stringify())
    }
    None => ()
  }
  match self.model_endpoint {
    Some(endpoint) => {
      buf.write_string(",\"model_endpoint\":")
      buf.write_string(endpoint.to_json_string())
    }
    None => ()
  }
  match self.human_claim {
    Some(claim) => {
      buf.write_string(",\"human_claim\":")
      buf.write_string(Json::string(claim).stringify())
    }
    None => ()
  }
  match self.stopped_at {
    Some(stopped_at) => {
      buf.write_string(",\"stopped_at\":")
      buf.write_string(stopped_at.to_string())
    }
    None => ()
  }
  match self.request_id {
    Some(request_id) => {
      buf.write_string(",\"request_id\":")
      buf.write_string(Json::string(request_id).stringify())
    }
    None => ()
  }
  match self.project_id {
    Some(project_id) => {
      buf.write_string(",\"project_id\":")
      buf.write_string(Json::string(project_id).stringify())
    }
    None => ()
  }
  buf.write_string("}")
  buf.to_string()
}

// --- diagnostics ----------------------------------------------------------------------

///|
/// One container's last reported state from kubelet.
#derive(Eq, Debug)
pub(all) struct ContainerDiagnostic {
  name : String
  state : String
  reason : String?
  exit_code : Int32?
  message : String?
}

///|
pub fn ContainerDiagnostic::to_json(self : ContainerDiagnostic) -> Json {
  Json::object({
    "name": Json::string(self.name),
    "state": Json::string(self.state),
    "reason": json_opt_string(self.reason),
    "exit_code": match self.exit_code {
      Some(code) => json_int(code.to_int64())
      None => Json::null()
    },
    "message": json_opt_string(self.message),
  })
}

///|
/// One kubelet/API-server event about the session Pod; `event_type` is the Rust
/// field `type`.
#derive(Eq, Debug)
pub(all) struct PodEventDiagnostic {
  event_type : String
  reason : String
  message : String
}

///|
pub fn PodEventDiagnostic::to_json(self : PodEventDiagnostic) -> Json {
  Json::object({
    "type": Json::string(self.event_type),
    "reason": Json::string(self.reason),
    "message": Json::string(self.message),
  })
}

///|
/// Best-effort evidence that a launched session failed; never contains the Pod spec,
/// its environment or a Secret reference.
#derive(Eq, Debug)
pub(all) struct SessionDiagnostics {
  phase : String?
  exit_code : Int32?
  containers : Array[ContainerDiagnostic]
  events : Array[PodEventDiagnostic]
}

///|
pub fn SessionDiagnostics::to_json(self : SessionDiagnostics) -> Json {
  let containers : Array[Json] = []
  for item in self.containers {
    containers.push(item.to_json())
  }
  let events : Array[Json] = []
  for item in self.events {
    events.push(item.to_json())
  }
  Json::object({
    "phase": json_opt_string(self.phase),
    "exit_code": match self.exit_code {
      Some(code) => json_int(code.to_int64())
      None => Json::null()
    },
    "containers": Json::array(containers),
    "events": Json::array(events),
  })
}

// --- gateway environment (shared by local and Pod rendering) --------------------------

///|
/// How one gateway environment entry gets its value.
#derive(Eq, Debug)
pub(all) enum EnvValue {
  Literal(String)
  Inherited
  Secret(String)
}

///|
/// One environment entry of a session's gateway container.
#derive(Eq, Debug)
pub(all) struct Env {
  name : String
  value : EnvValue
}

///|
/// The host audit directory the local gateway container mounts at /audit and the
/// `LIMES_AUDIT_FILE` path it sees there. `host_file` is the host file the console reads
/// (the default is `<home>/audit/usage.jsonl`); `container_file` is `/audit/<basename>`.
/// The mount is always a directory, so the gateway can create the ledger file even with a
/// read-only root filesystem.
#derive(Eq, Debug)
pub(all) struct AuditMount {
  host_file : String
  host_dir : String
  container_file : String
}

///|
/// Where a Kubernetes Pod's gateway finds its provider key.
#derive(Eq, Debug)
pub(all) enum GatewayKeySource {
  Inline(String)
  Secret(String)
}
