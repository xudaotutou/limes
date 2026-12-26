///|
/// Effective MCP control and catalog refresh (ADR 0035).
///
/// `console.db` is the source: the DB MCP servers (`mcp_servers` + `mcp_server_sessions`),
/// the active DB tools and `limes_control` are combined by `McpControl::with_dynamic` on
/// every MCP-touching request, so a person's create/update/delete or a tool
/// grant/reject/revoke takes effect without a restart. There is no registry file to watch or
/// hot-reload. The toolhost URL is the external override when set, otherwise the managed
/// URL only while the managed toolhost reports `running`; when it is stopped, failed or
/// unsupported, active DB tools stay unserved. When the effective control's signature
/// changes, the global and per-session catalogs are rewritten; a DB read failure keeps the
/// last good control.

///|
/// Map one `console.db` provider row to the core-owned provider record. The SQLite adapter
/// is the only layer that knows its row type; core parses/validates the record fields.
fn provider_record_from_row(row : @db.ProviderRow) -> @core.ProviderRecord {
  {
    name: row.name,
    base_url: row.base_url,
    style: row.style,
    api_tags_json: row.api_tags_json,
    anthropic_version: row.anthropic_version,
    credential_ref: row.credential_ref,
    is_default: row.is_default,
    enabled: row.enabled,
  }
}

///|
/// Read the provider registry from `<home>/console.db` through the SQLite adapter, map the
/// rows to core records and let core build the control. Keeps the pre-inversion error texts.
fn load_provider_control(
  home : String,
  secrets_dir : String,
) -> Result[@core.ProviderControl, String] {
  let rows = match @db.list_providers(home) {
    Ok(value) => value
    Err(error) => return Err("cannot read providers from console.db: " + error)
  }
  let pairs = match @db.list_provider_sessions(home) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "cannot read the session provider overrides from console.db: " + error,
      )
  }
  let sessions : Map[String, String] = Map([])
  for pair in pairs {
    sessions[pair.0] = pair.1
  }
  let records : Array[@core.ProviderRecord] = []
  for row in rows {
    records.push(provider_record_from_row(row))
  }
  @core.ProviderControl::from_rows(records, sessions, secrets_dir)
}

///|
/// Map one `console.db` MCP-server row to the core-owned record.
fn mcp_server_record_from_row(row : @db.McpServerRow) -> @core.McpServerRecord {
  {
    name: row.name,
    url: row.url,
    auth_header: row.auth_header,
    credential_ref: row.credential_ref,
    tools_json: row.tools_json,
    artifact_json: row.artifact_json,
    enabled: row.enabled,
  }
}

///|
/// Read the MCP registry (servers and allowlists) from `<home>/console.db`, map the rows to
/// core records and let core build the base control. Keeps the pre-inversion error texts.
fn load_mcp_control(
  home : String,
  secrets_dir : String,
) -> Result[@core.McpControl, String] {
  let rows = match @db.list_mcp_servers(home) {
    Ok(value) => value
    Err(error) =>
      return Err("cannot read MCP servers from console.db: " + error)
  }
  let pairs = match @db.list_mcp_server_sessions(home) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "cannot read the MCP server allowlists from console.db: " + error,
      )
  }
  let allowlists : Map[String, Array[String]] = Map([])
  for pair in pairs {
    match allowlists.get(pair.0) {
      Some(existing) => existing.push(pair.1)
      None => {
        let list : Array[String] = [pair.1]
        allowlists[pair.0] = list
      }
    }
  }
  let records : Array[@core.McpServerRecord] = []
  for row in rows {
    records.push(mcp_server_record_from_row(row))
  }
  @core.McpControl::from_rows(records, allowlists, secrets_dir)
}

///|
/// Map one `console.db` active-tool row to the core-owned record used by
/// `McpControl::with_dynamic`.
fn active_tool_record_from_row(row : @db.ToolRow) -> @core.ActiveToolRecord {
  {
    id: row.id,
    name: row.name,
    version: row.version,
    description: row.description,
    manifest_json: row.manifest_json,
    wasm_sha256: row.wasm_sha256,
    scope: row.scope,
    session_id: row.session_id,
  }
}

