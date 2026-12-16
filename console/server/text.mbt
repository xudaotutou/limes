///|
/// Text and path helpers shared by the console adapter. The rules here are ports of
/// crates/console/src/{auth,ids,assets}.rs; keep them in step with the Rust oracle.

///|
fn ascii_lower(value : String) -> String {
  let bytes = @utf8.encode(value)
  let out : Array[Byte] = []
  for i in 0..<bytes.length() {
    let b = bytes[i].to_int()
    if b >= 65 && b <= 90 {
      out.push((b + 32).to_byte())
    } else {
      out.push(b.to_byte())
    }
  }
  @utf8.decode(Bytes::from_array(out)) catch {
    _ => value
  }
}

///|
fn byte_len(value : String) -> Int32 {
  @utf8.encode(value).length()
}

///|
/// Rust `str::trim().is_empty()`: "blank" means Unicode whitespace only.
fn is_blank(value : String) -> Bool {
  value.trim().is_empty()
}

///|
/// Rust `char::is_control`: Cc (U+0000..U+001F and U+007F..U+009F).
fn has_control_chars(value : String) -> Bool {
  for ch in value {
    let code = ch.to_int()
    if (code >= 0 && code <= 0x1f) || (code >= 0x7f && code <= 0x9f) {
      return true
    }
  }
  false
}

///|
/// Quote a string the way Rust's `{:?}` does for the error messages that embed an id.
fn rust_quote(value : String) -> String {
  let out = StringBuilder(capacity=value.length() + 2)
  out.write_string("\"")
  for ch in value {
    let code = ch.to_int()
    if ch == '"' {
      out.write_string("\\\"")
    } else if ch == '\\' {
      out.write_string("\\\\")
    } else if code == 10 {
      out.write_string("\\n")
    } else if code == 13 {
      out.write_string("\\r")
    } else if code == 9 {
      out.write_string("\\t")
    } else if code == 0 {
      out.write_string("\\0")
    } else if (code >= 0 && code <= 0x1f) || (code >= 0x7f && code <= 0x9f) {
      out.write_string("\\u{" + code.to_string(radix=16) + "}")
    } else {
      out.write_char(ch)
    }
  }
  out.write_string("\"")
  out.to_string()
}

///|
fn hex_value(b : Byte) -> Int32? {
  let code = b.to_int()
  if code >= 48 && code <= 57 {
    Some(code - 48)
  } else if code >= 65 && code <= 70 {
    Some(code - 65 + 10)
  } else if code >= 97 && code <= 102 {
    Some(code - 97 + 10)
  } else {
    None
  }
}

///|
/// Percent-decode a URL path component. '+' stays '+'; a '%' that is not followed by two
/// hex digits is left literal (axum's percent decoder leaves `%ZZ` as `%ZZ`).
fn percent_decode(raw : String) -> Bytes {
  let bytes = @utf8.encode(raw)
  let n = bytes.length()
  let out : Array[Byte] = []
  let mut i = 0
  while i < n {
    let b = bytes[i].to_int()
    if b == 37 && i + 2 < n {
      match (hex_value(bytes[i + 1]), hex_value(bytes[i + 2])) {
        (Some(hi), Some(lo)) => {
          out.push((hi * 16 + lo).to_byte())
          i += 3
        }
        _ => {
          out.push(b.to_byte())
          i += 1
        }
      }
    } else {
      out.push(b.to_byte())
      i += 1
    }
  }
  Bytes::from_array(out)
}

///|
/// Decode a path parameter as UTF-8. Axum rejects invalid UTF-8 with a plain 400.
fn decode_path_param(raw : String, label : String) -> Result[String, String] {
  let bytes = percent_decode(raw)
  try @utf8.decode(bytes) catch {
    _ => Err("Invalid URL: Invalid UTF-8 in `" + label + "`")
  } noraise {
    value => Ok(value)
  }
}

///|
/// Turn a URL path into a relative path made only of plain segments (assets.rs).
fn safe_relative_path(requested : String) -> Result[String, String] {
  let trimmed = requested.trim_start(chars="/").to_owned()
  if trimmed.length() == 0 {
    return Ok("index.html")
  }
  if trimmed.contains("\u{0}") {
    return Err("rejected: the path contains a NUL byte")
  }
  if trimmed.contains("\\") {
    return Err("rejected: the path contains a backslash")
  }
  for segment in trimmed.split("/") {
    if segment.length() == 0 {
      return Err("rejected: the path has an empty segment")
    }
    if segment == "." || segment == ".." {
      return Err("rejected: the path contains a dot segment")
    }
    if segment.has_prefix(".") {
      return Err("rejected: the path contains a hidden segment")
    }
  }
  Ok(trimmed)
}

///|
/// The MIME type for one of the files a luna build produces (assets.rs).
/// An unknown extension falls back to application/octet-stream, never sniffing.
fn static_content_type(path : String) -> String {
  let name = match path.rev_find("/") {
    Some(index) => path[index + 1:].to_owned()
    None => path
  }
  let ext = match name.rev_find(".") {
    Some(index) if index > 0 => name[index + 1:].to_owned()
    _ => ""
  }
  match ascii_lower(ext) {
    "html" | "htm" => "text/html; charset=utf-8"
    "js" | "mjs" => "text/javascript; charset=utf-8"
    "css" => "text/css; charset=utf-8"
    "json" | "map" => "application/json"
    "svg" => "image/svg+xml"
    "png" => "image/png"
    "jpg" | "jpeg" => "image/jpeg"
    "gif" => "image/gif"
    "ico" => "image/x-icon"
    "wasm" => "application/wasm"
    "woff2" => "font/woff2"
    "txt" => "text/plain; charset=utf-8"
    _ => "application/octet-stream"
  }
}

///|
/// Whether a Content-Type header names JSON the way axum's Json extractor accepts:
/// `application/json` or `application/*+json`, parameters allowed, case-insensitive.
fn json_mime_ok(value : String) -> Bool {
  let without_params = match value.find(";") {
    Some(index) => value[:index].to_owned()
    None => value
  }
  let media = ascii_lower(without_params.trim().to_owned())
  media == "application/json" ||
  (media.has_prefix("application/") && media.has_suffix("+json"))
}

///|
/// Parse a non-negative integer the way Rust's `usize::from_str` does: optional '+', ASCII
/// digits only, no whitespace, bounded by u64::MAX. Returns None for anything else.
fn parse_u64(raw : String) -> UInt64? {
  if raw.length() == 0 {
    return None
  }
  let bytes = @utf8.encode(raw)
  let mut i = 0
  if bytes[0].to_int() == 43 {
    i = 1
    if bytes.length() == 1 {
      return None
    }
  }
  let mut value : UInt64 = 0
  let limit : UInt64 = 18446744073709551615UL
  while i < bytes.length() {
    let b = bytes[i].to_int()
    if b < 48 || b > 57 {
      return None
    }
    let digit = (b - 48).to_uint64()
    if value > (limit - digit) / 10UL {
      return None
    }
    value = value * 10UL + digit
    i += 1
  }
  Some(value)
}

///|
/// The largest value MoonBit's 32-bit Int can hold; a `since` above it means "past the end".
const INT_MAX : Int32 = 2147483647

///|
fn since_to_int(value : UInt64) -> Int32 {
  if value > 2147483647UL {
    INT_MAX
  } else {
    value.to_int()
  }
}
