///|
/// Model-proposed Wasm tool artifacts (ADR 0033 Phase 1; durable owner from ADR 0037
/// Phase 2): manifest validation and the host-owned artifact store under `<home>/tools/`.
///
/// This module is pure manifest validation plus filesystem work: it imports no
/// `console/core`, no `console/repo`, no database and spawns nothing. A proposal is read
/// from the session's ephemeral work copy
/// (`<home>/ephemeral/<session>/work/<manifest_path>`) and validated against the
/// `schemas/tool-manifest.v1.json` rules plus digest and size checks. Nothing is written
/// until the caller stores the validated artifact:
///   - candidates: `<home>/tools/candidates/<tool_id>/tool.manifest.json` + `<entry>`;
///   - active:     `<home>/tools/active/<name>/tool.manifest.json` + `<entry>`.
/// Directories are 0755 and files 0644 so the operator-run toolhost (a different uid) can
/// read the active set; the agent only ever sees `<home>` read-only at most. Active
/// replacement is atomic (assemble a sibling temp dir, move the old active dir aside,
/// rename the new one in, then remove the old). The toolhost never reads `console.db`; the
/// console materializes this directory and removes it on revoke.

// --- local pure helpers (carried from the launcher; durable imports no launcher) --------

///|
let invalid_path_prefix : String = "invalid path: "

///|
let not_found_prefix : String = "not found: "

///|
let conflict_prefix : String = "conflict: "

///|
let max_relative_segment_bytes : Int32 = 255

///|
let max_relative_path_bytes : Int32 = 1024

///|
let max_relative_path_depth : Int32 = 16

///|
let max_session_id_len : Int32 = 128

///|
fn bytes_len(text : String) -> Int32 {
  @utf8.encode(text).length()
}

///|
fn contains_control(text : String) -> Bool {
  for c in text {
    if c.is_control() {
      return true
    }
  }
  false
}

///|
/// Quote a string the way Rust's `{:?}` formats a `String`: double quotes, with
/// backslash, quote, newline, carriage return and tab escaped.
fn debug_quote(text : String) -> String {
  let buf = StringBuilder()
  buf.write_char('"')
  for c in text {
    if c == '\\' {
      buf.write_string("\\\\")
    } else if c == '"' {
      buf.write_string("\\\"")
    } else if c == '\n' {
      buf.write_string("\\n")
    } else if c == '\r' {
      buf.write_string("\\r")
    } else if c == '\t' {
      buf.write_string("\\t")
    } else if c.is_control() {
      buf.write_string("\\u{")
      buf.write_string(c.to_uint().to_string(radix=16))
      buf.write_string("}")
    } else {
      buf.write_char(c)
    }
  }
  buf.write_char('"')
  buf.to_string()
}

///|
/// SHA-256 of `bytes` as 64 lowercase hex characters.
fn sha256_hex(bytes : Bytes) -> String {
  @crypto.bytes_to_hex_string(@crypto.sha256(bytes))
}

///|
fn random_hex(count : Int32) -> String {
  let bytes = match @env.rand(count) {
    Some(value) => value
    None => {
      // Not a secret, only a unique suffix: a hex mix of the clock is enough when
      // the platform random source is unavailable.
      let raw = @env.now().to_string(radix=16)
      let mut text = raw
      while text.length() < count * 2 {
        text = text + raw
      }
      return text[0:count * 2].to_owned()
    }
  }
  let buf = StringBuilder()
  for byte in bytes {
    buf.write_string(byte.to_hex())
  }
  buf.to_string()
}

///|
/// A fresh id with the given prefix followed by 24 lowercase hex characters (96 random
/// bits). Collision retry belongs to the callers that create a directory or metadata entry.
fn random_id(prefix : String) -> String {
  prefix + random_hex(12)
}

///|
/// True when `id` is `prefix` followed by exactly 24 lowercase hex characters.
fn is_valid_prefixed_id(id : String, prefix : String) -> Bool {
  if !id.has_prefix(prefix) {
    return false
  }
  let rest = id[prefix.length():].to_owned()
  if rest.length() != 24 {
    return false
  }
  for c in rest {
    let digit = c >= '0' && c <= '9'
    let lowercase_hex = c >= 'a' && c <= 'f'
    if !(digit || lowercase_hex) {
      return false
    }
  }
  true
}

///|
/// Accept an id only when it is exactly one ordinary path component.
fn validate_session_id(id : String) -> Result[Unit, String] {
  if id.length() == 0 {
    return Err("a session id must not be empty")
  }
  if id.trim().length() == 0 {
    return Err("a session id must not be blank")
  }
  if bytes_len(id) > max_session_id_len {
    return Err("a session id must be at most \{max_session_id_len} bytes")
  }
  if id.contains("/") || id.contains("\\") {
    return Err(
      "a session id must not contain a path separator (after decoding)",
    )
  }
  if id.contains("..") {
    return Err(
      "a session id must not contain \"..\" (that would leave the sessions root)",
    )
  }
  if id.has_prefix(".") {
    return Err(
      "a session id must not start with a dot (that names a hidden file)",
    )
  }
  if contains_control(id) {
    return Err("a session id must not contain control characters")
  }
  Ok(())
}

