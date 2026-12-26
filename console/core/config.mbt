// Startup configuration, read from the environment once and then passed around.
//
// The one non-negotiable rule lives here: **no token, no process**. A console that came up
// without LIMES_CONSOLE_TOKEN would be an open control plane on whatever interface it
// bound (or, at best, an unusable one), so an unset, blank or malformed token is a startup
// failure with instructions rather than a warning or a generated default.
//
// Nothing here reads a provider credential. This module parses only the *path* of the file
// a configured K8s or legacy local launcher hands to a session's gateway container
// (PROVIDER_KEY_FILE_VAR) and the *name* of a Secret (LAUNCHER_KEY_SECRET_VAR); the contents
// are read at launch time by the launcher, are never logged or written, and never reach the
// agent container (ADR 0006: the gateway is the only holder). The local socket/lease path
// needs no provider key file at all: the console leases one provider per gateway.

///|
/// The default listener: loopback only, on a port in the project's console range.
pub const DEFAULT_LISTEN : String = "127.0.0.1:18991"

///|
/// The default static UI directory, as just ui builds it.
pub const DEFAULT_UI_DIST : String = "build/ui"

///|
/// The bearer token every request except GET /api/health must carry.
pub const TOKEN_VAR : String = "LIMES_CONSOLE_TOKEN"

///|
/// Where to listen (host:port; the default is 127.0.0.1:18991).
pub const LISTEN_VAR : String = "LIMES_CONSOLE_LISTEN"

///|
/// The sessions root's parent, resolved exactly as the host resolves it.
pub const HOME_VAR : String = "LIMES_HOME"

///|
/// Optional override for the directory holding the built UI (build/ui by default).
pub const UI_DIST_VAR : String = "LIMES_UI_DIST"

///|
/// Which launch backend to use: none (read-only, the default), local, k8s, the Engine-API
/// socket backend (`socket`, alias `kiri-socket`), or the legacy local aliases
/// kiri/docker/podman (see read_launcher).
pub const LAUNCHER_VAR : String = "LIMES_LAUNCHER"

///|
/// The runtime profile the launcher speaks to: `kiri`, `docker` or `podman`. The socket
/// backend defaults to kiri; the legacy local backend derives it from the command unless
/// this variable is set.
pub const LAUNCHER_PROFILE_VAR : String = "LIMES_LAUNCHER_PROFILE"

///|
/// The default Docker Engine API Unix socket inside the console container.
pub const DEFAULT_LAUNCHER_SOCKET : String = "/var/run/docker.sock"

///|
/// The command a launch backend shells out to: podman for local (kiri/docker for the
/// aliases), kubectl for k8s.
pub const LAUNCHER_CMD_VAR : String = "LIMES_LAUNCHER_CMD"

///|
/// The image a launched session runs (limes:dev by default, both backends).
pub const LAUNCHER_IMAGE_VAR : String = "LIMES_LAUNCHER_IMAGE"

///|
/// The Docker Engine API Unix socket used by the socket-first local launcher.
pub const LAUNCHER_SOCKET_VAR : String = "LIMES_LAUNCHER_SOCKET"

///|
/// The host-visible path of LIMES_HOME, used as the source of container bind mounts.
pub const LAUNCHER_HOST_HOME_VAR : String = "LIMES_LAUNCHER_HOST_HOME"

///|
/// When set, session gateways lease the LLM provider from the console instead of receiving
/// a provider key at launch. Requires the console-internal URL and service token.
pub const LAUNCHER_PROVIDER_LEASE_VAR : String = "LIMES_LAUNCHER_PROVIDER_LEASE"

///|
/// The internal console base URL a session gateway uses for MCP credential leases
/// (for example http://limes-console:18991).
pub const LAUNCHER_MCP_INTERNAL_URL_VAR : String = "LIMES_LAUNCHER_MCP_INTERNAL_URL"

///|
/// The user-defined Docker network shared by the console and its session containers.
pub const LAUNCHER_NETWORK_VAR : String = "LIMES_LAUNCHER_NETWORK"

///|
/// The Kubernetes namespace to create a session Pod in (--namespace on every kubectl).
pub const LAUNCHER_NAMESPACE_VAR : String = "LIMES_LAUNCHER_NAMESPACE"

///|
/// The name of an existing Secret whose data key holds the provider key.
pub const LAUNCHER_KEY_SECRET_VAR : String = "LIMES_LAUNCHER_KEY_SECRET"

///|
/// The imagePullPolicy for a session Pod: Always, IfNotPresent (default) or Never.
pub const LAUNCHER_PULL_POLICY_VAR : String = "LIMES_LAUNCHER_PULL_POLICY"

///|
/// The model API base a launched session's gateway container is configured with.
pub const LAUNCHER_API_BASE_VAR : String = "LIMES_LAUNCHER_API_BASE"

///|
/// The model API wire style a launched session's gateway container is configured with.
pub const LAUNCHER_API_STYLE_VAR : String = "LIMES_LAUNCHER_API_STYLE"

///|
/// The wire styles a gateway can be configured with.
pub let api_styles : Array[String] = ["openai", "anthropic", "auto"]

///|
/// CPU request for a session Pod's agent container (250m by default for k8s).
pub const LAUNCHER_CPU_REQUEST_VAR : String = "LIMES_LAUNCHER_CPU_REQUEST"

///|
/// CPU limit for a session Pod's agent container (2 by default for k8s).
pub const LAUNCHER_CPU_LIMIT_VAR : String = "LIMES_LAUNCHER_CPU_LIMIT"

///|
/// Memory request for a session Pod's agent container (256Mi by default for k8s).
pub const LAUNCHER_MEMORY_REQUEST_VAR : String = "LIMES_LAUNCHER_MEMORY_REQUEST"

///|
/// Memory limit for a session Pod's agent container (2Gi by default for k8s).
pub const LAUNCHER_MEMORY_LIMIT_VAR : String = "LIMES_LAUNCHER_MEMORY_LIMIT"

///|
/// A ConfigMap to mount read-only at /skills instead of an emptyDir.
pub const LAUNCHER_SKILLS_CONFIGMAP_VAR : String = "LIMES_LAUNCHER_SKILLS_CONFIGMAP"

///|
/// A ConfigMap to mount read-only at /mcp instead of an emptyDir (the catalog.json).
pub const LAUNCHER_MCP_CONFIGMAP_VAR : String = "LIMES_LAUNCHER_MCP_CONFIGMAP"

///|
/// A PersistentVolumeClaim for the session record (/state) instead of an emptyDir.
pub const LAUNCHER_STATE_PVC_VAR : String = "LIMES_LAUNCHER_STATE_PVC"

///|
/// A PersistentVolumeClaim for the gateway's usage ledger (/audit) instead of an emptyDir.
pub const LAUNCHER_AUDIT_PVC_VAR : String = "LIMES_LAUNCHER_AUDIT_PVC"

///|
/// A PersistentVolumeClaim shared by the console and a session Pod for the human channel.
pub const LAUNCHER_HUMAN_PVC_VAR : String = "LIMES_LAUNCHER_HUMAN_PVC"

///|
/// Local runtime: one user spec for the container (\`1000:1000\` by default).
pub const LAUNCHER_USER_VAR : String = "LIMES_LAUNCHER_USER"

