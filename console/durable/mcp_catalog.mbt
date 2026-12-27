// MCP catalog persistence for the console (ADR 0037 Phase 3).
//
// The console derives its MCP discovery catalogs from the effective control and writes
// them under `<home>/mcp/`:
//
//   - `<home>/mcp/catalog.json` — the default catalog (same shape as `policy_json("")`);
//   - `<home>/mcp/catalogs/<session>.json` — one catalog per session.
//
// The catalogs are discovery data only: session containers mount `<home>` read-only at
// `/state`, and the gateway's per-session policy remains authoritative. `console/core`
// owns the catalog shape, the enable rule, session-id validation and the rewrite set;
// this module owns only the file I/O and the raw directory listing, exposed through the
// `mcp_catalog_sink()` port value the server composition hands to core.
//
// This module imports no core: the server maps the three operations below onto core's
// `McpCatalogSink` when it installs the port. Writes are the two catalog paths only (no
// credentials, no SQLite, no process spawn); a missing or unreadable directory lists as
// empty, matching the previous reader.

///|
/// The catalog file store value returned by `mcp_catalog_sink()`. Its three operations
/// mirror core's `McpCatalogSink` field-for-field; `console/server` maps them onto that
/// port at composition time.
pub(all) struct McpCatalogSink {
  /// Write the default catalog `<home>/mcp/catalog.json`.
  write_catalog : (String, @json.Json) -> Result[Unit, String]
  /// Write one per-session catalog `<home>/mcp/catalogs/<session>.json`. The caller has
  /// already validated `session` as one path component.
  write_session_catalog : (String, String, @json.Json) -> Result[Unit, String]
  /// Return the raw candidate session ids: `<home>/mcp/catalogs/*.json` with the `.json`
  /// suffix stripped, followed by the entries of `<home>/sessions/`. Missing, non-directory
  /// or unreadable directories contribute nothing. Core validates, dedupes and sorts them.
  list_session_ids : (String) -> Array[String]
}

///|
/// The file kind without following symlinks, or None when the path cannot be inspected.
fn mcp_catalog_lstat_kind(path : String) -> @fs.FileKind? {
  Some(@fs.kind(path, follow_symlink=false)) catch {
    _ => None
  }
}

///|
/// The parent path of a POSIX or Windows-style path, without resolving `..` or symlinks.
fn mcp_catalog_dirname(path : String) -> String {
  if path.length() == 0 {
    return ""
  }
  let mut end = path.length()
  while end > 1 && (path[end - 1] == '/' || path[end - 1] == '\\') {
    end -= 1
  }
  let mut index = end - 1
  while index >= 0 {
    let char = match path.get_char(index) {
      Some(char) => char
      None => '/'
    }
    if char == '/' || char == '\\' {
      if index == 0 {
        return "/"
      }
      return path[0:index].to_owned()
    }
    index -= 1
  }
  ""
}

///|
/// Create a directory and any missing parents. An existing directory is fine; anything else
/// at the path is refused by the create call with its OS error text.
fn mcp_catalog_create_dir_all(path : String) -> Result[Unit, String] {
  if path.length() == 0 {
    return Ok(())
  }
  match mcp_catalog_lstat_kind(path) {
    Some(@fs.Directory) => return Ok(())
    _ => ()
  }
  let parent = mcp_catalog_dirname(path)
  if parent.length() > 0 && parent != path {
    match mcp_catalog_create_dir_all(parent) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
  }
  @fs.create_dir(path) catch {
    @fs.IOError(message) => return Err(message)
  }
  Ok(())
}

///|
/// A Rust-Debug-like quoted string for error messages (`{id:?}`), matching core's
/// `debug_quote` so a failed session catalog write keeps the same error shape.
fn mcp_catalog_hex_lower(value : Int32) -> String {
  if value == 0 {
    return "0"
  }
  let collected : Array[Char] = []
  let mut current = value
  while current > 0 {
    let digit = current % 16
    collected.push(
      (if digit < 10 { 48 + digit } else { 87 + digit }).unsafe_to_char(),
    )
    current = current / 16
  }
  let reversed : Array[Char] = []
  let mut index = collected.length() - 1
  while index >= 0 {
    reversed.push(collected[index])
    index -= 1
  }
  String::from_array(reversed)
}