///|
/// Validate a relative path used for upload names, source paths, workspace `?path=`
/// and artifact pin paths. The path must be non-empty, `/`-separated, with no leading or
/// trailing `/`, no empty segment, no `.` or `..`, no `\`, no control character and no
/// `:`; each segment is at most 255 bytes, the whole path at most 1024 bytes and at
/// most 16 segments deep. The normalized string is returned unchanged (nothing is
/// rewritten or cleaned up; bad input is rejected).
fn normalize_relative_path(raw : String) -> Result[String, String] {
  if raw.length() == 0 {
    return Err(invalid_path_prefix + "a relative path must not be empty")
  }
  if raw.has_prefix("/") {
    return Err(
      invalid_path_prefix +
      debug_quote(raw) +
      " must be relative (no leading \"/\")",
    )
  }
  if raw.has_suffix("/") {
    return Err(
      invalid_path_prefix + debug_quote(raw) + " must not end with \"/\"",
    )
  }
  if raw.contains("\\") {
    return Err(
      invalid_path_prefix +
      debug_quote(raw) +
      " must use \"/\" separators (\"\\\\\" is not allowed)",
    )
  }
  if raw.contains(":") {
    return Err(
      invalid_path_prefix + debug_quote(raw) + " must not contain \":\"",
    )
  }
  for c in raw {
    if c.is_control() {
      return Err(
        invalid_path_prefix +
        debug_quote(raw) +
        " must not contain control characters",
      )
    }
  }
  if bytes_len(raw) > max_relative_path_bytes {
    return Err(
      invalid_path_prefix +
      debug_quote(raw) +
      " is too long (\{bytes_len(raw)} bytes; at most \{max_relative_path_bytes})",
    )
  }
  if raw.contains("//") {
    return Err(
      invalid_path_prefix +
      debug_quote(raw) +
      " must not contain empty segments",
    )
  }
  let segments : Array[String] = []
  for part in raw.split("/") {
    segments.push(part.to_owned())
  }
  if segments.length() > max_relative_path_depth {
    return Err(
      invalid_path_prefix +
      debug_quote(raw) +
      " is too deep (\{segments.length()} segments; at most \{max_relative_path_depth})",
    )
  }
  for segment in segments {
    if segment == "." {
      return Err(
        invalid_path_prefix +
        debug_quote(raw) +
        " must not contain a \".\" segment",
      )
    }
    if segment == ".." {
      return Err(
        invalid_path_prefix +
        debug_quote(raw) +
        " must not contain a \"..\" segment",
      )
    }
    if bytes_len(segment) > max_relative_segment_bytes {
      return Err(
        invalid_path_prefix +
        debug_quote(raw) +
        " has a segment longer than \{max_relative_segment_bytes} bytes: " +
        debug_quote(segment),
      )
    }
  }
  Ok(raw)
}

///|
/// Tool id prefix (`tl_<24 lowercase hex>`); generated by the caller.
pub let tool_id_prefix : String = "tl_"

///|
/// Tool build id prefix (`tb_<24 lowercase hex>`).
pub let tool_build_id_prefix : String = "tb_"

///|
/// Capability grant id prefix (`tg_<24 lowercase hex>`).
pub let capability_grant_id_prefix : String = "tg_"

///|
/// Largest accepted manifest (256 KiB).
pub let max_tool_manifest_bytes : Int32 = 262144

///|
/// Largest accepted Wasm artifact (32 MiB).
pub let max_tool_wasm_bytes : Int64 = 33554432

///|
/// At most this many live tools (pending + active); checked by the server through
/// `console/db` counts.
pub let max_live_tools : Int64 = 200

///|
/// At most this many pending tools; checked by the server through `console/db` counts.
pub let max_pending_tools : Int64 = 64

///|
/// The manifest filename inside a candidate or active tool directory.
pub let tool_manifest_filename : String = "tool.manifest.json"

///|
/// The validated manifest fields used by the control plane. `permissions` is the parsed
/// object; its canonical serialization is carried by `ToolProposalArtifact`.
#derive(Eq, Debug)
pub(all) struct ToolManifest {
  name : String
  version : String
  description : String
  entry : String
  runtime : String
  input_schema : @json.Json
  permissions : @json.Json
  source_sha256 : String
  wasm_sha256 : String
}

///|
/// A validated proposal ready to be stored: the exact manifest bytes/text and digest, the
/// parsed manifest, the Wasm bytes/digest, the canonical requested-permissions JSON and
/// whether the permissions are empty (pure compute).
#derive(Eq, Debug)
pub(all) struct ToolProposalArtifact {
  manifest_bytes : Bytes
  manifest_text : String
  manifest_sha256 : String
  manifest : ToolManifest
  wasm_bytes : Bytes
  wasm_sha256 : String
  requested_permissions_json : String
  permissions_empty : Bool
}

///|
/// One desired active tool for `sync_active_tools`: the active directory name
/// (`<home>/tools/active/<name>/`) and the candidate tool id whose validated artifact is
/// materialized there.
#derive(Eq, Debug)
pub(all) struct ToolActiveSpec {
  name : String
  tool_id : String
}

///|
fn tool_is_lower_hex_64(value : String) -> Bool {
  if value.length() != 64 {
    return false
  }
  for c in value {
    if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
      return false
    }
  }
  true
}

