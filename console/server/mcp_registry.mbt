///|
/// Effective MCP control, derived catalog refresh and derived tool active-directory sync
/// (ADR 0035; ADR 0037 Phase 4b).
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
///
/// Two derived projections are materialized at explicit boundaries from the DB facts: the
/// MCP catalogs under `<home>/mcp/` (`refresh_mcp_registry`) and the tool active directories
/// under `<home>/tools/active/` (`sync_tool_active_dirs` / `refresh_tool_active_dirs`, which
/// calls `console/durable`'s `sync_active_tools`). Both are host-owned storage maintenance:
/// they write derived files and outbox rows only, never DB facts, grants, sessions, audit,
/// or the toolhost lifecycle.
///
/// Tool active-directory mutations/syncs additionally serialize on the package-level
/// process-local `tool_active_lock` defined below, so DB active-tool snapshots, durable
/// syncs and `sync_tool_active` marks cannot interleave across grant, auto activation,
/// revoke, reconcile and startup.

///|
/// Read the provider registry from `<home>/console.db` through the repository layer, map
/// the rows to core records and let core build the control. Keeps the pre-inversion error
/// texts.
fn load_provider_control(
  home : String,
  secrets_dir : String,
) -> Result[@core.ProviderControl, String] {
  let records = match @repo.list_provider_records(home) {
    Ok(value) => value
    Err(error) => return Err("cannot read providers from console.db: " + error)
  }
  let pairs = match @repo.list_provider_session_overrides(home) {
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
  @core.ProviderControl::from_rows(records, sessions, secrets_dir)
}

///|
/// Read the MCP registry (servers and allowlists) from `<home>/console.db` through the
/// repository layer, map the rows to core records and let core build the base control.
/// Keeps the pre-inversion error texts.
fn load_mcp_control(
  home : String,
  secrets_dir : String,
) -> Result[@core.McpControl, String] {
  let records = match @repo.list_mcp_server_records(home) {
    Ok(value) => value
    Err(error) =>
      return Err("cannot read MCP servers from console.db: " + error)
  }
  let pairs = match @repo.list_mcp_server_allowlists(home) {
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
  @core.McpControl::from_rows(records, allowlists, secrets_dir)
}

///|
/// Read the active DB tools from `<home>/console.db` through the repository layer and map
/// them to core records.
fn load_active_tools(
  home : String,
) -> Result[Array[@core.ActiveToolRecord], String] {
  match @repo.list_active_tool_records(home) {
    Ok(value) => Ok(value)
    Err(error) => Err("cannot read active tools from console.db: " + error)
  }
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
  match @repo.get_toolhost_record(config.home) {
    Ok(Some(record)) =>
      if record.mode == "managed" && record.status == "running" {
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
/// Load the effective MCP control (configured servers + active DB tools + control server)
/// from `<home>/console.db`. The returned error text is factual and already names the
/// failed step; `refresh_mcp_registry` adds the "keeping the last good state" advice.
fn load_effective_mcp_control(
  state : ServerState,
) -> Result[@core.McpControl, String] {
  let config = state.config
  let base = match load_mcp_control(config.home, config.secrets_dir) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "could not read the MCP registry from console.db (" + error + ")",
      )
  }
  let active_tools = match load_active_tools(config.home) {
    Ok(value) => value
    Err(error) =>
      return Err("could not build the effective MCP control (" + error + ")")
  }
  match
    base.with_dynamic(
      active_tools,
      served_toolhost_url(state),
      config.tool_proposals,
      config.console_self_url,
    ) {
    Ok(value) => Ok(value)
    Err(error) =>
      Err("could not build the effective MCP control (" + error + ")")
  }
}

///|
/// Write the global catalog and every per-session catalog from the effective control.
/// Returns `Ok(())` only when both writes succeed; the individual error texts are preserved
/// and joined with `"; "` when both fail. Discovery data must not fail a request, so
/// callers warn and record the failure as an outbox fact instead.
fn materialize_mcp_catalogs(
  state : ServerState,
  control : @core.McpControl,
) -> Result[Unit, String] {
  let errors : Array[String] = []
  match control.write_catalog(state.config.home) {
    Ok(_) => ()
    Err(error) => errors.push(error)
  }
  match control.write_all_session_catalogs(state.config.home) {
    Ok(_) => ()
    Err(error) => errors.push(error)
  }
  if errors.length() == 0 {
    Ok(())
  } else {
    Err(errors.join("; "))
  }
}

///|
/// Mark the open outbox rows for one derived-projection `action` done after a successful
/// explicit-boundary materialization. A DB marking failure is a warning only: the derived
/// projection write already succeeded and must not be turned into a request failure.
fn mark_open_outbox_action_done(state : ServerState, action : String) -> Unit {
  match @repo.mark_open_outbox_done(state.config.home, action) {
    Ok(_) => ()
    Err(error) =>
      eprintln(
        "limes-console: warning: could not mark open outbox rows for action " +
        rust_quote(action) +
        " done: " +
        error,
      )
  }
}

///|
/// Mark the open outbox rows for one derived-projection `action` failed after a failed
/// explicit-boundary materialization, recording the factual error. A DB marking failure is a
/// warning only.
fn mark_open_outbox_action_failed(
  state : ServerState,
  action : String,
  failure : String,
) -> Unit {
  match @repo.mark_open_outbox_failed(state.config.home, action, failure) {
    Ok(_) => ()
    Err(error) =>
      eprintln(
        "limes-console: warning: could not mark open outbox rows for action " +
        rust_quote(action) +
        " failed: " +
        error,
      )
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
/// tools + control server) and materialize the derived catalogs at an explicit boundary.
///
/// A changed effective control, or any open `refresh_mcp_catalogs` outbox row, rewrites the
/// global and per-session catalogs (an enqueued row always gets an actual idempotent write,
/// even when the signature is unchanged, so a deleted or stale catalog file is repaired).
/// When there are no open rows and the signature is unchanged, no file I/O happens and
/// nothing is marked. `state.mcp` always reflects the newly loaded effective control; the
/// catalog signature advances only after a successful materialization, so a failed write is
/// retried at the next explicit boundary. A DB read or build failure keeps the last good
/// state and reports a warning. Outbox marking is a best effort warning; it never turns a
/// successful catalog write into a request failure.
fn refresh_mcp_registry(state : ServerState) -> Unit {
  let effective = match load_effective_mcp_control(state) {
    Ok(value) => value
    Err(error) => {
      eprintln(
        "limes-console: warning: " + error + "; keeping the last good state",
      )
      return
    }
  }
  let signature = mcp_control_signature(effective)
  let changed = match state.mcp_signature {
    Some(seen) if seen == signature => false
    _ => true
  }
  let action = @repo.outbox_action_refresh_mcp_catalogs
  let mut open_rows : Int64 = 0L
  let mut counted = true
  match @repo.count_open_outbox_action(state.config.home, action) {
    Ok(value) => open_rows = value
    Err(error) => {
      counted = false
      eprintln(
        "limes-console: warning: could not count open outbox rows for outbox action " +
        rust_quote(action) +
        ": " +
        error,
      )
    }
  }
  state.mcp = effective
  // Skip file I/O only when the signature is unchanged AND the open-row count succeeded and
  // is zero. If the count itself failed, materialize (idempotent) instead of marking rows
  // done without a write.
  if !changed && counted && open_rows == 0L {
    return
  }
  match materialize_mcp_catalogs(state, effective) {
    Ok(_) => {
      state.mcp_signature = Some(signature)
      mark_open_outbox_action_done(state, action)
    }
    Err(error) => {
      eprintln("limes-console: warning: " + error)
      mark_open_outbox_action_failed(state, action, error)
    }
  }
}

///|
/// Process-local mutex serializing every mutation of the derived tool active directories
/// (`<home>/tools/active/`) with its DB fact commit and `sync_tool_active` outbox row marks
/// (ADR 0037 Phase 4b). One console process owns one home, and the lock is package-level so
/// person grant, auto activation, revoke, the reconciler's `sync_tool_active` handler and
/// the startup refresh all order through it: a stale DB active-tool snapshot can never be
/// synced (or marked done) after a newer activation/revoke commit, and a failed activation
/// rollback never races a competing activation's materialized directory.
///
/// It is a plain non-re-entrant async mutex. Callers that already hold it use the
/// `*_locked` helpers / `sync_tool_active_dirs`; `refresh_tool_active_dirs` is the
/// self-locking entry point and must not be called while holding the lock. Every critical
/// section releases it with `defer` so every return, error and async-cancellation path
/// unlocks.
let tool_active_lock : @async.Mutex = @async.Mutex::Mutex()

///|
/// Load the desired active tool set for the `<home>/tools/active/` projection from
/// `console.db` through the repository layer: every active tool's directory name and
/// candidate tool id. A DB read failure is contextual and factual. Callers hold
/// `tool_active_lock` through the load, sync and outbox marks.
fn load_active_tool_specs(
  home : String,
) -> Result[Array[@durable.ToolActiveSpec], String] {
  let records = match @repo.list_active_tools(home) {
    Ok(value) => value
    Err(error) =>
      return Err("could not read active tools from console.db (" + error + ")")
  }
  let specs : Array[@durable.ToolActiveSpec] = []
  for record in records {
    specs.push(@durable.ToolActiveSpec::{
      name: record.name,
      tool_id: record.id,
    })
  }
  Ok(specs)
}

///|
/// Sync the derived `<home>/tools/active/` directory to the DB's active tool set at an
/// explicit boundary: list active tools through the repository layer, then ask
/// `console/durable` to materialize/remove active directories. No DB writes, no toolhost
/// start/stop, no policy/grants/session/audit change. A DB load or sync failure is factual
/// and returned without logging; explicit-boundary callers warn and record the failed fact.
///
/// Unlocked: the caller must hold `tool_active_lock` across the DB snapshot read, the
/// durable sync and the outbox marks (see `refresh_tool_active_dirs_locked` and the
/// reconciler's sync branch). Calling it unlocked could apply a stale snapshot after a
/// newer DB commit.
async fn sync_tool_active_dirs(state : ServerState) -> Result[Unit, String] {
  let home = state.config.home
  let specs = match load_active_tool_specs(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match @durable.sync_active_tools(home, specs) {
    Ok(_) => Ok(())
    Err(error) => Err("could not sync the tool active directory: " + error)
  }
}

///|
/// Explicit-boundary tool active-directory refresh, unlocked: the caller must hold
/// `tool_active_lock`. Fully sync the derived `<home>/tools/active/` directory from the DB
/// active tools, then mark all open `sync_tool_active` outbox rows done; on failure warn
/// and mark all open rows failed with the factual error. Never throws and never turns a
/// committed request into a 500; a DB marking failure is only a warning. Sync itself never
/// starts/stops a toolhost.
async fn refresh_tool_active_dirs_locked(state : ServerState) -> Unit {
  let action = @repo.outbox_action_sync_tool_active
  match sync_tool_active_dirs(state) {
    Ok(_) => mark_open_outbox_action_done(state, action)
    Err(error) => {
      eprintln("limes-console: warning: " + error)
      mark_open_outbox_action_failed(state, action, error)
    }
  }
}

///|
/// Explicit-boundary tool active-directory refresh (self-locking): acquires
/// `tool_active_lock`, runs `refresh_tool_active_dirs_locked`, and releases the lock via
/// `defer` on every path. Must not be called while the lock is already held (inside a
/// locked activation/revoke/reconcile critical section call
/// `refresh_tool_active_dirs_locked` instead).
async fn refresh_tool_active_dirs(state : ServerState) -> Unit {
  tool_active_lock.acquire()
  defer tool_active_lock.release()
  refresh_tool_active_dirs_locked(state)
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
/// Server-startup initialization: the managed toolhost is optional and lazy. Startup first
/// runs the explicit-boundary derived-projection refresh for the tool active directories
/// (`refresh_tool_active_dirs`): a DB-active tool with a missing/stale active directory is
/// repaired before the lazy-start rule looks at the directory, and a stale/orphan active
/// directory is removed before the "active nonempty" check. That refresh may mark open
/// `sync_tool_active` rows done/failed, warns on failure, never calls the reconcile API and
/// never starts/stops a toolhost. The managed toolhost is then started idempotently on the
/// socket backend only when at least one materialized active tool remains under
/// `<home>/tools/active/`; with none, **no** container starts and only the stored state is
/// refreshed (a previously started toolhost stays up until stopped or `down`; a fresh
/// install reports `stopped`). A missing image is a soft `failed` status with a hint; the
/// console keeps running with DB tools unserved. External override, provider control and
/// the MCP catalogs are handled as before; the catalog refresh is the other explicit
/// boundary and may materialize catalogs and resolve open refresh rows. Never throws: a
/// registry or projection problem is a warning, not a failed startup.
async fn initialize_registries(state : ServerState) -> Unit {
  let config = state.config
  // Explicit boundary for the derived active directories, before the lazy-start/refresh
  // block inspects `<home>/tools/active/`: sync first, then the existing toolhost rule.
  // `refresh_tool_active_dirs` self-locks `tool_active_lock` around its DB load, durable
  // sync and marks, so startup cannot apply a stale snapshot after a concurrent commit.
  refresh_tool_active_dirs(state)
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
    if @durable.tools_active_nonempty(config.home) {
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
  // Startup reports unresolved derived-projection outbox rows as a warning; it never
  // retries them or calls the reconcile API (reconciliation is strictly person-triggered).
  // The startup explicit boundaries above (active-directory sync and catalog refresh) may
  // already have resolved rows before this report reads the summary.
  report_outbox_startup(state)
}