///|
/// Read the active DB tools from `<home>/console.db` and map them to core records.
fn load_active_tools(
  home : String,
) -> Result[Array[@core.ActiveToolRecord], String] {
  let rows = match @db.list_active_tools(home) {
    Ok(value) => value
    Err(error) =>
      return Err("cannot read active tools from console.db: " + error)
  }
  let records : Array[@core.ActiveToolRecord] = []
  for row in rows {
    records.push(active_tool_record_from_row(row))
  }
  Ok(records)
}

///|
/// The base URL active DB tools are served at, or `""` when they are not served: the
/// external `LIMES_TOOLHOST_URL` override if set, else the managed URL only while the
/// stored toolhost state is `mode=managed, status=running`.
fn served_toolhost_url(state : ServerState) -> String {
  let config = state.config
  if config.toolhost_url.trim().length() > 0 {
    return config.toolhost_url.trim().to_owned()
  }
  match @db.get_toolhost(config.home) {
    Ok(Some(row)) =>
      if row.mode == "managed" && row.status == "running" {
        config.toolhost_effective_url()
      } else {
        ""
      }
    _ => ""
  }
}

///|
/// Rebuild the provider control from `console.db` and store it on the server state.
fn reload_provider_control(
  state : ServerState,
) -> Result[@core.ProviderControl, String] {
  match load_provider_control(state.config.home, state.config.secrets_dir) {
    Ok(control) => {
      state.provider = control
      Ok(control)
    }
    Err(error) => Err(error)
  }
}

///|
/// A stable signature of everything that affects the catalogs: enabled flag, every
/// effective server's name/URL/tools, and each server's session rule. A change rewrites
/// the catalogs; unchanged signatures do no file I/O.
fn mcp_control_signature(control : @core.McpControl) -> String {
  let parts : Array[String] = []
  parts.push(if control.enabled { "enabled" } else { "disabled" })
  for server in control.servers {
    let mut text = "server=" + server.name + "|" + server.url + "|"
    text = text + (if server.independent { "independent" } else { "registry" })
    match server.allowed_sessions {
      Some(sessions) => text = text + "|sessions=" + sessions.join(",")
      None => text = text + "|sessions=*"
    }
    if server.session_header {
      text = text + "|header"
    }
    for tool in server.tools {
      text = text +
        "|tool=" +
        tool.name +
        "|" +
        tool.description +
        "|" +
        tool.input_schema.stringify()
    }
    parts.push(text)
  }
  parts.join("\n")
}

///|
/// Write the global catalog and every per-session catalog from the current effective
/// control; failures are warnings (discovery data must not fail a request).
fn write_mcp_catalogs(state : ServerState, control : @core.McpControl) -> Unit {
  match control.write_catalog(state.config.home) {
    Ok(_) => ()
    Err(error) => eprintln("limes-console: warning: " + error)
  }
  match control.write_all_session_catalogs(state.config.home) {
    Ok(_) => ()
    Err(error) => eprintln("limes-console: warning: " + error)
  }
}

///|
/// Write one session's catalog on demand (lease/policy/create); best effort with a
/// warning. Only writes when the effective control is enabled.
fn write_session_catalog_best_effort(
  state : ServerState,
  session_id : String,
) -> Unit {
  if !state.mcp.enabled {
    return
  }
  match state.mcp.write_session_catalog(state.config.home, session_id) {
    Ok(_) => ()
    Err(error) => eprintln("limes-console: warning: " + error)
  }
}

///|
/// Rebuild the effective MCP control from `console.db` (configured servers + active DB
/// tools + control server). A changed effective control rewrites the global and
/// per-session catalogs; a DB read failure keeps the last good state and reports a warning.
fn refresh_mcp_registry(state : ServerState) -> Unit {
  let config = state.config
  let base = match load_mcp_control(config.home, config.secrets_dir) {
    Ok(value) => value
    Err(error) => {
      eprintln(
        "limes-console: warning: could not read the MCP registry from console.db (" +
        error +
        "); keeping the last good state",
      )
      return
    }
  }
  let active_tools = match load_active_tools(config.home) {
    Ok(value) => value
    Err(error) => {
      eprintln(
        "limes-console: warning: could not build the effective MCP control (" +
        error +
        "); keeping the last good state",
      )
      return
    }
  }
  let effective = match
    base.with_dynamic(
      active_tools,
      served_toolhost_url(state),
      config.tool_proposals,
      config.console_self_url,
    ) {
    Ok(value) => value
    Err(error) => {
      eprintln(
        "limes-console: warning: could not build the effective MCP control (" +
        error +
        "); keeping the last good state",
      )
      return
    }
  }
  let signature = mcp_control_signature(effective)
  let changed = match state.mcp_signature {
    Some(seen) if seen == signature => false
    _ => true
  }
  state.mcp = effective
  if changed {
    state.mcp_signature = Some(signature)
    write_mcp_catalogs(state, state.mcp)
  }
}