///|
/// Whether `name` matches `^[a-z][a-z0-9_.-]{0,63}$` (the manifest schema rule and the
/// only shape an active directory name may take).
pub fn valid_tool_name(name : String) -> Bool {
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
/// Whether a manifest entry is a plain `.wasm` filename: ends in `.wasm`, has no `/`, `\`,
/// `..`, NUL or control character, and nothing else.
pub fn valid_tool_entry(entry : String) -> Bool {
  if entry.length() <= 5 || !entry.has_suffix(".wasm") {
    return false
  }
  if entry.contains("/") || entry.contains("\\") || entry.contains("..") {
    return false
  }
  if entry.contains(":") {
    return false
  }
  for c in entry {
    if c.is_control() || c.is_whitespace() {
      return false
    }
  }
  true
}

///|
/// Canonical JSON: object keys sorted bytewise, no whitespace, arrays in order. Used for
/// `requested_permissions` so equal permission sets serialize identically regardless of
/// manifest key order.
pub fn canonical_tool_json(value : @json.Json) -> String {
  match value {
    @json.Json::Null => "null"
    @json.Json::True => "true"
    @json.Json::False => "false"
    @json.Json::String(text) => @json.Json::string(text).stringify()
    @json.Json::Number(number, ..) => @json.Json::number(number).stringify()
    @json.Json::Array(items) => {
      let parts : Array[String] = []
      for item in items {
        parts.push(canonical_tool_json(item))
      }
      "[" + parts.join(",") + "]"
    }
    @json.Json::Object(map) => {
      let keys : Array[String] = []
      for key, _ in map {
        keys.push(key)
      }
      keys.sort_by(utf8_byte_compare)
      let parts : Array[String] = []
      for key in keys {
        let item = match map.get(key) {
          Some(value) => value
          None => @json.Json::null()
        }
        parts.push(
          @json.Json::string(key).stringify() + ":" + canonical_tool_json(item),
        )
      }
      "{" + parts.join(",") + "}"
    }
  }
}

///|
/// True iff every capability in `permissions` is empty. The canonical permissions
/// grammar a built tool carries is `fs: {read, write}`, `net: {dns, connect, bind}`,
/// `env: {from_host, required_from_host, set}` and `process: {spawn}`; every list must be
/// empty (or absent), `env.set` empty (or absent) and the `process` capability's `spawn`
/// absent or false.
/// `{}` is empty. Non-empty values and any unknown key/subkey anywhere are non-empty and
/// need an operator grant (Phase 1 grants the requested set in full).
pub fn permissions_empty(permissions : @json.Json) -> Bool {
  match permissions {
    @json.Json::Object(map) => {
      for key, value in map {
        let sub = match value {
          @json.Json::Object(sub) => sub
          _ => return false
        }
        match key {
          "fs" =>
            for subkey, subvalue in sub {
              if subkey != "read" && subkey != "write" {
                return false
              }
              match subvalue {
                @json.Json::Array(items) if items.length() == 0 => ()
                _ => return false
              }
            }
          "net" =>
            for subkey, subvalue in sub {
              if subkey != "dns" && subkey != "connect" && subkey != "bind" {
                return false
              }
              match subvalue {
                @json.Json::Array(items) if items.length() == 0 => ()
                _ => return false
              }
            }
          "env" =>
            for subkey, subvalue in sub {
              if subkey == "from_host" || subkey == "required_from_host" {
                match subvalue {
                  @json.Json::Array(items) if items.length() == 0 => ()
                  _ => return false
                }
              } else if subkey == "set" {
                match subvalue {
                  @json.Json::Object(entries) if entries.is_empty() => ()
                  _ => return false
                }
              } else {
                return false
              }
            }
          "process" =>
            for subkey, subvalue in sub {
              if subkey != "spawn" {
                return false
              }
              match subvalue {
                @json.Json::False => ()
                _ => return false
              }
            }
          _ => return false
        }
      }
      true
    }
    _ => false
  }
}

///|
fn tool_manifest_field_string(
  obj : Map[String, @json.Json],
  key : String,
) -> Result[String, String] {
  match obj.get(key) {
    Some(@json.Json::String(value)) => Ok(value)
    Some(_) => Err("tool manifest field \"" + key + "\" must be a string")
    None => Err("tool manifest is missing required field \"" + key + "\"")
  }
}

///|
/// Parse and validate one manifest text against the `tool-manifest.v1.json` rules. Pure:
/// no filesystem access and no digest check against Wasm bytes (the caller does that).
/// Unknown top-level keys, missing required keys, bad names/versions/entries/runtimes,
/// non-object schemas/permissions and malformed digests are rejected with a clear reason.
pub fn parse_tool_manifest(text : String) -> Result[ToolManifest, String] {
  if bytes_len(text) > max_tool_manifest_bytes {
    return Err(
      "tool manifest is too large (" +
      bytes_len(text).to_string() +
      " bytes; at most " +
      max_tool_manifest_bytes.to_string() +
      " bytes)",
    )
  }
  let parsed = @json.parse(text) catch {
    error => return Err("tool manifest is not valid JSON: " + error.to_string())
  }
  let obj = match parsed {
    @json.Json::Object(obj) => obj
    _ => return Err("tool manifest must be a JSON object")
  }
  let required = [
    "schemaVersion", "name", "version", "description", "entry", "runtime", "inputSchema",
    "permissions", "sourceSha256", "wasmSha256",
  ]
  let allowed = [
    "schemaVersion", "name", "version", "description", "entry", "runtime", "inputSchema",
    "permissions", "sourceSha256", "wasmSha256", "builder",
  ]
  for key, _ in obj {
    let mut known = false
    for candidate in allowed {
      if candidate == key {
        known = true
      }
    }
    if !known {
      return Err("tool manifest has an unknown field " + debug_quote(key))
    }
  }
  for key in required {
    match obj.get(key) {
      Some(_) => ()
      None =>
        return Err(
          "tool manifest is missing required field " + debug_quote(key),
        )
    }
  }
  let schema_version = match obj.get("schemaVersion") {
    Some(@json.Json::Number(number, ..)) if number == 1.0 => ()
    _ => return Err("tool manifest schemaVersion must be the number 1")
  }
  let _ = schema_version
  let name = match tool_manifest_field_string(obj, "name") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if !valid_tool_name(name) {
    return Err(
      "tool manifest name " +
      debug_quote(name) +
      " is invalid: it must match ^[a-z][a-z0-9_.-]{0,63}$",
    )
  }
  let version = match tool_manifest_field_string(obj, "version") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if version.length() == 0 {
    return Err("tool manifest version must not be empty")
  }
  if bytes_len(version) > 64 {
    return Err(
      "tool manifest version is too long (" +
      bytes_len(version).to_string() +
      " bytes; at most 64 bytes)",
    )
  }
  let description = match tool_manifest_field_string(obj, "description") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if bytes_len(description) > 4096 {
    return Err(
      "tool manifest description is too long (" +
      bytes_len(description).to_string() +
      " bytes; at most 4096 bytes)",
    )
  }
  let entry = match tool_manifest_field_string(obj, "entry") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if !valid_tool_entry(entry) {
    return Err(
      "tool manifest entry " +
      debug_quote(entry) +
      " must be a plain .wasm filename with no path separator, \"..\" or control character",
    )
  }
  let runtime = match tool_manifest_field_string(obj, "runtime") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if runtime != "moonrun-v1" {
    return Err("tool manifest runtime must be \"moonrun-v1\"")
  }
  let input_schema = match obj.get("inputSchema") {
    Some(@json.Json::Object(schema)) => @json.Json::object(schema)
    Some(_) => return Err("tool manifest inputSchema must be a JSON object")
    None =>
      return Err("tool manifest is missing required field \"inputSchema\"")
  }
  let permissions = match obj.get("permissions") {
    Some(@json.Json::Object(permissions)) => @json.Json::object(permissions)
    Some(_) => return Err("tool manifest permissions must be a JSON object")
    None =>
      return Err("tool manifest is missing required field \"permissions\"")
  }
  let permission_obj = match permissions {
    @json.Json::Object(map) => map
    _ => return Err("tool manifest permissions must be a JSON object")
  }
  for key, value in permission_obj {
    if key != "fs" && key != "net" && key != "env" && key != "process" {
      return Err(
        "tool manifest permissions may contain only \"fs\", \"net\", \"env\" and \"process\", found " +
        debug_quote(key),
      )
    }
    match value {
      @json.Json::Object(_) => ()
      _ =>
        return Err(
          "tool manifest permissions." + key + " must be a JSON object",
        )
    }
  }
  let source_sha256 = match tool_manifest_field_string(obj, "sourceSha256") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if !tool_is_lower_hex_64(source_sha256) {
    return Err("tool manifest sourceSha256 must be 64 lowercase hex characters")
  }
  let wasm_sha256 = match tool_manifest_field_string(obj, "wasmSha256") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if !tool_is_lower_hex_64(wasm_sha256) {
    return Err("tool manifest wasmSha256 must be 64 lowercase hex characters")
  }
  match obj.get("builder") {
    None => ()
    Some(@json.Json::Object(_)) => ()
    Some(_) => return Err("tool manifest builder must be a JSON object")
  }
  Ok(ToolManifest::{
    name,
    version,
    description,
    entry,
    runtime,
    input_schema,
    permissions,
    source_sha256,
    wasm_sha256,
  })
}

///|
fn tool_workdir(home : String, session : String) -> String {
  join_path(join_path(join_path(home, "ephemeral"), session), "work")
}

///|
/// Candidate directory for one tool id (`<home>/tools/candidates/<tool_id>`).
pub fn tool_candidate_dir(home : String, tool_id : String) -> String {
  join_path(join_path(join_path(home, "tools"), "candidates"), tool_id)
}

///|
/// Active directory for one tool name (`<home>/tools/active/<name>`).
pub fn tool_active_dir(home : String, name : String) -> String {
  join_path(join_path(join_path(home, "tools"), "active"), name)
}

///|
/// Whether at least one materialized active tool exists under `<home>/tools/active/`.
/// Hidden sibling entries (the atomic `.tmp-*`/`.old-*` staging directories) do not count.
/// The console uses this to decide whether a managed toolhost is needed at startup: with no
/// active Wasm tools it starts no container.
pub async fn tools_active_nonempty(home : String) -> Bool {
  let names = @afs.readdir(
    join_path(join_path(home, "tools"), "active"),
    sort=true,
  ) catch {
    _ => return false
  }
  for name in names {
    if name.length() > 0 && !name.has_prefix(".") {
      return true
    }
  }
  false
}

///|
/// The candidate directory path relative under `<home>/tools` (stored in the build row's
/// `artifact_dir`).
pub fn tool_candidate_relative_dir(tool_id : String) -> String {
  "candidates/" + tool_id
}

///|
async fn tool_kind(path : String) -> @afs.FileKind {
  @afs.kind(path, follow_symlink=false) catch {
    _ => @afs.Unknown
  }
}

///|
/// Resolve `manifest_path` under the session's work copy, refusing absolute paths, `..`,
/// NUL/control characters, backslashes, symlinks and non-regular files. Returns
/// `(manifest_abs, manifest_dir)`.
async fn resolve_tool_manifest_path(
  home : String,
  session : String,
  manifest_path : String,
) -> Result[(String, String), String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let clean = match normalize_relative_path(manifest_path) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "invalid manifest path " + debug_quote(manifest_path) + ": " + error,
      )
  }
  let work = tool_workdir(home, session)
  match tool_kind(work) {
    @afs.Directory => ()
    @afs.Unknown =>
      return Err(
        not_found_prefix +
        "the working copy for session " +
        debug_quote(session) +
        " is gone",
      )
    _ =>
      return Err(
        not_found_prefix +
        "the working copy for session " +
        debug_quote(session) +
        " is not a directory",
      )
  }
  let segments : Array[String] = []
  for part in clean.split("/") {
    segments.push(part.to_owned())
  }
  let mut current = work
  let mut manifest_dir = work
  let last_index = segments.length() - 1
  for index in 0..<segments.length() {
    let segment = segments[index]
    current = join_path(current, segment)
    let kind = tool_kind(current)
    if index == last_index {
      match kind {
        @afs.Regular => ()
        @afs.Unknown =>
          return Err(
            not_found_prefix +
            "tool manifest " +
            debug_quote(manifest_path) +
            " does not exist in the session work copy",
          )
        _ =>
          return Err(
            "invalid path " +
            debug_quote(manifest_path) +
            ": the tool manifest must be a regular file, not a symlink or directory",
          )
      }
    } else {
      match kind {
        @afs.Directory => ()
        @afs.Unknown =>
          return Err(
            not_found_prefix +
            "tool manifest " +
            debug_quote(manifest_path) +
            " does not exist in the session work copy",
          )
        _ =>
          return Err(
            "invalid path " +
            debug_quote(manifest_path) +
            ": path component " +
            debug_quote(segment) +
            " is not a real directory (symlinks are not followed)",
          )
      }
    }
  }
  manifest_dir = join_path(work, segments[0])
  if segments.length() == 1 {
    manifest_dir = work
  } else {
    let mut dir = work
    for index in 0..<last_index {
      dir = join_path(dir, segments[index])
    }
    manifest_dir = dir
  }
  Ok((current, manifest_dir))
}

