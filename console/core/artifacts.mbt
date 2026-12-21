//! Tool-artifact metadata carried by an operator-managed MCP server entry (ADR 0017 §4).
//!
//! Metadata only: the console validates and renders it. It never executes a tool, uploads
//! an artifact or spawns `limes-toolhost`, and it keeps the operator's one MCP registry as
//! the source of truth (no second registry). The metadata is copied from the built
//! `tool.manifest.json` by the operator; the console holds no credential for it.
//!
//! `GET /api/tools` renders only this metadata. It never includes the server's `url`,
//! `auth_header`, `credential`, `secrets_dir`, a file path or the console token.

///|
/// Artifact metadata for one tool exposed through an MCP server. `visibility` is `"shared"`
/// (a session with no allowlist entry may use it) or `"session"` (only a session whose
/// allowlist entry names the server may use it).
pub(all) struct ArtifactMeta {
  name : String
  version : String
  description : String
  runtime : String
  input_schema : @json.Json
  permissions : @json.Json
  source_sha256 : String
  wasm_sha256 : String
  visibility : String
}

///|
/// Whether a name is a valid tool-artifact name: non-empty, up to 64 characters, the first a
/// lowercase ASCII letter and the rest lowercase ASCII letters, digits, `_`, `-` or `.`.
/// The same rule as `schemas/tool-manifest.v1.json`.
fn artifact_name_is_valid(name : String) -> Bool {
  let chars = name.to_array()
  if chars.length() == 0 || chars.length() > 64 {
    return false
  }
  let first = chars[0]
  if first < 'a' || first > 'z' {
    return false
  }
  for index in 1..<chars.length() {
    let ch = chars[index]
    let ok = (ch >= 'a' && ch <= 'z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '_' ||
      ch == '-' ||
      ch == '.'
    if !ok {
      return false
    }
  }
  true
}

///|
/// Whether a digest is exactly 64 lowercase hexadecimal characters.
fn artifact_is_lower_hex_64(value : String) -> Bool {
  let chars = value.to_array()
  if chars.length() != 64 {
    return false
  }
  for ch in chars {
    let ok = (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f')
    if !ok {
      return false
    }
  }
  true
}

///|
/// Parse and validate one `artifact` object on an MCP server entry. Every violation is an
/// error so a malformed registry fails closed at load, exactly like the rest of the registry.
fn mcp_parse_artifact(
  server_name : String,
  value : @json.Json,
) -> Result[ArtifactMeta, String] {
  let obj = match mcp_json_object(value) {
    Some(obj) => obj
    None =>
      return Err(
        "MCP server '\{server_name}' has an artifact that is not a JSON object",
      )
  }
  let name = match mcp_json_string(obj, "name") {
    Some(name) => name
    None =>
      return Err(
        "MCP server '\{server_name}' has an artifact with no string name",
      )
  }
  if !artifact_name_is_valid(name) {
    return Err(
      "artifact '\{name}' on MCP server '\{server_name}' has an invalid name (expected [a-z][a-z0-9_.-]{0,63})",
    )
  }
  let version = match mcp_json_string(obj, "version") {
    Some(version) if version.length() > 0 => version
    Some(_) => return Err("artifact '\{name}' has an empty version")
    None => return Err("artifact '\{name}' has no string version")
  }
  let description = match mcp_json_string(obj, "description") {
    Some(description) => description
    None => return Err("artifact '\{name}' has no string description")
  }
  let runtime = match mcp_json_string(obj, "runtime") {
    Some(runtime) if runtime == "moonrun-v1" => runtime
    Some(other) =>
      return Err(
        "artifact '\{name}' has unsupported runtime '\{other}' (expected 'moonrun-v1')",
      )
    None => return Err("artifact '\{name}' has no string runtime")
  }
  let source_sha256 = match mcp_json_string(obj, "sourceSha256") {
    Some(digest) if artifact_is_lower_hex_64(digest) => digest
    Some(_) =>
      return Err(
        "artifact '\{name}' has an invalid sourceSha256 (expected 64 lowercase hex characters)",
      )
    None => return Err("artifact '\{name}' has no string sourceSha256")
  }
  let wasm_sha256 = match mcp_json_string(obj, "wasmSha256") {
    Some(digest) if artifact_is_lower_hex_64(digest) => digest
    Some(_) =>
      return Err(
        "artifact '\{name}' has an invalid wasmSha256 (expected 64 lowercase hex characters)",
      )
    None => return Err("artifact '\{name}' has no string wasmSha256")
  }
  let visibility = match obj.get("visibility") {
    None => "shared"
    Some(@json.Json::String(value)) if value == "shared" || value == "session" =>
      value
    Some(@json.Json::String(value)) =>
      return Err(
        "artifact '\{name}' has unknown visibility '\{value}' (expected 'shared' or 'session')",
      )
    Some(_) => return Err("artifact '\{name}' has a non-string visibility")
  }
  let input_schema = obj
    .get("inputSchema")
    .unwrap_or(@json.Json::empty_object())
  let permissions = obj.get("permissions").unwrap_or(@json.Json::empty_object())
  Ok({
    name,
    version,
    description,
    runtime,
    input_schema,
    permissions,
    source_sha256,
    wasm_sha256,
    visibility,
  })
}

///|
/// The sessions whose allowlist explicitly names `server`, sorted for a stable response, or
/// `None` when no session entry names it. Only explicit entries are enumerable; a shared
/// artifact still allows sessions that have no entry at all.
fn mcp_explicit_sessions(
  control : McpControl,
  server : String,
) -> Array[String]? {
  let allowed : Array[String] = []
  for session_id, servers in control.sessions {
    let mut listed = false
    for candidate in servers {
      if candidate == server {
        listed = true
      }
    }
    if listed {
      allowed.push(session_id)
    }
  }
  if allowed.length() == 0 {
    return None
  }
  allowed.sort_by(fn(left, right) { utf8_byte_compare(left, right) })
  Some(allowed)
}

///|
/// The configured artifact metadata, as `(server_name, artifact)` in registry order. Legacy
/// servers without an artifact are omitted.
pub fn McpControl::artifacts(
  self : McpControl,
) -> Array[(String, ArtifactMeta)] {
  let found : Array[(String, ArtifactMeta)] = []
  for server in self.servers {
    match server.artifact {
      Some(artifact) => found.push((server.name, artifact))
      None => ()
    }
  }
  found
}

///|
/// The body of `GET /api/tools`: every configured artifact in registry order, with the
/// server it belongs to and the sessions explicitly allowed to use it. `allowedSessions` is
/// the explicit list when one exists, `null` for a shared artifact with no explicit entry
/// (every session), or `[]` for a session-only artifact nobody is allowed yet.
///
/// Only artifact metadata and the server name are rendered: never `url`, `auth_header`,
/// `credential`, `secrets_dir`, a file path or the token. A disabled control returns an
/// empty list.
pub fn McpControl::tools_json(self : McpControl) -> @json.Json {
  let tools : Array[@json.Json] = []
  if self.enabled {
    for server in self.servers {
      if server.independent {
        continue
      }
      match server.artifact {
        None => ()
        Some(artifact) => {
          let allowed_sessions : @json.Json = match
            mcp_explicit_sessions(self, server.name) {
            Some(sessions) =>
              @json.Json::array(
                sessions.map(fn(session) { @json.Json::string(session) }),
              )
            None =>
              if artifact.visibility == "shared" {
                @json.Json::null()
              } else {
                @json.Json::array([])
              }
          }
          tools.push(
            @json.Json::object({
              "name": @json.Json::string(artifact.name),
              "version": @json.Json::string(artifact.version),
              "description": @json.Json::string(artifact.description),
              "runtime": @json.Json::string(artifact.runtime),
              "inputSchema": artifact.input_schema,
              "permissions": artifact.permissions,
              "sourceSha256": @json.Json::string(artifact.source_sha256),
              "wasmSha256": @json.Json::string(artifact.wasm_sha256),
              "visibility": @json.Json::string(artifact.visibility),
              "server": @json.Json::string(server.name),
              "allowedSessions": allowed_sessions,
            }),
          )
        }
      }
    }
  }
  @json.Json::object({ "tools": @json.Json::array(tools) })
}
