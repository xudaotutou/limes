// Retention: prune disposable **workspace copies**, never session records.
//
// limes run --ephemeral copies a project into $LIMES_HOME/ephemeral/<session>/ (the host's
// workspace.rs writes work/ and, with --apply, workspace.diff). Those copies are seeds, not
// evidence: they are the one thing under $LIMES_HOME that is safe to throw away, and they
// are exactly what fills a long-lived volume.
//
// This module removes an ephemeral/<session> entry once nothing inside it has been touched
// for LIMES_RETENTION_DAYS. Two rules make that safe:
//
// 1. **Only ephemeral/ is in scope.** sessions/ holds the record — transcript, meta, logs,
//    the launch record's evidence — and is never read, changed or removed here. The prune
//    code builds every path below $LIMES_HOME/ephemeral and refuses to leave it.
// 2. **Age is the newest modification under the entry, not the directory's own mtime.** A
//    workspace is written through nested directories, so the top-level mtime of
//    ephemeral/<session> is not "last activity"; taking the maximum over the tree is. A file
//    touched a minute ago keeps its whole entry alive.
//
// The console prunes once at startup and then every RETENTION_INTERVAL_SECS (6 hours), and
// it logs each sweep. The API exposes the same plan (GET /api/retention) and the same action
// (POST /api/retention/prune) to the token holder, so an operator can see what would go
// before it goes.
//
// What this deliberately does **not** do: prune by quota, prune session records, or follow a
// symlink out of ephemeral/. A symlinked entry is unlinked (the link itself), never
// traversed, so retention cannot be aimed at another directory.
//
// ADR 0037: the retention sweep lives in the durable layer (it owns the one console filesystem
// mutation that is not session/ledger evidence), and `console/durable` does not import
// `console/core`. `join_path` is the package-local pure path joiner defined in `journal.mbt`;
// the other local helpers (`now_seconds`, `utf8_byte_compare`, `lstat_kind`, `remove_entry`)
// are carried here so the layer split does not reintroduce a core dependency.

///|
/// The directory under $LIMES_HOME holding disposable workspaces.
pub const EPHEMERAL_DIR : String = "ephemeral"

///|
/// Seconds in a whole day.
pub const DAY_SECONDS : UInt64 = 24 * 60 * 60

///|
/// How often the retention sweep runs after the startup one: every 6 hours.
pub const RETENTION_INTERVAL_SECS : UInt64 = 6 * 60 * 60

///|
/// Current Unix time in whole seconds (0 when the clock says something impossible).
pub fn now_seconds() -> UInt64 {
  @env.now() / 1000UL
}

///|
/// Compare two strings in UTF-8 byte order, like Rust's `str::cmp` (and Rust's `Ord for
/// String`). Negative when `left < right`, zero when equal, positive when `left > right`.
///
/// MoonBit's `String::compare` is shortlex (length-first), so `"old-run"` sorts before
/// `"old-empty"`; Rust compares UTF-8 bytes, so `"old-empty"` comes first. Retention
/// candidate ordering is part of the console's output contract and must use this comparator.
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
/// The file kind without following symlinks, or None when the path cannot be inspected.
fn lstat_kind(path : String) -> @fs.FileKind? {
  Some(@fs.kind(path, follow_symlink=false)) catch {
    _ => None
  }
}