///|
/// Read and validate one tool proposal from a session work copy: path safety, size caps,
/// manifest schema, Wasm digest and the Wasm size bounds. No files are written and no DB
/// rows are touched; the caller stores the returned artifact.
pub async fn read_tool_proposal(
  home : String,
  session : String,
  manifest_path : String,
) -> Result[ToolProposalArtifact, String] {
  let (manifest_abs, manifest_dir) = match
    resolve_tool_manifest_path(home, session, manifest_path) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let manifest_size = @afs.file_size(manifest_abs) catch {
    error =>
      return Err(
        "could not inspect the tool manifest " +
        debug_quote(manifest_path) +
        ": " +
        error.to_string(),
      )
  }
  if manifest_size > max_tool_manifest_bytes.to_int64() {
    return Err(
      "tool manifest is too large (" +
      manifest_size.to_string() +
      " bytes; at most " +
      max_tool_manifest_bytes.to_string() +
      " bytes)",
    )
  }
  let manifest_bytes = @afs.read_binary(manifest_abs) catch {
    error =>
      return Err(
        "could not read the tool manifest " +
        debug_quote(manifest_path) +
        ": " +
        error.to_string(),
      )
  }
  if manifest_bytes.length() > max_tool_manifest_bytes {
    return Err(
      "tool manifest is too large (" +
      manifest_bytes.length().to_string() +
      " bytes; at most " +
      max_tool_manifest_bytes.to_string() +
      " bytes)",
    )
  }
  let manifest_text = @utf8.decode(manifest_bytes) catch {
    _ => return Err("tool manifest is not valid UTF-8")
  }
  let manifest = match parse_tool_manifest(manifest_text) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let entry_abs = join_path(manifest_dir, manifest.entry)
  match tool_kind(entry_abs) {
    @afs.Regular => ()
    @afs.Unknown =>
      return Err(
        not_found_prefix +
        "the tool entry " +
        debug_quote(manifest.entry) +
        " named by the manifest does not exist next to it",
      )
    _ =>
      return Err(
        "invalid path: the tool entry " +
        debug_quote(manifest.entry) +
        " named by the manifest must be a regular file, not a symlink or directory",
      )
  }
  let wasm_size = @afs.file_size(entry_abs) catch {
    error =>
      return Err(
        "could not inspect the tool entry " +
        debug_quote(manifest.entry) +
        ": " +
        error.to_string(),
      )
  }
  if wasm_size == 0L {
    return Err(
      "tool wasm " + debug_quote(manifest.entry) + " is empty (at least 1 byte)",
    )
  }
  if wasm_size > max_tool_wasm_bytes {
    return Err(
      "tool wasm " +
      debug_quote(manifest.entry) +
      " is too large (" +
      wasm_size.to_string() +
      " bytes; at most " +
      max_tool_wasm_bytes.to_string() +
      " bytes)",
    )
  }
  let wasm_bytes = @afs.read_binary(entry_abs) catch {
    error =>
      return Err(
        "could not read the tool entry " +
        debug_quote(manifest.entry) +
        ": " +
        error.to_string(),
      )
  }
  if wasm_bytes.length() == 0 {
    return Err(
      "tool wasm " + debug_quote(manifest.entry) + " is empty (at least 1 byte)",
    )
  }
  if wasm_bytes.length().to_int64() > max_tool_wasm_bytes {
    return Err(
      "tool wasm " +
      debug_quote(manifest.entry) +
      " is too large (" +
      wasm_bytes.length().to_string() +
      " bytes; at most " +
      max_tool_wasm_bytes.to_string() +
      " bytes)",
    )
  }
  let wasm_sha256 = sha256_hex(wasm_bytes)
  if wasm_sha256 != manifest.wasm_sha256 {
    return Err(
      "tool wasm sha256 does not match wasmSha256: manifest says " +
      debug_quote(manifest.wasm_sha256) +
      ", actual bytes hash to " +
      debug_quote(wasm_sha256),
    )
  }
  let manifest_sha256 = sha256_hex(manifest_bytes)
  let requested_permissions_json = canonical_tool_json(manifest.permissions)
  let artifact = ToolProposalArtifact::{
    manifest_bytes,
    manifest_text,
    manifest_sha256,
    manifest,
    wasm_bytes,
    wasm_sha256,
    requested_permissions_json,
    permissions_empty: permissions_empty(manifest.permissions),
  }
  Ok(artifact)
}