///|
/// Local runtime: SELinux bind-mount labelling, \`auto\` (default), \`on\` or \`off\`.
pub const LAUNCHER_SELINUX_VAR : String = "LIMES_LAUNCHER_SELINUX"

///|
/// Local runtime: image pull policy, \`auto\` (default, pull only when missing),
/// \`always\` or \`never\`.
pub const LAUNCHER_PULL_VAR : String = "LIMES_LAUNCHER_PULL"

///|
/// A file holding the provider key that the gateway sidecar of a launched session gets.
pub const PROVIDER_KEY_FILE_VAR : String = "LIMES_PROVIDER_KEY_FILE"

///|
/// The default local container user spec.
pub const DEFAULT_LAUNCHER_USER : String = "1000:1000"

///|
/// The default container runtime command for LIMES_LAUNCHER=local.
pub const DEFAULT_LAUNCHER_CMD : String = "podman"

///|
/// The default Kubernetes command for LIMES_LAUNCHER=k8s.
pub const DEFAULT_KUBECTL_CMD : String = "kubectl"

///|
/// The default image for a launched session.
pub const DEFAULT_LAUNCHER_IMAGE : String = "limes:dev"

///|
/// The default imagePullPolicy for a session Pod.
pub const DEFAULT_PULL_POLICY : String = "IfNotPresent"

///|
/// The default CPU request for a session Pod's agent container.
pub const DEFAULT_CPU_REQUEST : String = "250m"

///|
/// The default CPU limit for a session Pod's agent container.
pub const DEFAULT_CPU_LIMIT : String = "2"

///|
/// The default memory request for a session Pod's agent container.
pub const DEFAULT_MEMORY_REQUEST : String = "256Mi"

///|
/// The default memory limit for a session Pod's agent container.
pub const DEFAULT_MEMORY_LIMIT : String = "2Gi"

// --- authentication ----------------------------------------------------------------------

///|
/// Token authentication: the single person label the shared token stands for ("person"
/// by default).
pub const PERSON_LABEL_VAR : String = "LIMES_PERSON_LABEL"

///|
/// The default person label for the single shared token.
pub const DEFAULT_PERSON_LABEL : String = "person"

// --- quotas and retention -----------------------------------------------------------------

///|
/// The maximum number of concurrently active sessions one owner may have (0 = unlimited).
pub const MAX_SESSIONS_VAR : String = "LIMES_MAX_SESSIONS_PER_OWNER"

///|
/// The maximum spend one owner may have on record before a new launch is refused (0 =
/// unlimited). Read from the gateway's usage ledger, which must carry the optional owner
/// field for this to mean anything.
pub const MAX_SPEND_VAR : String = "LIMES_MAX_SPEND_USD_PER_OWNER"

///|
/// How many days a disposable workspace copy under $LIMES_HOME/ephemeral/ is kept (0 = never
/// prune). Session records under sessions/ are never pruned.
pub const RETENTION_DAYS_VAR : String = "LIMES_RETENTION_DAYS"

///|
/// The gateway's authoritative usage ledger, as the console reads it for the spend quota.
pub const AUDIT_FILE_VAR : String = "LIMES_AUDIT_FILE"

///|
/// How often the retention sweep runs after the startup one: every 6 hours.
pub const RETENTION_INTERVAL_SECS : UInt64 = 6 * 60 * 60

///|
/// The shared bearer token and the single person label it authenticates as. Show redacts
/// the token.
pub(all) struct AuthSettings {
  /// The shared bearer token; never logged.
  mut token : String
  /// The person label every authenticated request carries.
  mut token_user : String
}

///|
pub fn AuthSettings::default() -> AuthSettings {
  { token: "", token_user: DEFAULT_PERSON_LABEL, }
}

///|
pub impl Default for AuthSettings with fn default() -> AuthSettings {
  AuthSettings::default()
}

///|
/// One token and the default person label.
pub fn AuthSettings::token_mode(token : String) -> AuthSettings {
  let settings = AuthSettings::default()
  settings.token = token
  settings
}

///|
/// One token and a named person label.
pub fn AuthSettings::token_mode_for(
  token : String,
  user : String,
) -> AuthSettings {
  let settings = AuthSettings::default()
  settings.token = token
  settings.token_user = user
  settings
}

///|
/// Redacted display: the token is never shown.
pub impl Show for AuthSettings with fn to_string(self : AuthSettings) -> String {
  let token = if self.token.length() == 0 { "<unset>" } else { "<redacted>" }
  "AuthSettings { token: \{token}, token_user: \{debug_quote(self.token_user)} }"
}

///|
pub extend AuthSettings with Show::{to_string}

///|
/// Which launcher the console was configured with.
#derive(Eq, Debug)
pub(all) enum LauncherBackend {
  /// No session can be started here; the console is read-mostly (the default).
  NoLauncher
  /// One container pair per session, started through LIMES_LAUNCHER_CMD (legacy host CLI).
  Local
  /// One container pair per session, created through the Docker Engine API on a Unix socket.
  Socket
  /// One Pod per session, created/deleted through LIMES_LAUNCHER_CMD (kubectl).
  K8s
}

///|
/// The name the API and the startup banner use.
pub fn LauncherBackend::as_str(self : LauncherBackend) -> String {
  match self {
    NoLauncher => "none"
    Local => "local"
    Socket => "socket"
    K8s => "k8s"
  }
}

///|
/// Which container runtime a local launch speaks to. The runtime's CLI shape is the only
/// thing that differs; SessionHandle.backend and the launch record's backend stay "local" for all
/// three. It mirrors console/launcher's RuntimeProfile so the server can map field by field.
#derive(Eq, Debug)
pub(all) enum RuntimeProfile {
  Podman
  Docker
  Kiri
}

///|
pub fn RuntimeProfile::as_str(self : RuntimeProfile) -> String {
  match self {
    Podman => "podman"
    Docker => "docker"
    Kiri => "kiri"
  }
}

///|
/// A runtime profile from its name (case-insensitive, trimmed), or None.
pub fn RuntimeProfile::from_name(name : String) -> RuntimeProfile? {
  match ascii_lower(trim_whitespace(name)) {
    "podman" => Some(Podman)
    "docker" => Some(Docker)
    "kiri" => Some(Kiri)
    _ => None
  }
}

///|
/// The last path component of a command, splitting at either separator.
fn program_basename(command : String) -> String {
  let chars = command.to_array()
  let mut start = 0
  for index in 0..<chars.length() {
    if chars[index] == '/' || chars[index] == '\\' {
      start = index + 1
    }
  }
  String::from_array(chars[start:chars.length()])
}

///|
/// The runtime profile a command's basename selects (path separators of both hosts are
/// understood and a trailing .exe is stripped, so C:\tools\kiri.exe is Kiri). Unknown
/// basenames use the podman argv shape, as in console/launcher.
pub fn profile_from_command(command : String) -> RuntimeProfile {
  let lower = ascii_lower(program_basename(command))
  let stem = match lower.strip_suffix(".exe") {
    Some(value) => value.to_owned()
    None => lower
  }
  match stem {
    "kiri" => Kiri
    "docker" => Docker
    "podman" => Podman
    _ => Podman
  }
}

///|
/// SELinux bind-mount labelling for the local runtime: auto (default), on or off.
#derive(Eq, Debug)
pub(all) enum SelinuxMode {
  Auto
  On
  Off
}

