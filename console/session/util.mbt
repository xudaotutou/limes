///|
/// The Unicode White_Space set, the same characters Rust's `str::trim` removes.
/// MoonBit's default `trim()` is ASCII-only, so the reader names the set explicitly;
/// matching the Rust oracle matters for blank-message checks and transcript roles.
const WHITESPACE : String = "\t\n\u{000B}\u{000C}\r \u{0085}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}"

///|
/// `line.trim()` with Rust's definition of whitespace.
fn trim_ws(line : String) -> String {
  line.trim(chars=WHITESPACE).to_owned()
}

///|
/// `line.trim_start()` with Rust's definition of whitespace; a view into `line`.
fn trim_start_ws(line : String) -> StringView {
  line.trim_start(chars=WHITESPACE)
}

///|
/// `view.trim_start()` with Rust's definition of whitespace.
fn trim_start_view(view : StringView) -> StringView {
  view.trim_start(chars=WHITESPACE)
}

///|
/// Join a relative name onto a base directory, without normalising.
///
/// The names joined here are relative (transcript, ledger, "human", ...); an absolute
/// `LIMES_HUMAN_DIR` is resolved before this is called, matching `Path::join`'s
/// replace-on-absolute rule for the one case where that could matter.
fn join_path(base : String, name : String) -> String {
  if name == "" {
    base
  } else if base == "" {
    name
  } else if base.has_suffix("/") {
    base + name
  } else {
    base + "/" + name
  }
}

///|
/// Is this an absolute Unix path? (Rust `Path::is_absolute`.)
fn path_is_absolute(path : String) -> Bool {
  path.has_prefix("/")
}

///|
/// The last component of a path, like Rust `Path::file_name`:
/// trailing slashes are ignored and `""` / `"."` / `".."` have none.
fn path_basename(path : String) -> String {
  let trimmed = path.trim_end(chars="/").to_owned()
  if trimmed == "" {
    return ""
  }
  let parts = trimmed.split("/").to_array()
  let base = parts[parts.length() - 1].to_owned()
  if base == "." || base == ".." {
    ""
  } else {
    base
  }
}

///|
/// The directory containing a path, like Rust `Path::parent` for the paths this
/// package builds: `"a/b/c"` -> `"a/b"`, `"/a"` -> `"/"`, `"a"` -> `""`.
fn parent_path(path : String) -> String {
  let trimmed = path.trim_end(chars="/").to_owned()
  if trimmed == "" {
    return ""
  }
  match trimmed.rev_find("/") {
    Some(index) =>
      if index == 0 {
        "/"
      } else {
        trimmed.exact_view(end=index).to_owned()
      }
    None => ""
  }
}

///|
/// `dir.is_dir()`, as a Bool: a missing or unreadable path is not a directory.
fn path_is_dir(path : String) -> Bool {
  @fs.is_dir(path) catch {
    _ => false
  }
}

///|
/// `path.is_file()`, as a Bool: a missing or unreadable path is not a file.
/// Follows symlinks (the legacy transcript name is one).
fn path_is_file(path : String) -> Bool {
  @fs.is_file(path) catch {
    _ => false
  }
}

///|
/// Read a whole UTF-8 file, like Rust `fs::read_to_string`: any I/O error or invalid
/// UTF-8 is an absence (None), never an exception. A live session is written while the
/// reader runs, so a torn read must not take the reader down.
fn read_text_strict(path : String) -> String? {
  let bytes = @fs.read_file(path) catch { _ => return None }
  let text = @utf8.decode(bytes) catch { _ => return None }
  Some(text)
}

///|
/// The names in a directory, or None when it cannot be read. `read_dir` returns names,
/// not paths (Rust's std returns entries; callers here join the same way).
fn list_dir_names(path : String) -> Array[String]? {
  // path_exists first: x/fs read_dir prints the OS error to stderr on a missing
  // directory, and a missing sessions/ or agents/ is an ordinary absence here.
  if !@fs.path_exists(path) {
    return None
  }
  let names = @fs.read_dir(path) catch { _ => return None }
  Some(names.to_owned())
}

