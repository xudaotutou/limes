///|
/// The Kubernetes backend: one Pod per session, created/read/deleted through the
/// operator's own kubectl command. No Kubernetes SDK, socket client or watch stream;
/// status is a poll of `kubectl get pod -o json`. The manifest (and an inlined key)
/// travels on stdin only, never argv; kubectl's environment never carries the key.

///|
pub(all) struct K8sLauncher {
  settings : LauncherSettings
  home : String
}

///|
/// A one-line startup warning when console provider leasing is active but a provider key
/// source is still configured: the lease wins and the key source is ignored, so a leftover
/// `limes-credentials` Secret or key file must not appear to be in use. `None` when not
/// leasing or when no key source is configured. Pure so tests can check the message without
/// capturing stderr.
fn provider_key_notice(settings : LauncherSettings) -> String? {
  if !settings.provider_lease {
    return None
  }
  let sources : Array[String] = []
  match settings.key_secret {
    Some(secret) =>
      sources.push("\{launcher_key_secret_var}=\{debug_quote(secret)}")
    None => ()
  }
  match settings.provider_key_file {
    Some(path) => sources.push("\{provider_key_file_var}=\{debug_quote(path)}")
    None => ()
  }
  if sources.length() == 0 {
    None
  } else {
    Some(
      "limes-console: warning: console provider leasing is active; the configured provider key setting(s) \{sources.join(", ")} are ignored and session gateways lease their provider from the console instead (remove them to silence this warning)",
    )
  }
}

///|
/// Validate the Kubernetes-specific settings. Called by `K8sLauncher::new` at startup
/// so a bad deployment fails before serving; `from_env` defers this to startup like the
/// Rust config does.
pub fn validate_k8s_settings(
  settings : LauncherSettings,
) -> Result[Unit, String] {
  if settings.image_pull_policy != "Always" &&
    settings.image_pull_policy != "IfNotPresent" &&
    settings.image_pull_policy != "Never" {
    return Err(
      "LIMES_LAUNCHER_PULL_POLICY must be Always, IfNotPresent or Never, got \{debug_quote(settings.image_pull_policy)}",
    )
  }
  match settings.kube_namespace {
    Some(ns) =>
      if !valid_dns1123_label(ns) {
        return Err(
          "LIMES_LAUNCHER_NAMESPACE \{debug_quote(ns)} is not a valid Kubernetes namespace name (lowercase DNS-1123 label)",
        )
      }
    None => ()
  }
  match settings.key_secret {
    Some(secret) =>
      if !valid_dns1123_subdomain(secret) {
        return Err(
          "LIMES_LAUNCHER_KEY_SECRET \{debug_quote(secret)} is not a valid Kubernetes Secret name (a lowercase DNS-1123 subdomain)",
        )
      }
    None => ()
  }
  match settings.skills_config_map {
    Some(value) =>
      if !valid_dns1123_subdomain(value) {
        return Err(
          "LIMES_LAUNCHER_SKILLS_CONFIGMAP \{debug_quote(value)} is not a valid Kubernetes ConfigMap name (a lowercase DNS-1123 subdomain)",
        )
      }
    None => ()
  }
  match settings.mcp_config_map {
    Some(value) =>
      if !valid_dns1123_subdomain(value) {
        return Err(
          "LIMES_LAUNCHER_MCP_CONFIGMAP \{debug_quote(value)} is not a valid Kubernetes ConfigMap name (a lowercase DNS-1123 subdomain)",
        )
      }
    None => ()
  }
  if settings.provider_key_file is None &&
    settings.key_secret is None &&
    !settings.provider_lease {
    return Err(
      "LIMES_LAUNCHER=k8s needs a provider key source or console provider leasing: configure \{provider_key_file_var} (inlined into the Pod spec at launch time) or LIMES_LAUNCHER_KEY_SECRET (referenced by the Pod and never read by the console), or set LIMES_LAUNCHER_MCP_INTERNAL_URL and LIMES_MCP_INTERNAL_TOKEN so session gateways lease providers from the console (LIMES_LAUNCHER_PROVIDER_LEASE=1 is implied); none is configured",
    )
  }
  Ok(())
}