///|
pub fn SelinuxMode::as_str(self : SelinuxMode) -> String {
  match self {
    Auto => "auto"
    On => "on"
    Off => "off"
  }
}

///|
pub fn SelinuxMode::from_name(name : String) -> SelinuxMode? {
  match ascii_lower(trim_whitespace(name)) {
    "auto" => Some(Auto)
    "on" => Some(On)
    "off" => Some(Off)
    _ => None
  }
}

///|
/// Local image pull policy: IfMissing (default; the env name is auto), Always or Never.
/// Kubernetes uses LauncherSettings.image_pull_policy instead.
#derive(Eq, Debug)
pub(all) enum PullPolicy {
  IfMissing
  Always
  Never
}

///|
pub fn PullPolicy::as_str(self : PullPolicy) -> String {
  match self {
    IfMissing => "auto"
    Always => "always"
    Never => "never"
  }
}

///|
pub fn PullPolicy::from_name(name : String) -> PullPolicy? {
  match ascii_lower(trim_whitespace(name)) {
    "auto" | "missing" | "if-missing" | "ifmissing" => Some(IfMissing)
    "always" => Some(Always)
    "never" => Some(Never)
    _ => None
  }
}

///|
/// The launcher part of the configuration: which backend, and the knobs that backend needs.
///
/// The first four fields are shared by local and k8s; the rest are only read by the K8s
/// launcher, and the local backend leaves them at their defaults. Keeping one struct (rather
/// than an enum of settings) keeps Config simple and lets a test construct exactly the
/// fields it means to exercise.
pub(all) struct LauncherSettings {
  mut backend : LauncherBackend
  /// The runtime profile (podman / docker / kiri). The socket backend uses it to choose
  /// Podman `keep-id`, SELinux defaults and the handle's runtime; K8s ignores it.
  mut profile : RuntimeProfile
  /// The backend's command: podman for local, kubectl for k8s, or the alias/profile command
  /// for LIMES_LAUNCHER=kiri|docker|podman unless LIMES_LAUNCHER_CMD overrides it.
  mut command : String
  /// The image a session container/Pod runs.
  mut image : String
  /// The file the gateway's provider key is read from. Never its contents, only the path.
  mut provider_key_file : String?
  /// The namespace a session Pod is created in (None = the current context's).
  mut namespace : String?
  /// An existing Secret holding the provider key; takes precedence over the key file.
  mut key_secret : String?
  /// The Pod's imagePullPolicy.
  mut image_pull_policy : String
  /// The model API base a session's gateway gets as LIMES_API_BASE.
  mut api_base : String?
  /// The wire style a session's gateway gets as LIMES_API_STYLE.
  mut api_style : String?
  /// CPU request for the agent container.
  mut cpu_request : String
  /// CPU limit for the agent container.
  mut cpu_limit : String
  /// Memory request for the agent container.
  mut memory_request : String
  /// Memory limit for the agent container.
  mut memory_limit : String
  /// A ConfigMap to mount at /skills (read-only) instead of an emptyDir.
  mut skills_config_map : String?
  /// A ConfigMap to mount at /mcp (read-only) instead of an emptyDir.
  mut mcp_config_map : String?
  /// A claim for /state when the backend is k8s: the record outlives the Pod.
  mut state_pvc : String?
  /// A claim for /audit when the backend is k8s: the ledger outlives the Pod.
  mut audit_pvc : String?
  /// A claim shared with the console for /human when the backend is k8s.
  mut human_pvc : String?
  /// The local container user spec (LIMES_LAUNCHER_USER, 1000:1000 by default).
  mut user : String
  /// SELinux bind-mount labelling (LIMES_LAUNCHER_SELINUX, auto by default).
  mut selinux : SelinuxMode
  /// Local image pull policy (LIMES_LAUNCHER_PULL, auto/IfMissing by default).
  mut pull : PullPolicy
  /// Docker Engine API Unix socket inside the console container for the socket backend.
  mut socket_path : String?
  /// Host-visible path corresponding to this console's `home`; bind mount sources use it.
  mut host_home : String?
  /// Console-internal MCP lease base passed to each session gateway.
  mut mcp_internal_url : String?
  /// Service token for the console-internal MCP/provider API.
  mut mcp_internal_token : String?
  /// Lease the LLM provider from the console instead of injecting a key at launch.
  mut provider_lease : Bool
  /// Docker network shared by the console and socket session containers.
  mut network : String?
}