///|
fn mcp_catalog_debug_quote(text : String) -> String {
  let buf = StringBuilder()
  buf.write_char('"')
  for char in text.iter() {
    let code = char.to_int()
    if char == '"' {
      buf.write_string("\\\"")
    } else if char == '\\' {
      buf.write_string("\\\\")
    } else if char == '\n' {
      buf.write_string("\\n")
    } else if char == '\r' {
      buf.write_string("\\r")
    } else if char == '\t' {
      buf.write_string("\\t")
    } else if char.is_control() {
      buf.write_string("\\u{")
      buf.write_string(mcp_catalog_hex_lower(code))
      buf.write_char('}')
    } else {
      buf.write_char(char)
    }
  }
  buf.write_char('"')
  buf.to_string()
}

///|
/// Write the global catalog `<home>/mcp/catalog.json`, creating `<home>/mcp` (and missing
/// parents) first. Error text keeps the pre-port shapes:
/// `cannot create the MCP catalog directory: ...` and `cannot write the MCP catalog: ...`.
fn mcp_catalog_write_global(
  home : String,
  catalog : @json.Json,
) -> Result[Unit, String] {
  let dir = home + "/mcp"
  match mcp_catalog_create_dir_all(dir) {
    Ok(_) => ()
    Err(error) =>
      return Err("cannot create the MCP catalog directory: " + error)
  }
  let path = dir + "/catalog.json"
  @fs.write_string_to_file(path, catalog.stringify()) catch {
    @fs.IOError(message) =>
      return Err("cannot write the MCP catalog: " + message)
  }
  Ok(())
}

///|
/// Write one per-session catalog `<home>/mcp/catalogs/<session>.json`, creating
/// `<home>/mcp/catalogs` (and missing parents) first. Error text keeps the pre-port shapes:
/// `cannot create the MCP catalog directory: ...` and
/// `cannot write the MCP catalog for session "...": ...`.
fn mcp_catalog_write_session(
  home : String,
  session_id : String,
  catalog : @json.Json,
) -> Result[Unit, String] {
  let dir = home + "/mcp/catalogs"
  match mcp_catalog_create_dir_all(dir) {
    Ok(_) => ()
    Err(error) =>
      return Err("cannot create the MCP catalog directory: " + error)
  }
  let path = dir + "/" + session_id + ".json"
  @fs.write_string_to_file(path, catalog.stringify()) catch {
    @fs.IOError(message) =>
      return Err(
        "cannot write the MCP catalog for session " +
        mcp_catalog_debug_quote(session_id) +
        ": " +
        message,
      )
  }
  Ok(())
}

///|
/// Raw session-id candidates for the per-session catalog rewrite: every `.json` file in
/// `<home>/mcp/catalogs/` (suffix stripped) and every entry under `<home>/sessions/`.
/// Validation, deduplication and UTF-8 byte sorting belong to core.
fn mcp_catalog_list_session_ids(home : String) -> Array[String] {
  let sessions : Array[String] = []
  let catalog_dir = home + "/mcp/catalogs"
  let catalog_entries : Array[String] = match
    mcp_catalog_lstat_kind(catalog_dir) {
    Some(@fs.Directory) =>
      (@fs.read_dir(catalog_dir) catch { @fs.IOError(_) => [] }).to_owned()
    _ => []
  }
  for name in catalog_entries {
    if name.has_suffix(".json") {
      sessions.push(name[:name.length() - 5].to_owned())
    }
  }
  let sessions_dir = home + "/sessions"
  let session_entries : Array[String] = match
    mcp_catalog_lstat_kind(sessions_dir) {
    Some(@fs.Directory) =>
      (@fs.read_dir(sessions_dir) catch { @fs.IOError(_) => [] }).to_owned()
    _ => []
  }
  for name in session_entries {
    sessions.push(name)
  }
  sessions
}

///|
/// The durable MCP catalog sink. Installed by `console/server` into core's
/// `McpCatalogSink` port at composition time; tests use it directly or install their own
/// in-memory sink.
pub fn mcp_catalog_sink() -> McpCatalogSink {
  McpCatalogSink::{
    write_catalog: fn(home : String, catalog : @json.Json) {
      mcp_catalog_write_global(home, catalog)
    },
    write_session_catalog: fn(
      home : String,
      session_id : String,
      catalog : @json.Json,
    ) {
      mcp_catalog_write_session(home, session_id, catalog)
    },
    list_session_ids: fn(home : String) { mcp_catalog_list_session_ids(home) },
  }
}