///|
/// Build the Kubernetes backend, refusing at startup when settings are malformed or
/// `kubectl` is not an executable on PATH.
pub async fn K8sLauncher::new(
  settings : LauncherSettings,
  home : String,
) -> Result[K8sLauncher, String] {
  match validate_k8s_settings(settings) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if !command_available(settings.command) {
    return Err(
      "LIMES_LAUNCHER=k8s needs `kubectl`, but \{debug_quote(settings.command)} is not an executable on PATH.\n\nSet LIMES_LAUNCHER_CMD to the kubectl binary (or a wrapper that sets KUBECONFIG), and make sure the console's ServiceAccount may create, get and delete Pods in its namespace. The console only ever runs `kubectl` as a child process; it has no Kubernetes client library.",
    )
  }
  match provider_key_notice(settings) {
    Some(notice) => eprintln(notice)
    None => ()
  }
  Ok({ settings, home, })
}

///|
/// The key source for a launch, at launch time. A configured Secret wins over a file,
/// and the console never reads the key file when a Secret is configured.
async fn gateway_key_source(
  settings : LauncherSettings,
) -> Result[GatewayKeySource, String] {
  if settings.provider_lease {
    return Ok(GatewayKeySource::Inline(""))
  }
  match settings.key_secret {
    Some(secret) => return Ok(GatewayKeySource::Secret(secret))
    None => ()
  }
  match settings.provider_key_file {
    None =>
      Err(
        "no provider key source is configured for LIMES_LAUNCHER=k8s; set \{provider_key_file_var} or LIMES_LAUNCHER_KEY_SECRET",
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
          "the provider key file \{path} is empty (set \{provider_key_file_var} or use LIMES_LAUNCHER_KEY_SECRET)",
        )
      } else {
        Ok(GatewayKeySource::Inline(key))
      }
    }
  }
}

///|
fn kubectl_arguments(
  settings : LauncherSettings,
  args : Array[String],
) -> Array[String] {
  let argv : Array[String] = []
  match settings.kube_namespace {
    Some(ns) => {
      argv.push("--namespace")
      argv.push(ns)
    }
    None => ()
  }
  for arg in args {
    argv.push(arg)
  }
  argv
}

///|
async fn kubectl_run(
  settings : LauncherSettings,
  args : Array[String],
  stdin_data : String?,
) -> Result[CommandOutput, String] {
  let argv = kubectl_arguments(settings, args)
  match run_program(settings.command, argv, filtered_env(), stdin_data, None) {
    Ok(output) => Ok(output)
    Err(error) =>
      Err(
        "could not run \{debug_quote(settings.command)} (set LIMES_LAUNCHER_CMD if kubectl is not on PATH): \{error}",
      )
  }
}

///|
async fn delete_pod_raw(
  settings : LauncherSettings,
  pod : String,
) -> Result[Unit, String] {
  let args = ["delete", "pod", pod, "--grace-period=5"]
  let argv = kubectl_arguments(settings, args)
  let output = match kubectl_run(settings, args, None) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if output.exit_code == 0 {
    Ok(())
  } else {
    let subcommand = if argv.length() > 0 { argv[0] } else { "" }
    Err(failure_message(settings.command, subcommand, output))
  }
}

///|
/// The Pod, if it exists, after proving it is one this console created.
async fn fetch_managed_pod(
  launcher : K8sLauncher,
  session : String,
  pod : String,
) -> Result[Json?, String] {
  let output = match
    kubectl_run(launcher.settings, ["get", "pod", pod, "-o", "json"], None) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if output.exit_code != 0 {
    if is_not_found(output.stderr) {
      return Ok(None)
    }
    return Err(
      "could not read Pod \{debug_quote(pod)} for session \{debug_quote(session)}: \{tail(output.stderr.trim().to_owned(), 2000)}",
    )
  }
  let value = @json.parse(output.stdout) catch {
    error =>
      return Err(
        "kubectl returned invalid JSON for Pod \{debug_quote(pod)}: \{error}",
      )
  }
  match verify_managed_pod(value, session, pod) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  Ok(Some(value))
}

