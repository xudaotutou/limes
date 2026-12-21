///|
/// Small shared helpers for the launcher package: path joins, no-key environment
/// filtering, JSON accessors, timestamp, and boundary-safe text truncation.

///|
pub fn now_seconds() -> Int64 {
  (@env.now() / 1000).reinterpret_as_int64()
}

///|
/// Platform name used by pure resolution helpers: "windows", "macos" or "linux".
#cfg(platform="windows")
pub fn host_platform() -> String {
  "windows"
}

///|
#cfg(platform="macos")
pub fn host_platform() -> String {
  "macos"
}

///|
#cfg(all(not(platform="windows"), not(platform="macos")))
pub fn host_platform() -> String {
  "linux"
}

///|
/// Join one ordinary path component onto a base path with the host separator.
pub fn join_path(base : String, child : String) -> String {
  join_path_for(base, child, host_platform())
}

///|
pub fn join_path_for(
  base : String,
  child : String,
  platform : String,
) -> String {
  let sep = if platform == "windows" { "\\" } else { "/" }
  let trimmed = if base.has_suffix(sep) { base } else { base + sep }
  if child.has_prefix(sep) {
    trimmed + child[1:].to_owned()
  } else {
    trimmed + child
  }
}

///|
/// True when `path` is absolute on `platform`. Both host separators are accepted on
/// Windows, as is a drive prefix; POSIX platforms accept a leading `/`.
pub fn is_absolute_path(path : String, platform : String) -> Bool {
  let clean = strip_windows_extended_prefix(path)
  let chars = clean.to_array()
  if chars.length() == 0 {
    false
  } else if platform == "windows" {
    if chars[0] == '/' || chars[0] == '\\' {
      true
    } else if chars.length() >= 2 && chars[1] == ':' {
      (chars[0] >= 'A' && chars[0] <= 'Z') ||
      (chars[0] >= 'a' && chars[0] <= 'z')
    } else {
      false
    }
  } else {
    chars[0] == '/'
  }
}

///|
/// The last path component, splitting at `/` (and `\\` on Windows). A trailing
/// separator yields an empty component.
pub fn path_basename(path : String, platform : String) -> String {
  let clean = strip_windows_extended_prefix(path)
  let chars = clean.to_array()
  let mut last = -1
  for i in 0..<chars.length() {
    let c = chars[i]
    if c == '/' || (platform == "windows" && c == '\\') {
      last = i
    }
  }
  if last < 0 {
    return clean
  }
  let buf = StringBuilder()
  for i in (last + 1)..<chars.length() {
    buf.write_char(chars[i])
  }
  buf.to_string()
}

///|
/// Everything before the last path separator, or None when there is none. A path whose
/// only separator is the leading `/` has parent `/`; a Windows drive root keeps its
/// separator (`C:\\`).
pub fn path_parent(path : String, platform : String) -> String? {
  let clean = strip_windows_extended_prefix(path)
  let chars = clean.to_array()
  let mut last = -1
  for i in 0..<chars.length() {
    let c = chars[i]
    if c == '/' || (platform == "windows" && c == '\\') {
      last = i
    }
  }
  if last < 0 {
    return None
  }
  if last == 0 {
    return Some("/")
  }
  if platform == "windows" && last == 2 && chars[1] == ':' {
    return Some(clean[0:3].to_owned())
  }
  let buf = StringBuilder()
  for i in 0..<last {
    buf.write_char(chars[i])
  }
  Some(buf.to_string())
}

///|
/// True when `path` names a filesystem root or drive root and so must never be mounted
/// as the gateway's audit directory.
pub fn is_root_path(path : String, platform : String) -> Bool {
  let clean = strip_windows_extended_prefix(path)
  if platform == "windows" {
    clean == "/" ||
    clean == "\\" ||
    (
      clean.length() == 3 &&
      clean[1] == ':' &&
      (clean[2] == '\\' || clean[2] == '/')
    )
  } else {
    clean == "/"
  }
}

///|
fn trim_trailing_path_separators(path : String, platform : String) -> String {
  let chars = path.to_array()
  let mut end = chars.length()
  while end > 1 {
    let c = chars[end - 1]
    if c == '/' || (platform == "windows" && c == '\\') {
      // Keep a Windows drive root ("C:\\") intact.
      if platform == "windows" && end == 3 && chars[1] == ':' {
        break
      }
      end -= 1
    } else {
      break
    }
  }
  let buf = StringBuilder()
  for i in 0..<end {
    buf.write_char(chars[i])
  }
  buf.to_string()
}