///|
/// `create_dir_all` for one path: create missing parents first, then the directory.
/// Success when the directory already exists or was created; an error message otherwise.
fn mkdir_p(path : String) -> Result[Unit, String] {
  if path == "" || path == "/" || path_is_dir(path) {
    return Ok(())
  }
  let parent = parent_path(path)
  if parent != "" && parent != path {
    match mkdir_p(parent) {
      Err(error) => return Err(error)
      Ok(_) => ()
    }
  }
  if path_is_dir(path) {
    return Ok(())
  }
  @fs.create_dir(path) catch {
    error =>
      if path_is_dir(path) {
        return Ok(())
      } else {
        return Err(@debug.to_string(error))
      }
  }
  Ok(())
}

///|
/// Append one line to a file: create parent directories, open for append (creating if
/// missing), write `line + "\n"`, close. Never truncates, never touches anything else.
/// Error messages follow the Rust reader's context strings.
fn append_human_line(path : String, line : String) -> Result[Unit, String] {
  let parent = parent_path(path)
  if parent != "" {
    match mkdir_p(parent) {
      Err(error) => return Err("could not create \{parent}: \{error}")
      Ok(_) => ()
    }
  }
  let file = @fs.open(
    path,
    mode=@fs.Mode::WriteOnly,
    create_mode=@fs.CreateMode::OpenOrCreate,
    append=true,
    permission=0o666,
    sync=@fs.SyncMode::NoSync,
  ) catch {
    error => return Err("could not open \{path}: \{@debug.to_string(error)}")
  }
  let data = @utf8.encode(line + "\n")
  file.write(data) catch {
    error => {
      file.close()
      return Err("could not append to \{path}: \{@debug.to_string(error)}")
    }
  }
  file.close()
  Ok(())
}

///|
/// Render a string the way Rust's Debug for str does, for the malformed-pid context
/// "<path> does not name a process id: <debug>". Quotes, backslashes, tab/newline/CR/NUL
/// and other ASCII control characters are escaped (the latter as \u{hex}, lowercase, no
/// padding); printable characters, including non-ASCII, are kept. Non-printable
/// non-ASCII characters (e.g. U+00A0, U+200B) are kept verbatim: a residual difference
/// for exotic corrupt pid files only.
fn rust_debug_string(text : String) -> String {
  let mut out = "\""
  for char in text {
    let code = char.to_int()
    if char == '"' {
      out = out + "\\\""
    } else if char == '\\' {
      out = out + "\\\\"
    } else if char == '\t' {
      out = out + "\\t"
    } else if char == '\n' {
      out = out + "\\n"
    } else if char == '\r' {
      out = out + "\\r"
    } else if code == 0 {
      out = out + "\\0"
    } else if code < 0x20 || code == 0x7f {
      out = out + "\\u{" + code.to_string(radix=16) + "}"
    } else {
      out = out + char.to_string()
    }
  }
  out + "\""
}

///|
/// Parse a decimal `i32` the way Rust's `str::parse::<i32>` does: an optional '+' or
/// '-', then one or more ASCII digits, nothing else, no underscores or radix prefix.
/// Keeps Rust's `ParseIntError` display text for the failure: the `request_stop`
/// context is built with anyhow's `.with_context`, whose Display appends `: <source>`,
/// and carrying the exact source text is what makes the error string match the Rust
/// console byte for byte.
///
/// Rust checks overflow digit by digit before looking at the rest of the input, so
/// `99999999999999999999x` is an overflow, not an invalid digit — replicated here.
fn parse_i32_decimal_detailed(text : String) -> Result[Int32, String] {
  let chars = text.to_array()
  let length = chars.length()
  if length == 0 {
    return Err("cannot parse integer from empty string")
  }
  let mut index = 0
  let mut negative = false
  if chars[0] == '+' {
    index = 1
  } else if chars[0] == '-' {
    negative = true
    index = 1
  }
  if index >= length {
    return Err("invalid digit found in string")
  }
  // The magnitude limit: i32::MAX for positive, |i32::MIN| for negative.
  let limit : Int64 = if negative { 2147483648L } else { 2147483647L }
  let mut value : Int64 = 0L
  while index < length {
    let code = chars[index].to_int()
    if code < '0'.to_int() || code > '9'.to_int() {
      return Err("invalid digit found in string")
    }
    let digit = (code - '0'.to_int()).to_int64()
    if value > (limit - digit) / 10L {
      return if negative {
        Err("number too small to fit in target type")
      } else {
        Err("number too large to fit in target type")
      }
    }
    value = value * 10L + digit
    index += 1
  }
  if negative {
    Ok((-value).to_int())
  } else {
    Ok(value.to_int())
  }
}