///|
/// Events for one Pod, bounded in time and output. A failed events query does not
/// erase the Pod/container evidence already collected.
async fn recent_pod_events(
  launcher : K8sLauncher,
  pod : String,
) -> Array[PodEventDiagnostic] {
  let selector = "--field-selector=involvedObject.kind=Pod,involvedObject.name=\{pod}"
  let request_timeout = "--request-timeout=\{diagnostic_event_timeout_secs}s"
  let args = kubectl_arguments(launcher.settings, [
    "get", "events", selector, request_timeout, "-o", "json",
  ])
  let timeout_ms = diagnostic_event_timeout_secs * 1000
  let output = match
    run_program(
      launcher.settings.command,
      args,
      filtered_env(),
      None,
      Some(timeout_ms),
    ) {
    Ok(output) => output
    Err(error) => {
      eprintln(
        "limes-console: warning: could not read events for Pod \{debug_quote(pod)}: \{error}",
      )
      return []
    }
  }
  if output.exit_code != 0 {
    eprintln(
      "limes-console: warning: could not read events for Pod \{debug_quote(pod)}: \{tail(output.stderr.trim().to_owned(), 500)}",
    )
    return []
  }
  let value = @json.parse(output.stdout) catch {
    error => {
      eprintln(
        "limes-console: warning: kubectl returned invalid JSON for events of Pod \{debug_quote(pod)}: \{error}",
      )
      return []
    }
  }
  parse_pod_events(value, pod)
}

///|
/// Start one Pod through `kubectl create -f -`. The manifest travels on stdin; the key
/// is either inline in the gateway env or a Secret reference. A failed record append
/// deletes the Pod it just created.
pub async fn K8sLauncher::start(
  self : K8sLauncher,
  spec : SessionSpec,
) -> Result[SessionHandle, String] {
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
  // With a shared human claim, the Pod mounts `subPath: <session>`; that directory
  // must exist before the Pod is created or the kubelet cannot mount /human.
  match self.settings.human_pvc {
    Some(_) => {
      let _ = match ensure_human_dir(self.home, session) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
    }
    None => ()
  }
  // The state claim likewise mounts `subPath: workspaces/<session>` at /work for every
  // session Pod (plain sessions included), so its directory must exist before create too.
  match self.settings.state_pvc {
    Some(_) => {
      let _ = match ensure_workspace_dir(self.home, session) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
    }
    None => ()
  }
  let key = match gateway_key_source(self.settings) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let manifest = match pod_manifest(self.settings, session, spec, key) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let payload = manifest.stringify()
  let handle = match handle_for_backend(session, backend_k8s) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let pod = handle.containers[0]
  // Rust's run_checked names the first argv element: with a namespace configured
  // that is "--namespace", otherwise "create". Match that in the failure detail.
  let create_argv = kubectl_arguments(self.settings, ["create", "-f", "-"])
  let create_subcommand = if create_argv.length() > 0 {
    create_argv[0]
  } else {
    ""
  }
  let output = match
    kubectl_run(self.settings, ["create", "-f", "-"], Some(payload)) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if output.exit_code != 0 {
    return Err(
      "could not create Pod \{debug_quote(pod)} for session \{debug_quote(session)}: \{failure_message(self.settings.command, create_subcommand, output)}",
    )
  }
  let record = LaunchRecord::{
    ts: now_seconds(),
    session,
    backend: backend_k8s,
    task: spec.task,
    containers: handle.containers,
    owner: spec.owner,
    model_endpoint: Some(model_endpoint_from_settings(self.settings)),
    human_claim: self.settings.human_pvc,
    stopped_at: None,
    runtime: None,
    request_id: spec.request_id,
    project_id: spec.project_id,
  }
  match append_launch(self.home, record) {
    Err(error) => {
      match delete_pod_raw(self.settings, pod) {
        Ok(_) => ()
        Err(_) => ()
      }
      Err("could not record the launch; the Pod was deleted: \{error}")
    }
    Ok(_) => Ok(handle)
  }
}

