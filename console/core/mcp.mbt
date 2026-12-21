//! MCP control-plane storage for the single-operator console.
//!
//! The console is the only process that holds MCP credentials. A gateway asks it for a
//! short-lived lease by server name; the agent only ever receives the catalog and the
//! session capability token. This first implementation keeps the operator-managed registry
//! in an operator-only config file and each credential in a separate 0600 file under a
//! directory that is not mounted into session containers. A deployment can provide that
//! directory from a Kubernetes Secret or another external secret store.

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
  credential : String
  tools : Array[McpTool]
  /// Optional tool-artifact metadata (ADR 0017 §4). Absent means a legacy MCP server: it
  /// keeps the old allowlist behaviour and is not listed by `GET /api/tools`. DB tools
  /// carry it, but `GET /api/tools` skips independent servers so it stays the
  /// operator-registry view (ADR 0033).
  artifact : ArtifactMeta?
  /// True for servers synthesized by the console (DB active tools and `limes_control`):
  /// their allowed-session rule is `allowed_sessions` and the operator registry's
  /// `sessions` map does not apply, so operator allowlists cannot hide DB tools. False
  /// for operator-registry servers (which keep the existing rules).
  independent : Bool
  /// Exact session allowlist for an independent server; None means every session.
  /// Session-scoped DB tools list their proposing session; shared tools and the control
  /// server use None.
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
  /// Optional per-session allowlist. An absent session uses every configured server.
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
fn mcp_json_array(
  obj : Map[String, @json.Json],
  key : String,
) -> Array[@json.Json] {
  match obj.get(key) {
    Some(@json.Json::Array(values)) => values
    _ => []
  }
}

///|
fn mcp_parse_tool(value : @json.Json) -> McpTool? {
  match mcp_json_object(value) {
    Some(obj) => {
      let name = match mcp_json_string(obj, "name") {
        Some(name) if name.trim().length() > 0 => name
        _ => return None
      }
      Some({
        name,
        description: mcp_json_string(obj, "description").unwrap_or(""),
        input_schema: obj.get("inputSchema").unwrap_or(@json.Json::null()),
      })
    }
    None => None
  }
}

///|
fn mcp_parse_server(value : @json.Json) -> Result[McpServer, String] {
  let obj = match mcp_json_object(value) {
    Some(obj) => obj
    None => return Err("an MCP server entry is not a JSON object")
  }
  let name = match mcp_json_string(obj, "name") {
    Some(name) if name.trim().length() > 0 => name
    _ => return Err("an MCP server entry has no non-empty name")
  }
  if name == "limes_control" {
    return Err(
      "MCP server 'limes_control' is reserved for the console control server; rename it in the operator registry",
    )
  }
  if name.has_prefix("limes_tool_") {
    return Err(
      "MCP server '" +
      name +
      "' is reserved for DB tools (names starting with 'limes_tool_'); rename it in the operator registry",
    )
  }
  let url = match mcp_json_string(obj, "url") {
    Some(url) if url.trim().length() > 0 => url
    _ => return Err("MCP server '\{name}' has no non-empty url")
  }
  let auth_header = mcp_json_string(obj, "auth_header").unwrap_or(
    "authorization",
  )
  let credential = mcp_json_string(obj, "credential").unwrap_or(name)
  let tools : Array[McpTool] = []
  for value in mcp_json_array(obj, "tools") {
    match mcp_parse_tool(value) {
      Some(tool) => tools.push(tool)
      None => ()
    }
  }
  let artifact = match obj.get("artifact") {
    Some(value) =>
      match mcp_parse_artifact(name, value) {
        Ok(artifact) => Some(artifact)
        Err(error) => return Err(error)
      }
    None => None
  }
  Ok(McpServer::{
    name,
    url,
    auth_header,
    credential,
    tools,
    artifact,
    independent: false,
    allowed_sessions: None,
    session_header: false,
  })
}

///|
fn mcp_parse_sessions(
  obj : Map[String, @json.Json],
) -> Map[String, Array[String]] {
  let sessions : Map[String, Array[String]] = Map([])
  match obj.get("sessions") {
    Some(@json.Json::Object(m)) =>
      for name, value in m {
        let allowed : Array[String] = []
        match value {
          @json.Json::Array(items) =>
            for item in items {
              match item {
                @json.Json::String(server) => allowed.push(server)
                _ => ()
              }
            }
          _ => ()
        }
        sessions[name] = allowed
      }
    _ => ()
  }
  sessions
}

