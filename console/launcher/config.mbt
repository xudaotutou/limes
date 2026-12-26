///|
/// Parsing the launcher's environment variables into `LauncherSettings`.
///
/// This is the launcher-local equivalent of `read_launcher` in
/// `crates/console/src/config.rs`, extended by the plan's runtime aliases and the
/// `LIMES_LAUNCHER_USER` / `LIMES_LAUNCHER_SELINUX` / `LIMES_LAUNCHER_PULL`
/// variables. An adapter that already parsed a `core.Config` can build a
/// `LauncherSettings` directly with the same field names; keeping the parser here
/// means the launcher package is testable and usable without `console/core`.

///|
fn non_empty(get : (String) -> String?, name : String) -> String? {
  match get(name) {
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
fn parse_api_style(get : (String) -> String?) -> Result[String?, String] {
  match non_empty(get, launcher_api_style_var) {
    None => Ok(None)
    Some(style) =>
      if style == "openai" || style == "anthropic" || style == "auto" {
        Ok(Some(style))
      } else {
        Err(
          "\{launcher_api_style_var} must be one of `openai`, `anthropic` or `auto` (lower case), got \{debug_quote(style)}.\n\nThe value is copied into every launched session's gateway container as `LIMES_API_STYLE`, so it selects the wire format the gateway speaks to the model endpoint. Unset (or empty) leaves the gateway image's own default.\n\nUse one of:\n\n    export \{launcher_api_style_var}=openai\n    # or anthropic, or auto",
        )
      }
  }
}

///|
fn parse_user(get : (String) -> String?) -> Result[String, String] {
  match non_empty(get, launcher_user_var) {
    None => Ok(default_user)
    Some(user) =>
      if contains_control(user) || contains_whitespace(user) {
        Err(
          "\{launcher_user_var} must be one user spec without spaces or control characters (e.g. `1000:1000`), got \{debug_quote(user)}",
        )
      } else if user.length() > 128 {
        Err("\{launcher_user_var} is too long: at most 128 bytes")
      } else {
        Ok(user)
      }
  }
}

///|
fn parse_selinux(get : (String) -> String?) -> Result[SelinuxMode, String] {
  match non_empty(get, launcher_selinux_var) {
    None => Ok(SelinuxMode::Auto)
    Some(raw) =>
      match SelinuxMode::from_name(raw) {
        Some(mode) => Ok(mode)
        None =>
          Err(
            "\{launcher_selinux_var} must be `auto`, `on` or `off`, got \{debug_quote(raw)}",
          )
      }
  }
}

///|
fn parse_pull(get : (String) -> String?) -> Result[PullPolicy, String] {
  match non_empty(get, launcher_pull_var) {
    None => Ok(PullPolicy::IfMissing)
    Some(raw) =>
      match PullPolicy::from_name(raw) {
        Some(policy) => Ok(policy)
        None =>
          Err(
            "\{launcher_pull_var} must be `auto` (pull only when missing), `always` or `never`, got \{debug_quote(raw)}",
          )
      }
  }
}

///|
/// Parse a `LauncherSettings` from an environment lookup. Mirrors the Rust config
/// parser's defaults and errors for the existing variables and adds the plan's new
/// ones. `kubectl` availability and Kubernetes object-name validation happen in
/// `K8sLauncher::new` at startup, like the Rust implementation.
pub fn LauncherSettings::from_env(
  get : (String) -> String?,
) -> Result[LauncherSettings, String] {
  let raw = match get(launcher_var) {
    Some(value) => value.trim().to_owned().to_lower()
    None => ""
  }
  let requested_profile = match non_empty(get, launcher_profile_var) {
    Some(raw_profile) =>
      match RuntimeProfile::from_name(raw_profile) {
        Some(profile) => Some(profile)
        None =>
          return Err(
            "\{launcher_profile_var} must be `kiri`, `docker` or `podman`, got \{debug_quote(raw_profile)}.\n\nThe runtime profile selects the launcher's container options: rootless Podman adds `UsernsMode: keep-id` / `--userns=keep-id` (rootful Podman omits it), SELinux defaults follow the profile, and the session handle reports it. The socket backend defaults to `kiri`; the legacy local backend derives it from \{launcher_cmd_var} unless set here.",
          )
      }
    None => None
  }
  let parsed_backend : (LauncherBackend, RuntimeProfile?) = match raw {
    "" | "none" => (LauncherBackend::Disabled, None)
    "local" => (LauncherBackend::Local, None)
    "k8s" => (LauncherBackend::K8s, None)
    "kiri" => (LauncherBackend::Local, Some(RuntimeProfile::Kiri))
    "docker" => (LauncherBackend::Local, Some(RuntimeProfile::Docker))
    "podman" => (LauncherBackend::Local, Some(RuntimeProfile::Podman))
    "socket" | "kiri-socket" => (LauncherBackend::Socket, None)
    other =>
      return Err(
        "\{launcher_var} must be `none`, `local`, `k8s`, `socket`, `kiri-socket`, `kiri`, `docker` or `podman`, got \{debug_quote(other)}.\n\n`none` (the default) keeps a read-only deployment: the console shows and messages sessions but answers 501 to POST /api/sessions.\n`local` starts one container pair per session through \{launcher_cmd_var} (default \{default_launcher_cmd}) and needs \{provider_key_file_var}.\n`socket` (alias `kiri-socket`) is the single-host launcher: it calls the Docker Engine API on \{launcher_socket_var} and creates the session containers itself. It needs \{launcher_host_home_var} pointing at the host-visible state directory and, unless \{launcher_provider_lease_var}=1, \{provider_key_file_var}.\n`kiri`, `docker` and `podman` are legacy aliases for `local` with that runtime's argv profile and default command.\n`k8s` creates one Pod per session through \{launcher_cmd_var} (default \{default_kubectl_cmd}) and needs either \{provider_key_file_var} or \{launcher_key_secret_var}.",
      )
  }
  let (backend, alias_profile) = parsed_backend
  let alias_or_explicit = match requested_profile {
    Some(profile) => Some(profile)
    None => alias_profile
  }
  let default_command = match backend {
    LauncherBackend::K8s => default_kubectl_cmd
    LauncherBackend::Socket =>
      match alias_or_explicit {
        Some(profile) => profile.as_str()
        None => "kiri"
      }
    LauncherBackend::Local =>
      match alias_or_explicit {
        Some(profile) => profile.as_str()
        None => default_launcher_cmd
      }
    LauncherBackend::Disabled => default_launcher_cmd
  }
  let command = match non_empty(get, launcher_cmd_var) {
    Some(value) => value
    None => default_command
  }
  let profile = match requested_profile {
    Some(profile) => profile
    None =>
      match backend {
        LauncherBackend::Local =>
          match alias_profile {
            Some(profile) => profile
            None => resolve_local_profile(command)
          }
        LauncherBackend::Socket => RuntimeProfile::Kiri
        LauncherBackend::Disabled | LauncherBackend::K8s =>
          RuntimeProfile::Podman
      }
  }
  let image = match non_empty(get, launcher_image_var) {
    Some(value) => value
    None => default_launcher_image
  }
  let provider_key_file = non_empty(get, provider_key_file_var)
  let key_secret = non_empty(get, launcher_key_secret_var)
  let kube_namespace = non_empty(get, launcher_namespace_var)
  let image_pull_policy = match non_empty(get, launcher_pull_policy_var) {
    Some(value) => value
    None => default_pull_policy
  }
  let api_base = non_empty(get, launcher_api_base_var)
  let api_style = match parse_api_style(get) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let cpu_request = match non_empty(get, launcher_cpu_request_var) {
    Some(value) => value
    None => default_cpu_request
  }
  let cpu_limit = match non_empty(get, launcher_cpu_limit_var) {
    Some(value) => value
    None => default_cpu_limit
  }
  let memory_request = match non_empty(get, launcher_memory_request_var) {
    Some(value) => value
    None => default_memory_request
  }
  let memory_limit = match non_empty(get, launcher_memory_limit_var) {
    Some(value) => value
    None => default_memory_limit
  }
  let skills_config_map = non_empty(get, launcher_skills_configmap_var)
  let mcp_config_map = non_empty(get, launcher_mcp_configmap_var)
  let state_pvc = non_empty(get, launcher_state_pvc_var)
  let audit_pvc = non_empty(get, launcher_audit_pvc_var)
  let human_pvc = non_empty(get, launcher_human_pvc_var)
  let user = match parse_user(get) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let selinux = match parse_selinux(get) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let pull = match parse_pull(get) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let socket_path = match non_empty(get, launcher_socket_var) {
    Some(value) => Some(value)
    None => Some(default_socket_path)
  }
  let host_home = non_empty(get, launcher_host_home_var)
  let mcp_internal_url = non_empty(get, launcher_mcp_internal_url_var)
  let mcp_internal_token = non_empty(get, mcp_internal_token_var)
  let provider_lease = (match non_empty(get, launcher_provider_lease_var) {
      Some(value) =>
        match value.to_lower() {
          "1" | "true" | "yes" | "on" => true
          _ => false
        }
      None => false
    }) ||
    (mcp_internal_url is Some(_) && mcp_internal_token is Some(_))
  let network = non_empty(get, launcher_network_var)
  if provider_lease && (mcp_internal_url is None || mcp_internal_token is None) {
    return Err(
      "\{launcher_provider_lease_var}=1 needs \{launcher_mcp_internal_url_var} and \{mcp_internal_token_var}: the gateway must reach the console to lease a provider",
    )
  }
  if (backend is LauncherBackend::Local || backend is LauncherBackend::Socket) &&
    provider_key_file is None &&
    !provider_lease {
    return Err(
      "\{launcher_var}=local or \{launcher_var}=socket needs \{provider_key_file_var} or console provider leasing (\{launcher_provider_lease_var}=1 with the console internal URL/token).\n\nThe file holds the provider key for the session's gateway sidecar. Only the gateway container receives it; the agent container never does, so the model's commands cannot read it. Point the variable at a file only the console (and the person) can read:\n\n    export \{provider_key_file_var}=/run/secrets/limes-provider-key\n\nIt is read at launch time and never printed, logged or written by the console.",
    )
  }
  if backend is LauncherBackend::K8s &&
    provider_key_file is None &&
    key_secret is None &&
    !provider_lease {
    return Err(
      "\{launcher_var}=k8s needs a provider key for each session's gateway container. Configure one of:\n\n    export \{provider_key_file_var}=/run/secrets/limes-provider-key\n    # or let the Pod reference a Secret that already holds it:\n    export \{launcher_key_secret_var}=limes-credentials\n\nWith \{provider_key_file_var} the console reads the file at launch time and puts its contents into the Pod spec it sends to `kubectl` on stdin (never on a command line, never in a log). With \{launcher_key_secret_var} the console never reads the key at all: it writes a `secretKeyRef` and the kubelet mounts it into the gateway container only. Either way the agent container never receives it.",
    )
  }
  if backend is LauncherBackend::Socket && host_home is None {
    return Err(
      "\{launcher_var}=socket needs \{launcher_host_home_var}: the Docker Engine API runs on the host, so bind sources cannot be the container's /state path. Set it to the host-visible directory that this console sees as <home> (for example the directory mounted at /state).",
    )
  }
  Ok({
    backend,
    profile,
    command,
    image,
    provider_key_file,
    kube_namespace,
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
/// Parse a `LauncherSettings` from the current process environment.
pub fn LauncherSettings::from_env_default() -> Result[LauncherSettings, String] {
  LauncherSettings::from_env(@env.get_env_var)
}