///|
pub fn LauncherSettings::default() -> LauncherSettings {
  {
    backend: NoLauncher,
    profile: Podman,
    command: DEFAULT_LAUNCHER_CMD,
    image: DEFAULT_LAUNCHER_IMAGE,
    provider_key_file: None,
    namespace: None,
    key_secret: None,
    image_pull_policy: DEFAULT_PULL_POLICY,
    api_base: None,
    api_style: None,
    cpu_request: DEFAULT_CPU_REQUEST,
    cpu_limit: DEFAULT_CPU_LIMIT,
    memory_request: DEFAULT_MEMORY_REQUEST,
    memory_limit: DEFAULT_MEMORY_LIMIT,
    skills_config_map: None,
    mcp_config_map: None,
    state_pvc: None,
    audit_pvc: None,
    human_pvc: None,
    user: DEFAULT_LAUNCHER_USER,
    selinux: Auto,
    pull: IfMissing,
    socket_path: Some(DEFAULT_LAUNCHER_SOCKET),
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
/// A listener address: an IP literal host (unbracketed for IPv6) and a port.
///
/// LIMES_CONSOLE_LISTEN is parsed the way Rust's SocketAddr::from_str parses it: an IP
/// literal (never a hostname), with IPv6 in brackets for the host:port form.
pub(all) struct ListenAddr {
  host : String
  port : UInt16
}

///|
/// Parse a listener address ("127.0.0.1:18991", "[::1]:18991", "0.0.0.0:9000").
///
/// The host is canonicalised: IPv4 is dotted, IPv6 is compressed lowercase, and IPv4-mapped
/// IPv6 keeps Rust's ::ffff:a.b.c.d form. A hostname, a bare IPv6 address with a port, a
/// bracket-less IPv6 port form and a port outside 0..=65535 are refused.
pub fn ListenAddr::parse(raw : String) -> Result[ListenAddr, String] {
  let text = trim_whitespace(raw)
  let pair : (String, String) = if text.has_prefix("[") {
    match text.find("]") {
      Some(close) => {
        let inside = text[1:close].to_owned()
        let rest = text[close + 1:].to_owned()
        if !rest.has_prefix(":") {
          return Err("invalid socket address syntax")
        }
        (inside, rest[1:].to_owned())
      }
      None => return Err("invalid socket address syntax")
    }
  } else {
    match text.rev_split_once(":") {
      Some((host, port)) => (host.to_owned(), port.to_owned())
      None => return Err("invalid socket address syntax")
    }
  }
  let (host_text, port_text) = pair
  let port = match parse_port(port_text) {
    Some(port) => port
    None => return Err("invalid socket address syntax")
  }
  let canonical : IpLiteral? = if text.has_prefix("[") {
    // Bracketed literals must be IPv6, as in Rust.
    if host_text.contains(":") {
      match parse_ip_literal(host_text) {
        Some(V6(host)) => Some(V6(host))
        _ => None
      }
    } else {
      None
    }
    // Unbracketed literals must be IPv4; a bare IPv6:port form is ambiguous and refused.
  } else if host_text.contains(":") {
    None
  } else {
    match parse_ip_literal(host_text) {
      Some(V4(host)) => Some(V4(host))
      _ => None
    }
  }
  match canonical {
    Some(V4(host)) => Ok({ host, port, })
    Some(V6(host)) => Ok({ host, port, })
    None => Err("invalid socket address syntax")
  }
}

///|
/// Whether the listener is on a loopback address (IPv4 127.0.0.0/8 or IPv6 ::1).
pub fn ListenAddr::is_loopback(self : ListenAddr) -> Bool {
  host_is_loopback(self.host)
}

///|
/// The address as Rust's SocketAddr Display writes it: 127.0.0.1:18991 or [::1]:18991.
pub fn ListenAddr::to_string(self : ListenAddr) -> String {
  if self.host.contains(":") {
    "[" + self.host + "]:" + self.port.to_string()
  } else {
    self.host + ":" + self.port.to_string()
  }
}

///|
pub impl Show for ListenAddr with fn to_string(self : ListenAddr) -> String {
  ListenAddr::to_string(self)
}

///|
/// Everything the process needs to run. Built once at startup; the HTTP layer only reads it.
///
/// Every field is public and mutable so tests (and the server's fixture harness) can build a
/// configuration and adjust one knob without re-parsing an environment map.

///|
/// Service token the per-session gateway uses on the console-internal MCP API.
pub const MCP_INTERNAL_TOKEN_VAR : String = "LIMES_MCP_INTERNAL_TOKEN"

///|
/// Directory holding the console-owned secret files (`<secrets_dir>/<sec_id>`, 0600).
/// The local containerized path is `/config/secrets`, outside `$LIMES_HOME`.
pub const CONSOLE_SECRETS_DIR_VAR : String = "LIMES_CONSOLE_SECRETS_DIR"

///|
/// Base URL of an external Wasm toolhost (for example `http://limes-toolhost:19876`).
/// Empty means the console uses the managed local toolhost at `MANAGED_TOOLHOST_URL`;
/// an override sets external mode and is never replaced by the managed lifecycle.
pub const TOOLHOST_URL_VAR : String = "LIMES_TOOLHOST_URL"

///|
/// The image the console-managed local toolhost container runs (`limes-toolhost:dev` by
/// default).
pub const TOOLHOST_IMAGE_VAR : String = "LIMES_TOOLHOST_IMAGE"

///|
/// The default managed toolhost image for local development.
pub const DEFAULT_TOOLHOST_IMAGE : String = "limes-toolhost:dev"

///|
/// The address the managed `limes-toolhost` container answers on the console network.
pub const MANAGED_TOOLHOST_URL : String = "http://limes-toolhost:19876"

///|
/// Operator policy: when `1|true|yes|on`, empty-permission (pure-compute) proposed tools
/// auto-activate with `shared` scope. Default off: auto-activation is `session` scope.
pub const TOOL_AUTO_GLOBAL_VAR : String = "LIMES_TOOL_AUTO_GLOBAL"

///|
/// Whether the console's model-facing `tool.propose` control endpoint and `limes_control`
/// catalog server are offered. Default on; `0|false|no|off` disables proposals only
/// (already active DB tools and operator servers keep serving).
pub const TOOL_PROPOSALS_VAR : String = "LIMES_TOOL_PROPOSALS"

///|
/// Local-only host bridge base URL (`http://127.0.0.1:<port>`). Set together with
/// `LIMES_HOST_BRIDGE_TOKEN` by the local host entry; unset or empty leaves the bridge
/// disabled (K8s, remote and read-only consoles keep `host_bridge: null`).
pub const HOST_BRIDGE_URL_VAR : String = "LIMES_HOST_BRIDGE_URL"

///|
/// Local-only host bridge bearer token (64 lower-case hex). The console hands it to the
/// browser only through authenticated `GET /api/host`; never logged or printed.
pub const HOST_BRIDGE_TOKEN_VAR : String = "LIMES_HOST_BRIDGE_TOKEN"

///|
pub(all) struct Config {
  /// $LIMES_HOME: sessions live at <home>/sessions/<id>.
  mut home : String
  /// The shared bearer token and the single person identity it authenticates as.
  mut auth : AuthSettings
  /// The address to bind.
  mut listen : ListenAddr
  /// Where the built static UI lives, if it exists.
  mut ui_dist : String
  /// Which launcher (if any) this deployment has, and its settings.
  mut launcher : LauncherSettings
  /// The maximum number of active sessions one owner may have (0 = unlimited).
  mut max_sessions_per_owner : UInt64
  /// The spend ceiling per owner, in USD, read from the usage ledger (0 = unlimited).
  mut max_spend_usd_per_owner : Double
  /// How many days an ephemeral workspace copy is kept (0 = never prune).
  mut retention_days : UInt64
  /// The gateway's usage ledger the spend quota reads (LIMES_AUDIT_FILE, or
  /// <home>/audit/usage.jsonl).
  mut audit_file : String
  /// Service token for the gateway -> console internal MCP/provider API; empty = disabled.
  mut mcp_internal_token : String
  /// External toolhost base URL override (`LIMES_TOOLHOST_URL`); empty = managed local
  /// toolhost at `MANAGED_TOOLHOST_URL`.
  mut toolhost_url : String
  /// Image the console-managed local toolhost container runs.
  mut toolhost_image : String
  /// Allow empty-permission auto-activation as shared (`LIMES_TOOL_AUTO_GLOBAL`).
  mut tool_auto_global : Bool
  /// Offer the model-facing `tool.propose` control server (`LIMES_TOOL_PROPOSALS`, on by default).
  mut tool_proposals : Bool
  /// The console's own base URL for the control MCP server (from
  /// `LIMES_LAUNCHER_MCP_INTERNAL_URL`); empty = control server not offered.
  mut console_self_url : String
  /// Console-owned secret file directory (`LIMES_CONSOLE_SECRETS_DIR`, or a fallback
  /// outside/under the home); values never enter the DB, audit, logs or argv.
  mut secrets_dir : String
  /// Local host bridge origin (`LIMES_HOST_BRIDGE_URL`); empty = bridge disabled.
  mut host_bridge_url : String
  /// Local host bridge bearer token (`LIMES_HOST_BRIDGE_TOKEN`); never logged or printed.
  mut host_bridge_token : String
}

///|
/// Redacted display: every secret is replaced before printing.
pub impl Show for Config with fn to_string(self : Config) -> String {
  "Config { home: \{debug_quote(self.home)}, auth: \{self.auth.to_string()}, listen: \{self.listen.to_string()}, ui_dist: \{debug_quote(self.ui_dist)}, launcher: \{self.launcher.backend.as_str()}, max_sessions_per_owner: \{self.max_sessions_per_owner}, max_spend_usd_per_owner: \{self.max_spend_usd_per_owner}, retention_days: \{self.retention_days}, audit_file: \{debug_quote(self.audit_file)}, mcp_internal_token: <redacted>, toolhost_url: \{debug_quote(self.toolhost_url)}, toolhost_image: \{debug_quote(self.toolhost_image)}, tool_auto_global: \{self.tool_auto_global}, tool_proposals: \{self.tool_proposals}, console_self_url: \{debug_quote(self.console_self_url)}, secrets_dir: \{debug_quote(self.secrets_dir)}, host_bridge_url: \{debug_quote(self.host_bridge_url)}, host_bridge_token: <redacted> }"
}

///|
pub extend Config with Show::{to_string}

///|
/// The environment variable that names the user's home directory: HOME on Unix,
/// USERPROFILE on Windows.
#cfg(platform="windows")
fn home_base_var() -> String {
  "USERPROFILE"
}

///|
#cfg(not(platform="windows"))
fn home_base_var() -> String {
  "HOME"
}

///|
/// Resolve the console home with the project rule: LIMES_HOME when set and non-blank, else
/// <HOME>/.limes (Windows: <USERPROFILE>/.limes), else the relative .limes when neither is
/// set.
///
/// The Rust tree was synced to this rule by the lead: crates/session/src/lib.rs
/// (default_home / default_home_base), crates/host/src/sessions.rs (home), and
/// crates/console/src/config.rs (the from_source fallback and its tests). This module keeps
/// the same rule so the MoonBit console, the host and the Rust oracle resolve one home.
fn resolve_home(get : (String) -> String?, override_home : String?) -> String {
  match override_home {
    Some(home) => home
    None =>
      match non_empty(get(HOME_VAR)) {
        Some(home) => home
        None =>
          match non_empty(get(home_base_var())) {
            Some(base) => join_path(base, ".limes")
            None => ".limes"
          }
      }
  }
}

///|
/// Read the configuration from the process environment.
///
/// LIMES_HOME defaults to <HOME>/.limes (Windows <USERPROFILE>/.limes); the console and the
/// host agree on where sessions are without a flag.
pub fn Config::from_env() -> Result[Config, String] {
  Config::from_source(fn(name) { @env.get_env_var(name) }, None)
}

///|
/// The testable core of Config::from_env.
///
/// get returns a variable's raw value (if any), and home overrides the resolved LIMES_HOME —
/// tests pass a fixture home instead of mutating process-global state.
pub fn Config::from_source(
  get : (String) -> String?,
  home : String?,
) -> Result[Config, String] {
  let resolved_home = resolve_home(get, home)
  let listen = match read_listen(get) {
    Ok(listen) => listen
    Err(error) => return Err(error)
  }
  let auth = match read_auth(get) {
    Ok(auth) => auth
    Err(error) => return Err(error)
  }
  let ui_dist = match non_empty(get(UI_DIST_VAR)) {
    Some(value) => value
    None => DEFAULT_UI_DIST
  }
  let launcher = match read_launcher(get) {
    Ok(launcher) => launcher
    Err(error) => return Err(error)
  }
  let max_sessions_per_owner = match read_count(get, MAX_SESSIONS_VAR) {
    Ok(count) => count
    Err(error) => return Err(error)
  }
  let max_spend_usd_per_owner = match read_amount(get, MAX_SPEND_VAR) {
    Ok(amount) => amount
    Err(error) => return Err(error)
  }
  let retention_days = match read_count(get, RETENTION_DAYS_VAR) {
    Ok(count) => count
    Err(error) => return Err(error)
  }
  let audit_file = match non_empty(get(AUDIT_FILE_VAR)) {
    Some(path) => path
    None => join_path(join_path(resolved_home, "audit"), "usage.jsonl")
  }
  let mcp_internal_token = non_empty(get(MCP_INTERNAL_TOKEN_VAR)).unwrap_or("")
  let toolhost_url = strip_trailing_slashes(
    non_empty(get(TOOLHOST_URL_VAR)).unwrap_or(""),
  )
  let toolhost_image = non_empty(get(TOOLHOST_IMAGE_VAR)).unwrap_or(
    DEFAULT_TOOLHOST_IMAGE,
  )
  let tool_auto_global = read_bool_flag(get, TOOL_AUTO_GLOBAL_VAR)
  let tool_proposals = match non_empty(get(TOOL_PROPOSALS_VAR)) {
    Some(value) =>
      match ascii_lower(value) {
        "0" | "false" | "no" | "off" => false
        _ => true
      }
    None => true
  }
  let console_self_url = strip_trailing_slashes(
    non_empty(get(LAUNCHER_MCP_INTERNAL_URL_VAR)).unwrap_or(""),
  )
  let secrets_dir = match non_empty(get(CONSOLE_SECRETS_DIR_VAR)) {
    Some(dir) => dir
    None =>
      match non_empty(get(PROVIDER_KEY_FILE_VAR)) {
        Some(key_file) => join_path(dirname(key_file), "secrets")
        None =>
          // The secret store must stay outside the state home: local/socket agents mount
          // the home read-only, so `<home>/secrets` would put credentials in their view.
          // The containerized start sets LIMES_CONSOLE_SECRETS_DIR=/config/secrets; a
          // hand-run `serve`/tests get the sibling `<home>.secrets` (0700).
          resolved_home + ".secrets"
      }
  }
  let (host_bridge_url, host_bridge_token) = match read_host_bridge(get) {
    Ok(pair) => pair
    Err(error) => return Err(error)
  }
  Ok({
    home: resolved_home,
    auth,
    listen,
    ui_dist,
    launcher,
    max_sessions_per_owner,
    max_spend_usd_per_owner,
    retention_days,
    audit_file,
    mcp_internal_token,
    toolhost_url,
    toolhost_image,
    tool_auto_global,
    tool_proposals,
    console_self_url,
    secrets_dir,
    host_bridge_url,
    host_bridge_token,
  })
}

///|
/// The effective toolhost base URL: the external override when set, else the managed
/// local toolhost address on the console network.
pub fn Config::toolhost_effective_url(self : Config) -> String {
  if self.toolhost_url.length() > 0 {
    self.toolhost_url
  } else {
    MANAGED_TOOLHOST_URL
  }
}

///|
/// Drop trailing `/` characters from a base URL; an empty or slash-only value becomes empty.
fn strip_trailing_slashes(value : String) -> String {
  let mut trimmed = value
  while trimmed.has_suffix("/") {
    trimmed = trimmed[:trimmed.length() - 1].to_owned()
  }
  trimmed
}

///|
/// The local host bridge pair from the environment: both unset/empty is off (`("", "")`),
/// one of them alone is a refusal naming the missing variable, and a set pair must be an
/// `http://` loopback origin plus a 64 lower-case hex token. Error messages name the
/// offending variable and never echo the token value.
fn read_host_bridge(
  get : (String) -> String?,
) -> Result[(String, String), String] {
  let url = non_empty(get(HOST_BRIDGE_URL_VAR))
  let token = non_empty(get(HOST_BRIDGE_TOKEN_VAR))
  match (url, token) {
    (None, None) => Ok(("", ""))
    (Some(_), None) =>
      Err(
        "\{HOST_BRIDGE_URL_VAR} is set but \{HOST_BRIDGE_TOKEN_VAR} is unset or empty. Set both \{HOST_BRIDGE_URL_VAR} and \{HOST_BRIDGE_TOKEN_VAR} to enable the local host bridge, or unset both to disable it.",
      )
    (None, Some(_)) =>
      Err(
        "\{HOST_BRIDGE_TOKEN_VAR} is set but \{HOST_BRIDGE_URL_VAR} is unset or empty. Set both \{HOST_BRIDGE_URL_VAR} and \{HOST_BRIDGE_TOKEN_VAR} to enable the local host bridge, or unset both to disable it.",
      )
    (Some(url), Some(token)) => {
      let origin = match validate_host_bridge_url(url) {
        Ok(origin) => origin
        Err(error) => return Err(error)
      }
      if !host_bridge_token_valid(token) {
        return Err(
          "\{HOST_BRIDGE_TOKEN_VAR} must be exactly 64 lower-case hexadecimal characters (32 random bytes, for example `openssl rand -hex 32`). The token value is never echoed in errors.",
        )
      }
      Ok((origin, token))
    }
  }
}

///|
/// Validate and normalize a host bridge origin. Only `http://` loopback origins are
/// accepted (`127.0.0.1`, `localhost` or `[::1]`, with an explicit port 1-65535); https,
/// non-loopback hosts, credentials, a path, a query or a fragment are refused. A single
/// trailing slash is ignored so the returned value is always a bare origin.
fn validate_host_bridge_url(raw : String) -> Result[String, String] {
  let example = "for example http://127.0.0.1:18992"
  let text = non_empty(Some(raw)).unwrap_or("")
  if !text.has_prefix("http://") {
    return Err(
      "\{HOST_BRIDGE_URL_VAR} must be a plain `http://` loopback origin (\{example}); https and other schemes are refused, and the local host bridge only listens on loopback.",
    )
  }
  let rest = text[7:].to_owned()
  if rest.contains("@") {
    return Err(
      "\{HOST_BRIDGE_URL_VAR} must not contain credentials (userinfo): use a bare `http://` loopback origin (\{example}).",
    )
  }
  let mut cut = rest.length()
  for separator in ["/", "?", "#"] {
    match rest.find(separator) {
      Some(index) => if index < cut { cut = index }
      None => ()
    }
  }
  let authority = rest[:cut].to_owned()
  let suffix = rest[cut:].to_owned()
  if suffix.length() > 0 && suffix != "/" {
    return Err(
      "\{HOST_BRIDGE_URL_VAR} must be a bare origin with no path, query or fragment (\{example}); only a trailing slash is ignored.",
    )
  }
  let (host, port_text) = if authority.has_prefix("[") {
    match authority.find("]") {
      Some(close) => {
        let host = authority[:close + 1].to_owned()
        let after = authority[close + 1:].to_owned()
        if !after.has_prefix(":") {
          return Err(host_bridge_url_host_message(example))
        }
        (host, after[1:].to_owned())
      }
      None => return Err(host_bridge_url_host_message(example))
    }
  } else {
    match authority.rev_split_once(":") {
      Some((host, port)) => (host.to_owned(), port.to_owned())
      None => return Err(host_bridge_url_host_message(example))
    }
  }
  if host != "127.0.0.1" && host != "localhost" && host != "[::1]" {
    return Err(host_bridge_url_host_message(example))
  }
  let port = match parse_port(port_text) {
    Some(port) if port != 0 => port
    _ =>
      return Err(
        "\{HOST_BRIDGE_URL_VAR} must include an explicit port 1-65535 (\{example}).",
      )
  }
  Ok("http://" + host + ":" + port.to_string())
}

///|
fn host_bridge_url_host_message(example : String) -> String {
  "\{HOST_BRIDGE_URL_VAR} must name a loopback host (127.0.0.1, localhost or [::1]) with an explicit port 1-65535 (\{example}); the local host bridge only listens on loopback."
}

///|
/// Whether a token is exactly 64 lower-case hexadecimal characters (32 random bytes).
fn host_bridge_token_valid(token : String) -> Bool {
  if token.length() != 64 {
    return false
  }
  for char in token.iter() {
    let hex = (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f')
    if !hex {
      return false
    }
  }
  true
}

///|
/// The shared bearer token and the single person label, or a refusal that says how to
/// fix it. Environment variables from the removed header/JWT modes are ignored.
fn read_auth(get : (String) -> String?) -> Result[AuthSettings, String] {
  let settings = AuthSettings::default()
  settings.token = match read_token(get) {
    Ok(token) => token
    Err(error) => return Err(error)
  }
  settings.token_user = match
    read_user_name(get, PERSON_LABEL_VAR, DEFAULT_PERSON_LABEL) {
    Ok(user) => user
    Err(error) => return Err(error)
  }
  Ok(settings)
}

///|
/// A user name from an environment variable (a default when unset, a refusal when malformed).
fn read_user_name(
  get : (String) -> String?,
  variable : String,
  default : String,
) -> Result[String, String] {
  match non_empty(get(variable)) {
    Some(user) =>
      match validate_user_name(user, variable) {
        Ok(_) => Ok(user)
        Err(error) => Err(error)
      }
    None => Ok(default)
  }
}

///|
/// A non-negative count from the environment (unset/empty = 0 = "the feature is off").
fn read_count(
  get : (String) -> String?,
  variable : String,
) -> Result[UInt64, String] {
  let raw = match non_empty(get(variable)) {
    Some(raw) => raw
    None => return Ok(0UL)
  }
  let value = @string.parse_uint64(raw) catch {
    _ =>
      return Err(
        "\{variable} must be a non-negative whole number (0 disables it), got \{debug_quote(raw)} (invalid digit found in string)",
      )
  }
  Ok(value)
}

///|
/// A non-negative dollar amount from the environment (unset/empty = 0 = unlimited).
fn read_amount(
  get : (String) -> String?,
  variable : String,
) -> Result[Double, String] {
  let raw = match non_empty(get(variable)) {
    Some(raw) => raw
    None => return Ok(0.0)
  }
  let value = @string.parse_double(raw) catch {
    _ =>
      return Err(
        "\{variable} must be a non-negative number of USD (0 disables it), got \{debug_quote(raw)} (invalid float literal)",
      )
  }
  if !value.is_finite() || value < 0.0 {
    return Err(
      "\{variable} must be a finite, non-negative number of USD, got \{debug_quote(raw)}",
    )
  }
  Ok(value)
}

///|
/// The token, or a refusal with instructions. Fail closed: no fallback, no generated value.
fn read_token(get : (String) -> String?) -> Result[String, String] {
  // A token pasted from $(openssl rand -hex 32) often carries a trailing newline; strip the
  // ends, but refuse a token with interior whitespace rather than guessing which part was
  // meant (a bearer token cannot contain it anyway).
  let raw = match get(TOKEN_VAR) {
    Some(raw) => raw
    None => return Err(missing_token_message())
  }
  let token = trim_whitespace(raw)
  if token.length() == 0 {
    return Err(blank_token_message())
  }
  for char in token.iter() {
    if char.is_whitespace() {
      return Err(whitespace_token_message())
    }
  }
  Ok(token)
}

///|
/// The listen address, or a refusal. Empty means "the default", never "any interface".
fn read_listen(get : (String) -> String?) -> Result[ListenAddr, String] {
  let raw = match get(LISTEN_VAR) {
    Some(raw) => trim_whitespace(raw)
    None => ""
  }
  if raw.length() == 0 {
    return match ListenAddr::parse(DEFAULT_LISTEN) {
      Ok(listen) => Ok(listen)
      Err(_) => Err("internal: default listen address is invalid")
    }
  }
  match ListenAddr::parse(raw) {
    Ok(listen) => Ok(listen)
    Err(_) =>
      Err(
        "\{LISTEN_VAR} is not a socket address: \{debug_quote(raw)} (invalid socket address syntax)\n\nWrite it as host:port, for example:\n\n    export \{LISTEN_VAR}=127.0.0.1:18991\n\nThe default, when the variable is unset, is \{DEFAULT_LISTEN} — loopback only.",
      )
  }
}

///|
/// The optional gateway wire style, or a refusal that names the variable and its values.
///
/// The comparison is case-sensitive on purpose: OpenAI is refused rather than lowered,
/// because the value is a contract with the gateway and silently rewriting it would hide a
/// configuration mistake. Empty (or whitespace) means "unset", not auto.
fn read_api_style(get : (String) -> String?) -> Result[String?, String] {
  let style = match non_empty(get(LAUNCHER_API_STYLE_VAR)) {
    Some(style) => style
    None => return Ok(None)
  }
  let mut allowed = false
  for candidate in api_styles {
    if style == candidate {
      allowed = true
    }
  }
  if !allowed {
    return Err(
      "\{LAUNCHER_API_STYLE_VAR} must be one of `openai`, `anthropic` or `auto` (lower case), got \{debug_quote(style)}.\n\nThe value is copied into every launched session's gateway container as `LIMES_API_STYLE`, so it selects the wire format the gateway speaks to the model endpoint. Unset (or empty) leaves the gateway image's own default.\n\nUse one of:\n\n    export \{LAUNCHER_API_STYLE_VAR}=openai\n    # or anthropic, or auto",
    )
  }
  Ok(Some(style))
}

///|
/// Parse the launcher settings, defaulting to none.
///
/// Starting sessions is opt-in, so an unset or empty LIMES_LAUNCHER means no launcher rather
/// than the local one. A local/socket launcher without console provider leasing needs a
/// provider key for the gateway sidecar; a launcher with neither would start a gateway that
/// cannot talk to a provider, so that is refused at startup instead of failing at the first
/// request.
fn read_bool_flag(get : (String) -> String?, name : String) -> Bool {
  match non_empty(get(name)) {
    Some(value) =>
      match value.to_lower() {
        "1" | "true" | "yes" | "on" => true
        _ => false
      }
    None => false
  }
}

///|
fn read_launcher(get : (String) -> String?) -> Result[LauncherSettings, String] {
  let raw = match get(LAUNCHER_VAR) {
    Some(raw) => raw
    None => ""
  }
  let requested = ascii_lower(trim_whitespace(raw))
  let requested_profile = match non_empty(get(LAUNCHER_PROFILE_VAR)) {
    Some(raw_profile) =>
      match RuntimeProfile::from_name(raw_profile) {
        Some(profile) => Some(profile)
        None =>
          return Err(
            "\{LAUNCHER_PROFILE_VAR} must be `kiri`, `docker` or `podman`, got \{debug_quote(raw_profile)}.\n\nThe runtime profile selects the launcher's container options: rootless Podman adds `UsernsMode: keep-id` / `--userns=keep-id` (rootful Podman omits it), SELinux defaults follow the profile, and the session handle reports it. The socket backend defaults to `kiri`; the legacy local backend derives it from \{LAUNCHER_CMD_VAR} unless set here.",
          )
      }
    None => None
  }
  let parsed_backend : (LauncherBackend, RuntimeProfile?) = match requested {
    "" | "none" => (NoLauncher, None)
    "local" => (Local, None)
    "k8s" => (K8s, None)
    "kiri" => (Local, Some(Kiri))
    "docker" => (Local, Some(Docker))
    "podman" => (Local, Some(Podman))
    "socket" | "kiri-socket" => (Socket, None)
    other =>
      return Err(
        "\{LAUNCHER_VAR} must be `none`, `local`, `k8s`, `socket`, `kiri-socket`, `kiri`, `docker` or `podman`, got \{debug_quote(other)}.\n\n`none` (the default) keeps a read-only deployment: the console shows and messages sessions but answers 501 to POST /api/sessions.\n`local` starts one container pair per session through \{LAUNCHER_CMD_VAR} (default \{DEFAULT_LAUNCHER_CMD}) and needs \{PROVIDER_KEY_FILE_VAR} unless console provider leasing is configured.\n`socket` (alias `kiri-socket`) is the single-host launcher: it calls the Docker Engine API on \{LAUNCHER_SOCKET_VAR} and creates the session containers itself. It needs \{LAUNCHER_HOST_HOME_VAR} pointing at the host-visible state directory and, unless \{LAUNCHER_PROVIDER_LEASE_VAR}=1, \{PROVIDER_KEY_FILE_VAR}.\n`kiri`, `docker` and `podman` are legacy aliases for `local` with that runtime's argv profile and default command.\n`k8s` creates one Pod per session through \{LAUNCHER_CMD_VAR} (default \{DEFAULT_KUBECTL_CMD}) and needs either \{PROVIDER_KEY_FILE_VAR} or \{LAUNCHER_KEY_SECRET_VAR}.",
      )
  }
  let (backend, alias_profile) = parsed_backend
  let alias_or_explicit = match requested_profile {
    Some(profile) => Some(profile)
    None => alias_profile
  }
  let default_command = match backend {
    K8s => DEFAULT_KUBECTL_CMD
    Local =>
      match alias_or_explicit {
        Some(profile) => profile.as_str()
        None => DEFAULT_LAUNCHER_CMD
      }
    Socket =>
      match alias_or_explicit {
        Some(profile) => profile.as_str()
        None => "kiri"
      }
    NoLauncher => DEFAULT_LAUNCHER_CMD
  }
  let command = match non_empty(get(LAUNCHER_CMD_VAR)) {
    Some(command) => command
    None => default_command
  }
  let profile = match requested_profile {
    Some(profile) => profile
    None =>
      match backend {
        Local =>
          match alias_profile {
            Some(profile) => profile
            None => profile_from_command(command)
          }
        Socket => Kiri
        NoLauncher | K8s => Podman
      }
  }
  let image = match non_empty(get(LAUNCHER_IMAGE_VAR)) {
    Some(image) => image
    None => DEFAULT_LAUNCHER_IMAGE
  }
  let provider_key_file = non_empty(get(PROVIDER_KEY_FILE_VAR))
  let key_secret = non_empty(get(LAUNCHER_KEY_SECRET_VAR))
  let namespace = non_empty(get(LAUNCHER_NAMESPACE_VAR))
  let image_pull_policy = match non_empty(get(LAUNCHER_PULL_POLICY_VAR)) {
    Some(policy) => policy
    None => DEFAULT_PULL_POLICY
  }
  let api_base = non_empty(get(LAUNCHER_API_BASE_VAR))
  let api_style = match read_api_style(get) {
    Ok(style) => style
    Err(error) => return Err(error)
  }
  let cpu_request = match non_empty(get(LAUNCHER_CPU_REQUEST_VAR)) {
    Some(value) => value
    None => DEFAULT_CPU_REQUEST
  }
  let cpu_limit = match non_empty(get(LAUNCHER_CPU_LIMIT_VAR)) {
    Some(value) => value
    None => DEFAULT_CPU_LIMIT
  }
  let memory_request = match non_empty(get(LAUNCHER_MEMORY_REQUEST_VAR)) {
    Some(value) => value
    None => DEFAULT_MEMORY_REQUEST
  }
  let memory_limit = match non_empty(get(LAUNCHER_MEMORY_LIMIT_VAR)) {
    Some(value) => value
    None => DEFAULT_MEMORY_LIMIT
  }
  let skills_config_map = non_empty(get(LAUNCHER_SKILLS_CONFIGMAP_VAR))
  let mcp_config_map = non_empty(get(LAUNCHER_MCP_CONFIGMAP_VAR))
  let state_pvc = non_empty(get(LAUNCHER_STATE_PVC_VAR))
  let audit_pvc = non_empty(get(LAUNCHER_AUDIT_PVC_VAR))
  let human_pvc = non_empty(get(LAUNCHER_HUMAN_PVC_VAR))
  let user = match non_empty(get(LAUNCHER_USER_VAR)) {
    Some(user) => {
      let mut bad_character = false
      for char in user.iter() {
        if char.is_control() || char.is_whitespace() {
          bad_character = true
        }
      }
      if bad_character {
        return Err(
          "\{LAUNCHER_USER_VAR} must be one user spec without spaces or control characters (e.g. `1000:1000`), got \{debug_quote(user)}",
        )
      }
      if user.length() > 128 {
        return Err("\{LAUNCHER_USER_VAR} is too long: at most 128 bytes")
      }
      user
    }
    None => DEFAULT_LAUNCHER_USER
  }
  let selinux = match non_empty(get(LAUNCHER_SELINUX_VAR)) {
    Some(raw) =>
      match SelinuxMode::from_name(raw) {
        Some(mode) => mode
        None =>
          return Err(
            "\{LAUNCHER_SELINUX_VAR} must be `auto`, `on` or `off`, got \{debug_quote(raw)}",
          )
      }
    None => Auto
  }
  let pull = match non_empty(get(LAUNCHER_PULL_VAR)) {
    Some(raw) =>
      match PullPolicy::from_name(raw) {
        Some(policy) => policy
        None =>
          return Err(
            "\{LAUNCHER_PULL_VAR} must be `auto` (pull only when missing), `always` or `never`, got \{debug_quote(raw)}",
          )
      }
    None => IfMissing
  }
  let socket_path = match non_empty(get(LAUNCHER_SOCKET_VAR)) {
    Some(value) => Some(value)
    None => Some(DEFAULT_LAUNCHER_SOCKET)
  }
  let host_home = non_empty(get(LAUNCHER_HOST_HOME_VAR))
  let mcp_internal_url = non_empty(get(LAUNCHER_MCP_INTERNAL_URL_VAR))
  let mcp_internal_token = non_empty(get(MCP_INTERNAL_TOKEN_VAR))
  // The console-internal channel is also enough to lease providers: the gateway can reach
  // the console, so it should not receive a long-lived key at launch.
  let provider_lease = read_bool_flag(get, LAUNCHER_PROVIDER_LEASE_VAR) ||
    (mcp_internal_url is Some(_) && mcp_internal_token is Some(_))
  let network = non_empty(get(LAUNCHER_NETWORK_VAR))

  if provider_lease && (mcp_internal_url is None || mcp_internal_token is None) {
    return Err(
      "\{LAUNCHER_PROVIDER_LEASE_VAR}=1 needs \{LAUNCHER_MCP_INTERNAL_URL_VAR} and \{MCP_INTERNAL_TOKEN_VAR}: the gateway must reach the console to lease a provider",
    )
  }
  if (backend is Local || backend is Socket) &&
    provider_key_file is None &&
    !provider_lease {
    return Err(
      "\{LAUNCHER_VAR}=local or \{LAUNCHER_VAR}=socket needs \{PROVIDER_KEY_FILE_VAR} or console provider leasing (\{LAUNCHER_PROVIDER_LEASE_VAR}=1 with the console internal URL/token).\n\nThe file can be the console-owned provider key for the session's gateway sidecar. Only the gateway container receives it (or a lease from the console); the agent container never does, so the model's commands cannot read it. Point the variable at a file only the console (and the person) can read:\n\n    export \{PROVIDER_KEY_FILE_VAR}=/run/secrets/limes-provider-key\n\nIt is never printed, logged or written into a session record.",
    )
  }
  if backend is Socket && host_home is None {
    return Err(
      "\{LAUNCHER_VAR}=socket needs \{LAUNCHER_HOST_HOME_VAR}: the Docker Engine API runs on the host, so bind sources cannot be the container's /state path. Set it to the host-visible directory that this console sees as <home> (for example the directory mounted at /state).",
    )
  }
  if backend is K8s &&
    provider_key_file is None &&
    key_secret is None &&
    !provider_lease {
    return Err(
      "\{LAUNCHER_VAR}=k8s needs a provider key for each session's gateway container. Configure one of:\n\n    export \{PROVIDER_KEY_FILE_VAR}=/run/secrets/limes-provider-key\n    # or let the Pod reference a Secret that already holds it:\n    export \{LAUNCHER_KEY_SECRET_VAR}=limes-credentials\n\nWith \{PROVIDER_KEY_FILE_VAR} the console reads the file at launch time and puts its contents into the Pod spec it sends to kubectl on stdin (never on a command line, never in a log). With \{LAUNCHER_KEY_SECRET_VAR} the console never reads the key at all: it writes a secretKeyRef and the kubelet mounts it into the gateway container only. Either way the agent container never receives it.",
    )
  }
  Ok({
    backend,
    profile,
    command,
    image,
    provider_key_file,
    namespace,
    key_secret,
    image_pull_policy,
    api_base,
    api_style,
    cpu_request,
    cpu_limit,
    memory_request,
    memory_limit,
    skills_config_map,
    mcp_config_map,
    state_pvc,
    audit_pvc,
    human_pvc,
    user,
    selinux,
    pull,
    socket_path,
    host_home,
    mcp_internal_url,
    mcp_internal_token,
    provider_lease,
    network,
  })
}

///|
fn missing_token_message() -> String {
  "\{TOKEN_VAR} is not set.\n\nThe console refuses to start without a bearer token: every request except\nGET /api/health must carry Authorization: Bearer <token>, and a console with\nno token would be an open control plane on whatever interface it binds.\n\nGenerate one and export it before starting, then keep it out of images, logs and\nshell history:\n\n    export \{TOKEN_VAR}=\"$(openssl rand -hex 32)\"\n    # or without openssl:\n    export \{TOKEN_VAR}=\"$(python3 -c 'import secrets; print(secrets.token_hex(32))')\"\n\nThe token is never printed or written to disk by this program."
}

///|
fn blank_token_message() -> String {
  "\{TOKEN_VAR} is set but empty.\n\nAn empty token would let any client in with Authorization: Bearer , so the\nconsole treats it as missing and refuses to start. Set a real secret:\n\n    export \{TOKEN_VAR}=\"$(openssl rand -hex 32)\""
}

///|
fn whitespace_token_message() -> String {
  "\{TOKEN_VAR} contains whitespace.\n\nA bearer token is a single opaque word as far as HTTP is concerned, so a token\nwith spaces or a newline inside cannot be sent back verbatim. Generate one:\n\n    export \{TOKEN_VAR}=\"$(openssl rand -hex 32)\""
}
