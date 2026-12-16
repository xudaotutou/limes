// Shared helpers for the console core: Rust-compatible whitespace trimming, Debug-style
// quoting for error messages, path joining and the strict IP:port parser.
//
// Nothing in this package reads a provider credential: the only path a provider key file
// has is the *path* in LauncherSettings.provider_key_file, which the launcher reads at
// launch time. This file has no knowledge of it.

///|
/// Current Unix time in whole seconds (0 when the clock says something impossible).
pub fn now_seconds() -> UInt64 {
  @env.now() / 1000UL
}

///|
/// Trim leading and trailing Unicode whitespace, like Rust's `str::trim`.
///
/// MoonBit's default `String::trim` only trims the four ASCII whitespace characters, while
/// Rust trims every Unicode `White_Space` character. Configuration values and user names
/// are trimmed with the Rust rule so the two consoles agree on what is blank.
pub fn trim_whitespace(text : String) -> String {
  let chars = text.to_array()
  let length = chars.length()
  let mut start = 0
  while start < length && chars[start].is_whitespace() {
    start += 1
  }
  let mut end = length
  while end > start && chars[end - 1].is_whitespace() {
    end -= 1
  }
  if start == 0 && end == length {
    text
  } else {
    String::from_array(chars[start:end])
  }
}

///|
/// Whether a string is empty or only whitespace (the Rust `trim().is_empty()` test).
pub fn is_blank(text : String) -> Bool {
  let chars = text.to_array()
  for char in chars {
    if !char.is_whitespace() {
      return false
    }
  }
  true
}

///|
/// The UTF-8 byte length of a string. Rust's `str::len()` counts bytes, and the bounds in
/// the configuration and user-name rules are byte bounds, so UTF-16 code units would
/// disagree for non-ASCII names and ids.
pub fn utf8_len(text : String) -> Int32 {
  @utf8.encode(text).length()
}

///|
/// Compare two strings in UTF-8 byte order, like Rust's `str::cmp` (and Rust's `Ord for
/// String`). Negative when `left < right`, zero when equal, positive when `left > right`.
///
/// MoonBit's `String::compare` is shortlex (length-first), so `"old-run"` sorts before
/// `"old-empty"`; Rust compares UTF-8 bytes, so `"old-empty"` comes first. Any ordering that is
/// part of the console's output contract (retention candidate ordering, sorted listings) must
/// use this comparator instead. Both strings are encoded with `@utf8.encode`, so a prefix is
/// ordered before a longer string and non-ASCII text follows UTF-8 byte order rather than
/// UTF-16 code-unit order.
pub fn utf8_byte_compare(left : String, right : String) -> Int32 {
  let a = @utf8.encode(left)
  let b = @utf8.encode(right)
  let shared = if a.length() < b.length() { a.length() } else { b.length() }
  let mut index = 0
  while index < shared {
    let l = a[index].to_int()
    let r = b[index].to_int()
    if l != r {
      return if l < r { -1 } else { 1 }
    }
    index += 1
  }
  if a.length() == b.length() {
    0
  } else if a.length() < b.length() {
    -1
  } else {
    1
  }
}

///|
/// Trim a possible value: whitespace-only is the same as unset.
pub fn non_empty(value : String?) -> String? {
  match value {
    None => None
    Some(raw) => {
      let trimmed = trim_whitespace(raw)
      if trimmed.length() == 0 {
        None
      } else {
        Some(trimmed)
      }
    }
  }
}

///|
/// Lower-case with ASCII rules only, preserving the rest. Rust's `str::to_ascii_lowercase`
/// never changes a non-ASCII character, and the launcher mode names are ASCII.
pub fn ascii_lower(text : String) -> String {
  let buf = StringBuilder()
  for char in text.iter() {
    buf.write_char(char.to_ascii_lowercase())
  }
  buf.to_string()
}

///|
/// A Rust-Debug-like quoted string for error messages (`{value:?}`): double quotes with
/// backslash, quote, newline, carriage return and tab escaped, and other control characters
/// as `\u{hex}`.
pub fn debug_quote(text : String) -> String {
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
      buf.write_string(hex_lower(code))
      buf.write_char('}')
    } else {
      buf.write_char(char)
    }
  }
  buf.write_char('"')
  buf.to_string()
}

