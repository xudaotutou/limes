///|
/// Local-only host bridge (ADR 0034, P2): the Linux host entry's loopback HTTP
/// service for folder snapshot and save-to-folder. The bridge is a person-only
/// capability: the browser never names a path; a host-owned picker chooses folders;
/// grants live in memory; the token comes from the environment and is never
/// printed, persisted or logged.
///
/// This file holds the bridge's whole implementation: configuration and limits,
/// the picker, the deterministic snapshot walk (skip/secret/hash/limits rules),
/// in-memory grants, the HTTP protocol, and the state-file / lifecycle helpers
/// `start` and `down` use.

///|
pub let host_bridge_url_var : String = "LIMES_HOST_BRIDGE_URL"

///|
pub let host_bridge_token_var : String = "LIMES_HOST_BRIDGE_TOKEN"

///|
pub let host_bridge_picker_var : String = "LIMES_HOST_BRIDGE_PICKER"

///|
pub let host_bridge_purpose_var : String = "LIMES_HOST_BRIDGE_PURPOSE"

///|
pub let host_bridge_max_files_var : String = "LIMES_HOST_BRIDGE_MAX_FILES"

///|
pub let host_bridge_max_bytes_var : String = "LIMES_HOST_BRIDGE_MAX_BYTES"

///|
pub let host_bridge_max_file_bytes_var : String = "LIMES_HOST_BRIDGE_MAX_FILE_BYTES"

///|
pub let bridge_state_file_name : String = "host-bridge.json"

///|
pub let bridge_service_name : String = "limes-host-bridge"

///|
pub let bridge_default_max_files : Int32 = 200

///|
pub let bridge_default_max_bytes : Int32 = 134217728

///|
pub let bridge_default_max_file_bytes : Int32 = 33554432

///|
pub let bridge_max_grants : Int32 = 64

///|
pub let bridge_max_skipped : Int32 = 200

///|
pub let bridge_max_plan_paths : Int32 = 200

///|
pub let bridge_max_json_body : Int32 = 65536

///|
pub let bridge_picker_timeout_ms : Int32 = 600000

///|
pub let bridge_ready_timeout_ms : Int32 = 5000

///|
pub let bridge_stop_wait_ms : Int32 = 2000

///|
/// How long the bridge stop waits after SIGKILL before giving up and keeping the state
/// file (the process is then reported as stubborn and left for the operator).
let bridge_kill_wait_ms : Int32 = 500

///|
extern "C" fn limes_console_process_id() -> Int32 = "limes_console_process_id"

///|
/// The snapshot and export limits. Defaults match the console's source limits
/// (200 files, 128 MiB total, 32 MiB per file) and can be overridden with
/// `LIMES_HOST_BRIDGE_MAX_FILES` / `_MAX_BYTES` / `_MAX_FILE_BYTES`.
#derive(Eq, Debug)
pub(all) struct BridgeLimits {
  max_files : Int32
  max_bytes : Int32
  max_file_bytes : Int32
}

///|
pub fn default_bridge_limits() -> BridgeLimits {
  {
    max_files: bridge_default_max_files,
    max_bytes: bridge_default_max_bytes,
    max_file_bytes: bridge_default_max_file_bytes,
  }
}

///|
fn parse_bridge_limit(
  get : (String) -> String?,
  variable : String,
  fallback : Int32,
) -> Result[Int32, String] {
  match get(variable) {
    None => Ok(fallback)
    Some(raw) => {
      let text = raw.trim().to_owned()
      if text.length() == 0 {
        return Ok(fallback)
      }
      let value = @string.parse_uint64(text) catch {
        _ =>
          return Err(
            "\{variable} must be a positive whole number of bytes or files, got \{@core.debug_quote(raw)}",
          )
      }
      if value < 1UL || value > 2147483647UL {
        return Err(
          "\{variable} must be between 1 and 2147483647, got \{@core.debug_quote(raw)}",
        )
      }
      Ok(value.to_int())
    }
  }
}

