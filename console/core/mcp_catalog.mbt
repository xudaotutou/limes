// The MCP catalog store port (ADR 0037 Phase 3).
//
// Core owns the catalog shape, the enable rule, session-id validation and the rewrite set,
// but it no longer touches the filesystem for catalogs. The composition root installs an
// `McpCatalogSink` with `install_mcp_catalog_sink`: `console/server` wires the durable file
// store (`console/durable`), and tests can install an in-memory sink. Without an installed
// sink the catalog writers fail predictably instead of silently writing nothing.
//
// The catalog itself is discovery data only: session containers mount `<home>` read-only at
// `/state`, and the gateway's per-session policy remains authoritative.

///|
/// The catalog file store port installed at composition time. `write_catalog` writes the
/// global catalog `<home>/mcp/catalog.json`; `write_session_catalog` writes one
/// `<home>/mcp/catalogs/<session>.json` (core has already validated `session`); and
/// `list_session_ids` returns the raw candidate ids from the catalog and session
/// directories (core validates, dedupes and sorts them).
pub(all) struct McpCatalogSink {
  write_catalog : (String, @json.Json) -> Result[Unit, String]
  write_session_catalog : (String, String, @json.Json) -> Result[Unit, String]
  list_session_ids : (String) -> Array[String]
}

///|
/// The installed catalog sink, or `None` before composition installs one.
let installed_mcp_catalog_sink : Ref[McpCatalogSink?] = Ref(None)

///|
/// Install the MCP catalog sink used by the catalog writers. Called by the server's
/// composition root (and by tests); installing again replaces the previous sink.
pub fn install_mcp_catalog_sink(sink : McpCatalogSink) -> Unit {
  installed_mcp_catalog_sink.val = Some(sink)
}

///|
/// Remove the installed MCP catalog sink. Production never calls this; tests use it to
/// check the predictable no-sink behavior.
pub fn clear_mcp_catalog_sink() -> Unit {
  installed_mcp_catalog_sink.val = None
}

///|
/// The installed sink, or the predictable error the catalog writers return when the
/// composition root has not installed one.
fn require_mcp_catalog_sink() -> Result[McpCatalogSink, String] {
  match installed_mcp_catalog_sink.val {
    Some(sink) => Ok(sink)
    None =>
      Err(
        "MCP catalog sink is not installed (install_mcp_catalog_sink must run at composition time)",
      )
  }
}
