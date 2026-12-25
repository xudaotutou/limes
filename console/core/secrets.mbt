///|
/// The console secret store's read side, shared by the provider/MCP leases and the console's
/// own MCP discovery probe. The write/delete side lives in `console/launcher/secrets.mbt`
/// (only the launcher writes); this module validates the id, refuses symlinks and
/// non-regular files, and reads the value without ever exposing it in an error sentence.
///
/// `secret_health` is the read-only check used by the person APIs to show whether a DB
/// `credential_ref` still has a usable value file (a DB-only restore leaves metadata with a
/// missing file). Its strings are stable: `ok`, `missing`, `symlink`, `not-regular`,
/// `invalid-id`, `no-dir`.

///|
/// True when `id` is exactly `sec_` followed by 24 lower-case hexadecimal characters. Kept
/// identical to `console/launcher/secrets.mbt::is_secret_id` so a value read through either
/// path is subject to the same path-safety rule.
pub fn secret_id_is_valid(id : String) -> Bool {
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
fn secret_store_path(secrets_dir : String, id : String) -> String {
  if secrets_dir.has_suffix("/") {
    secrets_dir + id
  } else {
    secrets_dir + "/" + id
  }
}

///|
/// Whether the value file for `id` is usable. Never returns or formats the value; the only
/// things this reads are the directory entry kind and metadata.
pub fn secret_health(secrets_dir : String, id : String) -> String {
  if secrets_dir.trim().length() == 0 {
    return "no-dir"
  }
  if !secret_id_is_valid(id) {
    return "invalid-id"
  }
  let path = secret_store_path(secrets_dir, id)
  match lstat_kind(path) {
    Some(@fs.Regular) => "ok"
    Some(@fs.SymLink) => "symlink"
    None => "missing"
    _ => "not-regular"
  }
}

///|
/// Read one secret value synchronously (the console leases and discovery are synchronous or
/// want one consistent validation path). A missing, unreadable, symlink or non-regular file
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
        debug_quote(id) +
        " (expected sec_ followed by 24 lower-case hex characters)",
      )
    "missing" =>
      return Err(
        "the secret " + debug_quote(id) + " is not set (missing value file)",
      )
    "symlink" =>
      return Err(
        "refusing to read the secret " +
        debug_quote(id) +
        ": the value file is a symlink",
      )
    "not-regular" =>
      return Err(
        "refusing to read the secret " +
        debug_quote(id) +
        ": the value file is not a regular file",
      )
    _ =>
      return Err(
        "could not read the secret " + debug_quote(id) + ": store unavailable",
      )
  }
  let value = @fs.read_file_to_string(path) catch {
    @fs.IOError(message) =>
      return Err(
        "could not read the secret " + debug_quote(id) + ": " + message,
      )
  }
  Ok(value)
}
