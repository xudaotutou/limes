///|
/// Core-record loaders shared with `console/server/mcp_registry.mbt` (ADR 0037 Phase 3).
///
/// The provider/MCP control loaders live in `registry.mbt`; this module owns the
/// active-tool and toolhost-state reads that are not part of the person-registry CRUD. The
/// server keeps building `ProviderControl`/`McpControl` with core's `from_rows` and
/// `with_dynamic`; only the SQL adapter calls and row mapping live here.

///|
/// Map one repository tool record to the core-owned record `McpControl::with_dynamic`
/// uses to synthesize the dynamic tool servers.
pub fn active_tool_record_of(tool : ToolRecord) -> @core.ActiveToolRecord {
  {
    id: tool.id,
    name: tool.name,
    version: tool.version,
    description: tool.description,
    manifest_json: tool.manifest_json,
    wasm_sha256: tool.wasm_sha256,
    scope: tool.scope,
    session_id: tool.session_id,
  }
}

///|
/// Read the active DB tools as core-owned records. Keeps the SQL adapter's error text (the
/// caller adds its own context prefix before reporting a warning).
pub fn list_active_tool_records(
  home : String,
) -> Result[Array[@core.ActiveToolRecord], String] {
  match list_active_tools(home) {
    Ok(tools) => {
      let records : Array[@core.ActiveToolRecord] = []
      for tool in tools {
        records.push(active_tool_record_of(tool))
      }
      Ok(records)
    }
    Err(error) => Err(error)
  }
}

///|
/// The toolhost-state fields `served_toolhost_url` needs: `mode` (`"managed"` or
/// `"external"`) and the last reported lifecycle `status`. The full toolhost record lives
/// in `registry.mbt`; this narrow view keeps the serving check independent of the
/// person-registry CRUD.
pub(all) struct ToolhostStateRecord {
  mode : String
  status : String
}

///|
/// Read the stored toolhost state (`mode`/`status`), or `None` before the server has ever
/// recorded one. Keeps the SQL adapter's error text.
pub fn get_toolhost_record(
  home : String,
) -> Result[ToolhostStateRecord?, String] {
  match @db.get_toolhost(home) {
    Ok(Some(row)) => Ok(Some({ mode: row.mode, status: row.status, }))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}