///|
/// Read and validate the artifact stored in one candidate directory
/// (`<home>/tools/candidates/<tool_id>/tool.manifest.json` plus the entry it names). The
/// tool id must be `tl_<24 lowercase hex>`; the tools, candidates and candidate directories
/// must be real directories (never a symlink), the manifest a regular non-symlink file within
/// the manifest size cap, and the entry a regular non-symlink, non-empty Wasm file within the
/// Wasm size cap whose SHA-256 matches `wasmSha256`. Nothing is written and no symlink is
/// followed.
pub async fn read_tool_candidate_artifact(
  home : String,
  tool_id : String,
) -> Result[ToolProposalArtifact, String] {
  if !is_valid_prefixed_id(tool_id, tool_id_prefix) {
    return Err(
      "invalid tool id " + debug_quote(tool_id) + ": expected tl_<24 hex>",
    )
  }
  let tools_root = join_path(home, "tools")
  let candidates_root = join_path(tools_root, "candidates")
  match tool_kind(tools_root) {
    @afs.Directory => ()
    @afs.Unknown =>
      return Err(
        not_found_prefix +
        "the tool candidates directory " +
        debug_quote(candidates_root) +
        " does not exist",
      )
    _ =>
      return Err(
        "invalid path: the tool directory " +
        debug_quote(tools_root) +
        " must be a real directory, not a symlink or file (symlinks are not followed)",
      )
  }
  match tool_kind(candidates_root) {
    @afs.Directory => ()
    @afs.Unknown =>
      return Err(
        not_found_prefix +
        "the tool candidates directory " +
        debug_quote(candidates_root) +
        " does not exist",
      )
    _ =>
      return Err(
        "invalid path: the tool candidates directory " +
        debug_quote(candidates_root) +
        " must be a real directory, not a symlink or file (symlinks are not followed)",
      )
  }
  let dir = tool_candidate_dir(home, tool_id)
  match tool_kind(dir) {
    @afs.Directory => ()
    @afs.Unknown =>
      return Err(
        not_found_prefix +
        "tool candidate " +
        debug_quote(tool_id) +
        " does not exist at " +
        debug_quote(dir),
      )
    _ =>
      return Err(
        "invalid path: tool candidate " +
        debug_quote(tool_id) +
        " must be a real directory, not a symlink or file (symlinks are not followed)",
      )
  }
  let manifest_path = join_path(dir, tool_manifest_filename)
  match tool_kind(manifest_path) {
    @afs.Regular => ()
    @afs.Unknown =>
      return Err(
        not_found_prefix +
        "candidate tool manifest " +
        debug_quote(manifest_path) +
        " does not exist",
      )
    _ =>
      return Err(
        "invalid path: candidate tool manifest " +
        debug_quote(manifest_path) +
        " must be a regular file, not a symlink or directory",
      )
  }
  let manifest_size = @afs.file_size(manifest_path) catch {
    error =>
      return Err("could not read the candidate manifest: " + error.to_string())
  }
  if manifest_size > max_tool_manifest_bytes.to_int64() {
    return Err(
      "candidate tool manifest is too large (" +
      manifest_size.to_string() +
      " bytes; at most " +
      max_tool_manifest_bytes.to_string() +
      " bytes)",
    )
  }
  let manifest_bytes = @afs.read_binary(manifest_path) catch {
    error =>
      return Err("could not read the candidate manifest: " + error.to_string())
  }
  if manifest_bytes.length() > max_tool_manifest_bytes {
    return Err(
      "candidate tool manifest is too large (" +
      manifest_bytes.length().to_string() +
      " bytes; at most " +
      max_tool_manifest_bytes.to_string() +
      " bytes)",
    )
  }
  let manifest_text = @utf8.decode(manifest_bytes) catch {
    _ => return Err("candidate tool manifest is not valid UTF-8")
  }
  let manifest = match parse_tool_manifest(manifest_text) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let entry_path = join_path(dir, manifest.entry)
  match tool_kind(entry_path) {
    @afs.Regular => ()
    @afs.Unknown =>
      return Err(
        not_found_prefix +
        "the candidate tool wasm " +
        debug_quote(manifest.entry) +
        " named by the manifest does not exist next to it",
      )
    _ =>
      return Err(
        "invalid path: the candidate tool wasm " +
        debug_quote(manifest.entry) +
        " named by the manifest must be a regular file, not a symlink or directory",
      )
  }
  let wasm_size = @afs.file_size(entry_path) catch {
    error =>
      return Err(
        "could not read the candidate wasm " +
        debug_quote(manifest.entry) +
        ": " +
        error.to_string(),
      )
  }
  if wasm_size == 0L {
    return Err(
      "candidate tool wasm " +
      debug_quote(manifest.entry) +
      " is empty (at least 1 byte)",
    )
  }
  if wasm_size > max_tool_wasm_bytes {
    return Err(
      "candidate tool wasm " +
      debug_quote(manifest.entry) +
      " is too large (" +
      wasm_size.to_string() +
      " bytes; at most " +
      max_tool_wasm_bytes.to_string() +
      " bytes)",
    )
  }
  let wasm_bytes = @afs.read_binary(entry_path) catch {
    error =>
      return Err(
        "could not read the candidate wasm " +
        debug_quote(manifest.entry) +
        ": " +
        error.to_string(),
      )
  }
  if wasm_bytes.length() == 0 {
    return Err(
      "candidate tool wasm " +
      debug_quote(manifest.entry) +
      " is empty (at least 1 byte)",
    )
  }
  if wasm_bytes.length().to_int64() > max_tool_wasm_bytes {
    return Err(
      "candidate tool wasm " +
      debug_quote(manifest.entry) +
      " is too large (" +
      wasm_bytes.length().to_string() +
      " bytes; at most " +
      max_tool_wasm_bytes.to_string() +
      " bytes)",
    )
  }
  let wasm_sha256 = sha256_hex(wasm_bytes)
  if wasm_sha256 != manifest.wasm_sha256 {
    return Err(
      "candidate wasm sha256 does not match the manifest (expected " +
      manifest.wasm_sha256 +
      ", got " +
      wasm_sha256 +
      ")",
    )
  }
  let manifest_sha256 = sha256_hex(manifest_bytes)
  let requested_permissions_json = canonical_tool_json(manifest.permissions)
  Ok(ToolProposalArtifact::{
    manifest_bytes,
    manifest_text,
    manifest_sha256,
    manifest,
    wasm_bytes,
    wasm_sha256,
    requested_permissions_json,
    permissions_empty: permissions_empty(manifest.permissions),
  })
}