///|
/// Read a Pod's phase through `kubectl get pod -o json`, after verifying the console's
/// labels. A missing Pod, a kubectl that cannot answer or an unreadable object is
/// Unknown; a kubectl that answers with another error is an error.
pub async fn K8sLauncher::status(
  self : K8sLauncher,
  handle : SessionHandle,
) -> Result[SessionStatus, String] {
  let pod = match expected_pod_name(handle) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let output = match
    kubectl_run(self.settings, ["get", "pod", pod, "-o", "json"], None) {
    Ok(output) => output
    Err(_) => return Ok(SessionStatus::Unknown)
  }
  if output.exit_code != 0 {
    if is_not_found(output.stderr) {
      return Ok(SessionStatus::Unknown)
    }
    return Err(
      "could not read Pod \{debug_quote(pod)} for session \{debug_quote(handle.session)}: \{tail(output.stderr.trim().to_owned(), 2000)}",
    )
  }
  let value = @json.parse(output.stdout) catch {
    _ => return Ok(SessionStatus::Unknown)
  }
  match verify_managed_pod(value, handle.session, pod) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  Ok(status_from_pod(value))
}

///|
/// Delete a Pod after reading it back and verifying the console's labels; a missing
/// Pod (or one deleted by a race) is already stopped, not an error.
pub async fn K8sLauncher::stop(
  self : K8sLauncher,
  handle : SessionHandle,
) -> Result[Unit, String] {
  let pod = match expected_pod_name(handle) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match
    (match fetch_managed_pod(self, handle.session, pod) {
      Ok(value) => value
      Err(error) => return Err(error)
    }) {
    None => return Ok(())
    Some(_) => ()
  }
  let output = match
    kubectl_run(self.settings, ["delete", "pod", pod, "--grace-period=5"], None) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if output.exit_code == 0 {
    return Ok(())
  }
  if is_not_found(output.stderr) {
    return Ok(())
  }
  Err(
    "could not delete Pod \{debug_quote(pod)} for session \{debug_quote(handle.session)}: \{tail(output.stderr.trim().to_owned(), 2000)}",
  )
}

///|
async fn diagnose_inner(
  launcher : K8sLauncher,
  handle : SessionHandle,
) -> Result[SessionDiagnostics?, String] {
  let pod = match expected_pod_name(handle) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let value = match
    (match fetch_managed_pod(launcher, handle.session, pod) {
      Ok(value) => value
      Err(error) => return Err(error)
    }) {
    None => return Ok(None)
    Some(value) => value
  }
  let diagnostics = match diagnostics_from_pod(value) {
    None => return Ok(None)
    Some(diagnostics) => diagnostics
  }
  let events = recent_pod_events(launcher, pod)
  Ok(
    Some(SessionDiagnostics::{
      phase: diagnostics.phase,
      exit_code: diagnostics.exit_code,
      containers: diagnostics.containers,
      events,
    }),
  )
}

///|
/// Best-effort failure diagnostics for a session Pod: a kubectl that cannot run or
/// answer, a missing Pod or a foreign Pod yields Ok(None) rather than an API error.
pub async fn K8sLauncher::diagnose(
  self : K8sLauncher,
  handle : SessionHandle,
) -> Result[SessionDiagnostics?, String] {
  match diagnose_inner(self, handle) {
    Ok(diagnostics) => Ok(diagnostics)
    Err(error) => {
      eprintln(
        "limes-console: warning: could not read failure diagnostics for session \{debug_quote(handle.session)}: \{error}",
      )
      Ok(None)
    }
  }
}
