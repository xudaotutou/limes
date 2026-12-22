//! MCP control-plane storage for the single-person console (ADR 0035).
//!
//! The console is the only process that holds MCP credentials. A gateway asks it for a
//! short-lived lease by server name; the agent only ever receives the catalog and the
//! session capability token. The registry lives in `console.db` (schema v5): every row
//! carries its URL, auth header, optional `credential_ref` naming a secret, tools and
//! optional artifact metadata; a row with no `mcp_server_sessions` allowlist rows is
//! allowed for every session. The secret value itself lives only in
//! `<secrets_dir>/<credential_ref>` and is read only on a lease.
//!
//! The effective control is the DB MCP servers plus the console's dynamic servers
//! (`limes_control` and active DB tools, added by `with_dynamic`). There is no operator
//! registry file and no hot-reload of files.

///|
pub(all) struct McpTool {
  name : String
  description : String
  input_schema : @json.Json
}

///|
pub(all) struct McpServer {
  name : String
  url : String
  auth_header : String
  /// The secret id (`sec_<24hex>`) under `secrets_dir`, or `None` when the server is
  /// configured without a credential (for example `auth_header: ""`).
  credential_ref : String?
  tools : Array[McpTool]
  /// Optional tool-artifact metadata (ADR 0017 §4). Absent means a plain MCP server: it
  /// keeps the allowlist behaviour and is not listed by `GET /api/tools`. DB tools carry
  /// it, but `GET /api/tools` skips independent servers so it stays the person-registry
  /// artifact view (ADR 0033).
  artifact : ArtifactMeta?
  /// True for servers synthesized by the console (DB active tools and `limes_control`):
  /// their allowed-session rule is `allowed_sessions` and the person registry's allowlist
  /// does not apply, so person allowlists cannot hide DB tools. False for person-configured
  /// servers (which also use `allowed_sessions`, derived from `mcp_server_sessions`).
  independent : Bool
  /// Exact session allowlist; `None` means every session is allowed. Session-scoped DB
  /// tools list their proposing session; shared tools and the control server use `None`.
  /// Person-configured servers get `Some(list)` when allowlist rows exist and `None`
  /// otherwise (no row = all sessions).
  allowed_sessions : Array[String]?
  /// True when `/internal/mcp/lease` must return `session_header: true` so the gateway
  /// adds `x-limes-session-id` (only the console control server).
  session_header : Bool
}

///|
pub(all) struct McpLease {
  server : String
  url : String
  auth_header : String
  value : String
}

///|
pub(all) struct McpControl {
  enabled : Bool
  servers : Array[McpServer]
  secrets_dir : String
  /// session id -> names of servers whose allowlist explicitly names that session (the
  /// inverse of `mcp_server_sessions`). Used by the artifact view (`allowedSessions`); a
  /// server with no allowlist rows has no entry here. An absent session is allowed every
  /// server that has no allowlist rows.
  sessions : Map[String, Array[String]]
}

///|
fn mcp_json_object(obj : @json.Json) -> Map[String, @json.Json]? {
  match obj {
    @json.Json::Object(map) => Some(map)
    _ => None
  }
}

