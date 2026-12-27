// The console secret store (ADR 0037 Phase 2/3): read/health and write/delete.
//
// This module is the sole owner of the secret-store files. `secret_health` and
// `secret_read_sync` (the read side that used to live in `console/core`) inspect the value
// file without following symlinks and return its bytes verbatim, refusing anything that is
// not a regular file; error sentences never expose the value, and the stable
// missing/invalid/symlink/non-regular errors omit the value-file path (some underlying
// `x/fs` read/write/chmod/rename errors may include the operation path, and directory
// setup errors quote the configured directory, never the value); the read/health path is
// synchronous so `console/server` can map it onto core's
// `SecretReadPort`. The write/delete side moved here from `console/launcher/secrets.mbt`
// (Phase 2 wave 5): `secret_write` writes byte-for-byte through a private `.tmp` file
// (0600) and renames it into place, `secret_delete` is idempotent and unlinks a symlink
// without following it, and an invalid id is refused before any path is formed. The async
// operations use `@afs` (`moonbitlang/core/async/fs`); the sync read/health uses `@fs`
// (`moonbitlang/x/fs`).
//
// This module imports no core: `console/server` maps `secret_read_sync` and `secret_health`
// onto core's `SecretReadPort` when it installs the port. `secret_health` returns the same
// stable strings as before: `ok`, `missing`, `symlink`, `not-regular`, `invalid-id`,
// `no-dir`.

///|
/// Prefix of a secret id (`sec_<24 hex>`).
pub let secret_id_prefix : String = "sec_"

///|
/// The exact byte length of a secret id: `sec_` plus 24 hex characters.
pub let secret_id_length : Int32 = 28

///|
/// True when `id` is exactly `sec_` followed by 24 lower-case hexadecimal characters. Kept
/// identical to `console/core/secrets.mbt::secret_id_is_valid` so a value written or read
/// through either path is subject to the same path-safety rule.
pub fn is_secret_id(id : String) -> Bool {
  if id.length() != secret_id_length || !id.has_prefix(secret_id_prefix) {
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
/// The read/health path keeps the pre-existing helper name; same rule as `is_secret_id`.
fn secret_store_id_is_valid(id : String) -> Bool {
  is_secret_id(id)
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
/// A Rust-Debug-like quoted string for error messages (`{id:?}`), matching core's and the
/// launcher's `debug_quote` so the port and the write/delete errors keep the exact
/// pre-move error sentences.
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
/// is a clear error naming the id; the stable missing/invalid/symlink/non-regular errors
/// never include the value or the value-file path, while an underlying `x/fs` read failure
/// may include the operation path (never the value).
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

///|
/// The error sentence for an id that cannot safely name a secret file.
fn secret_id_error(id : String, what : String) -> String {
  what +
  ": invalid secret id " +
  secret_store_debug_quote(id) +
  "; a secret id is `sec_` followed by 24 lower-case hex characters"
}

///|
/// Create `secrets_dir` (0700) if needed, enforce 0700 on it, and refuse a symlink or
/// non-directory in its place.
async fn ensure_secrets_dir(dir : String) -> Result[Unit, String] {
  if dir.trim().length() == 0 {
    return Err(
      "the console secret directory is empty; set LIMES_CONSOLE_SECRETS_DIR (or run setup/start to create <config>/secrets)",
    )
  }
  let kind = @afs.kind(dir, follow_symlink=false) catch {
    _ => @afs.FileKind::Unknown
  }
  match kind {
    @afs.FileKind::Directory => ()
    @afs.FileKind::SymLink =>
      return Err(
        "refusing to use the console secret directory " +
        secret_store_debug_quote(dir) +
        ": it is a symlink, not a directory",
      )
    @afs.FileKind::Unknown =>
      @afs.mkdir(dir, permission=0o700, recursive=true, allow_existing=true) catch {
        error =>
          return Err(
            "could not create the console secret directory " +
            secret_store_debug_quote(dir) +
            ": " +
            error.to_string(),
          )
      }
    _ =>
      return Err(
        "refusing to use the console secret directory " +
        secret_store_debug_quote(dir) +
        ": it exists but is not a directory",
      )
  }
  @afs.chmod(dir, 0o700) catch {
    error =>
      return Err(
        "could not set mode 0700 on the console secret directory " +
        secret_store_debug_quote(dir) +
        ": " +
        error.to_string(),
      )
  }
  Ok(())
}

///|
/// The file holding one secret.
fn secret_file_path(secrets_dir : String, id : String) -> String {
  secret_store_path(secrets_dir, id)
}

///|
/// Write one secret value to `<secrets_dir>/<id>` (0600, directory 0700). The value is
/// written byte-for-byte (no trailing newline is added) through a private temporary file
/// and renamed into place; a failure leaves no partial file. An invalid id is refused
/// before any path is formed.
pub async fn secret_write(
  secrets_dir : String,
  id : String,
  value : String,
) -> Result[Unit, String] {
  if !is_secret_id(id) {
    return Err(secret_id_error(id, "could not write the secret"))
  }
  match ensure_secrets_dir(secrets_dir) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let target = secret_file_path(secrets_dir, id)
  let temp = target + ".tmp"
  @afs.write_binary(
    temp,
    @utf8.encode(value),
    create_mode=CreateOrTruncate,
    permission=0o600,
  ) catch {
    error => {
      @afs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      return Err(
        "could not write the secret " +
        secret_store_debug_quote(id) +
        ": " +
        error.to_string(),
      )
    }
  }
  let chmod_failed : String? = try {
    @afs.chmod(temp, 0o600)
    None
  } catch {
    error => Some(error.to_string())
  }
  match chmod_failed {
    Some(detail) => {
      @afs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      return Err(
        "could not set mode 0600 on the secret " +
        secret_store_debug_quote(id) +
        ": " +
        detail,
      )
    }
    None => ()
  }
  @afs.rename(temp, target, replace=true) catch {
    error => {
      @afs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      return Err(
        "could not store the secret " +
        secret_store_debug_quote(id) +
        ": " +
        error.to_string(),
      )
    }
  }
  Ok(())
}

///|
/// Delete one secret file. Missing is success (delete is idempotent); an invalid id is
/// refused before any path is formed and a symlink target is unlinked, never followed.
pub async fn secret_delete(
  secrets_dir : String,
  id : String,
) -> Result[Unit, String] {
  if !is_secret_id(id) {
    return Err(secret_id_error(id, "could not delete the secret"))
  }
  let path = secret_file_path(secrets_dir, id)
  @afs.remove(path, allow_missing=true) catch {
    error =>
      return Err(
        "could not delete the secret " +
        secret_store_debug_quote(id) +
        ": " +
        error.to_string(),
      )
  }
  Ok(())
}