///|
/// Parse an unsigned decimal integer exactly (for JSON integer literals carried in
/// `repr`): digits only, no sign, no fraction, no exponent, no overflow.
fn parse_u64_decimal(text : String) -> UInt64? {
  if text == "" {
    return None
  }
  let chars = text.to_array()
  let max : UInt64 = 18446744073709551615UL
  let mut value : UInt64 = 0UL
  for char in chars {
    let code = char.to_int()
    if code < '0'.to_int() || code > '9'.to_int() {
      return None
    }
    let digit = (code - '0'.to_int()).to_uint64()
    if value > (max - digit) / 10UL {
      return None
    }
    value = value * 10UL + digit
  }
  Some(value)
}

///|
/// Parse a signed decimal integer exactly (for JSON integer literals carried in
/// `repr`): optional '-', digits only, no overflow.
fn parse_i64_decimal(text : String) -> Int64? {
  if text == "" {
    return None
  }
  let chars = text.to_array()
  let length = chars.length()
  let mut index = 0
  let mut negative = false
  if chars[0] == '-' {
    negative = true
    index = 1
  }
  if index >= length {
    return None
  }
  let max_magnitude : UInt64 = if negative {
    9223372036854775808UL
  } else {
    9223372036854775807UL
  }
  let mut magnitude : UInt64 = 0UL
  while index < length {
    let code = chars[index].to_int()
    if code < '0'.to_int() || code > '9'.to_int() {
      return None
    }
    let digit = (code - '0'.to_int()).to_uint64()
    if magnitude > (max_magnitude - digit) / 10UL {
      return None
    }
    magnitude = magnitude * 10UL + digit
    index += 1
  }
  if negative {
    if magnitude == 9223372036854775808UL {
      Some(-9223372036854775807L - 1L)
    } else {
      Some(-magnitude.reinterpret_as_int64())
    }
  } else {
    Some(magnitude.reinterpret_as_int64())
  }
}

///|
/// One field of a JSON object, or JSON `null` when the value is not an object or has
/// no such key (Rust's `value["key"]` indexing semantics).
fn json_field(value : @json.Json, key : String) -> @json.Json {
  match value {
    @json.Json::Object(map) =>
      match map.get(key) {
        Some(found) => found
        None => @json.null
      }
    _ => @json.null
  }
}

///|
/// Parse JSON retaining each number's source text in `repr`, so integer fields can be
/// read exactly (large ids/timestamps do not lose precision through a Double) and with
/// serde_json's integer-literal-only rule. Every parse in this package goes through here.
fn parse_json(text : String) -> @json.Json? {
  let parsed = @json.parse(text, preserve_number_repr=true) catch {
    _ => return None
  }
  Some(parsed)
}

///|
/// Compare two strings the way Rust's `str::cmp` does: lexicographically by UTF-8 bytes.
/// MoonBit's `Compare for String` is shortlex (shorter first), which would order
/// `epoch:90` before `epoch:100` and `agent-2` before `agent-10` — unlike Rust.
fn compare_utf8(left : String, right : String) -> Int32 {
  let a = @utf8.encode(left)
  let b = @utf8.encode(right)
  let a_len = a.length()
  let b_len = b.length()
  let common = if a_len < b_len { a_len } else { b_len }
  for index in 0..<common {
    let x = a[index].to_int()
    let y = b[index].to_int()
    if x != y {
      return if x < y { -1 } else { 1 }
    }
  }
  a_len.compare(b_len)
}