///|
/// Lower-case hexadecimal without a 0x prefix.
pub fn hex_lower(value : Int32) -> String {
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
/// Join a path below a base, keeping a single separator. Rust's `PathBuf::join` on a Unix
/// host produces the same string. An empty base means the child itself.
pub fn join_path(base : String, child : String) -> String {
  if base.length() == 0 {
    return child
  }
  if base.has_suffix("/") || base.has_suffix("\\") {
    base + child
  } else {
    base + "/" + child
  }
}

///|
/// What a parsed listen address is. Private to the config helpers: the public shape of a
/// listener is a host string and a port.
priv enum IpLiteral {
  V4(String)
  V6(String)
}

///|
/// Parse a strict IPv4 literal (four decimal octets, no leading zeros, exactly as Rust's
/// `Ipv4Addr::from_str`). Returns the dotted string.
fn parse_ipv4(text : StringView) -> String? {
  let parts = text.split(".").to_array()
  if parts.length() != 4 {
    return None
  }
  let out = StringBuilder()
  for index, part in parts {
    let bytes = @utf8.encode(part)
    let length = bytes.length()
    if length == 0 || length > 3 {
      return None
    }
    if length > 1 && bytes[0] == b'0' {
      return None
    }
    let mut value = 0
    for i in 0..<length {
      let byte = bytes[i].to_int()
      if byte < 48 || byte > 57 {
        return None
      }
      value = value * 10 + (byte - 48)
    }
    if value > 255 {
      return None
    }
    if index > 0 {
      out.write_char('.')
    }
    out.write_string(value.to_string())
  }
  Some(out.to_string())
}

///|
/// Parse one or more colon-separated IPv6 hex groups into UInt16 values. An embedded IPv4
/// tail (the last token contains a dot) contributes two groups.
fn parse_ipv6_part(part : StringView, allow_ipv4_tail : Bool) -> Array[UInt16]? {
  let groups : Array[UInt16] = []
  if part.length() == 0 {
    return Some(groups)
  }
  let tokens = part.split(":").to_array()
  let last_index = tokens.length() - 1
  for index, token in tokens {
    if token.length() == 0 {
      return None
    }
    if token.contains(".") {
      if !allow_ipv4_tail || index != last_index {
        return None
      }
      match parse_ipv4(token) {
        None => return None
        Some(ipv4) => {
          let octets = ipv4.split(".").to_array()
          let high = parse_decimal(octets[0]) * 256 + parse_decimal(octets[1])
          let low = parse_decimal(octets[2]) * 256 + parse_decimal(octets[3])
          groups.push(high.to_uint16())
          groups.push(low.to_uint16())
        }
      }
    } else {
      if token.length() > 4 {
        return None
      }
      let mut value = 0
      for char in token.iter() {
        let code = char.to_int()
        let digit = if code >= 48 && code <= 57 {
          code - 48
        } else if code >= 65 && code <= 70 {
          code - 55
        } else if code >= 97 && code <= 102 {
          code - 87
        } else {
          return None
        }
        value = value * 16 + digit
      }
      groups.push(value.to_uint16())
    }
  }
  Some(groups)
}

///|
/// Parse a non-negative decimal without a sign (used for IPv4 octets).
fn parse_decimal(text : StringView) -> Int32 {
  let mut value = 0
  for char in text.iter() {
    value = value * 10 + (char.to_int() - 48)
  }
  value
}

///|
/// Parse an IPv6 literal into its eight 16-bit groups, or `None`. Rejects zone ids,
/// brackets, and any compression that does not expand to exactly eight groups.
fn parse_ipv6_groups(text : StringView) -> Array[UInt16]? {
  if text.length() == 0 ||
    text.contains("%") ||
    text.contains("[") ||
    text.contains("]") {
    return None
  }
  match text.split_once("::") {
    Some((left, right)) => {
      if right.contains("::") || left.contains("::") {
        return None
      }
      let left_groups = match parse_ipv6_part(left, false) {
        Some(groups) => groups
        None => return None
      }
      let right_groups = match parse_ipv6_part(right, true) {
        Some(groups) => groups
        None => return None
      }
      let total = left_groups.length() + right_groups.length()
      if total >= 8 {
        return None
      }
      let groups : Array[UInt16] = []
      for group in left_groups {
        groups.push(group)
      }
      let zeros = 8 - total
      for _ in 0..<zeros {
        groups.push(0)
      }
      for group in right_groups {
        groups.push(group)
      }
      Some(groups)
    }
    None => {
      let groups = match parse_ipv6_part(text, true) {
        Some(groups) => groups
        None => return None
      }
      if groups.length() != 8 {
        return None
      }
      Some(groups)
    }
  }
}

///|
/// Format eight 16-bit IPv6 groups the way Rust's `Ipv6Addr::Display` does: IPv4-mapped
/// addresses as `::ffff:a.b.c.d`, everything else RFC 5952 compressed lowercase hex.
fn format_ipv6(groups : Array[UInt16]) -> String {
  if groups.length() != 8 {
    return ""
  }
  if groups[0] == 0 &&
    groups[1] == 0 &&
    groups[2] == 0 &&
    groups[3] == 0 &&
    groups[4] == 0 &&
    groups[5] == 0xffff {
    let high = groups[6].to_int()
    let low = groups[7].to_int()
    return "::ffff:" +
      (high / 256).to_string() +
      "." +
      (high % 256).to_string() +
      "." +
      (low / 256).to_string() +
      "." +
      (low % 256).to_string()
  }
  // Find the longest run of zero groups (length >= 2); the first wins a tie.
  let mut best_start = -1
  let mut best_len = 0
  let mut index = 0
  while index < 8 {
    if groups[index] == 0 {
      let start = index
      while index < 8 && groups[index] == 0 {
        index += 1
      }
      let run = index - start
      if run >= 2 && run > best_len {
        best_start = start
        best_len = run
      }
    } else {
      index += 1
    }
  }
  let out = StringBuilder()
  let mut position = 0
  while position < 8 {
    if position == best_start {
      out.write_string("::")
      position += best_len
    } else {
      let after_compression = best_start >= 0 &&
        position == best_start + best_len
      if position > 0 && !after_compression {
        out.write_char(':')
      }
      out.write_string(groups[position].to_string())
      position += 1
    }
  }
  out.to_string()
}

///|
/// Parse an IP literal (no port, no brackets) exactly enough to compare with Rust's
/// `IpAddr::is_loopback` and to canonicalise IPv6 for display.
fn parse_ip_literal(text : StringView) -> IpLiteral? {
  if text.contains(":") {
    match parse_ipv6_groups(text) {
      Some(groups) => Some(V6(format_ipv6(groups)))
      None => None
    }
  } else {
    match parse_ipv4(text) {
      Some(ipv4) => Some(V4(ipv4))
      None => None
    }
  }
}

///|
/// Whether an IP literal is a loopback address, with Rust's `IpAddr::is_loopback` rule:
/// IPv4 `127.0.0.0/8` and IPv6 `::1` only (an IPv4-mapped address is not loopback).
fn ip_is_loopback(ip : IpLiteral) -> Bool {
  match ip {
    V4(host) => {
      let octets = host.split(".").to_array()
      octets.length() == 4 && octets[0] == "127"
    }
    V6(host) => host == "::1"
  }
}

///|
/// Whether a bare host string is a loopback IP literal. Hostnames are never loopback here:
/// `LIMES_CONSOLE_LISTEN` accepts an IP literal and a port, not a name.
pub fn host_is_loopback(host : String) -> Bool {
  match parse_ip_literal(host) {
    Some(ip) => ip_is_loopback(ip)
    None => false
  }
}

///|
/// Parse a port number (digits only, 0..=65535).
pub fn parse_port(text : StringView) -> UInt16? {
  if text.length() == 0 || text.length() > 5 {
    return None
  }
  let mut value = 0
  for char in text.iter() {
    let code = char.to_int()
    if code < 48 || code > 57 {
      return None
    }
    value = value * 10 + (code - 48)
  }
  if value > 65535 {
    return None
  }
  Some(value.to_uint16())
}

///|
/// The parent directory of a path, or "" when there is no parent component.
pub fn dirname(path : String) -> String {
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
/// Escape a string for a JSON string literal (the surrounding quotes are not added): the
/// same escapes serde_json emits for the console audit and launch records.
pub fn json_escape(text : String) -> String {
  let digits = "0123456789abcdef"
  let digit_chars = digits.to_array()
  let buf = StringBuilder()
  for char in text.iter() {
    let code = char.to_int()
    if char == '"' {
      buf.write_string("\\\"")
    } else if char == '\\' {
      buf.write_string("\\\\")
    } else if code == 8 {
      buf.write_string("\\b")
    } else if code == 12 {
      buf.write_string("\\f")
    } else if code == 10 {
      buf.write_string("\\n")
    } else if code == 13 {
      buf.write_string("\\r")
    } else if code == 9 {
      buf.write_string("\\t")
    } else if code < 32 {
      buf.write_string("\\u00")
      buf.write_char(digit_chars[code / 16])
      buf.write_char(digit_chars[code % 16])
    } else {
      buf.write_char(char)
    }
  }
  buf.to_string()
}

///|
/// The file kind without following symlinks, or None when the path cannot be inspected.
pub fn lstat_kind(path : String) -> @fs.FileKind? {
  Some(@fs.kind(path, follow_symlink=false)) catch {
    _ => None
  }
}

///|
/// Create a directory and any missing parents.
pub fn create_dir_all(path : String) -> Result[Unit, String] {
  if path.length() == 0 {
    return Ok(())
  }
  match lstat_kind(path) {
    Some(@fs.Directory) => return Ok(())
    _ => ()
  }
  let parent = dirname(path)
  if parent.length() > 0 && parent != path {
    match create_dir_all(parent) {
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
/// Remove a file, symlink or directory tree. A symlink is unlinked, never traversed.
pub fn remove_entry(path : String) -> Result[Unit, String] {
  match lstat_kind(path) {
    None => Ok(())
    Some(@fs.Directory) => {
      let names = @fs.read_dir(path) catch {
        @fs.IOError(message) => return Err(message)
      }
      for name in names.to_owned() {
        let child = join_path(path, name)
        match remove_entry(child) {
          Ok(_) => ()
          Err(error) => return Err(error)
        }
      }
      @fs.remove_dir(path) catch {
        @fs.IOError(message) => return Err(message)
      }
      Ok(())
    }
    Some(_) => {
      @fs.remove_file(path) catch {
        @fs.IOError(message) => return Err(message)
      }
      Ok(())
    }
  }
}
