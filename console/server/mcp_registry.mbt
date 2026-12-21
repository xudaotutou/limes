///|
/// MCP registry hot reload and effective-control refresh (ADR 0033).
///
/// The operator registry file stays the source for external MCP servers and manually
/// registered artifacts. Every MCP-touching request compares the file's current text with
/// the text this server last acted on, so a changed registry is picked up without a
/// restart. A valid change replaces the last good registry; a read or validation failure
/// keeps it and leaves the catalogs untouched (the broken text is remembered, so the
/// failure is reported once). On top of the registry, the effective control is rebuilt from
/// `console.db` active tools and the console control server (`with_dynamic`); when its
/// signature changes, the global catalog and the per-session catalogs are rewritten.
/// With no registry configured the operator registry stays disabled, while DB tools and
/// `limes_control` can still make the effective control enabled.

///|
/// What the console keeps serving after a failed load: the last good registry, or disabled
/// when there has not been a good registry yet (startup failure, or a registry that has
/// never been readable).
fn mcp_fallback_state(state : ServerState) -> String {
  if state.mcp_registry.enabled {
    "keeping the last good state"
  } else {
    "MCP control plane disabled"
  }
}

///|
/// A stable signature of everything that affects the catalogs: enabled flag, every
/// effective server's name/URL/tools, and each server's independent-session rule. A change
/// rewrites the catalogs; unchanged signatures do no file I/O.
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
/// Refresh the operator registry (when its file changed) and rebuild the effective control
/// from DB active tools + the control server. A changed effective control rewrites the
/// global catalog and the per-session catalogs; a broken registry keeps the last good
/// state and reports once.
async fn refresh_mcp_registry(state : ServerState) -> Unit {
  let config = state.config
  let config_file = config.mcp_config_file
  if config_file.trim().length() > 0 {
    let text = @fs.read_text(config_file) catch {
      error => {
        eprintln(
          "limes-console: warning: cannot read MCP registry " +
          @core.debug_quote(config_file) +
          ": " +
          error.to_string() +
          "; " +
          mcp_fallback_state(state),
        )
        return
      }
    }
    let unchanged = match state.mcp_seen_text {
      Some(seen) if seen == text => true
      _ => false
    }
    if !unchanged {
      match @core.McpControl::load(config_file, config.mcp_secrets_dir) {
        Ok(control) => {
          state.mcp_registry = control
          state.mcp_seen_text = Some(text)
        }
        Err(error) => {
          state.mcp_seen_text = Some(text)
          eprintln(
            "limes-console: warning: MCP registry " +
            @core.debug_quote(config_file) +
            " is not usable (" +
            error +
            "); " +
            mcp_fallback_state(state),
          )
        }
      }
    }
  }
  let effective = match
    state.mcp_registry.with_dynamic(
      config.home,
      config.toolhost_url,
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