// --- store ------------------------------------------------------------------------------

///|
async fn remove_tool_path(path : String) -> Result[Unit, String] {
  let kind = tool_kind(path)
  match kind {
    @afs.Unknown => Ok(())
    @afs.Directory =>
      try @afs.remove(path, recursive=true, allow_missing=true) catch {
        error =>
          Err(
            "could not remove " + debug_quote(path) + ": " + error.to_string(),
          )
      } noraise {
        _ => Ok(())
      }
    _ =>
      try @afs.remove(path, allow_missing=true) catch {
        error =>
          Err(
            "could not remove " + debug_quote(path) + ": " + error.to_string(),
          )
      } noraise {
        _ => Ok(())
      }
  }
}

///|
async fn ensure_tool_dir_0755(path : String) -> Result[Unit, String] {
  match tool_kind(path) {
    @afs.Directory => {
      @afs.chmod(path, 0o755) catch {
        _ => ()
      }
      Ok(())
    }
    @afs.Unknown => {
      @afs.mkdir(path, permission=0o755, recursive=true, allow_existing=true) catch {
        error =>
          return Err(
            "could not create tool directory " +
            debug_quote(path) +
            ": " +
            error.to_string(),
          )
      }
      match tool_kind(path) {
        @afs.Directory => {
          @afs.chmod(path, 0o755) catch {
            _ => ()
          }
          Ok(())
        }
        _ => Err(conflict_prefix + debug_quote(path) + " is not a directory")
      }
    }
    _ =>
      Err(
        conflict_prefix +
        debug_quote(path) +
        " is not a directory; the console will not write through a symlink",
      )
  }
}

