// The console secret store's read side (ADR 0037 Phase 3).
//
// `console/core` keeps the pure secret-id shape and the composition-installed
// `SecretReadPort`; the actual read/health and write/delete file I/O lives in
// `console/durable/secrets.mbt`, which does not import core and is the sole owner of the
// value files (Phase 2 wave 5 moved the write/delete side out of the launcher). The durable
// read validates the id, refuses symlinks and non-regular files, and reads the value without
// ever exposing it in an error sentence.
//
// `secret_health` is the read-only check used by the person APIs to show whether a DB
// `credential_ref` still has a usable value file (a DB-only restore leaves metadata with a
// missing file). Its strings are stable: `ok`, `missing`, `symlink`, `not-regular`,
// `invalid-id`, `no-dir`; without an installed port it reports `unavailable`.

///|
/// True when `id` is exactly `sec_` followed by 24 lower-case hexadecimal characters. Kept
/// identical to `console/durable/secrets.mbt::secret_store_id_is_valid` and the durable
/// `is_secret_id` so a value read or written through either path is subject to the same
/// path-safety rule.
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
/// The secret-store read port installed at composition time. `read` reads one value from
/// `<secrets_dir>/<id>`; `health` reports whether that value file is usable. Core
/// short-circuits `no-dir` and `invalid-id` before calling `health`, so a port only receives
/// a non-empty directory and a valid id.
pub(all) struct SecretReadPort {
  read : (String, String) -> Result[String, String]
  health : (String, String) -> String
}

///|
/// The installed secret read port, or `None` before composition installs one.
let installed_secret_read_port : Ref[SecretReadPort?] = Ref(None)

///|
/// Install the secret read port used by the provider/MCP leases and the person APIs'
/// credential health checks. Called by the server's composition root (and by tests);
/// installing again replaces the previous port.
pub fn install_secret_read_port(port : SecretReadPort) -> Unit {
  installed_secret_read_port.val = Some(port)
}

///|
/// Remove the installed secret read port. Production never calls this; tests use it to
/// check the predictable no-port behavior.
pub fn clear_secret_read_port() -> Unit {
  installed_secret_read_port.val = None
}

///|
/// The installed read port, or the predictable error the readers return when the
/// composition root has not installed one.
fn require_secret_read_port() -> Result[SecretReadPort, String] {
  match installed_secret_read_port.val {
    Some(port) => Ok(port)
    None =>
      Err(
        "console secret read port is not installed (install_secret_read_port must run at composition time)",
      )
  }
}

///|
/// Whether the value file for `id` is usable. Empty-directory and invalid-id inputs are
/// pure, checked before the port; everything else is delegated to the installed
/// `SecretReadPort`. Never returns or formats the value; only the entry kind is inspected.
pub fn secret_health(secrets_dir : String, id : String) -> String {
  if secrets_dir.trim().length() == 0 {
    return "no-dir"
  }
  if !secret_id_is_valid(id) {
    return "invalid-id"
  }
  match require_secret_read_port() {
    Ok(port) => (port.health)(secrets_dir, id)
    Err(_) => "unavailable"
  }
}

///|
/// Read one secret value synchronously through the installed `SecretReadPort` (the console
/// leases and discovery are synchronous or want one consistent validation path). A missing,
/// unreadable, symlink or non-regular file is a clear error naming the id, never the value
/// and never a filesystem path.
pub fn secret_read_sync(
  secrets_dir : String,
  id : String,
) -> Result[String, String] {
  match require_secret_read_port() {
    Ok(port) => (port.read)(secrets_dir, id)
    Err(error) => Err(error)
  }
}
