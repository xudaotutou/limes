///|
/// The backend seam. Nothing in the API or the UI names a container runtime: it holds
/// one `Launcher` value and calls start/status/stop/diagnose. `Noop` refuses starts
/// (the read-only default); `Local` starts one container pair per session; `K8s`
/// creates one Pod per session.

///|
pub(all) enum Launcher {
  Noop
  Local(LocalLauncher)
  Socket(SocketLauncher)
  K8s(K8sLauncher)
}

///|
/// A fresh per-session capability token. 32 random bytes, lower-case hex. This is not a
/// provider credential: it only lets the sandbox use the MCP servers already allowed for
/// this session, and a leak costs no more than the session's own capability set.
fn generate_session_token() -> Result[String, String] {
  match @env.rand(32) {
    Some(bytes) => {
      if bytes.length() != 32 {
        return Err("could not read 32 random bytes for the MCP session token")
      }
      let buf = StringBuilder()
      for byte in bytes {
        buf.write_string(byte.to_hex())
      }
      Ok(buf.to_string())
    }
    None => Err("could not read random bytes for the MCP session token")
  }
}

///|
/// Build the launcher for a configuration. This is the only place that maps the
/// configured backend to an implementation. Fallible for k8s only: it checks at
/// startup that kubectl exists and the Kubernetes-specific settings are well formed.
pub async fn launcher_from_config(
  settings : LauncherSettings,
  home : String,
) -> Result[Launcher, String] {
  match settings.backend {
    LauncherBackend::Disabled => Ok(Launcher::Noop)
    LauncherBackend::Local =>
      Ok(Launcher::Local(LocalLauncher::new(settings, home)))
    LauncherBackend::Socket =>
      Ok(Launcher::Socket(SocketLauncher::new(settings, home)))
    LauncherBackend::K8s =>
      match K8sLauncher::new(settings, home) {
        Ok(k8s) => Ok(Launcher::K8s(k8s))
        Err(error) => Err(error)
      }
  }
}

///|
/// Alias of `launcher_from_config` for callers holding a `Result`.
pub async fn launcher_from_settings(
  settings : LauncherSettings,
  home : String,
) -> Result[Launcher, String] {
  launcher_from_config(settings, home)
}

///|
/// Start a session. Noop returns the documented refusal; Local/K8s return once the
/// runtime accepted the containers/Pod and the launch was recorded (partial starts are
/// cleaned up before an error).
pub async fn Launcher::start(
  self : Launcher,
  spec : SessionSpec,
) -> Result[SessionHandle, String] {
  let spec = spec
  if spec.session_token.length() == 0 {
    match generate_session_token() {
      Ok(token) => spec.session_token = token
      Err(error) => return Err(error)
    }
  }
  match self {
    Launcher::Noop => Err(noop_refusal)
    Launcher::Local(local_launcher) => local_launcher.start(spec)
    Launcher::Socket(socket_launcher) => socket_launcher.start(spec)
    Launcher::K8s(k8s) => k8s.start(spec)
  }
}

///|
/// Ask the backend what happened to a session it started. Noop knows nothing; Local
/// and K8s return Unknown when the runtime cannot answer (and K8s errors only when
/// kubectl answered with an unexpected failure).
pub async fn Launcher::status(
  self : Launcher,
  handle : SessionHandle,
) -> Result[SessionStatus, String] {
  match self {
    Launcher::Noop => Ok(SessionStatus::Unknown)
    Launcher::Local(local_launcher) => local_launcher.status(handle)
    Launcher::Socket(socket_launcher) => socket_launcher.status(handle)
    Launcher::K8s(k8s) => k8s.status(handle)
  }
}

///|
/// Stop a session: remove the local containers by verified ID, or delete the Pod
/// after verifying labels. Noop started nothing, so stopping is a no-op.
pub async fn Launcher::stop(
  self : Launcher,
  handle : SessionHandle,
) -> Result[Unit, String] {
  match self {
    Launcher::Noop => Ok(())
    Launcher::Local(local_launcher) => local_launcher.stop(handle)
    Launcher::Socket(socket_launcher) => socket_launcher.stop(handle)
    Launcher::K8s(k8s) => k8s.stop(handle)
  }
}

///|
/// Continue a finished session with one new task while keeping its transcript and
/// counters. Only the socket backend replaces the exited containers; other backends
/// keep their one-run semantics.
pub async fn Launcher::continue_session(
  self : Launcher,
  handle : SessionHandle,
  message : String,
  owner : String?,
  project_id~ : String? = None,
) -> Result[SessionHandle, String] {
  match self {
    Launcher::Socket(socket_launcher) =>
      socket_launcher.continue_session(handle, message, owner, project_id~)
    Launcher::Noop | Launcher::Local(_) | Launcher::K8s(_) =>
      Err("continuing a finished session is not supported by this launcher")
  }
}

///|
/// Ask a running session to stop the command in flight without stopping the session.
/// Only the socket backend can do this: it signals `limes` (PID 1 in the agent container)
/// through the Engine API. The legacy local backend stops through `host.pid` in the
/// server, and Kubernetes has no reachable host PID (the server answers 501).
pub async fn Launcher::soft_stop(
  self : Launcher,
  handle : SessionHandle,
) -> Result[Unit, String] {
  match self {
    Launcher::Socket(socket_launcher) => socket_launcher.soft_stop(handle)
    Launcher::Noop | Launcher::Local(_) | Launcher::K8s(_) =>
      Err("soft stop is only supported by the socket launcher")
  }
}

///|
/// Best-effort failure evidence for a session this console launched. Noop has none;
/// Local reports only a non-zero exit code; K8s reports Pod phase, container states
/// and bounded events, swallowing its own read errors as "no diagnostics".
pub async fn Launcher::diagnose(
  self : Launcher,
  handle : SessionHandle,
) -> Result[SessionDiagnostics?, String] {
  match self {
    Launcher::Noop => Ok(None)
    Launcher::Local(local_launcher) => local_launcher.diagnose(handle)
    Launcher::Socket(socket_launcher) => socket_launcher.diagnose(handle)
    Launcher::K8s(k8s) => k8s.diagnose(handle)
  }
}

///|
/// The API's 501 text for a deployment with no launcher. Exported so the server and the
/// read-only refusal never drift apart.
pub fn no_launcher_message() -> String {
  "\{noop_refusal}: \{launcher_var}=none is the read-only default. Restart the console with LIMES_LAUNCHER=local (and a container runtime it may call) or LIMES_LAUNCHER=k8s (and a kubectl it may call) to enable starting sessions. Everything else on this API keeps working."
}