///|
async fn ensure_tools_roots(home : String) -> Result[Unit, String] {
  let tools = join_path(home, "tools")
  let candidates = join_path(tools, "candidates")
  let active = join_path(tools, "active")
  match ensure_tool_dir_0755(tools) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match ensure_tool_dir_0755(candidates) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match ensure_tool_dir_0755(active) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  Ok(())
}

///|
async fn write_tool_file(path : String, bytes : Bytes) -> Result[Unit, String] {
  let temp = path + ".tmp"
  @afs.write_binary(temp, bytes, create_mode=CreateOrTruncate, permission=0o644) catch {
    error =>
      return Err(
        "could not write " + debug_quote(path) + ": " + error.to_string(),
      )
  }
  @afs.chmod(temp, 0o644) catch {
    _ => ()
  }
  @afs.rename(temp, path, replace=true) catch {
    error => {
      @afs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      return Err(
        "could not write " + debug_quote(path) + ": " + error.to_string(),
      )
    }
  }
  Ok(())
}

///|
async fn write_tool_artifact_dir(
  dir : String,
  artifact : ToolProposalArtifact,
) -> Result[Unit, String] {
  match ensure_tool_dir_0755(dir) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  match
    write_tool_file(
      join_path(dir, tool_manifest_filename),
      artifact.manifest_bytes,
    ) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  write_tool_file(join_path(dir, artifact.manifest.entry), artifact.wasm_bytes)
}

///|
/// Copy a validated proposal to its host-owned candidate directory
/// (`<home>/tools/candidates/<tool_id>/`). The directory is assembled under a sibling temp
/// name and renamed into place; an existing candidate is a conflict. Returns an error
/// without leaving a partial candidate directory.
pub async fn store_tool_candidate(
  home : String,
  tool_id : String,
  artifact : ToolProposalArtifact,
) -> Result[Unit, String] {
  if !is_valid_prefixed_id(tool_id, tool_id_prefix) {
    return Err(
      "invalid tool id " + debug_quote(tool_id) + ": expected tl_<24 hex>",
    )
  }
  match ensure_tools_roots(home) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let root = join_path(join_path(home, "tools"), "candidates")
  let target = join_path(root, tool_id)
  match tool_kind(target) {
    @afs.Unknown => ()
    _ =>
      return Err(
        conflict_prefix +
        "tool candidate " +
        debug_quote(tool_id) +
        " already exists",
      )
  }
  let temp = join_path(root, ".tmp-" + tool_id + "-" + random_id(""))
  match write_tool_artifact_dir(temp, artifact) {
    Ok(_) => ()
    Err(error) => {
      let _ = remove_tool_path(temp)
      return Err(error)
    }
  }
  @afs.chmod(temp, 0o755) catch {
    _ => ()
  }
  @afs.rename(temp, target, replace=true) catch {
    error => {
      let _ = remove_tool_path(temp)
      return Err(
        "could not store tool candidate " +
        debug_quote(tool_id) +
        ": " +
        error.to_string(),
      )
    }
  }
  Ok(())
}

///|
/// Remove a candidate directory (best-effort; a missing directory is fine). Used when a
/// proposal fails after the artifact copy and for explicit rollback.
pub async fn remove_tool_candidate(
  home : String,
  tool_id : String,
) -> Result[Unit, String] {
  if !is_valid_prefixed_id(tool_id, tool_id_prefix) {
    return Err(
      "invalid tool id " + debug_quote(tool_id) + ": expected tl_<24 hex>",
    )
  }
  remove_tool_path(tool_candidate_dir(home, tool_id))
}

///|
/// Materialize one active tool atomically at `<home>/tools/active/<name>/` (dirs 0755,
/// files 0644). An existing active directory is moved aside first and removed only after
/// the replacement is in place; a failed replacement restores the old directory.
pub async fn materialize_active_tool(
  home : String,
  name : String,
  artifact : ToolProposalArtifact,
) -> Result[Unit, String] {
  if !valid_tool_name(name) {
    return Err(
      "invalid tool name " +
      debug_quote(name) +
      ": it must match ^[a-z][a-z0-9_.-]{0,63}$",
    )
  }
  match ensure_tools_roots(home) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let active_root = join_path(join_path(home, "tools"), "active")
  let target = join_path(active_root, name)
  let temp = join_path(active_root, ".tmp-" + name + "-" + random_id(""))
  match write_tool_artifact_dir(temp, artifact) {
    Ok(_) => ()
    Err(error) => {
      let _ = remove_tool_path(temp)
      return Err(error)
    }
  }
  @afs.chmod(temp, 0o755) catch {
    _ => ()
  }
  match tool_kind(target) {
    @afs.Unknown =>
      @afs.rename(temp, target, replace=true) catch {
        error => {
          let _ = remove_tool_path(temp)
          return Err(
            "could not materialize active tool " +
            debug_quote(name) +
            ": " +
            error.to_string(),
          )
        }
      }
    _ => {
      let old = join_path(active_root, ".old-" + name + "-" + random_id(""))
      @afs.rename(target, old, replace=true) catch {
        error => {
          let _ = remove_tool_path(temp)
          return Err(
            "could not replace active tool " +
            debug_quote(name) +
            ": " +
            error.to_string(),
          )
        }
      }
      @afs.rename(temp, target, replace=true) catch {
        error => {
          @afs.rename(old, target, replace=true) catch {
            _ => ()
          }
          let _ = remove_tool_path(temp)
          return Err(
            "could not materialize active tool " +
            debug_quote(name) +
            ": " +
            error.to_string(),
          )
        }
      }
      // Best-effort cleanup of the previous materialization.
      let _ = remove_tool_path(old)
    }
  }
  Ok(())
}