///|
pub fn McpControl::disabled() -> McpControl {
  { enabled: false, servers: [], secrets_dir: "", sessions: Map([]), }
}

///|
/// Load the operator registry. An empty path means MCP is disabled. A malformed explicit
/// registry is an error: silently starting with no tools would hide a deployment mistake.
pub fn McpControl::load(
  config_file : String,
  secrets_dir : String,
) -> Result[McpControl, String] {
  if config_file.trim().length() == 0 {
    return Ok({ enabled: false, servers: [], secrets_dir, sessions: Map([]), })
  }
  let text = @fs.read_file_to_string(config_file) catch {
    @fs.IOError(message) =>
      return Err("cannot read MCP registry \{config_file}: \{message}")
  }
  let parsed = @json.parse(text) catch {
    _ => return Err("MCP registry \{config_file} is not valid JSON")
  }
  let obj = match mcp_json_object(parsed) {
    Some(obj) => obj
    None => return Err("MCP registry \{config_file} must be a JSON object")
  }
  let servers : Array[McpServer] = []
  let artifact_names : Map[String, String] = Map([])
  for value in mcp_json_array(obj, "servers") {
    match mcp_parse_server(value) {
      Ok(server) => {
        match server.artifact {
          Some(artifact) =>
            match artifact_names.get(artifact.name) {
              Some(previous) =>
                return Err(
                  "duplicate artifact name '\{artifact.name}' in MCP registry (servers '\{previous}' and '\{server.name}')",
                )
              None => artifact_names[artifact.name] = server.name
            }
          None => ()
        }
        servers.push(server)
      }
      Err(error) => return Err(error)
    }
  }
  Ok({ enabled: true, servers, secrets_dir, sessions: mcp_parse_sessions(obj), })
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
/// Whether this session may use the named server. An explicit session entry decides by
/// membership alone (an empty array means none). With no entry for the session, a legacy
/// server (no artifact) and a `visibility: "shared"` artifact are allowed, while a
/// `visibility: "session"` artifact is denied. The same rule reaches `lease`, `policy_json`,
/// `catalog_json` and `/internal/mcp/policy` because they all call this.
pub fn McpControl::session_allows(
  self : McpControl,
  session_id : String,
  server : String,
) -> Bool {
  match self.server(server) {
    Some(found) if found.independent =>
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
    _ =>
      match self.sessions.get(session_id) {
        Some(servers) => {
          let mut allowed = false
          for candidate in servers {
            if candidate == server {
              allowed = true
            }
          }
          allowed
        }
        None =>
          match self.server(server) {
            Some(found) =>
              match found.artifact {
                Some(artifact) => artifact.visibility == "shared"
                None => true
              }
            None => false
          }
      }
  }
}

///|
fn mcp_credential_path(secrets_dir : String, credential : String) -> String {
  if secrets_dir.length() == 0 {
    ""
  } else if secrets_dir.has_suffix("/") {
    secrets_dir + credential
  } else {
    secrets_dir + "/" + credential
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
    let path = mcp_credential_path(self.secrets_dir, found.credential)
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
/// Build the effective control from the operator registry plus the console's dynamic
/// servers (ADR 0033 §4):
///   - `limes_control` (when proposals are enabled and the console knows its own URL),
///     allowed for every session, carrying `tool.propose`;
///   - one server per active DB tool when `LIMES_TOOLHOST_URL` is non-empty:
///     `limes_tool_<name>` at `<toolhost>/mcp/<name>`, allowed for `[session_id]` for
///     session scope and unrestricted for shared scope, independent of the operator
///     `sessions` map. When the toolhost URL is empty active tools are not listed or
///     callable ("not served").
/// Operator-registry servers keep their order, rules and `sessions` map. `enabled` is true
/// when the registry is enabled or any dynamic server exists.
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
      credential: "",
      tools: [
        McpTool::{
          name: "tool.propose",
          description: "Propose a validated Wasm tool artifact as a candidate tool; the operator grants requested capabilities when needed.",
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
        credential: "",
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
/// change (registry reload, auto-activation, grant, reject, revoke) and at startup.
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