///|
/// Start the managed toolhost on the socket backend and persist its state. Soft: a missing
/// image or runtime error becomes a `failed` row and a warning; the console keeps running.
/// `warn_failure` is false when the caller only refreshes state without needing the toolhost.
async fn start_managed_toolhost(
  state : ServerState,
  warn_failure : Bool,
) -> Unit {
  let config = state.config
  let settings = launcher_settings_from(config)
  let now = @launcher.now_seconds()
  let row = match
    @launcher.toolhost_start(settings, config.home, config.toolhost_image, None) {
    Ok(status) => toolhost_row_from_status(state, status, now)
    Err(error) => toolhost_failed_row(state, error, now)
  }
  match persist_toolhost_row(state, row) {
    Ok(stored) =>
      if warn_failure && stored.status != "running" {
        eprintln(
          "limes-console: warning: managed toolhost is " +
          stored.status +
          " (" +
          stored.detail +
          "); active DB tools stay unserved until it starts",
        )
      }
    Err(error) =>
      eprintln(
        "limes-console: warning: could not store the toolhost state: " + error,
      )
  }
}

///|
/// Ensure the managed toolhost is up before an active tool must be served (auto-activation
/// or a person grant). No-op for external overrides and non-socket launchers; best effort.
async fn ensure_managed_toolhost(state : ServerState) -> Unit {
  let config = state.config
  if config.toolhost_url.trim().length() > 0 {
    return
  }
  if !(config.launcher.backend is @core.LauncherBackend::Socket) {
    return
  }
  start_managed_toolhost(state, true)
}

///|
/// Server-startup initialization: the managed toolhost is optional and lazy. With at least
/// one materialized active tool under `<home>/tools/active/`, start it idempotently on the
/// socket backend; with none, start **no** container and only refresh the stored state (a
/// previously started toolhost stays up until stopped or `down`; a fresh install reports
/// `stopped`). A missing image is a soft `failed` status with a hint; the console keeps
/// running with DB tools unserved. External override, provider control and the first MCP
/// catalogs are handled as before. Never throws: a registry problem is a warning, not a
/// failed startup.
async fn initialize_registries(state : ServerState) -> Unit {
  let config = state.config
  if config.toolhost_url.trim().length() > 0 {
    let row = toolhost_external_row(
      state, "LIMES_TOOLHOST_URL is set; the console uses the external toolhost and manages no container",
    )
    match persist_toolhost_row(state, row) {
      Ok(_) => ()
      Err(error) =>
        eprintln(
          "limes-console: warning: could not store the toolhost state: " + error,
        )
    }
  } else if config.launcher.backend is @core.LauncherBackend::Socket {
    if @launcher.tools_active_nonempty(config.home) {
      start_managed_toolhost(state, true)
    } else {
      // No active Wasm tools: do not start a container. Refresh the stored state so a
      // stale `running` row is not trusted; an existing owned toolhost keeps running until
      // Stop/down (explicit Start also keeps it up).
      match toolhost_refresh(state) {
        Ok(_) => ()
        Err(_) => ()
      }
    }
  } else {
    // No managed toolhost on this backend (or no launcher): record the real state so a
    // stale `running` row from an earlier run cannot make DB tools look served.
    match toolhost_refresh(state) {
      Ok(_) => ()
      Err(_) => ()
    }
  }
  match reload_provider_control(state) {
    Ok(_) => ()
    Err(error) =>
      eprintln(
        "limes-console: warning: LLM provider control plane disabled: " + error,
      )
  }
  refresh_mcp_registry(state)
}