///|
/// True when `ancestor` and `descendant` are the same path or `ancestor` contains
/// `descendant`. Used to refuse an audit mount that would expose the console home.
pub fn path_is_same_or_ancestor(
  ancestor : String,
  descendant : String,
  platform : String,
) -> Bool {
  let a = trim_trailing_path_separators(
    strip_windows_extended_prefix(ancestor),
    platform,
  )
  let d = trim_trailing_path_separators(
    strip_windows_extended_prefix(descendant),
    platform,
  )
  let a_cmp = if platform == "windows" { ascii_lower(a) } else { a }
  let d_cmp = if platform == "windows" { ascii_lower(d) } else { d }
  if a_cmp == d_cmp {
    return true
  }
  if is_root_path(a_cmp, platform) {
    return if platform == "windows" {
      is_absolute_path(d_cmp, platform)
    } else {
      d_cmp.has_prefix("/")
    }
  }
  let sep = if platform == "windows" { "\\" } else { "/" }
  d_cmp.has_prefix(a_cmp + sep)
}

///|
/// Whether a canonical audit directory may be mounted read-write at /audit in the
/// gateway container. Only two shapes are allowed: a directory outside LIMES_HOME
/// (dedicated to the ledger), or \`<home>/audit\` / a subdirectory of it. The home itself,
/// any ancestor of it, and every other subdirectory inside the home (sessions,
/// ephemeral, human, workspaces, ...) are refused, because mounting them rw would hand
/// the gateway the session records or other console state.
pub fn audit_dir_allowed(
  audit_dir : String,
  home : String,
  platform : String,
) -> Bool {
  let dir = trim_trailing_path_separators(
    strip_windows_extended_prefix(audit_dir),
    platform,
  )
  let home_clean = trim_trailing_path_separators(
    strip_windows_extended_prefix(home),
    platform,
  )
  // The home itself or any ancestor of it would expose the whole console home.
  if path_is_same_or_ancestor(dir, home_clean, platform) {
    return false
  }
  // Outside LIMES_HOME: the operator chose a dedicated ledger directory.
  if !path_is_same_or_ancestor(home_clean, dir, platform) {
    return true
  }
  // Inside LIMES_HOME: only <home>/audit and its subdirectories are allowed. Mounting
  // any other subdirectory (sessions, ephemeral, human, workspaces, ...) rw into the
  // gateway would expose console state the gateway must not receive.
  let audit_root = join_path_for(home_clean, "audit", platform)
  path_is_same_or_ancestor(audit_root, dir, platform)
}

///|
pub fn is_control_char(c : Char) -> Bool {
  c.is_control()
}

///|
pub fn contains_control(text : String) -> Bool {
  for c in text {
    if c.is_control() {
      return true
    }
  }
  false
}

///|
/// True when the text contains any ASCII whitespace.
pub fn contains_whitespace(text : String) -> Bool {
  for c in text {
    if c.is_ascii_whitespace() || c.is_whitespace() {
      return true
    }
  }
  false
}

///|
pub fn bytes_len(text : String) -> Int32 {
  @utf8.encode(text).length()
}

///|
/// The first `max_bytes` bytes of `text`, on a UTF-8 character boundary, with an
/// ellipsis when cut. Mirrors the Rust helper's contract for ASCII and is safe for
/// multi-byte text.
pub fn truncate_text(text : String, max_bytes : Int32) -> String {
  if bytes_len(text) <= max_bytes {
    return text
  }
  let buf = StringBuilder()
  let mut used = 0
  for c in text {
    let width = bytes_len(c.to_string())
    if used + width > max_bytes {
      break
    }
    buf.write_char(c)
    used += width
  }
  buf.write_string("…")
  buf.to_string()
}

///|
/// The last `max_bytes` bytes of `text`, starting at a character boundary.
pub fn tail(text : String, max_bytes : Int32) -> String {
  if bytes_len(text) <= max_bytes {
    return text
  }
  let chars = text.to_array()
  let mut start = chars.length()
  let mut used = 0
  while start > 0 {
    let width = bytes_len(chars[start - 1].to_string())
    if used + width > max_bytes {
      break
    }
    used += width
    start -= 1
  }
  let buf = StringBuilder()
  for i in start..<chars.length() {
    buf.write_char(chars[i])
  }
  buf.to_string()
}