///|
/// Remove an active tool directory (`<home>/tools/active/<name>`). Missing is fine; a
/// symlink or file at the path is unlinked without following it.
pub async fn remove_active_tool(
  home : String,
  name : String,
) -> Result[Unit, String] {
  if !valid_tool_name(name) {
    return Err(
      "invalid tool name " +
      debug_quote(name) +
      ": it must match ^[a-z][a-z0-9_.-]{0,63}$",
    )
  }
  remove_tool_path(tool_active_dir(home, name))
}

///|
/// Prefix one per-tool sync error with the desired active tool name unless the underlying
/// materialization error already starts with that exact sentence.
fn tool_materialize_error(name : String, error : String) -> String {
  let prefix = "could not materialize active tool " + debug_quote(name) + ": "
  if error.has_prefix(prefix) {
    error
  } else {
    prefix + error
  }
}

///|
/// Idempotently fully sync `<home>/tools/active/` to an explicit desired active set: the
/// active directory is the host-owned projection of the DB's active tool rows, so the caller
/// passes every desired `(name, tool_id)` pair at an explicit boundary/reconcile/startup.
///
/// The desired set is validated first (`valid_tool_name`, no duplicate names or ids) before
/// any filesystem change. The tools and active roots are inspected without following
/// symlinks; a symlinked or non-directory root is refused. Every existing active entry that
/// is not a desired name (revoked tools, stale/orphan files and hidden `.tmp-*`/`.old-*`
/// staging leftovers) is removed first, even if a desired tool fails later. Each desired tool
/// is then materialized in order from its candidate directory atomically; the candidate
/// manifest's `name` must equal the desired active tool name, and a mismatch is a per-tool
/// error (nothing is materialized for that tool, and an existing active directory stays as
/// last-good). A desired tool whose candidate cannot be read, validated or materialized keeps
/// its existing active directory (the last-good copy) and the other desired tools still
/// proceed; all errors are returned joined with `"; "`. Empty `specs` removes every entry of
/// an existing active root (leaving the empty root) and creates no `tools/`/`active/`
/// directory when they do not exist. No toolhost, database, candidate-file deletion or
/// policy/grants action is taken.
pub async fn sync_active_tools(
  home : String,
  specs : Array[ToolActiveSpec],
) -> Result[Unit, String] {
  let desired_names : Map[String, Bool] = Map([])
  let desired_ids : Map[String, Bool] = Map([])
  for spec in specs {
    if !valid_tool_name(spec.name) {
      return Err(
        "invalid tool name " +
        debug_quote(spec.name) +
        ": it must match ^[a-z][a-z0-9_.-]{0,63}$",
      )
    }
    if desired_names.get(spec.name) is Some(_) {
      return Err(
        "duplicate active tool name " +
        debug_quote(spec.name) +
        " in the desired active set",
      )
    }
    desired_names[spec.name] = true
    if desired_ids.get(spec.tool_id) is Some(_) {
      return Err(
        "duplicate active tool id " +
        debug_quote(spec.tool_id) +
        " in the desired active set",
      )
    }
    desired_ids[spec.tool_id] = true
  }
  let tools_root = join_path(home, "tools")
  let active_root = join_path(tools_root, "active")
  let existing : Array[String] = []
  match tool_kind(tools_root) {
    @afs.Unknown => ()
    @afs.Directory =>
      match tool_kind(active_root) {
        @afs.Unknown => ()
        @afs.Directory => {
          let names = @afs.readdir(active_root, sort=true) catch {
            error =>
              return Err(
                "could not list the active tool directory " +
                debug_quote(active_root) +
                ": " +
                error.to_string(),
              )
          }
          for name in names {
            existing.push(name)
          }
        }
        _ =>
          return Err(
            conflict_prefix +
            debug_quote(active_root) +
            " is not a directory; the console will not write through a symlink",
          )
      }
    _ =>
      return Err(
        conflict_prefix +
        debug_quote(tools_root) +
        " is not a directory; the console will not write through a symlink",
      )
  }
  let errors : Array[String] = []
  // Remove revoked, stale, orphan and hidden entries first. `remove_tool_path` removes by
  // lstat kind, so a symlink entry is unlinked instead of followed.
  for entry in existing {
    if desired_names.get(entry) is None {
      match remove_tool_path(join_path(active_root, entry)) {
        Ok(_) => ()
        Err(error) =>
          errors.push(
            "could not remove active entry " + debug_quote(entry) + ": " + error,
          )
      }
    }
  }
  for spec in specs {
    let artifact = match read_tool_candidate_artifact(home, spec.tool_id) {
      Ok(value) => value
      Err(error) => {
        errors.push(tool_materialize_error(spec.name, error))
        continue
      }
    }
    // The active directory name is the tool name the toolhost serves; a candidate whose
    // manifest names another tool must not be materialized under a DB name that would 404.
    if artifact.manifest.name != spec.name {
      errors.push(
        tool_materialize_error(
          spec.name,
          "candidate manifest names tool " +
          debug_quote(artifact.manifest.name) +
          ", not the desired active tool name " +
          debug_quote(spec.name),
        ),
      )
      continue
    }
    match materialize_active_tool(home, spec.name, artifact) {
      Ok(_) => ()
      Err(error) => errors.push(tool_materialize_error(spec.name, error))
    }
  }
  if errors.length() > 0 {
    return Err(errors.join("; "))
  }
  Ok(())
}