///|
fn mcp_json_string(obj : Map[String, @json.Json], key : String) -> String? {
  match obj.get(key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}

///|
/// A tool name accepted in a person-configured MCP server: non-empty, at most 128 bytes,
/// no control characters, no whitespace or `/`. MCP servers define their own tool names;
/// this only keeps the derived catalog and the `limes_tool_*` namespace unambiguous.
fn mcp_tool_name_is_valid(name : String) -> Bool {
  if name.length() == 0 || name.length() > 128 {
    return false
  }
  for ch in name {
    let code = ch.to_int()
    if code < 0x20 || code == 0x7f || ch == ' ' || ch == '/' || ch == '\\' {
      return false
    }
  }
  true
}

///|
/// Parse and validate a JSON array of person-supplied MCP tools (`[{name, description?,
/// inputSchema?}]`) into `McpTool` values. Used by the server to validate a create/update
/// body before storing canonical `tools_json`; `from_rows` parses the stored array again.
/// Duplicate tool names are refused so the catalog has no ambiguous entries.
pub fn mcp_tools_from_json(
  value : @json.Json,
) -> Result[Array[McpTool], String] {
  let items = match value {
    @json.Json::Array(items) => items
    _ => return Err("tools must be a JSON array")
  }
  let tools : Array[McpTool] = []
  let names : Map[String, Bool] = Map([])
  for item in items {
    let obj = match mcp_json_object(item) {
      Some(obj) => obj
      None => return Err("each tool entry must be a JSON object")
    }
    let raw_name = match mcp_json_string(obj, "name") {
      Some(name) => name.trim().to_owned()
      None => return Err("each tool entry needs a string \"name\"")
    }
    if !mcp_tool_name_is_valid(raw_name) {
      return Err(
        "tool name \{debug_quote(raw_name)} is invalid (non-empty, at most 128 bytes, no control characters, whitespace or '/')",
      )
    }
    if names.get(raw_name) is Some(_) {
      return Err("duplicate tool name \{debug_quote(raw_name)}")
    }
    names[raw_name] = true
    let description = match obj.get("description") {
      None | Some(@json.Json::Null) => ""
      Some(@json.Json::String(text)) => text
      Some(_) =>
        return Err("tool \{debug_quote(raw_name)} description must be a string")
    }
    let input_schema = match obj.get("inputSchema") {
      None | Some(@json.Json::Null) => @json.Json::empty_object()
      Some(value) => value
    }
    tools.push({ name: raw_name, description, input_schema, })
  }
  Ok(tools)
}

///|
/// Canonical JSON for a tool list: `[{name, description, inputSchema}]`.
pub fn mcp_tools_to_json(tools : Array[McpTool]) -> @json.Json {
  let items : Array[@json.Json] = []
  for tool in tools {
    items.push(
      @json.Json::object({
        "name": @json.Json::string(tool.name),
        "description": @json.Json::string(tool.description),
        "inputSchema": tool.input_schema,
      }),
    )
  }
  @json.Json::array(items)
}

///|
/// Validate one `artifact` object on a person-configured MCP server. Exposed so the server
/// can refuse a malformed artifact at create/update time with the same rules
/// `from_rows` applies when the row is read back.
pub fn validate_artifact_meta(
  server_name : String,
  value : @json.Json,
) -> Result[Unit, String] {
  match mcp_parse_artifact(server_name, value) {
    Ok(_) => Ok(())
    Err(error) => Err(error)
  }
}

///|
/// Parse the stored `tools_json` of a DB MCP server. What the API accepts is what is
/// stored; a malformed row is a console.db error, not silently dropped.
fn mcp_parse_stored_tools(
  server_name : String,
  tools_json : String,
) -> Result[Array[McpTool], String] {
  let parsed = @json.parse(tools_json) catch {
    _ =>
      return Err(
        "MCP server '\{server_name}' has unreadable tools_json in console.db",
      )
  }
  match mcp_tools_from_json(parsed) {
    Ok(tools) => Ok(tools)
    Err(error) =>
      Err("MCP server '\{server_name}' has invalid tools_json: " + error)
  }
}

///|
/// Build the MCP control from database rows and allowlist rows. Only `enabled` rows are
/// listed (a disabled server is neither leased nor in the catalog); artifacts are parsed
/// with the same validation as the old registry, and duplicate artifact names across
/// enabled servers are refused. `allowlists` maps a server name to its session allowlist;
/// a missing/empty list means every session is allowed. `enabled` is true whenever the
/// control is built from the DB (even with zero servers) so an empty registry still
/// rewrites catalogs and clears stale ones.
pub fn McpControl::from_rows(
  rows : Array[@db.McpServerRow],
  allowlists : Map[String, Array[String]],
  secrets_dir : String,
) -> Result[McpControl, String] {
  let servers : Array[McpServer] = []
  let sessions : Map[String, Array[String]] = Map([])
  let artifact_servers : Map[String, String] = Map([])
  for row in rows {
    if !row.enabled {
      continue
    }
    let tools = match mcp_parse_stored_tools(row.name, row.tools_json) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    let artifact : ArtifactMeta? = match row.artifact_json {
      None => None
      Some(text) => {
        let parsed = @json.parse(text) catch {
          _ =>
            return Err(
              "MCP server '\{row.name}' has unreadable artifact_json in console.db",
            )
        }
        match mcp_parse_artifact(row.name, parsed) {
          Ok(meta) =>
            match artifact_servers.get(meta.name) {
              Some(previous) =>
                return Err(
                  "duplicate artifact name '\{meta.name}' in MCP servers (servers '\{previous}' and '\{row.name}')",
                )
              None => {
                artifact_servers[meta.name] = row.name
                Some(meta)
              }
            }
          Err(error) => return Err(error)
        }
      }
    }
    let allowed : Array[String]? = match allowlists.get(row.name) {
      Some(list) if list.length() > 0 => {
        let copy : Array[String] = []
        for session in list {
          copy.push(session)
          match sessions.get(session) {
            Some(existing) => existing.push(row.name)
            None => {
              let names : Array[String] = [row.name]
              sessions[session] = names
            }
          }
        }
        Some(copy)
      }
      _ => None
    }
    servers.push({
      name: row.name,
      url: row.url,
      auth_header: row.auth_header,
      credential_ref: row.credential_ref,
      tools,
      artifact,
      independent: false,
      allowed_sessions: allowed,
      session_header: false,
    })
  }
  Ok({ enabled: true, servers, secrets_dir, sessions, })
}

///|
/// Read the MCP registry from `<home>/console.db` and build the control.
pub fn McpControl::from_db(
  home : String,
  secrets_dir : String,
) -> Result[McpControl, String] {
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
  McpControl::from_rows(rows, allowlists, secrets_dir)
}

///|
pub fn McpControl::disabled() -> McpControl {
  { enabled: false, servers: [], secrets_dir: "", sessions: Map([]), }
}

///|
pub fn McpControl::server(self : McpControl, name : String) -> McpServer? {
  for server in self.servers {
    if server.name == name {
      return Some(server)
    }
  }
  None
}

///|
/// Whether this session may use the named server. A server with an explicit allowlist
/// decides by membership alone; `None` means every session is allowed. DB tools and
/// `limes_control` use the same rule through `allowed_sessions`. The same rule reaches
/// `lease`, `policy_json`, `catalog_json` and `/internal/mcp/policy` because they all call
/// this.
pub fn McpControl::session_allows(
  self : McpControl,
  session_id : String,
  server : String,
) -> Bool {
  match self.server(server) {
    Some(found) =>
      match found.allowed_sessions {
        Some(allowed) => {
          let mut permitted = false
          for candidate in allowed {
            if candidate == session_id {
              permitted = true
            }
          }
          permitted
        }
        None => true
      }
    None => false
  }
}

///|
fn mcp_credential_path(secrets_dir : String, credential_ref : String) -> String {
  if secrets_dir.length() == 0 {
    ""
  } else if secrets_dir.has_suffix("/") {
    secrets_dir + credential_ref
  } else {
    secrets_dir + "/" + credential_ref
  }
}

///|
/// Read one credential file and trim only the trailing newline a mounted Secret usually
/// carries. A missing file is an error when a server names a credential; a public server
/// can use `auth_header: ""` and no credential file.
pub fn McpControl::lease(
  self : McpControl,
  session_id : String,
  server : String,
) -> Result[McpLease, String] {
  if !self.enabled {
    return Err("MCP is not configured on this console")
  }
  let found = match self.server(server) {
    Some(server) => server
    None => return Err("MCP server '\{server}' is not configured")
  }
  if !self.session_allows(session_id, server) {
    return Err("MCP server '\{server}' is not allowed for this session")
  }
  let value = if found.auth_header.trim().length() == 0 {
    ""
  } else {
    let credential_ref = match found.credential_ref {
      Some(ref_id) if ref_id.trim().length() > 0 => ref_id
      _ => ""
    }
    if credential_ref.length() == 0 {
      return Err(
        "MCP server '\{server}' has no credential configured; set one through the console",
      )
    }
    let path = mcp_credential_path(self.secrets_dir, credential_ref)
    if path.length() == 0 {
      return Err(
        "MCP server '\{server}' needs a credential but no secrets directory is configured",
      )
    }
    let text = @fs.read_file_to_string(path) catch {
      @fs.IOError(message) =>
        return Err(
          "cannot read the credential for MCP server '\{server}': \{message}",
        )
    }
    text.trim().to_owned()
  }
  if found.auth_header.trim().length() > 0 && value.length() == 0 {
    return Err("the credential for MCP server '\{server}' is empty")
  }
  Ok({ server, url: found.url, auth_header: found.auth_header, value, })
}

///|
/// The session policy document returned by the internal API and used to generate the
/// read-only catalog. Tool schemas are included so the model can call without guessing.
pub fn McpControl::policy_json(
  self : McpControl,
  session_id : String,
) -> @json.Json {
  let servers : Array[@json.Json] = []
  for server in self.servers {
    if self.session_allows(session_id, server.name) {
      let tools : Array[@json.Json] = []
      for tool in server.tools {
        tools.push(
          @json.Json::object({
            "name": @json.Json::string(tool.name),
            "description": @json.Json::string(tool.description),
            "inputSchema": tool.input_schema,
          }),
        )
      }
      servers.push(
        @json.Json::object({
          "name": @json.Json::string(server.name),
          "url": @json.Json::string(server.url),
          "tools": @json.Json::array(tools),
        }),
      )
    }
  }
  @json.Json::object({
    "session_id": @json.Json::string(session_id),
    "servers": @json.Json::array(servers),
  })
}

///|
/// Render the catalog mounted read-only into the sandbox. It intentionally has the same
/// `servers`/`tools` shape `limes-mcp` already reads.
pub fn McpControl::catalog_json(
  self : McpControl,
  session_id : String,
) -> @json.Json {
  self.policy_json(session_id)
}

///|
/// Write the default catalog under `<home>/mcp/catalog.json`. Session containers mount the
/// console home read-only at `/state`, so no new bind mount or secret is involved. The
/// catalog is discovery data only; the gateway's per-session policy remains authoritative.
pub fn McpControl::write_catalog(
  self : McpControl,
  home : String,
) -> Result[Unit, String] {
  if !self.enabled {
    return Ok(())
  }
  let dir = home + "/mcp"
  match create_dir_all(dir) {
    Ok(_) => ()
    Err(error) =>
      return Err("cannot create the MCP catalog directory: " + error)
  }
  let path = dir + "/catalog.json"
  @fs.write_string_to_file(path, self.catalog_json("").stringify()) catch {
    @fs.IOError(message) =>
      return Err("cannot write the MCP catalog: " + message)
  }
  Ok(())
}

///|
fn mcp_trim_trailing_slashes(value : String) -> String {
  let mut trimmed = value
  while trimmed.has_suffix("/") {
    trimmed = trimmed[:trimmed.length() - 1].to_owned()
  }
  trimmed
}

///|
fn mcp_manifest_string_field(
  obj : Map[String, @json.Json],
  key : String,
) -> String? {
  match obj.get(key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}

///|
fn mcp_manifest_object_field(
  obj : Map[String, @json.Json],
  key : String,
) -> @json.Json {
  match obj.get(key) {
    Some(@json.Json::Object(map)) => @json.Json::object(map)
    _ => @json.Json::object(Map([]))
  }
}

///|
fn mcp_control_input_schema() -> @json.Json {
  @json.Json::object({
    "type": @json.Json::string("object"),
    "properties": @json.Json::object({
      "manifest_path": @json.Json::object({
        "type": @json.Json::string("string"),
      }),
    }),
    "required": @json.Json::array([@json.Json::string("manifest_path")]),
  })
}

///|
/// Build the effective control from the DB-configured servers plus the console's dynamic
/// servers (ADR 0033 §4):
///   - `limes_control` (when proposals are enabled and the console knows its own URL),
///     allowed for every session, carrying `tool.propose`;
///   - one server per active DB tool when `toolhost_url` is non-empty:
///     `limes_tool_<name>` at `<toolhost>/mcp/<name>`, allowed for `[session_id]` for
///     session scope and unrestricted for shared scope. When the toolhost URL is empty
///     (stopped, failed, unsupported or no override) active tools are not listed or
///     callable ("not served").
/// DB-configured servers keep their DB order, tools, artifacts and allowlists. `enabled` is
/// true when the DB control is enabled or any dynamic server exists.
pub fn McpControl::with_dynamic(
  self : McpControl,
  home : String,
  toolhost_url : String,
  proposals_enabled : Bool,
  self_url : String,
) -> Result[McpControl, String] {
  let active = match @db.list_active_tools(home) {
    Ok(value) => value
    Err(error) =>
      return Err("cannot read active tools from console.db: " + error)
  }
  let servers : Array[McpServer] = []
  for server in self.servers {
    servers.push(server)
  }
  let mut has_control = false
  if proposals_enabled && self_url.trim().length() > 0 {
    let base = mcp_trim_trailing_slashes(self_url.trim().to_owned())
    servers.push(McpServer::{
      name: "limes_control",
      url: base + "/mcp",
      auth_header: "authorization",
      credential_ref: None,
      tools: [
        McpTool::{
          name: "tool.propose",
          description: "Propose a validated Wasm tool artifact as a candidate tool; the person grants requested capabilities when needed.",
          input_schema: mcp_control_input_schema(),
        },
      ],
      artifact: None,
      independent: true,
      allowed_sessions: None,
      session_header: true,
    })
    has_control = true
  }
  let mut has_db_tools = false
  let host_base = mcp_trim_trailing_slashes(toolhost_url.trim().to_owned())
  if host_base.length() > 0 {
    for tool in active {
      let parsed_manifest = @json.parse(tool.manifest_json) catch {
        _ =>
          return Err(
            "active tool '" +
            tool.id +
            "' has an unreadable manifest in console.db",
          )
      }
      let manifest = match parsed_manifest {
        @json.Json::Object(map) => map
        _ =>
          return Err(
            "active tool '" +
            tool.id +
            "' has an unreadable manifest in console.db",
          )
      }
      let input_schema = mcp_manifest_object_field(manifest, "inputSchema")
      let permissions = mcp_manifest_object_field(manifest, "permissions")
      let runtime = mcp_manifest_string_field(manifest, "runtime").unwrap_or(
        "moonrun-v1",
      )
      let source_sha256 = mcp_manifest_string_field(manifest, "sourceSha256").unwrap_or(
        "",
      )
      let visibility = if tool.scope == "shared" { "shared" } else { "session" }
      let allowed_sessions : Array[String]? = if tool.scope == "shared" {
        None
      } else {
        match tool.session_id {
          Some(session_id) => Some([session_id])
          None => Some([])
        }
      }
      let artifact = ArtifactMeta::{
        name: tool.name,
        version: tool.version,
        description: tool.description,
        runtime,
        input_schema,
        permissions,
        source_sha256,
        wasm_sha256: tool.wasm_sha256,
        visibility,
      }
      servers.push(McpServer::{
        name: "limes_tool_" + tool.name,
        url: host_base + "/mcp/" + tool.name,
        auth_header: "",
        credential_ref: None,
        tools: [
          McpTool::{
            name: tool.name,
            description: tool.description,
            input_schema,
          },
        ],
        artifact: Some(artifact),
        independent: true,
        allowed_sessions,
        session_header: false,
      })
      has_db_tools = true
    }
  }
  Ok({
    enabled: self.enabled || has_control || has_db_tools,
    servers,
    secrets_dir: self.secrets_dir,
    sessions: self.sessions,
  })
}

///|
/// Write the per-session catalog `<home>/mcp/catalogs/<session>.json` (same shape as
/// `policy_json(session)`). Called before a session launches, on control changes for the
/// existing sessions, and on demand from the gateway's policy/lease request. Discovery
/// data only; the gateway's per-session policy remains authoritative.
pub fn McpControl::write_session_catalog(
  self : McpControl,
  home : String,
  session_id : String,
) -> Result[Unit, String] {
  if !self.enabled {
    return Ok(())
  }
  match validate_session_id(session_id) {
    Err(error) =>
      return Err(
        "cannot write the MCP catalog for invalid session id " +
        debug_quote(session_id) +
        ": " +
        error.message(),
      )
    Ok(_) => ()
  }
  let dir = home + "/mcp/catalogs"
  match create_dir_all(dir) {
    Ok(_) => ()
    Err(error) =>
      return Err("cannot create the MCP catalog directory: " + error)
  }
  let path = dir + "/" + session_id + ".json"
  @fs.write_string_to_file(path, self.catalog_json(session_id).stringify()) catch {
    @fs.IOError(message) =>
      return Err(
        "cannot write the MCP catalog for session " +
        debug_quote(session_id) +
        ": " +
        message,
      )
  }
  Ok(())
}

///|
/// Rewrite the per-session catalogs for every session that exists in `<home>/sessions/`
/// plus every catalog file already under `<home>/mcp/catalogs/`. Used after a control
/// change (server/provider/MCP mutation, tool grant/reject/revoke, toolhost lifecycle) and
/// at startup.
pub fn McpControl::write_all_session_catalogs(
  self : McpControl,
  home : String,
) -> Result[Unit, String] {
  if !self.enabled {
    return Ok(())
  }
  let sessions : Array[String] = []
  let catalog_dir = home + "/mcp/catalogs"
  let catalog_entries : Array[String] = match lstat_kind(catalog_dir) {
    Some(@fs.Directory) =>
      (@fs.read_dir(catalog_dir) catch { @fs.IOError(_) => [] }).to_owned()
    _ => []
  }
  for name in catalog_entries {
    if name.has_suffix(".json") {
      let id = name[:name.length() - 5].to_owned()
      match validate_session_id(id) {
        Ok(_) => sessions.push(id)
        Err(_) => ()
      }
    }
  }
  let sessions_dir = home + "/sessions"
  let session_entries : Array[String] = match lstat_kind(sessions_dir) {
    Some(@fs.Directory) =>
      (@fs.read_dir(sessions_dir) catch { @fs.IOError(_) => [] }).to_owned()
    _ => []
  }
  for name in session_entries {
    match validate_session_id(name) {
      Ok(_) => sessions.push(name)
      Err(_) => ()
    }
  }
  sessions.sort_by(utf8_byte_compare)
  let unique : Array[String] = []
  for session in sessions {
    let mut seen = false
    for prior in unique {
      if prior == session {
        seen = true
      }
    }
    if !seen {
      unique.push(session)
    }
  }
  for session in unique {
    match self.write_session_catalog(home, session) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
  }
  Ok(())
}
