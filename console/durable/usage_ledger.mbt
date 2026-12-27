// The console's read-only access to the gateway usage ledger for the spend quota (ADR 0037).
//
// The console may decide *who may spend and how much* (platform authority, ADR 0006) but the
// amount itself is the gateway's evidence — usage.jsonl, written outside the sandbox, not
// meta.json (docs/audit.md). This module owns the file read only; `console/core/quota.mbt`
// owns the pure summation over the returned text:
//
// - The file is LIMES_AUDIT_FILE, or $LIMES_HOME/audit/usage.jsonl when the variable is
//   unset — the same variable the gateway writes with.
// - A missing path (including a broken symlink) is an empty ledger, as Rust's
//   `ErrorKind::NotFound` is. Any other read failure is an error the caller should see, not
//   silently "no spend", matching Rust's `std::io::Error` display text.
// - The read is strict UTF-8: invalid bytes report `stream did not contain valid UTF-8`,
//   exactly like Rust's `fs::read_to_string` (a lossy read would have counted a corrupt
//   ledger instead of surfacing it).

///|
/// The Rust `std::io::Error` text for an OS error: `<strerror> (os error <errno>)`.
///
/// `@os_error.OsError::to_string` renders `<context>: <strerror>` (x/fs uses contexts like
/// `read` and `open <path>`); the strerror is everything after the last `": "`. Non-OS
/// errors (for example a decode failure from the read) keep their own message.
fn rust_style_os_error(error : Error) -> String {
  match error {
    @os_error.OsError(_, raw_code~, ..) => {
      let rendered = error.to_string()
      let text = match rendered.rev_find(": ") {
        Some(index) => rendered[index + 2:rendered.length()].to_owned()
        None => rendered
      }
      text + " (os error " + raw_code.to_string() + ")"
    }
    _ => error.to_string()
  }
}

///|
/// Read the usage ledger at `path` as text for the spend-quota sum.
///
/// A missing file (including a broken symlink) is an empty ledger. An unreadable file is an
/// error carrying the Rust `std::io::Error` display text the API's
/// `could not read the usage ledger <path> to check the spend quota: {error}` prefix
/// expects: `<strerror> (os error <errno>)`, e.g. `Is a directory (os error 21)` for a
/// directory ledger. A file that is not valid UTF-8 reports
/// `stream did not contain valid UTF-8`, exactly as Rust's `fs::read_to_string` does.
pub fn read_usage_ledger(path : String) -> Result[String, String] {
  // A missing path (including a broken symlink) is an empty ledger, as Rust's
  // ErrorKind::NotFound is.
  if !@fs.path_exists(path) {
    return Ok("")
  }
  let bytes = @fs.read_file(path) catch {
    error => {
      // A file removed between the existence check and the read is still "missing" rather
      // than an operational error.
      if !@fs.path_exists(path) {
        return Ok("")
      }
      return Err(rust_style_os_error(error))
    }
  }
  let text = @utf8.decode(bytes, ignore_bom=false) catch {
    _ => return Err("stream did not contain valid UTF-8")
  }
  Ok(text)
}
