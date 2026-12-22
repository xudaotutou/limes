///|
/// Test-only helper: seed the console.db MCP registry from the legacy registry-fixture
/// JSON shape (`{"servers":[...],"sessions":{...}}`) that the existing server tests
/// already author. This is a test convenience only; the console itself never reads a
/// registry file (ADR 0035). The person API (`POST /api/mcp-servers`) is exercised by
/// `registries_wbtest.mbt`.

///|
fn seed_mcp_row_from_legacy(
  home : String,
  entry : @json.Json,
  allowlist : Array[String],
  created_at : Int64,
) -> Unit {
  let obj = as_object(entry)
  let name = match obj.get("name") {
    Some(@json.Json::String(value)) => value
    _ => abort("legacy registry server has no name")
  }
  let url = match obj.get("url") {
    Some(@json.Json::String(value)) => value
    _ => abort("legacy registry server has no url")
  }
  let auth_header = match obj.get("auth_header") {
    Some(@json.Json::String(value)) => value
    None => "authorization"
    _ => abort("legacy registry server auth_header is not a string")
  }
  let tools_json = match obj.get("tools") {
    Some(value) =>
      match @core.mcp_tools_from_json(value) {
        Ok(tools) => @core.mcp_tools_to_json(tools).stringify()
        Err(error) => abort("legacy registry tools: " + error)
      }
    None => "[]"
  }
  let artifact_json : String? = match obj.get("artifact") {
    None | Some(@json.Json::Null) => None
    Some(value) => Some(value.stringify())
  }
  let row : @db.McpServerRow = {
    name,
    url,
    auth_header,
    credential_ref: None,
    tools_json,
    artifact_json,
    enabled: true,
    created_at,
    updated_at: created_at,
  }
  match @db.upsert_mcp_server(home, row) {
    Ok(_) => ()
    Err(error) => abort("seed MCP server " + name + ": " + error)
  }
  let sessions : Array[String]? = if allowlist.length() == 0 {
    None
  } else {
    Some(allowlist)
  }
  match @db.set_mcp_server_allowlist(home, name, sessions) {
    Ok(_) => ()
    Err(error) => abort("seed MCP allowlist " + name + ": " + error)
  }
}

///|
fn seed_registry_text(home : String, text : String) -> Unit {
  let root = as_object(parse_json(text))
  let session_map : Map[String, @json.Json] = match root.get("sessions") {
    Some(@json.Json::Object(map)) => map
    _ => Map([])
  }
  let servers : Array[@json.Json] = match root.get("servers") {
    Some(@json.Json::Array(items)) => items
    _ => []
  }
  let base = @launcher.now_seconds()
  let mut index = 0
  for item in servers {
    let obj = as_object(item)
    let name = match obj.get("name") {
      Some(@json.Json::String(value)) => value
      _ => abort("legacy registry server has no name")
    }
    let allowlist : Array[String] = []
    for session, names in session_map {
      match names {
        @json.Json::Array(items) =>
          for candidate in items {
            match candidate {
              @json.Json::String(server) =>
                if server == name {
                  allowlist.push(session)
                }
              _ => ()
            }
          }
        _ => ()
      }
    }
    allowlist.sort_by(fn(left, right) { left.compare(right) })
    seed_mcp_row_from_legacy(home, item, allowlist, base + index.to_int64())
    index += 1
  }
}

///|
/// Seed from a legacy registry fixture file when it exists. A missing file is a no-op.
async fn seed_registry_file(home : String, path : String) -> Unit {
  let text = read_text_or_empty(path)
  if text.trim().length() > 0 {
    seed_registry_text(home, text)
  }
}