///|
/// Read the three bridge limits from the environment. Unset or blank means the
/// default; an invalid value is a startup error naming the variable.
pub fn parse_bridge_limits(
  get : (String) -> String?,
) -> Result[BridgeLimits, String] {
  let max_files = match
    parse_bridge_limit(get, host_bridge_max_files_var, bridge_default_max_files) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let max_bytes = match
    parse_bridge_limit(get, host_bridge_max_bytes_var, bridge_default_max_bytes) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let max_file_bytes = match
    parse_bridge_limit(
      get, host_bridge_max_file_bytes_var, bridge_default_max_file_bytes,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  Ok({ max_files, max_bytes, max_file_bytes, })
}

///|
/// A 64-character lower-case hex token (32 random bytes), the shape `start` mints
/// for the bridge and `console/core` accepts for `LIMES_HOST_BRIDGE_TOKEN`.
pub fn is_bridge_token_valid(token : String) -> Bool {
  if token.length() != 64 {
    return false
  }
  for char in token {
    let ok = (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f')
    if !ok {
      return false
    }
  }
  true
}

///|
/// SHA-256 of `bytes` as 64 lower-case hex characters.
fn sha256_hex(bytes : Bytes) -> String {
  @crypto.bytes_to_hex_string(@crypto.sha256(bytes))
}

///|
fn random_hex(byte_count : Int32) -> Result[String, String] {
  match @env.rand(byte_count) {
    Some(bytes) =>
      if bytes.length() == byte_count {
        Ok(hex_lowercase_bytes(bytes))
      } else {
        Err("could not read random bytes")
      }
    None => Err("could not read random bytes")
  }
}

// ---------------------------------------------------------------------------
// Small path / JSON helpers
// ---------------------------------------------------------------------------

///|
fn join_abs(dir : String, name : String) -> String {
  if dir.has_suffix("/") {
    dir + name
  } else {
    dir + "/" + name
  }
}

///|
/// Best-effort removal that is awaited at the call site (never `let _ =` for an
/// async call: MoonBit starts the call but does not wait for it to finish).
async fn bridge_remove_quietly(path : String) -> Unit {
  @fs.remove(path, allow_missing=true) catch {
    _ => ()
  }
}

///|
fn parent_of_rel(root : String, rel : String) -> String {
  let segments = split_relative(rel)
  let mut parent = root
  let mut index = 0
  while index + 1 < segments.length() {
    parent = join_abs(parent, segments[index])
    index = index + 1
  }
  parent
}

///|
fn base_name_of(rel : String) -> String {
  match rel.rev_split_once("/") {
    Some((_, name)) => name.to_owned()
    None => rel
  }
}

///|
fn split_relative(rel : String) -> Array[String] {
  let out : Array[String] = []
  for part in rel.split("/") {
    out.push(part.to_owned())
  }
  out
}

///|
/// The display name of a folder: its basename, or `"folder"` for the filesystem root.
fn bridge_folder_name(root : String) -> String {
  let mut end = root.length()
  while end > 1 && root[end - 1] == '/' {
    end = end - 1
  }
  let trimmed = root[:end].to_owned()
  if trimmed == "/" || trimmed.length() == 0 {
    return "folder"
  }
  let name = base_name_of(trimmed)
  if name.length() == 0 || name == "/" {
    "folder"
  } else {
    name
  }
}

///|
/// Validate a browser-supplied workspace/destination-relative path: non-empty,
/// relative, `/`-separated, no `.`/`..`/empty segments, no backslash and no NUL.
/// Returns the path unchanged (it is already normalized) or a message naming the
/// problem; callers decide the HTTP status.
fn validate_relative_path(raw : String) -> Result[String, String] {
  if raw.length() == 0 {
    return Err("path must not be empty")
  }
  for char in raw {
    if char.to_int() == 0 {
      return Err("path must not contain a NUL byte")
    }
    if char == '\\' {
      return Err("path must use `/` separators: \{raw}")
    }
  }
  if raw.has_prefix("/") {
    return Err("path must be relative: \{raw}")
  }
  if raw.has_suffix("/") {
    return Err("path must not end with `/`: \{raw}")
  }
  for segment in raw.split("/") {
    let part = segment.to_owned()
    if part.length() == 0 {
      return Err("path is not normalized: \{raw}")
    }
    if part == "." || part == ".." {
      return Err("path must not contain `.` or `..` segments: \{raw}")
    }
  }
  Ok(raw)
}

///|
fn json_string_field(obj : Map[String, @json.Json], key : String) -> String? {
  match obj.get(key) {
    Some(@json.Json::String(text)) => Some(text)
    _ => None
  }
}

///|
fn json_int_field(obj : Map[String, @json.Json], key : String) -> Int32? {
  match obj.get(key) {
    Some(@json.Json::Number(number, ..)) =>
      if number.is_finite() && number >= -2147483648.0 && number <= 2147483647.0 {
        Some(number.to_int())
      } else {
        None
      }
    _ => None
  }
}

///|
fn error_json(message : String) -> @json.Json {
  @json.Json::object({ "error": @json.Json::string(message) })
}

///|
fn string_array_json(items : Array[String]) -> @json.Json {
  @json.Json::array(items.map(fn(item) { @json.Json::string(item) }))
}

// ---------------------------------------------------------------------------
// Picker
// ---------------------------------------------------------------------------

///|
/// A command runner for the picker and stop helpers. Same shape as the host entry's
/// `ProgramRunner`, so production passes `run_program_default` and tests inject fakes.
pub type PickerRunner = async (
  String,
  Array[String],
  Map[String, String],
  Int32?,
) -> Result[@launcher.CommandOutput, String]

///|
enum PickerOutcome {
  PickerChosen(String)
  PickerCancelled
  PickerMissing
  PickerFailed
}

///|
/// The custom picker's environment: filtered host env (tokens/provider key stripped)
/// plus `LIMES_HOST_BRIDGE_PURPOSE`. The bridge token is always removed: no host
/// picker needs it.
fn picker_env(purpose : String) -> Map[String, String] {
  let env = @launcher.filtered_env()
  env.remove(host_bridge_token_var)
  env.set(host_bridge_purpose_var, purpose)
  env
}

///|
fn first_output_line(stdout : String) -> String {
  match stdout.find("\n") {
    Some(index) => stdout[:index].trim().to_owned()
    None => stdout.trim().to_owned()
  }
}

///|
fn picker_output_outcome(output : @launcher.CommandOutput) -> PickerOutcome {
  if output.exit_code != 0 {
    return PickerCancelled
  }
  let chosen = first_output_line(output.stdout)
  if chosen.length() == 0 {
    PickerCancelled
  } else {
    PickerChosen(chosen)
  }
}

///|
/// Ask the host-owned picker for one folder. `custom` is `--picker` / the env value
/// (a shell command whose stdout's first line is the directory); without it the
/// bridge tries `zenity --file-selection --directory` then `kdialog
/// --getexistingdirectory`. A non-zero exit or empty output is a cancellation, not
/// an error. No dialog is ever opened without a host command.
async fn pick_folder_with(
  runner : PickerRunner,
  custom : String?,
  purpose : String,
) -> PickerOutcome {
  let env = picker_env(purpose)
  match custom {
    Some(command) => {
      let trimmed = command.trim().to_owned()
      if trimmed.length() == 0 {
        return PickerMissing
      }
      match
        runner("/bin/sh", ["-c", trimmed], env, Some(bridge_picker_timeout_ms)) {
        Ok(output) => picker_output_outcome(output)
        Err(_) => PickerFailed
      }
    }
    None => {
      let zenity = runner(
        "zenity",
        ["--file-selection", "--directory"],
        env,
        Some(bridge_picker_timeout_ms),
      )
      match zenity {
        Ok(output) => return picker_output_outcome(output)
        Err(error) => if error.contains("timed out") { return PickerFailed }
      }
      let kdialog = runner(
        "kdialog",
        ["--getexistingdirectory"],
        env,
        Some(bridge_picker_timeout_ms),
      )
      match kdialog {
        Ok(output) => picker_output_outcome(output)
        Err(error) =>
          if error.contains("timed out") {
            PickerFailed
          } else {
            PickerMissing
          }
      }
    }
  }
}

///|
/// Resolve the picker's answer to a canonical folder root and display name. A
/// symlinked directory path is allowed (the realpath is what grants store); a
/// missing path or a non-directory is refused without echoing the path back.
async fn resolve_picked_folder(
  raw : String,
) -> Result[(String, String), String] {
  let trimmed = raw.trim().to_owned()
  if trimmed.length() == 0 {
    return Err("the picker did not return a folder")
  }
  let kind : @fs.FileKind? = Some(@fs.kind(trimmed)) catch { _ => None }
  match kind {
    Some(@fs.FileKind::Directory) => ()
    _ => return Err("the picker did not return an existing folder")
  }
  let root = @fs.realpath(trimmed) catch {
    _ => return Err("the picker did not return an existing folder")
  }
  let root_kind : @fs.FileKind? = Some(@fs.kind(root)) catch { _ => None }
  match root_kind {
    Some(@fs.FileKind::Directory) => Ok((root, bridge_folder_name(root)))
    _ => Err("the picker did not return an existing folder")
  }
}

// ---------------------------------------------------------------------------
// Snapshot walk
// ---------------------------------------------------------------------------

///|
let bridge_vcs_dirs : Array[String] = [".git", ".hg", ".svn", ".jj"]

///|
let bridge_build_dirs : Array[String] = [
  "node_modules", "target", "_build", ".mooncakes", "__pycache__", ".venv", "venv",
  "dist",
]

///|
let bridge_secret_dirs : Array[String] = [".ssh", ".aws", ".gnupg", ".kube"]

///|
let bridge_skip_vcs_reason : String = "skipped VCS/build directory"

///|
let bridge_skip_build_reason : String = "skipped build directory"

///|
let bridge_skip_secret_reason : String = "secret pattern (never snapshotted)"

///|
fn skipped_dir_reason(name : String) -> String? {
  if bridge_vcs_dirs.contains(name) {
    return Some(bridge_skip_vcs_reason)
  }
  if bridge_build_dirs.contains(name) {
    return Some(bridge_skip_build_reason)
  }
  if bridge_secret_dirs.contains(name.to_lower()) {
    return Some(bridge_skip_secret_reason)
  }
  None
}

///|
fn is_secret_file_name(name : String) -> Bool {
  let lower = name.to_lower()
  if lower.has_prefix(".env") {
    return true
  }
  for prefix in ["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"] {
    if lower.has_prefix(prefix) {
      return true
    }
  }
  for suffix in [".pem", ".key", ".p12", ".pfx"] {
    if lower.has_suffix(suffix) {
      return true
    }
  }
  if lower == "credentials" || lower.has_prefix("credentials.") {
    return true
  }
  for exact in [".netrc", ".npmrc", ".git-credentials", ".pgpass", ".htpasswd"] {
    if lower == exact {
      return true
    }
  }
  if lower.has_prefix("secrets.") {
    return true
  }
  false
}

///|
#derive(Eq, Debug)
struct SnapshotFile {
  path : String
  size : Int32
  sha256 : String
}

///|
#derive(Eq, Debug)
struct SkippedEntry {
  path : String
  kind : String
  reason : String
}

///|
#derive(Eq, Debug)
struct SnapshotSummary {
  files : Int32
  bytes : Int32
  skipped : Array[SkippedEntry]
  truncated : Bool
}

///|
#derive(Eq, Debug)
struct SnapshotWalk {
  files : Array[SnapshotFile]
  bytes : Int32
  skipped : Array[SkippedEntry]
  truncated : Bool
}

///|
enum WalkFailure {
  WalkTooLarge(Int32, Int32)
  WalkRootUnreadable
}

///|
/// Byte-wise UTF-8 path order (MoonBit's `String::compare` is not byte-lexicographic:
/// it orders by length first). The snapshot manifest and skipped list must be sorted
/// POSIX relative paths, the same order the Node bridge's `<` on UTF-8 strings gives.
fn utf8_byte_compare(left : String, right : String) -> Int32 {
  @utf8.encode(left).lexical_compare(@utf8.encode(right))
}

///|
fn sorted_skipped(entries : Array[SkippedEntry]) -> (Array[SkippedEntry], Bool) {
  let sorted = entries.copy()
  sorted.sort_by(fn(left, right) { utf8_byte_compare(left.path, right.path) })
  if sorted.length() <= bridge_max_skipped {
    return (sorted, false)
  }
  let out : Array[SkippedEntry] = []
  let mut index = 0
  while index < bridge_max_skipped {
    let entry = sorted[index]
    out.push(
      if index == bridge_max_skipped - 1 {
        { path: entry.path, kind: entry.kind, reason: "truncated", }
      } else {
        entry
      },
    )
    index = index + 1
  }
  (out, true)
}

///|
/// Deterministically walk `root` (an already-resolved realpath): VCS/build and
/// secret entries are skipped and listed, symlinks are never followed, non-regular
/// files are skipped, unreadable entries are skipped, and every regular file gets
/// its size and SHA-256. Exceeding a limit fails the whole walk with the attempted
/// totals; no partial snapshot is ever returned.
async fn walk_snapshot(
  root : String,
  limits : BridgeLimits,
) -> Result[SnapshotWalk, WalkFailure] {
  let files : Array[SnapshotFile] = []
  let skipped : Array[SkippedEntry] = []
  let stack : Array[(String, String)] = [(root, "")]
  let mut total_bytes = 0
  while stack.length() > 0 {
    let (abs_dir, rel_dir) = stack.pop().unwrap()
    let names = @fs.readdir(abs_dir, sort=true) catch {
      _ => {
        if rel_dir.length() == 0 {
          return Err(WalkRootUnreadable)
        }
        skipped.push({ path: rel_dir, kind: "dir", reason: "unreadable", })
        continue
      }
    }
    for name in names {
      let rel = if rel_dir.length() == 0 { name } else { rel_dir + "/" + name }
      let abs = join_abs(abs_dir, name)
      let kind : @fs.FileKind? = Some(@fs.kind(abs, follow_symlink=false)) catch {
        _ => None
      }
      match kind {
        None => skipped.push({ path: rel, kind: "file", reason: "unreadable", })
        Some(@fs.FileKind::SymLink) =>
          skipped.push({ path: rel, kind: "file", reason: "symlink", })
        Some(@fs.FileKind::Directory) =>
          match skipped_dir_reason(name) {
            Some(reason) => skipped.push({ path: rel, kind: "dir", reason, })
            None => stack.push((abs, rel))
          }
        Some(@fs.FileKind::Regular) =>
          if is_secret_file_name(name) {
            skipped.push({
              path: rel,
              kind: "file",
              reason: bridge_skip_secret_reason,
            })
          } else {
            let size64 = @fs.file_size(abs) catch {
              _ => {
                skipped.push({ path: rel, kind: "file", reason: "unreadable", })
                continue
              }
            }
            let size = if size64 > 2147483647L {
              2147483647
            } else {
              size64.to_int()
            }
            if size > limits.max_file_bytes ||
              files.length() + 1 > limits.max_files ||
              total_bytes + size > limits.max_bytes {
              return Err(WalkTooLarge(files.length() + 1, total_bytes + size))
            }
            let bytes = @fs.read_binary(abs) catch {
              _ => {
                skipped.push({ path: rel, kind: "file", reason: "unreadable", })
                continue
              }
            }
            let actual = bytes.length()
            if actual > limits.max_file_bytes ||
              files.length() + 1 > limits.max_files ||
              total_bytes + actual > limits.max_bytes {
              return Err(WalkTooLarge(files.length() + 1, total_bytes + actual))
            }
            files.push({ path: rel, size: actual, sha256: sha256_hex(bytes), })
            total_bytes = total_bytes + actual
          }
        Some(_) =>
          skipped.push({
            path: rel,
            kind: "file",
            reason: "not a regular file",
          })
      }
    }
  }
  files.sort_by(fn(left, right) { utf8_byte_compare(left.path, right.path) })
  let (capped_skipped, truncated) = sorted_skipped(skipped)
  Ok({ files, bytes: total_bytes, skipped: capped_skipped, truncated, })
}

// ---------------------------------------------------------------------------
// Grants and their in-memory table
// ---------------------------------------------------------------------------

///|
#derive(Eq, Debug)
struct SnapshotGrantData {
  id : String
  name : String
  root : String
  files : Array[SnapshotFile]
  summary : SnapshotSummary
}

///|
#derive(Eq, Debug)
struct SaveGrantData {
  id : String
  name : String
  root : String
}

///|
enum BridgeGrant {
  Snapshot(SnapshotGrantData)
  Save(SaveGrantData)
}

///|
struct BridgeApp {
  token : String
  origins : Array[String]
  port : Int32
  limits : BridgeLimits
  picker : String?
  picker_runner : PickerRunner
  mut picker_busy : Bool
  grants : Array[(String, BridgeGrant)]
}

///|
fn find_grant(app : BridgeApp, id : String) -> BridgeGrant? {
  for pair in app.grants {
    if pair.0 == id {
      return Some(pair.1)
    }
  }
  None
}

///|
fn add_grant(app : BridgeApp, id : String, grant : BridgeGrant) -> Unit {
  while app.grants.length() >= bridge_max_grants {
    ignore(app.grants.remove(0))
  }
  app.grants.push((id, grant))
}

///|
fn new_grant_id(app : BridgeApp) -> Result[String, String] {
  let mut attempt = 0
  while attempt < 8 {
    let id = match random_hex(16) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    if find_grant(app, id) is None {
      return Ok(id)
    }
    attempt = attempt + 1
  }
  Err("could not allocate a grant id")
}

///|
fn find_snapshot_file(
  files : Array[SnapshotFile],
  rel : String,
) -> SnapshotFile? {
  for file in files {
    if file.path == rel {
      return Some(file)
    }
  }
  None
}

///|
/// The newest snapshot baseline for `rel` whose root is the save destination. Grants
/// are appended chronologically, so a reverse scan finds the most recent one.
fn latest_baseline(
  app : BridgeApp,
  dest_root : String,
  rel : String,
) -> SnapshotFile? {
  let mut index = app.grants.length() - 1
  while index >= 0 {
    match app.grants[index].1 {
      BridgeGrant::Snapshot(snapshot) =>
        if snapshot.root == dest_root {
          match find_snapshot_file(snapshot.files, rel) {
            Some(file) => return Some(file)
            None => ()
          }
        }
      BridgeGrant::Save(_) => ()
    }
    index = index - 1
  }
  None
}

///|
fn skipped_json(entry : SkippedEntry) -> @json.Json {
  @json.Json::object({
    "path": @json.Json::string(entry.path),
    "kind": @json.Json::string(entry.kind),
    "reason": @json.Json::string(entry.reason),
  })
}

///|
fn summary_json(summary : SnapshotSummary) -> @json.Json {
  @json.Json::object({
    "files": @json.Json::number(summary.files.to_double()),
    "bytes": @json.Json::number(summary.bytes.to_double()),
    "skipped": @json.Json::array(summary.skipped.map(skipped_json)),
    "truncated": @json.Json::boolean(summary.truncated),
  })
}

///|
fn snapshot_file_json(file : SnapshotFile) -> @json.Json {
  @json.Json::object({
    "path": @json.Json::string(file.path),
    "size": @json.Json::number(file.size.to_double()),
    "sha256": @json.Json::string(file.sha256),
  })
}

///|
fn snapshot_grant_json(snapshot : SnapshotGrantData) -> @json.Json {
  @json.Json::object({
    "grant_id": @json.Json::string(snapshot.id),
    "name": @json.Json::string(snapshot.name),
    "purpose": @json.Json::string("snapshot"),
    "summary": summary_json(snapshot.summary),
  })
}

///|
fn snapshot_meta_json(snapshot : SnapshotGrantData) -> @json.Json {
  @json.Json::object({
    "grant_id": @json.Json::string(snapshot.id),
    "name": @json.Json::string(snapshot.name),
    "purpose": @json.Json::string("snapshot"),
    "summary": summary_json(snapshot.summary),
    "files": @json.Json::array(snapshot.files.map(snapshot_file_json)),
  })
}

///|
fn save_grant_json(save : SaveGrantData) -> @json.Json {
  @json.Json::object({
    "grant_id": @json.Json::string(save.id),
    "name": @json.Json::string(save.name),
    "purpose": @json.Json::string("save"),
    "summary": @json.Json::empty_object(),
  })
}

// ---------------------------------------------------------------------------
// Destination path probes, baseline comparison, verified reads and atomic writes
// ---------------------------------------------------------------------------

///|
async fn lstat_kind(path : String) -> @fs.FileKind? {
  let kind = @fs.kind(path, follow_symlink=false) catch { _ => return None }
  Some(kind)
}

///|
enum TargetState {
  TargetMissing
  TargetRegular(String)
  TargetDirectory
  TargetOther
}

///|
enum ProbeError {
  ProbeSymlink
  ProbeParentNotDir
  ProbeRootGone
}

///|
/// Probe `rel` under the destination `root`: every existing parent component must
/// be a directory (never a symlink), the target itself must be missing or a regular
/// file. A symlink anywhere on the path is `ProbeSymlink`; a non-directory parent is
/// `ProbeParentNotDir`.
async fn probe_target(
  root : String,
  rel : String,
) -> Result[TargetState, ProbeError] {
  match lstat_kind(root) {
    Some(@fs.FileKind::Directory) => ()
    _ => return Err(ProbeRootGone)
  }
  let segments = split_relative(rel)
  if segments.length() == 0 {
    return Err(ProbeParentNotDir)
  }
  let mut current = root
  let mut index = 0
  while index + 1 < segments.length() {
    current = join_abs(current, segments[index])
    match lstat_kind(current) {
      Some(@fs.FileKind::Directory) => ()
      Some(@fs.FileKind::SymLink) => return Err(ProbeSymlink)
      Some(_) => return Err(ProbeParentNotDir)
      None => return Ok(TargetMissing)
    }
    index = index + 1
  }
  let target = join_abs(current, segments[segments.length() - 1])
  match lstat_kind(target) {
    Some(@fs.FileKind::Regular) => Ok(TargetRegular(target))
    Some(@fs.FileKind::Directory) => Ok(TargetDirectory)
    Some(@fs.FileKind::SymLink) => Err(ProbeSymlink)
    Some(_) => Ok(TargetOther)
    None => Ok(TargetMissing)
  }
}

///|
async fn ensure_parent_dirs(
  root : String,
  rel : String,
) -> Result[Unit, ProbeError] {
  match lstat_kind(root) {
    Some(@fs.FileKind::Directory) => ()
    _ => return Err(ProbeRootGone)
  }
  let segments = split_relative(rel)
  let mut current = root
  let mut index = 0
  while index + 1 < segments.length() {
    current = join_abs(current, segments[index])
    match lstat_kind(current) {
      Some(@fs.FileKind::Directory) => ()
      Some(@fs.FileKind::SymLink) => return Err(ProbeSymlink)
      Some(_) => return Err(ProbeParentNotDir)
      None => {
        @fs.mkdir(
          current,
          permission=0o755,
          recursive=false,
          allow_existing=true,
        ) catch {
          _ => return Err(ProbeParentNotDir)
        }
        match lstat_kind(current) {
          Some(@fs.FileKind::Directory) => ()
          Some(@fs.FileKind::SymLink) => return Err(ProbeSymlink)
          _ => return Err(ProbeParentNotDir)
        }
      }
    }
    index = index + 1
  }
  Ok(())
}

///|
/// Whether the current destination file differs from a snapshot baseline. A file
/// that is missing or unreadable cannot be verified and counts as changed, so the
/// person must confirm the overwrite explicitly.
async fn current_differs_from_baseline(
  abs : String,
  baseline : SnapshotFile,
) -> Bool {
  let size = @fs.file_size(abs) catch { _ => return true }
  if size != baseline.size.to_int64() {
    return true
  }
  let bytes = @fs.read_binary(abs) catch { _ => return true }
  if bytes.length() != baseline.size {
    return true
  }
  sha256_hex(bytes) != baseline.sha256
}

///|
async fn changed_since_snapshot(
  app : BridgeApp,
  dest_root : String,
  rel : String,
  target_abs : String,
) -> Bool {
  match latest_baseline(app, dest_root, rel) {
    None => false
    Some(baseline) => current_differs_from_baseline(target_abs, baseline)
  }
}

///|
enum SnapshotReadError {
  ReadChanged
  ReadTooLarge
}

///|
/// Re-verify one manifest file before handing its bytes to the browser: the root
/// must still be a directory, every path component must be a real directory/file
/// (no symlink followed), and the current size and SHA-256 must equal the manifest.
async fn read_snapshot_file(
  snapshot : SnapshotGrantData,
  rel : String,
  limits : BridgeLimits,
) -> Result[Bytes, SnapshotReadError] {
  let entry = match find_snapshot_file(snapshot.files, rel) {
    Some(file) => file
    None => return Err(ReadChanged)
  }
  match lstat_kind(snapshot.root) {
    Some(@fs.FileKind::Directory) => ()
    _ => return Err(ReadChanged)
  }
  let segments = split_relative(rel)
  let last = segments.length() - 1
  if last < 0 {
    return Err(ReadChanged)
  }
  let mut current = snapshot.root
  let mut index = 0
  while index <= last {
    current = join_abs(current, segments[index])
    match lstat_kind(current) {
      Some(@fs.FileKind::Directory) if index < last => ()
      Some(@fs.FileKind::Regular) if index == last => ()
      _ => return Err(ReadChanged)
    }
    index = index + 1
  }
  let bytes = @fs.read_binary(current) catch { _ => return Err(ReadChanged) }
  if bytes.length() != entry.size || sha256_hex(bytes) != entry.sha256 {
    return Err(ReadChanged)
  }
  if bytes.length() > limits.max_file_bytes {
    return Err(ReadTooLarge)
  }
  Ok(bytes)
}

///|
fn sanitize_header_filename(name : String) -> String {
  let out = StringBuilder()
  for char in name {
    let code = char.to_int()
    if char == '"' || char == '\\' || code < 0x20 || code == 0x7f {
      out.write_char('_')
    } else {
      out.write_char(char)
    }
  }
  let cleaned = out.to_string()
  if cleaned.length() == 0 {
    "file"
  } else {
    cleaned
  }
}

// ---------------------------------------------------------------------------
// HTTP helpers
// ---------------------------------------------------------------------------

///|
fn reason_phrase(code : Int32) -> String {
  match code {
    200 => "OK"
    204 => "No Content"
    400 => "Bad Request"
    401 => "Unauthorized"
    403 => "Forbidden"
    404 => "Not Found"
    405 => "Method Not Allowed"
    409 => "Conflict"
    413 => "Payload Too Large"
    415 => "Unsupported Media Type"
    500 => "Internal Server Error"
    503 => "Service Unavailable"
    _ => "OK"
  }
}

///|
fn bare_path(path : String) -> String {
  match path.find("?") {
    Some(index) => path[:index].to_owned()
    None => path
  }
}

///|
fn hex_digit_value(char : Char) -> Int32? {
  let code = char.to_int()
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
/// Percent-decode a query value; `+` is a space (the form/query convention).
fn decode_query_value(raw : String) -> Result[String, String] {
  let chars = raw.to_array()
  let out : Array[Byte] = []
  let mut index = 0
  while index < chars.length() {
    let char = chars[index]
    if char == '+' {
      out.push(b' ')
      index = index + 1
    } else if char == '%' {
      if index + 2 >= chars.length() {
        return Err("invalid percent-encoding in query")
      }
      match
        (hex_digit_value(chars[index + 1]), hex_digit_value(chars[index + 2])) {
        (Some(hi), Some(lo)) => {
          out.push((hi * 16 + lo).to_byte())
          index = index + 3
        }
        _ => return Err("invalid percent-encoding in query")
      }
    } else {
      match @utf8.encode(char.to_string()) {
        bytes =>
          for byte in bytes {
            out.push(byte)
          }
      }
      index = index + 1
    }
  }
  try @utf8.decode(Bytes::from_array(out)) catch {
    _ => Err("invalid UTF-8 in query")
  } noraise {
    value => Ok(value)
  }
}

///|
fn query_param(raw_path : String, name : String) -> Result[String?, String] {
  match raw_path.find("?") {
    None => Ok(None)
    Some(index) => {
      let query = raw_path[index + 1:].to_owned()
      for part in query.split("&") {
        let item = part.to_owned()
        if item.length() == 0 {
          continue
        }
        let (raw_key, raw_value) = match item.split_once("=") {
          Some((key, value)) => (key.to_owned(), value.to_owned())
          None => (item, "")
        }
        match decode_query_value(raw_key) {
          Ok(key) =>
            if key == name {
              match decode_query_value(raw_value) {
                Ok(value) => return Ok(Some(value))
                Err(error) => return Err(error)
              }
            }
          Err(error) => return Err(error)
        }
      }
      Ok(None)
    }
  }
}

///|
fn origin_in_allowlist(origins : Array[String], origin : String) -> Bool {
  origins.contains(origin)
}

///|
/// DNS-rebinding defense: the Host header must name a loopback host, optionally
/// with the bridge's actual port; any other host (or a missing Host) is refused.
fn host_header_allowed(host : String?, port : Int32) -> Bool {
  match host {
    None => false
    Some(raw) => {
      let text = raw.trim().to_lower()
      if text.length() == 0 {
        return false
      }
      let (host_part, port_part) = if text.has_prefix("[") {
        match text.find("]") {
          Some(close) => {
            let host = text[:close + 1].to_owned()
            let rest = text[close + 1:].to_owned()
            if rest.length() == 0 {
              (host, None)
            } else if rest.has_prefix(":") {
              (host, Some(rest[1:].to_owned()))
            } else {
              return false
            }
          }
          None => return false
        }
      } else {
        match text.rev_split_once(":") {
          Some((host, port_text)) =>
            (host.to_owned(), Some(port_text.to_owned()))
          None => (text.to_owned(), None)
        }
      }
      let host_ok = host_part == "127.0.0.1" ||
        host_part == "localhost" ||
        host_part == "[::1]"
      if !host_ok {
        return false
      }
      match port_part {
        None => true
        Some(port_text) => {
          if port_text.length() == 0 {
            return false
          }
          for char in port_text {
            if char < '0' || char > '9' {
              return false
            }
          }
          port_text == port.to_string()
        }
      }
    }
  }
}

///|
fn request_authorized(token : String, authorization : String?) -> Bool {
  match authorization {
    None => false
    Some(raw) => {
      let text = raw.trim()
      match text.find(" ") {
        Some(index) => {
          let scheme = text[:index].to_lower()
          let value = text[index + 1:].trim().to_owned()
          scheme == "bearer" && value == token
        }
        None => false
      }
    }
  }
}

///|
fn host_bridge_headers(
  cors : String?,
  extra : Array[(String, String)],
) -> Map[@http.CaseInsensitiveString, String] {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers["Cache-Control"] = "no-store"
  headers["X-Content-Type-Options"] = "nosniff"
  match cors {
    Some(origin) => {
      headers["Access-Control-Allow-Origin"] = origin
      headers["Vary"] = "Origin"
    }
    None => ()
  }
  for pair in extra {
    headers[pair.0] = pair.1
  }
  headers
}

///|
async fn respond_json_text(
  conn : @http.ServerConnection,
  code : Int32,
  body : String,
  cors : String?,
  extra : Array[(String, String)],
  close_after : Bool,
) -> Unit {
  let bytes = @utf8.encode(body)
  let headers = host_bridge_headers(
    cors,
    [
      ("Content-Type", "application/json"),
      ("Content-Length", bytes.length().to_string()),
    ] +
    extra,
  )
  conn.send_response(code, reason_phrase(code), extra_headers=headers)
  conn.write(bytes)
  conn.end_response()
  if close_after {
    conn.close()
  }
}

///|
async fn respond_json_value(
  conn : @http.ServerConnection,
  code : Int32,
  value : @json.Json,
  cors : String?,
  extra : Array[(String, String)],
  close_after : Bool,
) -> Unit {
  respond_json_text(conn, code, value.stringify(), cors, extra, close_after)
}

///|
async fn respond_error(
  conn : @http.ServerConnection,
  code : Int32,
  message : String,
  cors : String?,
  extra : Array[(String, String)],
  close_after : Bool,
) -> Unit {
  respond_json_value(conn, code, error_json(message), cors, extra, close_after)
}

///|
async fn respond_preflight(
  conn : @http.ServerConnection,
  origin : String,
) -> Unit {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers["Access-Control-Allow-Origin"] = origin
  headers["Vary"] = "Origin"
  headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
  headers["Access-Control-Allow-Headers"] = "authorization, content-type"
  headers["Access-Control-Max-Age"] = "600"
  headers["Cache-Control"] = "no-store"
  headers["X-Content-Type-Options"] = "nosniff"
  conn.send_response(204, "No Content", extra_headers=headers)
  conn.end_response()
}

///|
async fn respond_method_not_allowed(
  conn : @http.ServerConnection,
  allow : String,
  cors : String?,
) -> Unit {
  conn.skip_request_body()
  respond_error(
    conn,
    405,
    "method not allowed",
    cors,
    [("Allow", allow)],
    false,
  )
}

///|
enum BodyReadError {
  BodyTooLarge
  BodyUnreadable
}

///|
/// Read the whole request body bounded by `limit`. A declared Content-Length above
/// the limit is refused before reading (the connection is closed by the caller);
/// a chunked/undeclared body is read and then checked.
async fn read_body_limited(
  conn : @http.ServerConnection,
  limit : Int32,
) -> Result[Bytes, BodyReadError] {
  try {
    let bytes = conn.read_all()
    if bytes.length() > limit {
      Err(BodyTooLarge)
    } else {
      Ok(bytes)
    }
  } catch {
    _ => Err(BodyUnreadable)
  }
}

///|
fn content_length_too_large(req : @http.RequestHeader, limit : Int32) -> Bool {
  match req.headers.get("content-length") {
    None => false
    Some(raw) => {
      let text = raw.trim()
      if text.length() == 0 {
        return false
      }
      let value = @string.parse_uint64(text) catch { _ => return false }
      value > limit.to_uint64()
    }
  }
}

///|
fn raw_upload_content_type_ok(req : @http.RequestHeader) -> Bool {
  match req.headers.get("content-type") {
    None => true
    Some(raw) => {
      let media = match raw.find(";") {
        Some(index) => raw[:index].to_owned()
        None => raw
      }
      media.trim().to_lower() == "application/octet-stream"
    }
  }
}

///|
fn parse_json_object(body : Bytes) -> Result[Map[String, @json.Json], String] {
  let text = @utf8.decode(body) catch {
    _ => return Err("request body is not UTF-8")
  }
  let parsed = @json.parse(text) catch {
    _ => return Err("request body is not valid JSON")
  }
  match parsed {
    @json.Json::Object(map) => Ok(map)
    _ => Err("request body must be a JSON object")
  }
}

///|
fn parse_path_list(
  map : Map[String, @json.Json],
) -> Result[Array[String], String] {
  let items = match map.get("paths") {
    Some(@json.Json::Array(items)) => items
    _ => return Err("paths must be an array of relative paths")
  }
  if items.length() == 0 {
    return Err("paths must not be empty")
  }
  if items.length() > bridge_max_plan_paths {
    return Err(
      "too many paths: at most \{bridge_max_plan_paths} paths per plan or write",
    )
  }
  let paths : Array[String] = []
  for item in items {
    match item {
      @json.Json::String(path) => {
        let validated = match validate_relative_path(path) {
          Ok(value) => value
          Err(error) => return Err(error)
        }
        if paths.contains(validated) {
          return Err("duplicate path: \{validated}")
        }
        paths.push(validated)
      }
      _ => return Err("paths must be an array of strings")
    }
  }
  Ok(paths)
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

///|
async fn handle_create_grant(
  app : BridgeApp,
  conn : @http.ServerConnection,
  body : Bytes,
  cors : String?,
) -> Unit {
  let map = match parse_json_object(body) {
    Ok(map) => map
    Err(error) => {
      respond_error(conn, 400, error, cors, [], false)
      return
    }
  }
  // The folder is chosen by the host picker, never named by the browser.
  if map.contains("path") || map.contains("root") || map.contains("folder") {
    respond_error(
      conn,
      400,
      "the bridge chooses folders only through the host picker",
      cors,
      [],
      false,
    )
    return
  }
  let purpose = match json_string_field(map, "purpose") {
    Some("snapshot") => "snapshot"
    Some("save") => "save"
    _ => {
      respond_error(
        conn,
        400,
        "purpose must be \"snapshot\" or \"save\"",
        cors,
        [],
        false,
      )
      return
    }
  }
  if app.picker_busy {
    respond_error(conn, 409, "a folder picker is already open", cors, [], false)
    return
  }
  app.picker_busy = true
  let outcome = pick_folder_with(app.picker_runner, app.picker, purpose)
  app.picker_busy = false
  match outcome {
    PickerCancelled =>
      respond_json_value(
        conn,
        200,
        @json.Json::object({ "cancelled": @json.Json::boolean(true) }),
        cors,
        [],
        false,
      )
    PickerMissing =>
      respond_error(
        conn,
        503,
        "no native folder picker available on this host (install zenity or kdialog, or set LIMES_HOST_BRIDGE_PICKER)",
        cors,
        [],
        false,
      )
    PickerFailed =>
      respond_error(
        conn,
        503,
        "the folder picker failed to run; install zenity or kdialog, or set a working LIMES_HOST_BRIDGE_PICKER",
        cors,
        [],
        false,
      )
    PickerChosen(raw) => {
      let (root, name) = match resolve_picked_folder(raw) {
        Ok(value) => value
        Err(_) => {
          respond_error(
            conn,
            400,
            "the picker did not return an existing folder",
            cors,
            [],
            false,
          )
          return
        }
      }
      if purpose == "snapshot" {
        let walk = match walk_snapshot(root, app.limits) {
          Ok(walk) => walk
          Err(WalkTooLarge(files, bytes)) => {
            respond_error(
              conn,
              413,
              "folder snapshot is too large: \{files} files / \{bytes} bytes (bridge limit \{app.limits.max_files} files, \{app.limits.max_bytes} bytes; per file \{app.limits.max_file_bytes})",
              cors,
              [],
              false,
            )
            return
          }
          Err(WalkRootUnreadable) => {
            respond_error(
              conn,
              500,
              "could not read the selected folder",
              cors,
              [],
              false,
            )
            return
          }
        }
        let id = match new_grant_id(app) {
          Ok(value) => value
          Err(_) => {
            respond_error(
              conn,
              500,
              "could not allocate a grant id",
              cors,
              [],
              false,
            )
            return
          }
        }
        let summary : SnapshotSummary = {
          files: walk.files.length(),
          bytes: walk.bytes,
          skipped: walk.skipped,
          truncated: walk.truncated,
        }
        let snapshot : SnapshotGrantData = {
          id,
          name,
          root,
          files: walk.files,
          summary,
        }
        add_grant(app, id, BridgeGrant::Snapshot(snapshot))
        respond_json_value(
          conn,
          200,
          snapshot_grant_json(snapshot),
          cors,
          [],
          false,
        )
      } else {
        let id = match new_grant_id(app) {
          Ok(value) => value
          Err(_) => {
            respond_error(
              conn,
              500,
              "could not allocate a grant id",
              cors,
              [],
              false,
            )
            return
          }
        }
        let save : SaveGrantData = { id, name, root, }
        add_grant(app, id, BridgeGrant::Save(save))
        respond_json_value(conn, 200, save_grant_json(save), cors, [], false)
      }
    }
  }
}

///|
async fn handle_get_grant(
  app : BridgeApp,
  id : String,
  conn : @http.ServerConnection,
  cors : String?,
) -> Unit {
  match find_grant(app, id) {
    None => respond_error(conn, 404, "unknown grant", cors, [], false)
    Some(BridgeGrant::Snapshot(snapshot)) =>
      respond_json_value(
        conn,
        200,
        snapshot_meta_json(snapshot),
        cors,
        [],
        false,
      )
    Some(BridgeGrant::Save(save)) =>
      respond_json_value(conn, 200, save_grant_json(save), cors, [], false)
  }
}

///|
async fn handle_read_file(
  app : BridgeApp,
  id : String,
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
  cors : String?,
) -> Unit {
  let snapshot = match find_grant(app, id) {
    None => {
      respond_error(conn, 404, "unknown grant", cors, [], false)
      return
    }
    Some(BridgeGrant::Save(_)) => {
      respond_error(
        conn,
        409,
        "this grant is a save grant; file reads need a snapshot grant",
        cors,
        [],
        false,
      )
      return
    }
    Some(BridgeGrant::Snapshot(snapshot)) => snapshot
  }
  let raw = match query_param(req.path, "path") {
    Err(error) => {
      respond_error(conn, 400, error, cors, [], false)
      return
    }
    Ok(None) => {
      respond_error(conn, 400, "missing path query parameter", cors, [], false)
      return
    }
    Ok(Some(value)) => value
  }
  let rel = match validate_relative_path(raw) {
    Ok(value) => value
    Err(error) => {
      respond_error(conn, 400, error, cors, [], false)
      return
    }
  }
  if find_snapshot_file(snapshot.files, rel) is None {
    respond_error(
      conn,
      404,
      "file not found in this snapshot: \{rel}",
      cors,
      [],
      false,
    )
    return
  }
  let bytes = match read_snapshot_file(snapshot, rel, app.limits) {
    Ok(bytes) => bytes
    Err(ReadChanged) => {
      respond_error(
        conn,
        409,
        "file changed since snapshot: \{rel}; re-pick the folder",
        cors,
        [],
        false,
      )
      return
    }
    Err(ReadTooLarge) => {
      respond_error(conn, 413, "file is too large: \{rel}", cors, [], false)
      return
    }
  }
  let filename = sanitize_header_filename(base_name_of(rel))
  let headers = host_bridge_headers(cors, [
    ("Content-Type", "application/octet-stream"),
    ("Content-Length", bytes.length().to_string()),
    ("Content-Disposition", "attachment; filename=\"" + filename + "\""),
  ])
  conn.send_response(200, "OK", extra_headers=headers)
  conn.write(bytes)
  conn.end_response()
}

///|
async fn probe_error_response(
  conn : @http.ServerConnection,
  error : ProbeError,
  rel : String,
  cors : String?,
  root_gone_message : String,
) -> Unit {
  match error {
    ProbeSymlink =>
      respond_error(
        conn,
        400,
        "refusing to write through a symlink: \{rel}",
        cors,
        [],
        false,
      )
    ProbeParentNotDir =>
      respond_error(
        conn,
        400,
        "a parent of this path is not a directory: \{rel}",
        cors,
        [],
        false,
      )
    ProbeRootGone =>
      respond_error(conn, 409, root_gone_message, cors, [], false)
  }
}

///|
async fn handle_plan(
  app : BridgeApp,
  id : String,
  body : Bytes,
  conn : @http.ServerConnection,
  cors : String?,
) -> Unit {
  let save = match find_grant(app, id) {
    None => {
      respond_error(conn, 404, "unknown grant", cors, [], false)
      return
    }
    Some(BridgeGrant::Snapshot(_)) => {
      respond_error(
        conn,
        409,
        "this grant is a snapshot grant; the export plan needs a save grant",
        cors,
        [],
        false,
      )
      return
    }
    Some(BridgeGrant::Save(save)) => save
  }
  let map = match parse_json_object(body) {
    Ok(map) => map
    Err(error) => {
      respond_error(conn, 400, error, cors, [], false)
      return
    }
  }
  let paths = match parse_path_list(map) {
    Ok(paths) => paths
    Err(error) => {
      respond_error(conn, 400, error, cors, [], false)
      return
    }
  }
  let destination_gone = "the destination folder is no longer available; re-pick the folder"
  let files_json : Array[@json.Json] = []
  let overwrites : Array[String] = []
  let changed : Array[String] = []
  for rel in paths {
    let target = match probe_target(save.root, rel) {
      Ok(value) => value
      Err(error) => {
        probe_error_response(conn, error, rel, cors, destination_gone)
        return
      }
    }
    let exists = match target {
      TargetRegular(target_abs) => {
        let differs = changed_since_snapshot(app, save.root, rel, target_abs)
        if differs {
          changed.push(rel)
        }
        overwrites.push(rel)
        true
      }
      TargetMissing => false
      TargetDirectory => {
        respond_error(
          conn,
          409,
          "destination path is an existing directory: \{rel}",
          cors,
          [],
          false,
        )
        return
      }
      TargetOther => {
        respond_error(
          conn,
          409,
          "destination path is not a regular file: \{rel}",
          cors,
          [],
          false,
        )
        return
      }
    }
    let differs = changed.contains(rel)
    files_json.push(
      @json.Json::object({
        "path": @json.Json::string(rel),
        "exists": @json.Json::boolean(exists),
        "changed_since_snapshot": @json.Json::boolean(differs),
      }),
    )
  }
  let requires = overwrites.length() > 0 || changed.length() > 0
  respond_json_value(
    conn,
    200,
    @json.Json::object({
      "files": @json.Json::array(files_json),
      "overwrites": string_array_json(overwrites),
      "changed_since_snapshot": string_array_json(changed),
      "requires_confirmation": @json.Json::boolean(requires),
    }),
    cors,
    [],
    false,
  )
}

///|
async fn write_committed_answer(
  conn : @http.ServerConnection,
  rel : String,
  bytes : Int32,
  overwritten : Bool,
  cors : String?,
) -> Unit {
  respond_json_value(
    conn,
    200,
    @json.Json::object({
      "path": @json.Json::string(rel),
      "bytes": @json.Json::number(bytes.to_double()),
      "overwritten": @json.Json::boolean(overwritten),
    }),
    cors,
    [],
    false,
  )
}

///|
async fn handle_write_file(
  app : BridgeApp,
  id : String,
  req : @http.RequestHeader,
  body : Bytes,
  conn : @http.ServerConnection,
  cors : String?,
) -> Unit {
  let save = match find_grant(app, id) {
    None => {
      respond_error(conn, 404, "unknown grant", cors, [], false)
      return
    }
    Some(BridgeGrant::Snapshot(_)) => {
      respond_error(
        conn,
        409,
        "this grant is a snapshot grant; writes need a save grant",
        cors,
        [],
        false,
      )
      return
    }
    Some(BridgeGrant::Save(save)) => save
  }
  let raw = match query_param(req.path, "path") {
    Err(error) => {
      respond_error(conn, 400, error, cors, [], false)
      return
    }
    Ok(None) => {
      respond_error(conn, 400, "missing path query parameter", cors, [], false)
      return
    }
    Ok(Some(value)) => value
  }
  let rel = match validate_relative_path(raw) {
    Ok(value) => value
    Err(error) => {
      respond_error(conn, 400, error, cors, [], false)
      return
    }
  }
  let confirm = match query_param(req.path, "confirm") {
    Err(error) => {
      respond_error(conn, 400, error, cors, [], false)
      return
    }
    Ok(None) => false
    Ok(Some("0")) => false
    Ok(Some("1")) => true
    Ok(Some(_)) => {
      respond_error(conn, 400, "confirm must be 0 or 1", cors, [], false)
      return
    }
  }
  let destination_gone = "the destination folder is no longer available; re-pick the folder"
  // First probe: report a conflict before creating any directory or reading more.
  let exists = match probe_target(save.root, rel) {
    Ok(TargetRegular(target_abs)) => {
      let differs = changed_since_snapshot(app, save.root, rel, target_abs)
      if !confirm {
        let conflicts : Array[String] = [rel]
        let changed_list : Array[String] = if differs { [rel] } else { [] }
        respond_json_value(
          conn,
          409,
          @json.Json::object({
            "error": @json.Json::string(
              "file exists: \{rel}; set confirm=1 to overwrite",
            ),
            "conflicts": string_array_json(conflicts),
            "changed_since_snapshot": string_array_json(changed_list),
          }),
          cors,
          [],
          false,
        )
        return
      }
      true
    }
    Ok(TargetMissing) => false
    Ok(TargetDirectory) => {
      respond_error(
        conn,
        409,
        "destination path is an existing directory: \{rel}",
        cors,
        [],
        false,
      )
      return
    }
    Ok(TargetOther) => {
      respond_error(
        conn,
        409,
        "destination path is not a regular file: \{rel}",
        cors,
        [],
        false,
      )
      return
    }
    Err(error) => {
      probe_error_response(conn, error, rel, cors, destination_gone)
      return
    }
  }
  // Create missing parent directories only after the conflict check; the final
  // target is probed again so a symlink/file that appeared meanwhile is refused.
  match ensure_parent_dirs(save.root, rel) {
    Ok(_) => ()
    Err(error) => {
      probe_error_response(conn, error, rel, cors, destination_gone)
      return
    }
  }
  let target_abs = match probe_target(save.root, rel) {
    Ok(TargetRegular(abs)) => {
      if !confirm {
        let differs = changed_since_snapshot(app, save.root, rel, abs)
        let changed_list : Array[String] = if differs { [rel] } else { [] }
        respond_json_value(
          conn,
          409,
          @json.Json::object({
            "error": @json.Json::string(
              "file exists: \{rel}; set confirm=1 to overwrite",
            ),
            "conflicts": string_array_json([rel]),
            "changed_since_snapshot": string_array_json(changed_list),
          }),
          cors,
          [],
          false,
        )
        return
      }
      abs
    }
    Ok(TargetMissing) => {
      let parent = parent_of_rel(save.root, rel)
      join_abs(parent, base_name_of(rel))
    }
    Ok(TargetDirectory) => {
      respond_error(
        conn,
        409,
        "destination path is an existing directory: \{rel}",
        cors,
        [],
        false,
      )
      return
    }
    Ok(TargetOther) => {
      respond_error(
        conn,
        409,
        "destination path is not a regular file: \{rel}",
        cors,
        [],
        false,
      )
      return
    }
    Err(error) => {
      probe_error_response(conn, error, rel, cors, destination_gone)
      return
    }
  }
  let suffix = match random_hex(8) {
    Ok(value) => value
    Err(_) => {
      respond_error(
        conn,
        500,
        "could not allocate a temporary file name",
        cors,
        [],
        false,
      )
      return
    }
  }
  let parent = parent_of_rel(save.root, rel)
  let temp = join_abs(parent, ".limes-bridge-tmp-" + suffix)
  let wrote = try {
    @fs.write_binary(
      temp,
      body,
      create_mode=@fs.CreateMode::CreateNew,
      permission=0o644,
      sync=@fs.SyncMode::Full,
    )
    true
  } catch {
    _ => false
  }
  if !wrote {
    bridge_remove_quietly(temp)
    respond_error(conn, 500, "could not write the file", cors, [], false)
    return
  }
  let renamed = try {
    @fs.rename(temp, target_abs, replace=true)
    true
  } catch {
    _ => false
  }
  if !renamed {
    bridge_remove_quietly(temp)
    respond_error(conn, 500, "could not write the file", cors, [], false)
    return
  }
  write_committed_answer(conn, rel, body.length(), exists, cors)
}

// ---------------------------------------------------------------------------
// Request dispatch
// ---------------------------------------------------------------------------

///|
async fn handle_bridge_request(
  app : BridgeApp,
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  let origin : String? = match req.headers.get("origin") {
    Some(raw) => Some(raw.trim().to_owned())
    None => None
  }
  let origin_allowed = match origin {
    None => true
    Some(value) => origin_in_allowlist(app.origins, value)
  }
  if !origin_allowed {
    conn.skip_request_body()
    respond_error(conn, 403, "origin not allowed", None, [], false)
    return
  }
  let cors = origin
  if !host_header_allowed(req.headers.get("host"), app.port) {
    conn.skip_request_body()
    respond_error(conn, 403, "host not allowed", cors, [], false)
    return
  }
  if req.meth is @http.RequestMethod::Options {
    conn.skip_request_body()
    match origin {
      Some(value) => respond_preflight(conn, value)
      None => respond_error(conn, 403, "origin not allowed", None, [], false)
    }
    return
  }
  let bare = bare_path(req.path)
  let is_get = req.meth is @http.RequestMethod::Get
  let is_post = req.meth is @http.RequestMethod::Post
  // GET /health is the only unauthenticated route (and needs no CORS).
  if is_get && bare == "/health" {
    conn.skip_request_body()
    respond_json_text(
      conn,
      200,
      "{\"ok\":true,\"service\":\"limes-host-bridge\"}",
      cors,
      [],
      false,
    )
    return
  }
  if !request_authorized(app.token, req.headers.get("authorization")) {
    conn.skip_request_body()
    respond_error(
      conn,
      401,
      "missing or invalid bearer token",
      cors,
      [("WWW-Authenticate", "Bearer")],
      false,
    )
    return
  }
  let parts = split_relative(bare)
  // /health: any non-GET method reaches here only after auth.
  if parts.length() == 2 && parts[1] == "health" {
    respond_method_not_allowed(conn, "GET", cors)
    return
  }
  // POST /grants
  if parts.length() == 2 && parts[1] == "grants" {
    if !is_post {
      respond_method_not_allowed(conn, "POST", cors)
      return
    }
    if content_length_too_large(req, bridge_max_json_body) {
      respond_error(conn, 413, "request body is too large", cors, [], true)
      return
    }
    let body = match read_body_limited(conn, bridge_max_json_body) {
      Ok(bytes) => bytes
      Err(BodyTooLarge) => {
        respond_error(conn, 413, "request body is too large", cors, [], true)
        return
      }
      Err(BodyUnreadable) => {
        respond_error(conn, 400, "could not read request body", cors, [], true)
        return
      }
    }
    handle_create_grant(app, conn, body, cors)
    return
  }
  // /grants/{id}
  if parts.length() == 3 && parts[1] == "grants" && parts[2].length() > 0 {
    if !is_get {
      respond_method_not_allowed(conn, "GET", cors)
      return
    }
    handle_get_grant(app, parts[2], conn, cors)
    return
  }
  // /grants/{id}/files and /grants/{id}/plan
  if parts.length() == 4 && parts[1] == "grants" && parts[2].length() > 0 {
    let id = parts[2]
    let sub = parts[3]
    if sub == "files" {
      if is_get {
        handle_read_file(app, id, req, conn, cors)
        return
      }
      if is_post {
        if !raw_upload_content_type_ok(req) {
          respond_error(
            conn,
            415,
            "expected application/octet-stream for a raw file upload",
            cors,
            [],
            true,
          )
          return
        }
        if content_length_too_large(req, app.limits.max_file_bytes) {
          respond_error(conn, 413, "file is too large", cors, [], true)
          return
        }
        let body = match read_body_limited(conn, app.limits.max_file_bytes) {
          Ok(bytes) => bytes
          Err(BodyTooLarge) => {
            respond_error(conn, 413, "file is too large", cors, [], true)
            return
          }
          Err(BodyUnreadable) => {
            respond_error(
              conn,
              400,
              "could not read request body",
              cors,
              [],
              true,
            )
            return
          }
        }
        handle_write_file(app, id, req, body, conn, cors)
        return
      }
      respond_method_not_allowed(conn, "GET, POST", cors)
      return
    }
    if sub == "plan" {
      if !is_post {
        respond_method_not_allowed(conn, "POST", cors)
        return
      }
      if content_length_too_large(req, bridge_max_json_body) {
        respond_error(conn, 413, "request body is too large", cors, [], true)
        return
      }
      let body = match read_body_limited(conn, bridge_max_json_body) {
        Ok(bytes) => bytes
        Err(BodyTooLarge) => {
          respond_error(conn, 413, "request body is too large", cors, [], true)
          return
        }
        Err(BodyUnreadable) => {
          respond_error(
            conn,
            400,
            "could not read request body",
            cors,
            [],
            true,
          )
          return
        }
      }
      handle_plan(app, id, body, conn, cors)
      return
    }
  }
  conn.skip_request_body()
  respond_error(conn, 404, "not found", cors, [], false)
}

// ---------------------------------------------------------------------------
// State file, origin config, bridge command, and start/down lifecycle helpers
// ---------------------------------------------------------------------------

///|
#derive(Eq, Debug)
pub(all) struct BridgeState {
  pid : Int32
  url : String
  origins : Array[String]
  started_at : Int64
}

///|
fn bridge_state_json(state : BridgeState) -> @json.Json {
  @json.Json::object({
    "pid": @json.Json::number(state.pid.to_double()),
    "url": @json.Json::string(state.url),
    "origins": string_array_json(state.origins),
    "started_at": @json.Json::number(state.started_at.to_double()),
  })
}

///|
pub fn parse_bridge_state(text : String) -> Result[BridgeState, String] {
  let parsed = @json.parse(text) catch {
    _ => return Err("the bridge state file is not valid JSON")
  }
  match parsed {
    @json.Json::Object(map) => {
      let pid = match json_int_field(map, "pid") {
        Some(value) if value >= 1 => value
        _ => return Err("the bridge state file has no valid pid")
      }
      let url = match json_string_field(map, "url") {
        Some(value) if value.has_prefix("http://127.0.0.1:") => value
        _ => return Err("the bridge state file has no valid loopback url")
      }
      let origins = match map.get("origins") {
        Some(@json.Json::Array(items)) => {
          let out : Array[String] = []
          for item in items {
            match item {
              @json.Json::String(value) => out.push(value)
              _ =>
                return Err("the bridge state file has an invalid origins list")
            }
          }
          out
        }
        _ => return Err("the bridge state file has no origins list")
      }
      let started_at = match map.get("started_at") {
        Some(@json.Json::Number(number, ..)) =>
          if number.is_finite() && number >= 0.0 {
            number.to_int64()
          } else {
            return Err("the bridge state file has no valid started_at")
          }
        _ => return Err("the bridge state file has no valid started_at")
      }
      Ok({ pid, url, origins, started_at, })
    }
    _ => Err("the bridge state file is not a JSON object")
  }
}

///|
pub async fn read_bridge_state(path : String) -> Result[BridgeState?, String] {
  let exists = @fs.exists(path) catch { _ => false }
  if !exists {
    return Ok(None)
  }
  let text = @fs.read_text(path) catch {
    _ => return Err("could not read the bridge state file")
  }
  match parse_bridge_state(text) {
    Ok(state) => Ok(Some(state))
    Err(error) => Err(error)
  }
}

///|
/// Write the bridge state file atomically with mode 0600 (`{pid,url,origins,started_at}`;
/// never the token). The content goes to a sibling temp file created 0600, is chmodded
/// to 0600, and is renamed over the destination.
pub async fn write_bridge_state(
  path : String,
  state : BridgeState,
) -> Result[Unit, String] {
  let suffix = match random_hex(8) {
    Ok(value) => value
    Err(_) => "tmp"
  }
  let temp = path + ".tmp." + suffix
  let content = bridge_state_json(state).stringify()
  @fs.write_text(
    temp,
    content,
    create_mode=@fs.CreateMode::CreateOrTruncate,
    permission=0o600,
    sync=@fs.SyncMode::Full,
  ) catch {
    _ => {
      bridge_remove_quietly(temp)
      return Err("could not write the host-bridge state file")
    }
  }
  @fs.chmod(temp, 0o600) catch {
    _ => ()
  }
  let renamed = try {
    @fs.rename(temp, path, replace=true)
    true
  } catch {
    _ => false
  }
  if !renamed {
    bridge_remove_quietly(temp)
    return Err("could not write the host-bridge state file")
  }
  Ok(())
}

///|
pub fn default_bridge_origins(port : Int32) -> Array[String] {
  [
    "http://127.0.0.1:" + port.to_string(),
    "http://localhost:" + port.to_string(),
  ]
}

///|
fn normalize_origin(raw : String) -> Result[String, String] {
  let text = raw.trim()
  if text.length() == 0 {
    return Err("empty origin")
  }
  let (scheme, rest) = if text.has_prefix("http://") {
    ("http://", text[7:].to_owned())
  } else if text.has_prefix("https://") {
    ("https://", text[8:].to_owned())
  } else {
    return Err("an origin must start with http:// or https://")
  }
  let mut authority = rest
  if authority.has_suffix("/") {
    authority = authority[:authority.length() - 1].to_owned()
  }
  if authority.length() == 0 {
    return Err("an origin needs a host")
  }
  for char in authority {
    let code = char.to_int()
    if char == '/' ||
      char == '?' ||
      char == '#' ||
      char == '@' ||
      char == ' ' ||
      char == '\t' ||
      char == '\r' ||
      char == '\n' ||
      code < 0x20 ||
      code == 0x7f {
      return Err(
        "an origin must be scheme://host[:port] with no path, query, fragment or credentials",
      )
    }
  }
  Ok(scheme + authority)
}

///|
/// Parse `--allow-origin URL[,URL...]`: comma-separated origins, trimmed, deduplicated.
pub fn parse_origin_list(raw : String) -> Result[Array[String], String] {
  let out : Array[String] = []
  for part in raw.split(",") {
    let item = part.trim().to_owned()
    if item.length() == 0 {
      return Err("--allow-origin contains an empty origin")
    }
    let origin = match normalize_origin(item) {
      Ok(value) => value
      Err(error) => return Err("--allow-origin: \{error}")
    }
    if !out.contains(origin) {
      out.push(origin)
    }
  }
  if out.length() == 0 {
    return Err("--allow-origin needs at least one origin")
  }
  Ok(out)
}

///|
/// The origins `start` passes to the bridge: the published console URL
/// (`http://127.0.0.1:<port>`) plus `http://localhost:<port>` when the console
/// listens on loopback.
fn bridge_origins_for_console(listen : String) -> Array[String] {
  let (port, loopback) = match @core.ListenAddr::parse(listen) {
    Ok(addr) => (addr.port.to_int(), addr.is_loopback())
    Err(_) => (0, true)
  }
  let origins : Array[String] = ["http://127.0.0.1:" + port.to_string()]
  if loopback {
    origins.push("http://localhost:" + port.to_string())
  }
  origins
}

///|
/// The `(url, token)` pair the console container gets only when the bridge is up.
pub fn bridge_container_env_pairs(
  url : String,
  token : String,
) -> Array[(String, String)] {
  if url.length() == 0 || token.length() == 0 {
    []
  } else {
    [(host_bridge_url_var, url), (host_bridge_token_var, token)]
  }
}

///|
pub type BridgeSpawner = async (String, Array[String], Map[String, String]) -> Result[
  Int32,
  String,
]

///|
#derive(Eq, Debug)
pub(all) struct BridgeRunning {
  pid : Int32
  url : String
  state_file : String
}

///|
/// Everything needed to launch and find one bridge child: its token, the state
/// file under `<home>`, the console origins, the CLI args and the filtered child env.
struct BridgePlan {
  token : String
  state_file : String
  args : Array[String]
  env : Map[String, String]
}

///|
fn build_bridge_plan(
  home : String,
  console_listen : String,
  token : String,
  get : (String) -> String?,
) -> BridgePlan {
  let origins = bridge_origins_for_console(console_listen)
  let state_file = @core.join_path(home, bridge_state_file_name)
  let args : Array[String] = [
    "bridge",
    "--listen",
    "127.0.0.1:0",
    "--allow-origin",
    origins.join(","),
    "--state-file",
    state_file,
  ]
  let env = @launcher.filtered_env()
  env.set(host_bridge_token_var, token)
  for
    name in [
      host_bridge_picker_var, host_bridge_max_files_var, host_bridge_max_bytes_var,
      host_bridge_max_file_bytes_var,
    ] {
    match get(name) {
      Some(value) => {
        let trimmed = value.trim().to_owned()
        if trimmed.length() > 0 {
          env.set(name, trimmed)
        }
      }
      None => ()
    }
  }
  { token, state_file, args, env, }
}

///|
/// The production spawner: an orphan child of `start` (it survives the parent and
/// is stopped by `down` or by the foreground `start` exit path). stdin is empty and
/// stdout/stderr are discarded so the child cannot block on a pipe the parent left.
pub async fn spawn_bridge_orphan(
  program : String,
  args : Array[String],
  env : Map[String, String],
) -> Result[Int32, String] {
  let spawned = Some(
    @process.spawn_orphan(
      program,
      args,
      extra_env=env,
      inherit_env=false,
      stdin=@process.ProcessInput::Empty,
      stdout=@process.ProcessOutput::Discard,
      stderr=@process.ProcessOutput::Discard,
    ),
  ) catch {
    _ => None
  }
  match spawned {
    Some(process) => {
      let pid = process.pid
      process.close()
      Ok(pid)
    }
    None => Err("could not spawn the bridge process")
  }
}

///|
fn bridge_health_body_ok(body : String) -> Bool {
  let parsed = @json.parse(body) catch { _ => return false }
  match parsed {
    @json.Json::Object(map) =>
      match (map.get("ok"), map.get("service")) {
        (Some(@json.Json::True), Some(@json.Json::String(service))) =>
          service == bridge_service_name
        _ => false
      }
    _ => false
  }
}

///|
/// The production health probe for a bridge URL: `GET <url>/health` must answer
/// `200 {"ok":true,"service":"limes-host-bridge"}`. Every failure is `false`.
pub async fn probe_bridge_health(url : String) -> Bool {
  let target = url + "/health"
  let result = @async.with_timeout(1000, async fn() {
    Some(@http.get(target)) catch {
      _ => None
    }
  }) catch {
    _ => None
  }
  match result {
    Some((head, msg)) =>
      if head.code == 200 {
        bridge_health_body_ok(@utf8.decode_lossy(msg.binary()))
      } else {
        false
      }
    None => false
  }
}

///|
/// Send one best-effort signal to `pid`; a dead pid or a failed kill is not an error here,
/// the caller checks liveness with `kill -0`.
async fn bridge_signal_pid(
  pid : Int32,
  signal : String,
  runner : ProgramRunner,
) -> Unit {
  match
    runner(
      "kill",
      [signal, pid.to_string()],
      @launcher.filtered_env(),
      Some(3000),
    ) {
    _ => ()
  }
}

///|
/// Whether `pid` still exists according to `kill -0`. A failed runner call is treated as
/// gone, matching the previous best-effort behavior.
async fn bridge_pid_alive(pid : Int32, runner : ProgramRunner) -> Bool {
  match
    runner(
      "kill",
      ["-0", pid.to_string()],
      @launcher.filtered_env(),
      Some(2000),
    ) {
    Ok(output) => output.exit_code == 0
    Err(_) => false
  }
}

///|
/// Poll `kill -0` until the pid is gone or `wait_ms` elapses; true when it is gone.
async fn bridge_wait_pid_gone(
  pid : Int32,
  runner : ProgramRunner,
  wait_ms : Int32,
) -> Bool {
  let deadline = @env.now() +
    (if wait_ms > 0 { wait_ms.to_uint64() } else { 0UL })
  // Always check once, even with a zero wait, so a process that exited immediately after
  // the signal is not needlessly escalated.
  let mut alive = bridge_pid_alive(pid, runner)
  while alive && @env.now() < deadline {
    @async.sleep(25)
    alive = bridge_pid_alive(pid, runner)
  }
  !alive
}

///|
/// Stop one bridge pid: SIGTERM, wait briefly, then escalate to SIGKILL and wait briefly
/// again. `host-bridge.json` is removed only once the process is gone (or the recorded pid
/// is unusable). If it survives SIGKILL the state file is kept and a warning is printed so
/// the operator can stop it manually; returns whether the state was cleared. A dead pid, a
/// failed kill or a missing state file are otherwise fine and never fail `down` or a
/// foreground `start` exit.
async fn stop_bridge_pid_result(
  state_file : String,
  pid : Int32,
  runner : ProgramRunner,
  wait_ms~ : Int32 = bridge_stop_wait_ms,
  kill_wait_ms~ : Int32 = bridge_kill_wait_ms,
) -> Bool {
  if pid <= 0 || pid == limes_console_process_id().to_int() {
    bridge_remove_quietly(state_file)
    return true
  }
  bridge_signal_pid(pid, "-TERM", runner)
  if bridge_wait_pid_gone(pid, runner, wait_ms) {
    bridge_remove_quietly(state_file)
    return true
  }
  bridge_signal_pid(pid, "-KILL", runner)
  if bridge_wait_pid_gone(pid, runner, kill_wait_ms) {
    bridge_remove_quietly(state_file)
    return true
  }
  print_err_line(
    "limes-console: warning: the local host bridge (pid \{pid}) did not exit after SIGTERM and SIGKILL; keeping \{state_file} so the process can be inspected or stopped manually",
  ) catch {
    _ => ()
  }
  false
}

///|
/// Stop one bridge pid (best effort, Unit-returning wrapper around the result form).
async fn stop_bridge_pid(
  state_file : String,
  pid : Int32,
  runner : ProgramRunner,
  wait_ms~ : Int32 = bridge_stop_wait_ms,
  kill_wait_ms~ : Int32 = bridge_kill_wait_ms,
) -> Unit {
  let _ = stop_bridge_pid_result(
    state_file,
    pid,
    runner,
    wait_ms~,
    kill_wait_ms~,
  )
}

///|
/// The boolean-returning core of `stop_bridge_at`: true when the bridge is gone (or there
/// was no usable state file, which is removed), false when the recorded process survived
/// SIGKILL and the state file was kept.
async fn stop_bridge_at_result(
  state_file : String,
  runner : ProgramRunner,
  wait_ms~ : Int32 = bridge_stop_wait_ms,
  kill_wait_ms~ : Int32 = bridge_kill_wait_ms,
) -> Bool {
  match read_bridge_state(state_file) {
    Ok(Some(state)) =>
      stop_bridge_pid_result(
        state_file,
        state.pid,
        runner,
        wait_ms~,
        kill_wait_ms~,
      )
    _ => {
      bridge_remove_quietly(state_file)
      true
    }
  }
}

///|
/// Stop the bridge recorded in `state_file`, if any, and remove the state file when the
/// process is gone. SIGTERM is escalated to SIGKILL after `wait_ms`; if the process
/// survives SIGKILL its state file is kept and a warning is printed. A stale or malformed
/// state file is removed without killing anything. Best effort: this never fails `down`
/// or a foreground `start` exit.
pub async fn stop_bridge_at(
  state_file : String,
  runner : ProgramRunner,
  wait_ms~ : Int32 = bridge_stop_wait_ms,
  kill_wait_ms~ : Int32 = bridge_kill_wait_ms,
) -> Unit {
  let _ = stop_bridge_at_result(state_file, runner, wait_ms~, kill_wait_ms~)
}

///|
/// Start a bridge from `plan`: stop any bridge recorded in the state file first
/// (replacement), spawn the child, then wait up to `timeout_ms` for the state file
/// to name that pid (or any live bridge URL) and for `/health` to answer. On
/// failure the spawned child and state file are cleaned up.
pub async fn start_bridge_with(
  plan : BridgePlan,
  executable : String,
  spawner : BridgeSpawner,
  probe : async (String) -> Bool,
  runner : ProgramRunner,
  timeout_ms~ : Int32 = bridge_ready_timeout_ms,
  poll_ms~ : Int32 = 50,
) -> Result[BridgeRunning, String] {
  // Stop any bridge recorded in the state file first (replacement). If that process
  // survives SIGKILL the state file is kept; do not spawn a second bridge over it.
  match stop_bridge_at_result(plan.state_file, runner) {
    true => ()
    false =>
      return Err(
        "could not stop the previous local host bridge recorded in \{plan.state_file}; its state file was kept and no new bridge was started",
      )
  }
  let pid = match spawner(executable, plan.args, plan.env) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let deadline = @env.now() + timeout_ms.to_uint64()
  let mut failed_reason = "the host bridge did not become ready"
  while @env.now() <= deadline {
    match read_bridge_state(plan.state_file) {
      Ok(Some(state)) =>
        if state.pid == pid {
          let healthy = probe(state.url)
          if healthy {
            return Ok({
              pid: state.pid,
              url: state.url,
              state_file: plan.state_file,
            })
          }
          failed_reason = "the host bridge is not answering /health"
        } else {
          failed_reason = "the host bridge state file names another process"
        }
      Ok(None) => failed_reason = "the host bridge did not write its state file"
      Err(_) => failed_reason = "the host bridge state file is unreadable"
    }
    if @env.now() >= deadline {
      break
    }
    @async.sleep(poll_ms)
  }
  stop_bridge_pid(plan.state_file, pid.to_int(), runner, wait_ms=200)
  Err(failed_reason)
}

///|
/// Copy a prepared `start` spec with the bridge URL/token appended to both the
/// recorded env and the container `run` spec. Only called after the bridge is up.
fn attach_bridge_env(
  prepared : StartPrepared,
  url : String,
  token : String,
) -> StartPrepared {
  let pairs = bridge_container_env_pairs(url, token)
  if pairs.length() == 0 {
    return prepared
  }
  let env = prepared.env.copy()
  let spec_env = prepared.run_spec.env.copy()
  for pair in pairs {
    env.push(pair)
    spec_env.push(pair)
  }
  { ..prepared, env, run_spec: { ..prepared.run_spec, env: spec_env, }, }
}

///|
/// Start the bridge for `start` and attach it to `prepared` when it comes up. A
/// bridge failure is a warning and continuation without the bridge: the console
/// still starts, `/api/host` stays `host_bridge: null`, and uploads/Git keep working.
pub async fn start_bridge_for_start(
  prepared : StartPrepared,
  get : (String) -> String?,
  executable : String,
  spawner : BridgeSpawner,
  probe : async (String) -> Bool,
  runner : ProgramRunner,
  timeout_ms~ : Int32 = bridge_ready_timeout_ms,
  poll_ms~ : Int32 = 50,
) -> Result[(StartPrepared, BridgeRunning?), String] {
  let token = match generate_console_token() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let plan = build_bridge_plan(
    prepared.home,
    prepared.config.listen,
    token,
    get,
  )
  match
    start_bridge_with(
      plan,
      executable,
      spawner,
      probe,
      runner,
      timeout_ms~,
      poll_ms~,
    ) {
    Ok(running) => {
      let updated = attach_bridge_env(prepared, running.url, plan.token)
      Ok((updated, Some(running)))
    }
    Err(error) => {
      print_err_line(
        "limes-console: warning: the local host bridge did not start (\{error}); continuing without it (folder snapshot/save unavailable)",
      ) catch {
        _ => ()
      }
      Ok((prepared, None))
    }
  }
}

///|
/// Foreground `start` stops the bridge it started when it exits (SIGINT/SIGTERM or
/// container exit); `--detach` leaves the bridge running for `down`. A failed
/// `start` cleans up its bridge separately (it was never handed to the user).
pub async fn finish_start_bridge(
  detached : Bool,
  running : BridgeRunning?,
  runner : ProgramRunner,
) -> Unit {
  if detached {
    return
  }
  match running {
    Some(value) => stop_bridge_at(value.state_file, runner)
    None => ()
  }
}

///|
/// Stop the bridge a failed `start` just launched, regardless of `--detach`:
/// nothing may be left running for a start that returned an error.
pub async fn stop_bridge_for_start(
  running : BridgeRunning?,
  runner : ProgramRunner,
) -> Unit {
  match running {
    Some(value) => stop_bridge_at(value.state_file, runner)
    None => ()
  }
}

///|
/// The resolved state root `down` looks in for `host-bridge.json`: `LIMES_HOME`
/// (or the HOME fallback), resolved against cwd and realpath'd like `start`.
async fn bridge_home(
  cwd : String,
  get : (String) -> String?,
  platform : String,
) -> String {
  let raw = resolve_home_raw(get, platform)
  let resolved = resolve_path_for(cwd, raw, platform)
  @fs.realpath(resolved) catch {
    _ => resolved
  }
}

///|
/// The testable core of `down`: stop the bridge recorded in `<home>/host-bridge.json`
/// (best effort, even when the console container is absent), then run the existing
/// container removal. State and session records are left untouched.
pub async fn down_all_with(
  options : DownOptions,
  get : (String) -> String?,
  cwd : String,
  platform : String,
  runner : ProgramRunner,
  killer : ProgramRunner,
  bridge_wait_ms~ : Int32 = bridge_stop_wait_ms,
  bridge_kill_wait_ms~ : Int32 = bridge_kill_wait_ms,
) -> Result[DownOutcome, String] {
  let home = bridge_home(cwd, get, platform)
  let state_file = @core.join_path(home, bridge_state_file_name)
  stop_bridge_at(
    state_file,
    killer,
    wait_ms=bridge_wait_ms,
    kill_wait_ms=bridge_kill_wait_ms,
  )
  down_with(options, get, cwd, platform, runner)
}

///|
/// The running executable's path, used to spawn the bridge (`self bridge ...`).
/// On Linux `/proc/self/exe` is authoritative; elsewhere/fallback resolves argv[0].
pub async fn current_executable_path(
  cwd : String,
  get : (String) -> String?,
  platform : String,
) -> String {
  if platform == "linux" {
    let self_exe = @fs.realpath("/proc/self/exe") catch { _ => "" }
    if self_exe.length() > 0 {
      return self_exe
    }
  }
  let args = @env.args()
  let program = if args.length() > 0 { args[0] } else { "" }
  if program.length() == 0 {
    return ""
  }
  let dir = executable_dir(program, cwd, get, platform)
  if is_absolute_path(program, platform) ||
    path_has_separator(program, platform) {
    return resolve_path_for(cwd, program, platform)
  }
  match find_command_path(program, cwd, dir, get, platform) {
    Some(path) => path
    None => resolve_path_for(cwd, program, platform)
  }
}

///|
/// `limes-console bridge`: validate the host entry's token/limits/origins, bind
/// 127.0.0.1 (port 0 allowed), write the 0600 state file (never the token), print
/// the listening line and serve until SIGINT/SIGTERM, then remove the state file.
pub async fn run_bridge_command(
  options : BridgeOptions,
) -> Result[Unit, String] {
  let get = fn(name : String) -> String? { @env.get_env_var(name) }
  let raw_token = match get(host_bridge_token_var) {
    Some(value) => value.trim().to_owned()
    None => ""
  }
  if raw_token.length() == 0 {
    return Err(
      "\{host_bridge_token_var} is required for `limes-console bridge` (64 lower-case hex characters); set it in the environment, never in argv",
    )
  }
  if !is_bridge_token_valid(raw_token) {
    return Err(
      "\{host_bridge_token_var} must be exactly 64 lower-case hexadecimal characters; the token value is never echoed in errors",
    )
  }
  let limits = match parse_bridge_limits(get) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let picker = match options.picker {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() > 0 {
        Some(trimmed)
      } else {
        None
      }
    }
    None =>
      match get(host_bridge_picker_var) {
        Some(raw) => {
          let trimmed = raw.trim().to_owned()
          if trimmed.length() > 0 {
            Some(trimmed)
          } else {
            None
          }
        }
        None => None
      }
  }
  let listen = options.listen.trim().to_owned()
  let listen_addr = @socket.Addr::parse(listen) catch {
    _ =>
      return Err(
        "--listen is not a socket address: \{@core.debug_quote(listen)}",
      )
  }
  if !listen.has_prefix("127.0.0.1:") {
    return Err(
      "--listen must bind loopback 127.0.0.1 (for example 127.0.0.1:0); the host bridge never listens on another interface",
    )
  }
  let server = @http.Server(listen_addr) catch {
    error =>
      return Err(
        "could not listen on \{@core.debug_quote(listen)}: \{error.to_string()}",
      )
  }
  let actual = server.local_addr()
  let actual_text = actual.to_string()
  let port = match @core.ListenAddr::parse(actual_text) {
    Ok(addr) => addr.port.to_int()
    Err(_) => 0
  }
  let url = "http://" + actual_text
  let origins = match options.allow_origins {
    Some(list) => list
    None => default_bridge_origins(port)
  }
  let cwd = current_working_dir()
  let platform = @launcher.host_platform()
  let state_file = match options.state_file {
    None => None
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() == 0 {
        None
      } else {
        Some(resolve_path_for(cwd, trimmed, platform))
      }
    }
  }
  let app : BridgeApp = {
    token: raw_token,
    origins,
    port,
    limits,
    picker,
    picker_runner: run_program_default,
    picker_busy: false,
    grants: [],
  }
  match state_file {
    Some(path) => {
      let state : BridgeState = {
        pid: limes_console_process_id().to_int(),
        url,
        origins,
        started_at: (@env.now() / 1000UL).reinterpret_as_int64(),
      }
      match write_bridge_state(path, state) {
        Ok(_) => ()
        Err(error) => {
          server.close()
          return Err(error)
        }
      }
    }
    None => ()
  }
  print_line("limes-host-bridge listening on \{url}") catch {
    _ => ()
  }
  @async.with_task_group(group => {
    group.spawn_bg(async fn() {
      while true {
        @async.sleep(100)
        if limes_console_shutdown_requested() != 0 {
          group.return_immediately()
        }
      }
    })
    server.run_forever(async fn(
      req : @http.RequestHeader,
      conn : @http.ServerConnection,
    ) {
      handle_bridge_request(app, req, conn)
    })
  })
  server.close()
  match state_file {
    Some(path) => bridge_remove_quietly(path)
    None => ()
  }
  Ok(())
}