///|
/// Quote a string the way Rust's `{:?}` formats a `String`: double quotes, with
/// backslash, quote, newline, carriage return and tab escaped.
pub fn debug_quote(text : String) -> String {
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
/// The lower-case ASCII spelling used for case-insensitive comparisons.
pub fn ascii_lower(text : String) -> String {
  let buf = StringBuilder()
  for c in text {
    buf.write_char(c.to_ascii_lowercase())
  }
  buf.to_string()
}

///|
/// Compare two strings in constant time (length mismatch still returns false).
pub fn constant_time_eq(left : String, right : String) -> Bool {
  let a = @utf8.encode(left)
  let b = @utf8.encode(right)
  if a.length() != b.length() {
    return false
  }
  let mut difference = 0
  for i in 0..<a.length() {
    difference = difference | (a[i].to_int() ^ b[i].to_int())
  }
  difference == 0
}

///|
/// The current process environment with the secrets a child runtime must never see
/// removed. The gateway's provider key is added only by the caller that needs it.
pub fn filtered_env() -> Map[String, String] {
  let filtered : Map[String, String] = Map([])
  for key, value in @env.get_env_vars() {
    let upper = key.to_upper()
    if upper == "LIMES_API_KEY" ||
      upper == "LIMES_CONSOLE_TOKEN" ||
      upper == "LIMES_PROVIDER_KEY_FILE" ||
      upper == "LIMES_GIT_TOKEN" ||
      upper == "LIMES_GIT_TOKEN_FILE" {
      continue
    }
    filtered.set(key, value)
  }
  filtered
}

///|
pub fn env_with_key(key : String) -> Map[String, String] {
  let env = filtered_env()
  env.set("LIMES_API_KEY", key)
  env
}

///|
/// A JSON object lookup that returns None for non-objects or absent keys.
pub fn json_get(value : Json, key : String) -> Json? {
  match value {
    Object(map) => map.get(key)
    _ => None
  }
}

///|
pub fn json_get_string(value : Json, key : String) -> String? {
  match json_get(value, key) {
    Some(String(text)) => Some(text)
    _ => None
  }
}

///|
pub fn json_string(value : Json) -> String? {
  match value {
    String(text) => Some(text)
    _ => None
  }
}

///|
pub fn json_int64(value : Json) -> Int64? {
  match value {
    Number(number, ..) => Some(number.to_int64())
    _ => None
  }
}

///|
pub fn json_int32(value : Json) -> Int32? {
  match value {
    Number(number, ..) => Some(number.to_int())
    _ => None
  }
}

///|
pub fn json_bool(value : Json) -> Bool? {
  match value {
    True => Some(true)
    False => Some(false)
    _ => None
  }
}

///|
pub fn json_array(value : Json) -> Array[Json]? {
  match value {
    Array(items) => Some(items)
    _ => None
  }
}

///|
pub fn json_object(value : Json) -> Map[String, Json]? {
  match value {
    Object(map) => Some(map)
    _ => None
  }
}

///|
pub fn json_path(value : Json, keys : Array[String]) -> Json? {
  let mut current = value
  for key in keys {
    match json_get(current, key) {
      Some(next) => current = next
      None => return None
    }
  }
  Some(current)
}

///|
pub fn json_path_string(value : Json, keys : Array[String]) -> String? {
  match json_path(value, keys) {
    Some(found) => json_string(found)
    None => None
  }
}

///|
pub fn json_path_int32(value : Json, keys : Array[String]) -> Int32? {
  match json_path(value, keys) {
    Some(found) => json_int32(found)
    None => None
  }
}

///|
/// Serialize an integer as a JSON number without a floating-point suffix.
pub fn json_int(value : Int64) -> Json {
  Json::number(value.to_double(), repr=value.to_string())
}

///|
/// Serialize a milestone-free optional string as null or a JSON string.
pub fn json_opt_string(value : String?) -> Json {
  match value {
    Some(text) => Json::string(text)
    None => Json::null()
  }
}

///|
/// True when the path exists; an unreadable path is treated as absent.
pub async fn path_exists(path : String) -> Bool {
  @fs.exists(path) catch {
    _ => false
  }
}

///|
pub fn json_path_bool(value : Json, keys : Array[String]) -> Bool? {
  match json_path(value, keys) {
    Some(found) => json_bool(found)
    None => None
  }
}

///|
/// Reduce a MoonBit OS error string to the detail Rust's `std::io::Error` Display
/// gives for the same condition (for example `@fs.open(): "path": No such file or
/// directory` -> `No such file or directory (os error 2)`). Unknown errors pass
/// through unchanged. This keeps CLI/API messages close to the Rust oracle.
pub fn rust_io_detail(error : String) -> String {
  let lower = error.to_lower()
  if lower.contains("not a directory") {
    "Not a directory (os error 20)"
  } else if lower.contains("no such file or directory") {
    "No such file or directory (os error 2)"
  } else if lower.contains("permission denied") ||
    lower.contains("access denied") {
    "Permission denied (os error 13)"
  } else if lower.contains("file exists") || lower.contains("already exists") {
    "File exists (os error 17)"
  } else if lower.contains("is a directory") {
    "Is a directory (os error 21)"
  } else {
    error
  }
}