///|
/// The compact JSON rendering serde_json produces for a value that is not a string or
/// array-of-blocks: object keys sorted (serde_json's default map is a BTreeMap), arrays
/// compact, scalars through `Json::stringify`. Used only for the unexpected-content
/// fallback in the transcript reader.
fn json_display(value : @json.Json) -> String {
  match value {
    @json.Json::Object(map) => {
      let entries = map.to_array()
      entries.sort_by(fn(left, right) { compare_utf8(left.0, right.0) })
      let mut out = "{"
      let mut first = true
      for entry in entries {
        if !first {
          out = out + ","
        }
        first = false
        out = out +
          @json.Json::string(entry.0).stringify() +
          ":" +
          json_display(entry.1)
      }
      out + "}"
    }
    @json.Json::Array(items) => {
      let mut out = "["
      let mut first = true
      for item in items {
        if !first {
          out = out + ","
        }
        first = false
        out = out + json_display(item)
      }
      out + "]"
    }
    _ => value.stringify()
  }
}

///|
/// A JSON string field; a missing or mistyped value is None.
fn json_string_field(value : @json.Json, key : String) -> String? {
  match json_field(value, key) {
    @json.Json::String(text) => Some(text)
    _ => None
  }
}

///|
/// A JSON unsigned integer: serde_json's `as_u64`.
///
/// Every parse in this package passes `preserve_number_repr=true`, so the source text
/// of every number is available in `repr`. Like serde_json, only integer literals count:
/// a literal with a fraction or exponent (`1.0`, `1e2`) is a float and `as_u64` is
/// `None`; a negative integer is `None`; an integer beyond `u64` is `None`. The digits
/// are parsed exactly, so large ids and timestamps do not lose precision through a
/// Double.
fn json_u64(value : @json.Json) -> UInt64? {
  match value {
    @json.Json::Number(number, repr~) =>
      match repr {
        Some(raw) =>
          if raw.contains(".") || raw.contains("e") || raw.contains("E") {
            None
          } else {
            parse_u64_decimal(raw)
          }
        None =>
          // Only reachable for a Json built by hand or parsed without the repr option.
          if number.is_finite() &&
            number >= 0.0 &&
            number == number.floor() &&
            number <= 9007199254740992.0 {
            Some(number.to_uint64())
          } else {
            None
          }
      }
    _ => None
  }
}

///|
/// A JSON signed integer: serde_json's `as_i64`. Negative integer literals count;
/// fractions and exponents (`1.0`, `1e2`) are floats and return `None`; large integer
/// literals are parsed exactly from `repr` and return `None` on `i64` overflow.
fn json_i64(value : @json.Json) -> Int64? {
  match value {
    @json.Json::Number(number, repr~) =>
      match repr {
        Some(raw) =>
          if raw.contains(".") || raw.contains("e") || raw.contains("E") {
            None
          } else {
            parse_i64_decimal(raw)
          }
        None =>
          if number.is_finite() &&
            number == number.floor() &&
            number >= -9007199254740992.0 &&
            number <= 9007199254740992.0 {
            Some(number.to_int64())
          } else {
            None
          }
      }
    _ => None
  }
}

///|
/// A JSON number as a Double (any number; serde_json's `as_f64`).
fn json_f64(value : @json.Json) -> Double? {
  match value {
    @json.Json::Number(number, ..) => Some(number)
    _ => None
  }
}

///|
/// A JSON boolean field: exactly `true` or `false`, never a truthy value.
fn json_bool_field(value : @json.Json, key : String) -> Bool? {
  match json_field(value, key) {
    @json.Json::True => Some(true)
    @json.Json::False => Some(false)
    _ => None
  }
}

///|
/// The time of one source file as `(len, mtime_ms)`, matching the Rust reader's
/// `stamp`: `(0, 0)` when metadata fails; mtime is milliseconds since the Unix epoch
/// and 0 when it predates the epoch or is unavailable.
fn file_stamp(path : String) -> (UInt64, UInt64) {
  let length = @fs.file_size(path) catch { _ => return (0UL, 0UL) }
  let mtime = @fs.mtime(path) catch {
    _ => return (length.reinterpret_as_uint64(), 0UL)
  }
  let mtime_ms = if mtime.sec() < 0L {
    0UL
  } else {
    mtime.sec().reinterpret_as_uint64() * 1000UL +
    mtime.nsec().to_uint64() / 1000000UL
  }
  (length.reinterpret_as_uint64(), mtime_ms)
}
