///|
/// The console's MoonBack application and listener.
///
/// `build_app_with_config(config, launcher)` is the production constructor: main parses the
/// configuration and builds the launcher, the server serves the routes. The Phase 0
/// `build_app(token, ui_dist)` shim stays temporarily so console/src keeps compiling; it
/// reads the rest of the configuration from the environment and keeps POST /api/echo.

///|
/// Map the console configuration's launcher settings onto the launcher package's settings.
///
/// Field-by-field (the two types mirror the same environment variables); the launcher
/// package adds the local runtime profile and the `LIMES_LAUNCHER_USER` /
/// `LIMES_LAUNCHER_SELINUX` / `LIMES_LAUNCHER_PULL` knobs.
pub fn launcher_settings_from(
  config : @core.Config,
) -> @launcher.LauncherSettings {
  let source = config.launcher
  let backend = match source.backend {
    @core.LauncherBackend::NoLauncher => @launcher.LauncherBackend::Disabled
    @core.LauncherBackend::Local => @launcher.LauncherBackend::Local
    @core.LauncherBackend::Socket => @launcher.LauncherBackend::Socket
    @core.LauncherBackend::K8s => @launcher.LauncherBackend::K8s
  }
  let profile = match source.profile {
    @core.RuntimeProfile::Podman => @launcher.RuntimeProfile::Podman
    @core.RuntimeProfile::Docker => @launcher.RuntimeProfile::Docker
    @core.RuntimeProfile::Kiri => @launcher.RuntimeProfile::Kiri
  }
  let selinux = match source.selinux {
    @core.SelinuxMode::Auto => @launcher.SelinuxMode::Auto
    @core.SelinuxMode::On => @launcher.SelinuxMode::On
    @core.SelinuxMode::Off => @launcher.SelinuxMode::Off
  }
  let pull = match source.pull {
    @core.PullPolicy::IfMissing => @launcher.PullPolicy::IfMissing
    @core.PullPolicy::Always => @launcher.PullPolicy::Always
    @core.PullPolicy::Never => @launcher.PullPolicy::Never
  }
  {
    backend,
    profile,
    command: source.command,
    image: source.image,
    provider_key_file: source.provider_key_file,
    kube_namespace: source.namespace,
    key_secret: source.key_secret,
    image_pull_policy: source.image_pull_policy,
    api_base: source.api_base,
    api_style: source.api_style,
    cpu_request: source.cpu_request,
    cpu_limit: source.cpu_limit,
    memory_request: source.memory_request,
    memory_limit: source.memory_limit,
    skills_config_map: source.skills_config_map,
    mcp_config_map: source.mcp_config_map,
    state_pvc: source.state_pvc,
    audit_pvc: source.audit_pvc,
    human_pvc: source.human_pvc,
    user: source.user,
    selinux,
    pull,
    socket_path: source.socket_path,
    host_home: source.host_home,
    mcp_internal_url: source.mcp_internal_url,
    mcp_internal_token: source.mcp_internal_token,
    provider_lease: source.provider_lease,
    network: source.network,
  }
}

///|
/// Install the durable MCP catalog sink for core's `McpCatalogSink` port. `console/durable`
/// owns the catalog file I/O under `<home>/mcp` and does not import `console/core`; the
/// composition root maps its three operations onto the core port here. Called by
/// `build_state` beside `install_db_audit_sink`; idempotent.
fn install_durable_mcp_catalog_sink() -> Unit {
  let sink = @durable.mcp_catalog_sink()
  @core.install_mcp_catalog_sink(@core.McpCatalogSink::{
    write_catalog: sink.write_catalog,
    write_session_catalog: sink.write_session_catalog,
    list_session_ids: sink.list_session_ids,
  })
}

///|
/// Install the durable secret-store read port for core's `SecretReadPort`. `console/durable`
/// owns the secret value-file reads (`secret_health`/`secret_read_sync`) and does not import
/// `console/core`; the composition root maps those two operations onto the core port here.
/// Called by `build_state` beside the audit and catalog sink installs; idempotent.
fn install_durable_secret_read_port() -> Unit {
  @core.install_secret_read_port(@core.SecretReadPort::{
    read: @durable.secret_read_sync,
    health: @durable.secret_health,
  })
}

///|
/// Build the server state for one configuration and launcher. Registries are read from
/// `console.db` (ADR 0035); startup syncs the derived tool active directories, starts the
/// managed toolhost idempotently on the socket backend when no external override is set, then
/// derives the provider control and MCP catalogs. Registry/projection failures are warnings,
/// never a failed startup.
async fn build_state(
  config : @core.Config,
  launcher : @launcher.Launcher,
  legacy_echo : Bool,
) -> ServerState {
  // Composition root: install the SQLite audit sink before any handler can record an
  // action, the durable MCP catalog sink before any request or startup refresh can write a
  // catalog, and the durable secret read port before any provider/MCP lease or credential
  // health check can read a value file. `console/core` owns all three ports; the server
  // wires the adapters in.
  install_db_audit_sink()
  install_durable_mcp_catalog_sink()
  install_durable_secret_read_port()
  let state : ServerState = {
    config,
    launcher,
    mcp: @core.McpControl::disabled(),
    mcp_signature: None,
    provider: @core.ProviderControl::disabled(),
    legacy_echo,
  }
  initialize_registries(state)
  state
}

///|
/// The production application: configuration and a constructed launcher, no Phase 0 echo.
pub async fn build_app_with_config(
  config : @core.Config,
  launcher : @launcher.Launcher,
) -> @moonback.App {
  let state = build_state(config, launcher, false)
  @moonback.App(ctx => ctx.add_middleware(dispatch_middleware(state)))
}

///|
/// Phase 0 shim: build a token-mode app from the `token` and `ui_dist` arguments plus the
/// remaining environment configuration. Keeps the old single-string constructor compiling
/// until main switches to `build_app_with_config`.
pub async fn build_app(token : String, ui_dist : String) -> @moonback.App {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(token)
      "LIMES_UI_DIST" => Some(ui_dist)
      _ => @env.get_env_var(name)
    }
  }
  let safe_get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(token)
      "LIMES_UI_DIST" => Some(ui_dist)
      "LIMES_CONSOLE_LISTEN" => Some("127.0.0.1:18991")
      _ => None
    }
  }
  let config = match @core.Config::from_source(get, None) {
    Ok(config) => config
    Err(error) => {
      eprintln(
        "limes-console: warning: could not parse the environment in the Phase 0 build_app shim (" +
        error +
        "); using token-only defaults",
      )
      match @core.Config::from_source(safe_get, None) {
        Ok(config) => config
        Err(fatal) =>
          abort(
            "limes-console: could not build a default configuration for the Phase 0 shim: " +
            fatal,
          )
      }
    }
  }
  let launcher = match
    @launcher.launcher_from_config(launcher_settings_from(config), config.home) {
    Ok(launcher) => launcher
    Err(error) => {
      eprintln(
        "limes-console: warning: could not construct the configured launcher in the Phase 0 build_app shim (" +
        error +
        "); using the read-only launcher",
      )
      @launcher.Launcher::Noop
    }
  }
  let state = build_state(config, launcher, true)
  @moonback.App(ctx => ctx.add_middleware(dispatch_middleware(state)))
}

///|
pub async fn listen(host : String, port : UInt16) -> @http.Server {
  @moonback.listen(host~, port~)
}
