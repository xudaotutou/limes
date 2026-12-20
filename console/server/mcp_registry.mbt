///|
/// MCP registry hot reload.
///
/// The operator registry file can be replaced while the console runs (for example by
/// `limes-toolhost register`). Every MCP-touching request compares the file's current text
/// with the text this server last acted on, so a changed registry is picked up by the next
/// `GET /api/tools`, `/internal/mcp/*` request or session launch without a restart. An
/// unchanged file costs one read and no parsing.
///
/// A valid change replaces the in-memory control and rewrites `<home>/mcp/catalog.json`. A
/// read or validation failure keeps the last good control and leaves the catalog untouched;
/// because the broken text is remembered, it is reported once rather than re-parsed on every
/// request, and a later fix is still picked up as soon as it differs. With no registry
/// configured (`config.mcp_config_file` empty) MCP stays disabled and no file is read.

///|
/// What the console keeps serving after a failed load: the last good registry, or disabled
/// when there has not been a good registry yet (startup failure, or a registry that has
/// never been readable).
fn mcp_fallback_state(state : ServerState) -> String {
  if state.mcp.enabled {
    "keeping the last good state"
  } else {
    "MCP control plane disabled"
  }
}

///|
/// Reload the MCP registry when its file changed since the last read. Failures are warnings:
/// the last good state keeps serving and the request is never failed because of a bad edit.
async fn refresh_mcp_registry(state : ServerState) -> Unit {
  let config = state.config
  let config_file = config.mcp_config_file
  if config_file.trim().length() == 0 {
    return
  }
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
  match state.mcp_seen_text {
    Some(seen) if seen == text => return
    _ => ()
  }
  match @core.McpControl::load(config_file, config.mcp_secrets_dir) {
    Ok(control) => {
      state.mcp = control
      state.mcp_seen_text = Some(text)
      match control.write_catalog(config.home) {
        Ok(_) => ()
        Err(error) => eprintln("limes-console: warning: " + error)
      }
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
