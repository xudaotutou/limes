// The console secret store's read side (ADR 0037 Phase 3).
//
// This module owns the secret-store file reads that used to live in `console/core`:
// `secret_health` inspects the value file without following symlinks and
// `secret_read_sync` returns its bytes verbatim, refusing anything that is not a regular
// file and never exposing the value or a filesystem path in an error sentence. The write /
// delete side lives in `console/launcher/secrets.mbt` (only the launcher writes).
//
// This module imports no core: `console/server` maps `secret_read_sync` and `secret_health`
// onto core's `SecretReadPort` when it installs the port. `secret_health` returns the same
// stable strings as before: `ok`, `missing`, `symlink`, `not-regular`, `invalid-id`,
// `no-dir`.

///|
/// True when `id` is exactly `sec_` followed by 24 lower-case hexadecimal characters. Kept
/// identical to `console/launcher/secrets.mbt::is_secret_id` and
/// `console/core/secrets.mbt::secret_id_is_valid` so a value read through either path is
/// subject to the same path-safety rule.
fn secret_store_id_is_valid(id : String) -> Bool {
  if id.length() != 28 || !id.has_prefix("sec_") {
    return false
  }
  for i in 4..<id.length() {
    let char = match id.get_char(i) {
      Some(value) => value
      None => return false
    }
    let digit = char >= '0' && char <= '9'
    let lower_hex = char >= 'a' && char <= 'f'
    if !(digit || lower_hex) {
      return false
    }
  }
  true
}

///|
/// Lower-case hexadecimal without a 0x prefix (used by `secret_store_debug_quote`).
fn secret_store_hex_lower(value : Int32) -> String {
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
/// A Rust-Debug-like quoted string for error messages (`{id:?}`), matching core's
/// `debug_quote` so the port keeps the exact pre-port error sentences.
fn secret_store_debug_quote(text : String) -> String {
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
      buf.write_string(secret_store_hex_lower(code))
      buf.write_char('}')
    } else {
      buf.write_char(char)
    }
  }
  buf.write_char('"')
  buf.to_string()
}

///|
/// The value-file path for `id` below `secrets_dir`, keeping a single separator.
fn secret_store_path(secrets_dir : String, id : String) -> String {
  if secrets_dir.has_suffix("/") {
    secrets_dir + id
  } else {
    secrets_dir + "/" + id
  }
}

///|
/// The file kind without following symlinks, or None when the path cannot be inspected.
fn secret_store_lstat_kind(path : String) -> @fs.FileKind? {
  Some(@fs.kind(path, follow_symlink=false)) catch {
    _ => None
  }
}

///|
/// Whether the value file for `id` is usable. Never returns or formats the value; the only
/// things this reads are the directory entry kind and metadata. The strings are the stable
/// ones documented by the console: `ok`, `missing`, `symlink`, `not-regular`, `invalid-id`,
/// `no-dir`.
pub fn secret_health(secrets_dir : String, id : String) -> String {
  if secrets_dir.trim().length() == 0 {
    return "no-dir"
  }
  if !secret_store_id_is_valid(id) {
    return "invalid-id"
  }
  let path = secret_store_path(secrets_dir, id)
  match secret_store_lstat_kind(path) {
    Some(@fs.Regular) => "ok"
    Some(@fs.SymLink) => "symlink"
    None => "missing"
    _ => "not-regular"
  }
}

///|
/// Read one secret value synchronously. A missing, unreadable, symlink or non-regular file
/// is a clear error naming the id, never the value and never a filesystem path.
pub fn secret_read_sync(
  secrets_dir : String,
  id : String,
) -> Result[String, String] {
  if secrets_dir.trim().length() == 0 {
    return Err(
      "no console secrets directory is configured (set LIMES_CONSOLE_SECRETS_DIR)",
    )
  }
  let path = secret_store_path(secrets_dir, id)
  match secret_health(secrets_dir, id) {
    "ok" => ()
    "invalid-id" =>
      return Err(
        "invalid secret id " +
        secret_store_debug_quote(id) +
        " (expected sec_ followed by 24 lower-case hex characters)",
      )
    "missing" =>
      return Err(
        "the secret " +
        secret_store_debug_quote(id) +
        " is not set (missing value file)",
      )
    "symlink" =>
      return Err(
        "refusing to read the secret " +
        secret_store_debug_quote(id) +
        ": the value file is a symlink",
      )
    "not-regular" =>
      return Err(
        "refusing to read the secret " +
        secret_store_debug_quote(id) +
        ": the value file is not a regular file",
      )
    _ =>
      return Err(
        "could not read the secret " +
        secret_store_debug_quote(id) +
        ": store unavailable",
      )
  }
  let value = @fs.read_file_to_string(path) catch {
    @fs.IOError(message) =>
      return Err(
        "could not read the secret " +
        secret_store_debug_quote(id) +
        ": " +
        message,
      )
  }
  Ok(value)
}
