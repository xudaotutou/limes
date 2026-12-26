///|
/// Person-triggered MCP discovery persistence (ADR 0035, ADR 0037 Phase 3): the
/// transport/credential target a saved server was probed against and the guarded save of
/// the discovered tool catalog.
///
/// Secret values stay out of this module: a target carries only the `credential_ref` id,
/// and the server reads the value from the core secret store for the probe's auth header.
/// The save re-reads the server, refuses to overwrite a concurrent edit to its transport or
/// credential, and writes only the discovered tools and `updated_at`. Server rows and CRUD
/// live in `registry.mbt`, which this module calls.

///|
/// The fields of a saved MCP server that discovery probes and compares: name, URL, auth
/// header and credential reference. A change to any of them makes an in-flight probe's
/// tools stale.
pub(all) struct McpDiscoveryTarget {
  name : String
  url : String
  auth_header : String
  credential_ref : String?
}

///|
/// Project a stored MCP server entry onto the fields discovery probes.
pub fn McpDiscoveryTarget::from_server(
  server : McpServerEntry,
) -> McpDiscoveryTarget {
  {
    name: server.name,
    url: server.url,
    auth_header: server.auth_header,
    credential_ref: server.credential_ref,
  }
}

///|
/// Whether two targets name the same server transport and credential.
pub fn McpDiscoveryTarget::same_as(
  self : McpDiscoveryTarget,
  other : McpDiscoveryTarget,
) -> Bool {
  self.name == other.name &&
  self.url == other.url &&
  self.auth_header == other.auth_header &&
  self.credential_ref == other.credential_ref
}

///|
/// Outcome of saving one discovery's tools. `ReadFailed`/`SaveFailed` carry the raw SQL
/// adapter error; the server adds its own context prefix and audit row.
pub(all) enum McpDiscoverySave {
  Saved(McpServerEntry)
  Missing
  Changed
  ReadFailed(String)
  SaveFailed(String)
}

///|
/// Save the tools discovered for the target `expected`, but only when the stored server
/// still has the same transport/credential as when the probe started. The row's other
/// fields (artifact metadata, enabled flag, `created_at`) are preserved; `tools_json` is
/// the canonical JSON of `tools` and `updated_at` is set from the caller.
pub fn save_mcp_discovered_tools(
  home : String,
  expected : McpDiscoveryTarget,
  tools : Array[@core.McpTool],
  updated_at : Int64,
) -> McpDiscoverySave {
  let latest = match get_mcp_server(home, expected.name) {
    Ok(Some(value)) => value
    Ok(None) => return McpDiscoverySave::Missing
    Err(error) => return McpDiscoverySave::ReadFailed(error)
  }
  if !McpDiscoveryTarget::from_server(latest).same_as(expected) {
    return McpDiscoverySave::Changed
  }
  let updated : McpServerEntry = {
    ..latest,
    tools_json: @core.mcp_tools_to_json(tools).stringify(),
    updated_at,
  }
  match upsert_mcp_server(home, updated) {
    Ok(saved) => McpDiscoverySave::Saved(saved)
    Err(error) => McpDiscoverySave::SaveFailed(error)
  }
}