///|
/// Remove a file, symlink or directory tree. A symlink is unlinked, never traversed.
fn remove_entry(path : String) -> Result[Unit, String] {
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

///|
/// How much retention work one sweep would do, and (for the endpoint) what it found.
pub(all) struct PruneCandidate {
  /// The session id (the entry's name under ephemeral/).
  session : String
  /// The path relative to $LIMES_HOME, which is always ephemeral/<session>.
  path : String
  /// Unix seconds of the newest modification found under the entry.
  last_modified : UInt64
  /// Whole days since that modification.
  age_days : UInt64
  /// Apparent bytes under the entry (not disk blocks).
  bytes : UInt64
}

///|
/// The result of a sweep.
pub(all) struct PruneReport {
  /// The configured threshold; 0 means retention is disabled and nothing was removed.
  days : UInt64
  /// Unix seconds before which a modification makes an entry eligible.
  cutoff : UInt64
  /// Session ids whose ephemeral/<id> entry was removed.
  removed : Array[String]
  /// Apparent bytes removed.
  mut bytes_freed : UInt64
  /// Entries that could not be removed, with the reason. Never silently ignored.
  errors : Array[String]
}

///|
/// The cutoff time for a threshold: a modification strictly before it is eligible.
///
/// Saturating, like the Rust version: an absurd threshold yields 0 rather than wrapping.
pub fn cutoff_for(days : UInt64, now : UInt64) -> UInt64 {
  if days > now / DAY_SECONDS {
    return 0
  }
  now - days * DAY_SECONDS
}

///|
/// A path's modification time in Unix seconds (0 when the filesystem cannot say). The link
/// itself is inspected, not its target, so a symlink's age is the link's age.
fn modified_at(path : String) -> UInt64 {
  let stamp = @fs.mtime(path, follow_symlink=false) catch { _ => return 0 }
  let seconds = stamp.sec()
  if seconds < 0 {
    0UL
  } else {
    seconds.reinterpret_as_uint64()
  }
}

///|
/// The newest modification time under a directory tree, and the apparent size of its files.
///
/// Iterative (no recursion limit to blow) and bounded to what read_dir reports; an entry
/// that cannot be read is skipped rather than treated as ancient, so a permission problem
/// never deletes something on the guess that it is old.
fn scan_tree(root : String) -> (UInt64, UInt64) {
  let mut newest = modified_at(root)
  let mut bytes = 0UL
  let pending : Array[String] = [root]
  while pending.length() > 0 {
    let dir = match pending.pop() {
      Some(dir) => dir
      None => continue
    }
    let listed : ArrayView[String]? = Some(@fs.read_dir(dir)) catch {
      _ => None
    }
    let names = match listed {
      None => continue
      Some(names) => names.to_owned()
    }
    for name in names {
      let path = join_path(dir, name)
      let kind = lstat_kind(path)
      let touched = modified_at(path)
      newest = if touched > newest { touched } else { newest }
      match kind {
        Some(@fs.Directory) => pending.push(path)
        Some(@fs.Regular) => {
          let size = @fs.file_size(path) catch { _ => 0L }
          if size > 0L {
            bytes = bytes + size.reinterpret_as_uint64()
          }
        }
        _ => ()
      }
    }
  }
  (newest, bytes)
}

///|
/// Whether an entry name is a plain component directly under ephemeral/ (not empty, not
/// hidden, no path separator). The same rule candidates uses; prune re-checks it before
/// building a path.
fn is_plain_entry_name(session : String) -> Bool {
  if session.length() == 0 || session.has_prefix(".") {
    return false
  }
  !session.contains("/") && !session.contains("\\")
}

///|
/// Remove a single file or symlink, mapping the filesystem error to a message.
fn remove_file_result(path : String) -> Result[Unit, String] {
  @fs.remove_file(path) catch {
    @fs.IOError(message) => return Err(message)
  }
  Ok(())
}

///|
/// The entries a sweep with this threshold would remove, sorted by session name in UTF-8
/// byte order (Rust's `String::cmp`; `utf8_byte_compare`, not MoonBit's shortlex
/// `String::compare`).
///
/// days == 0 returns nothing: retention is off, not "prune everything". A missing ephemeral/
/// is simply empty, the normal state of a deployment that never uses --ephemeral.
pub fn candidates(
  home : String,
  days : UInt64,
  now : UInt64,
) -> Array[PruneCandidate] {
  let found : Array[PruneCandidate] = []
  if days == 0 {
    return found
  }
  let cutoff = cutoff_for(days, now)
  let root = join_path(home, EPHEMERAL_DIR)
  // A missing ephemeral/ is simply empty (the normal state of a deployment that never uses
  // --ephemeral); check before reading so absence is not an I/O error.
  if !@fs.path_exists(root) {
    return found
  }
  let listed : ArrayView[String]? = Some(@fs.read_dir(root)) catch { _ => None }
  let names = match listed {
    None => return found
    Some(names) => names.to_owned()
  }
  for session in names {
    if !is_plain_entry_name(session) {
      continue
    }
    let path = join_path(root, session)
    let kind = match lstat_kind(path) {
      Some(kind) => kind
      None => continue
    }
    // A symlink is only ever unlinked, never traversed: retention must not be aimable at a
    // directory outside ephemeral/. A stray file directly under ephemeral/ is not a workspace
    // copy and is left alone.
    let (last_modified, bytes) : (UInt64, UInt64) = match kind {
      @fs.SymLink => (modified_at(path), 0UL)
      @fs.Directory => scan_tree(path)
      _ => continue
    }
    if last_modified >= cutoff {
      continue
    }
    let age_days = (now - last_modified) / DAY_SECONDS
    found.push({
      session,
      path: EPHEMERAL_DIR + "/" + session,
      last_modified,
      age_days,
      bytes,
    })
  }
  // Rust's sort_by(|l, r| l.session.cmp(&r.session)) is UTF-8 byte order; MoonBit's
  // String::compare is shortlex, which would order "old-run" before "old-empty".
  found.sort_by(fn(left, right) {
    utf8_byte_compare(left.session, right.session)
  })
  found
}

///|
/// Remove every entry candidates reports. Session records are never in scope.
///
/// One entry's failure does not stop the sweep; it is reported in PruneReport.errors and the
/// next entry is attempted, because a single undeletable copy should not pin the volume.
pub fn prune(home : String, days : UInt64, now : UInt64) -> PruneReport {
  let cutoff = cutoff_for(days, now)
  let report : PruneReport = {
    days,
    cutoff,
    removed: [],
    bytes_freed: 0UL,
    errors: [],
  }
  for candidate in candidates(home, days, now) {
    // Defense in depth: a candidate comes from read_dir, but the path built here must never
    // leave $LIMES_HOME/ephemeral.
    if !is_plain_entry_name(candidate.session) {
      report.errors.push(candidate.path + ": refused (not a plain entry name)")
      continue
    }
    let path = join_path(join_path(home, EPHEMERAL_DIR), candidate.session)
    let result = match lstat_kind(path) {
      None => Err("could not inspect " + path)
      Some(@fs.SymLink) => remove_file_result(path)
      Some(@fs.Directory) => remove_entry(path)
      Some(_) => remove_file_result(path)
    }
    match result {
      Ok(_) => {
        report.removed.push(candidate.session)
        report.bytes_freed = report.bytes_freed + candidate.bytes
      }
      Err(error) => report.errors.push(candidate.path + ": " + error)
    }
  }
  report
}

///|
/// Print one line per sweep. A retention run that prints nothing is indistinguishable from
/// one that never ran, so every sweep says something.
pub fn log_report(report : PruneReport) -> Unit {
  if report.days == 0 {
    return
  }
  if report.errors.length() > 0 {
    println(
      "retention: \{report.days} day(s): removed \{report.removed.length()} workspace cop(ies), \{report.bytes_freed} byte(s); \{report.errors.length()} error(s): \{report.errors.join("; ")}",
    )
  } else if report.removed.length() == 0 {
    println(
      "retention: \{report.days} day(s): no workspace copies older than the threshold",
    )
  } else {
    println(
      "retention: \{report.days} day(s): removed \{report.removed.length()} workspace cop(ies), \{report.bytes_freed} byte(s) (\{report.removed.join(", ")})",
    )
  }
}

///|
/// Prune once at startup, then every RETENTION_INTERVAL_SECS (6 hours), logging each sweep.
///
/// Runs as a background task; it only touches ephemeral/, so it never races the API's reads
/// of sessions/. A read-only volume makes every sweep report errors instead of panicking:
/// a deployment that mounted its home read-only is misconfigured, not crashed.
pub async fn run_periodically(home : String, days : UInt64) -> Unit {
  if days == 0 {
    return
  }
  let interval_ms = (RETENTION_INTERVAL_SECS * 1000UL).to_int()
  while true {
    let report = prune(home, days, now_seconds())
    log_report(report)
    @async.sleep(interval_ms)
  }
}
