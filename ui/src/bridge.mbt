///|
/// P2 local host bridge on the browser side (ADR 0034): the `GET /api/host` capability plus
/// the two person actions that talk to the loopback host bridge directly.
///
/// - **Open a folder…** (New session): the bridge opens a host-owned native picker and returns
///   an opaque snapshot grant, its display name and a summary (counts + skipped entries). The
///   person confirms; this file then reads the manifest and each file from the bridge, uploads
///   the bytes through the existing console staging API (`POST /api/uploads` with the bridge
///   SHA-256, then `PUT .../content`) and appends the resulting entries to the existing staged
///   list. Nothing is uploaded before the confirmation and the Run commands tick is never set
///   automatically.
/// - **Save to folder…** (Files view): the person picks artifacts and/or changed workspace
///   files, chooses a destination through the bridge picker, and confirms. The browser fetches
///   the selected bytes from the existing console download endpoints, asks the bridge for a
///   plan, and writes only after the plan (or an explicit overwrite confirmation). Overwrites
///   and changed-since-snapshot targets are facts shown before any write.
///
/// The bridge URL/token live only in `App.host_bridge` (memory; never rendered, never in a URL,
/// never in a notice). Bridge requests carry `Authorization: Bearer <bridge token>` and never
/// the console token; console requests carry the console token and never the bridge token.
/// Everything here renders untrusted values through `text()`, and every limit/refusal the
/// console or the bridge reports is shown in its own words.

// ---------------------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------------------

///|
/// The loopback bridge capability returned by `GET /api/host` when P2 is enabled: the base URL
/// (`http://127.0.0.1:<port>`) and its bearer token. Both are kept in memory only.
struct BridgeInfo {
  url : String
  token : String
}

///|
/// Parsed `GET /api/host`: the existing `files` capability, the optional bridge, and a fact
/// when the console sent a non-null `host_bridge` object that is not a valid loopback bridge.
struct HostCapabilities {
  files : Bool
  bridge : BridgeInfo?
  bridge_error : String
}

///|
/// One entry of a snapshot summary's `skipped` list.
struct FolderSkip {
  path : String
  kind : String
  reason : String
}

///|
/// A snapshot grant as `POST /grants {purpose:"snapshot"}` returns it (and as `GET /grants/{id}`
/// carries the same summary). `name` is the folder's display name; the absolute path is never
/// returned by the bridge.
struct FolderGrant {
  id : String
  name : String
  files : Int32
  bytes : Double
  skipped : Array[FolderSkip]
  truncated : Bool
}

///|
/// One manifest row of a snapshot grant (`GET /grants/{id}`).
struct FolderFile {
  path : String
  size : Double
  sha256 : String
}

///|
/// A save grant: only its opaque id and the destination folder's display name are needed.
struct BridgeGrant {
  id : String
  name : String
}

///|
/// One choice in the Save-to-folder panel. Artifacts come first and default checked; changed
/// workspace files follow and default unchecked. `kind` is `"artifact"` or `"changed"`.
struct SaveCandidate {
  path : String
  kind : String
  artifact_id : String
  bytes : Double
  checked : Bool
}

///|
/// A bridge export plan (`POST /grants/{id}/plan`), or the conflict facts a `409` write answer
/// carries (`conflicts` is read as the overwrite list there).
struct SavePlan {
  overwrites : Array[String]
  changed : Array[String]
  requires_confirmation : Bool
}

///|
/// One failed export write: the workspace-relative path and the bridge's sentence.
struct SaveFailure {
  path : String
  message : String
}

// ---------------------------------------------------------------------------------------
// Static copy and Freehand statements
// ---------------------------------------------------------------------------------------

///|
/// The fact shown wherever local folder actions are unavailable because the console has no
/// host bridge (`host_bridge: null`): K8s/remote consoles, or a local bridge that failed to
/// start. Freehand: the feature is off; nothing is offered or retried.
fn bridge_unavailable_text() -> String {
  "Local folder actions are not available on this console (the local host bridge is not running)."
}

///|
/// The fact shown when `GET /api/host` sent a `host_bridge` object that is not a usable loopback
/// bridge (wrong scheme/host, missing token). It is treated as no bridge, never as a URL to try.
fn bridge_invalid_text() -> String {
  "The console reported an invalid local host bridge; local folder actions are off."
}

///|
/// The snapshot Freehand statement shown in the summary panel: the folder is a person action,
/// copied as ordinary session sources; the model decides the task and nothing runs on its own.
fn snapshot_freehand_text() -> String {
  "The folder is copied into the session as sources; nothing is run automatically."
}

///|
/// The save Freehand statement shown in the panel: only the files the person selects are
/// written to the folder they chose; nothing is exported or overwritten on its own.
fn save_freehand_text() -> String {
  "Only the files you select are copied to the folder you choose; nothing is saved automatically."
}

// ---------------------------------------------------------------------------------------
// Pure parsing: `/api/host` host bridge capability
// ---------------------------------------------------------------------------------------

///|
/// Whether a bridge token is usable: non-empty, with no whitespace or control bytes that would
/// break the `Authorization` header. The bridge mints 64 lower-case hex; the UI accepts any
/// non-empty token without inspecting its shape, and never prints it.
fn valid_bridge_token(token : String) -> Bool {
  if token == "" {
    return false
  }
  for ch in token {
    // Reject whitespace and control bytes anywhere in the token: they would break or inject
    // into the Authorization header.
    if ch <= ' ' {
      return false
    }
  }
  true
}

///|
/// Whether a candidate URL is a plain loopback `http://` origin (`127.0.0.1`, `localhost` or
/// `[::1]`, with an optional `:port`). A trailing slash is tolerated; a path, query, fragment,
/// userinfo, other scheme or non-loopback host is rejected so the bridge token is only ever
/// sent to the loopback bridge the console reported.
fn is_loopback_bridge_url(url : String) -> Bool {
  let trimmed = url.trim_end(chars="/").to_owned()
  match trimmed.strip_prefix("http://") {
    Some(rest_view) => {
      let rest = rest_view.to_owned()
      if rest == "" ||
        rest.contains("/") ||
        rest.contains("?") ||
        rest.contains("#") ||
        rest.contains("@") ||
        rest.contains(" ") {
        return false
      }
      if rest.has_prefix("[::1]") {
        let tail = rest[5:].to_owned()
        if tail == "" {
          return true
        }
        if tail.has_prefix(":") {
          return valid_bridge_port(tail[1:].to_owned())
        }
        return false
      }
      match rest.split_once(":") {
        Some(parts) => {
          let host = parts.0.to_owned()
          let port = parts.1.to_owned()
          (host == "127.0.0.1" || host == "localhost") &&
          valid_bridge_port(port)
        }
        None => rest == "127.0.0.1" || rest == "localhost"
      }
    }
    None => false
  }
}

///|
/// A bridge port is a non-empty run of ASCII digits (the bridge always reports its real port).
fn valid_bridge_port(port : String) -> Bool {
  if port == "" {
    return false
  }
  for ch in port {
    if ch < '0' || ch > '9' {
      return false
    }
  }
  true
}

///|
/// Parse `host_bridge` from a `GET /api/host` body: `None` for null/missing/invalid, `Some` only
/// for an object with a loopback `http://` URL and a non-empty token. A missing or null field
/// is "no bridge" (not an error); an object that fails validation is reported as an invalid
/// bridge fact by `parse_host_capabilities`.
fn parse_host_bridge_from(data : Json) -> (BridgeInfo?, Bool) {
  let raw = json_field(data, "host_bridge")
  match raw {
    Object(_) => {
      let url = json_string(raw, "url").trim().to_owned()
      let token = json_string(raw, "token")
      if is_loopback_bridge_url(url) && valid_bridge_token(token) {
        (Some({ url, token, }), false)
      } else {
        (None, true)
      }
    }
    // Missing or explicit null is the normal no-bridge state; any other shape (string, array,
    // number, bool) is a malformed capability and reported as an invalid-bridge fact.
    Null => (None, false)
    _ => (None, true)
  }
}

///|
/// `host_bridge` alone: the usable bridge, or `None` for null/missing/invalid. Backwards
/// compatible with consoles that predate P2.
fn parse_host_bridge(body : String) -> BridgeInfo? {
  let (bridge, _invalid) = parse_host_bridge_from(parse_json(body))
  bridge
}

///|
/// `GET /api/host` as a whole: the existing `files` flag, the bridge, and a fact when the
/// console sent a malformed `host_bridge` object.
fn parse_host_capabilities(body : String) -> HostCapabilities {
  let data = parse_json(body)
  let bridge = parse_host_bridge(body)
  let (_, invalid) = parse_host_bridge_from(data)
  {
    files: parse_host_files(body),
    bridge,
    bridge_error: if invalid {
      bridge_invalid_text()
    } else {
      ""
    },
  }
}

// ---------------------------------------------------------------------------------------
// Pure parsing: grants, manifests, skipped entries and plans
// ---------------------------------------------------------------------------------------

///|
/// Whether a bridge answer is the person cancelling the native picker (`{"cancelled":true}`).
fn bridge_cancelled(body : String) -> Bool {
  json_bool(parse_json(body), "cancelled")
}

///|
/// Parse a `POST /grants` (or plan) JSON body object; `None` when the body is not an object.
fn parse_grant_id(body : String) -> String {
  json_string(parse_json(body), "grant_id").trim().to_owned()
}

///|
/// The name of a `POST /grants` grant (`"folder"` is the bridge's fallback for a root folder).
fn parse_grant_name(body : String) -> String {
  let name = json_string(parse_json(body), "name")
  if name == "" {
    "folder"
  } else {
    name
  }
}

///|
/// A save grant: its opaque id and destination display name.
fn parse_bridge_grant(body : String) -> BridgeGrant? {
  let id = parse_grant_id(body)
  if id == "" {
    None
  } else {
    Some({ id, name: parse_grant_name(body), })
  }
}

///|
/// One skipped entry from a snapshot summary.
fn parse_folder_skip_row(row : Json) -> FolderSkip {
  {
    path: json_string(row, "path"),
    kind: json_string(row, "kind"),
    reason: json_string(row, "reason"),
  }
}

///|
/// The `skipped` array of a snapshot summary; absent/mistyped means none.
fn parse_folder_skips(data : Json) -> Array[FolderSkip] {
  let out : Array[FolderSkip] = []
  match json_field(data, "skipped") {
    Array(items) =>
      for row in items {
        out.push(parse_folder_skip_row(row))
      }
    _ => ()
  }
  out
}

///|
/// A snapshot grant from `POST /grants {purpose:"snapshot"}`: the opaque id, display name and
/// summary (`files`, `bytes`, `skipped`, `truncated`). `None` only when no grant id was sent.
fn parse_folder_grant(body : String) -> FolderGrant? {
  let data = parse_json(body)
  let id = parse_grant_id(body)
  if id == "" {
    return None
  }
  let summary = match json_field(data, "summary") {
    Object(_) => {
      let summary = json_field(data, "summary")
      summary
    }
    _ => Json::object(Map::Map([]))
  }
  Some({
    id,
    name: parse_grant_name(body),
    files: json_int(summary, "files"),
    bytes: json_double(summary, "bytes"),
    skipped: parse_folder_skips(summary),
    truncated: json_bool(summary, "truncated"),
  })
}

///|
/// A snapshot manifest from `GET /grants/{id}`: `None` when the body has no `files` array, so
/// a malformed/manifest-less answer is an error rather than an empty successful snapshot.
fn parse_folder_manifest(body : String) -> Array[FolderFile]? {
  let data = parse_json(body)
  match json_field(data, "files") {
    Array(items) => {
      let out : Array[FolderFile] = []
      for row in items {
        out.push({
          path: json_string(row, "path"),
          size: json_double(row, "size"),
          sha256: json_string(row, "sha256"),
        })
      }
      Some(out)
    }
    _ => None
  }
}

///|
/// Parse a changed workspace file list from a unified diff. The host now writes standard
/// `diff --git a/<p> b/<p>` headers; older diffs start directly at `--- a/<p>` / `+++ b/<p>`
/// (or `/dev/null` for an added/removed file), so both forms are accepted. Paths are recovered
/// from the symmetric `a/<p> b/<p>` shape first, so spaces survive; malformed lines are
/// ignored. Order is the diff's order (candidate building dedupes).
fn parse_changed_paths(diff : String) -> Array[String] {
  let out : Array[String] = []
  let lines : Array[String] = []
  for raw_line in diff.split("\n") {
    lines.push(raw_line.to_owned().trim_end(chars="\r").to_owned())
  }
  let mut has_git_header = false
  for line in lines {
    if line.has_prefix("diff --git ") {
      has_git_header = true
      break
    }
  }
  if has_git_header {
    let prefix = "diff --git a/"
    for line in lines {
      if line.has_prefix(prefix) {
        let rest = line[prefix.length():].to_owned()
        let total = rest.length()
        let symmetric = if total >= 3 && (total - 3) % 2 == 0 {
          let path_len = (total - 3) / 2
          let left = rest[:path_len].to_owned()
          let middle = rest[path_len:path_len + 3].to_owned()
          let right = rest[path_len + 3:].to_owned()
          if middle == " b/" && left == right && left != "" {
            Some(left)
          } else {
            None
          }
        } else {
          None
        }
        match symmetric {
          Some(path) => out.push(path)
          None =>
            // A rename/copy line (`a/<old> b/<new>`) is asymmetric; the destination path is
            // the one present in the workspace, so take the `b/` side when it is non-empty.
            match rest.find(" b/") {
              Some(index) => {
                let old = rest[:index].to_owned()
                let fresh = rest[index + 3:].to_owned()
                if old != "" && fresh != "" {
                  out.push(fresh)
                }
              }
              None => ()
            }
        }
      }
    }
    return out
  }
  // Headerless unified diff: pair `---` with the following `+++`. For a deletion
  // (`+++ /dev/null`) the old path is the changed file; for an addition (`--- /dev/null`) the
  // new path is. Repeated file headers (a multi-hunk older diff) are deduped, and a `+++`
  // without its preceding `---` is ignored.
  let mut old_path : String? = None
  let mut saw_old = false
  for line in lines {
    if line.has_prefix("--- ") {
      let raw = line[4:].to_owned()
      old_path = if raw == "/dev/null" {
        None
      } else if raw.has_prefix("a/") {
        Some(raw[2:].to_owned())
      } else {
        None
      }
      saw_old = true
    } else if line.has_prefix("+++ ") {
      if saw_old {
        let raw = line[4:].to_owned()
        let fresh = if raw == "/dev/null" {
          None
        } else if raw.has_prefix("b/") {
          Some(raw[2:].to_owned())
        } else {
          None
        }
        let chosen = match fresh {
          Some(path) => Some(path)
          None => old_path
        }
        match chosen {
          Some(path) if path != "" => if !out.contains(path) { out.push(path) }
          _ => ()
        }
      }
      old_path = None
      saw_old = false
    }
  }
  out
}

///|
/// A human count with singular/plural nouns (`1 file`, `2 files`).
fn count_noun(count : Int32, one : String, many : String) -> String {
  count.to_string() + " " + (if count == 1 { one } else { many })
}

///|
/// The snapshot summary line: `3 files, 1.5 MB; skipped 2 entries`. Bytes use the same human
/// size helper as the rest of the Files view.
fn snapshot_summary_text(
  files : Int32,
  bytes : Double,
  skipped : Int32,
) -> String {
  count_noun(files, "file", "files") +
  ", " +
  size_text(bytes) +
  "; skipped " +
  count_noun(skipped, "entry", "entries")
}

///|
/// The confirm button's label: `Snapshot 3 files` (singular for one file).
fn snapshot_confirm_label(files : Int32) -> String {
  "Snapshot " + count_noun(files, "file", "files")
}

///|
/// One skipped-list line: `path — reason`. Long paths wrap in the bounded scroll list.
fn skipped_entry_text(skip : FolderSkip) -> String {
  skip.path + " — " + skip.reason
}

///|
/// The skipped-list lines in manifest order.
fn skipped_entry_lines(skips : Array[FolderSkip]) -> Array[String] {
  let out : Array[String] = []
  for skip in skips {
    out.push(skipped_entry_text(skip))
  }
  out
}

///|
/// The upload progress line: `Uploading 3/12: docs/plan.txt` (1-based index).
fn snapshot_progress_text(
  index : Int32,
  total : Int32,
  path : String,
) -> String {
  "Uploading " + index.to_string() + "/" + total.to_string() + ": " + path
}

///|
/// The save confirm label: `Save 2 files` (singular for one file).
fn save_confirm_label(count : Int32) -> String {
  "Save " + count_noun(count, "file", "files")
}

///|
/// The destination line shown in the Save-to-folder panel.
fn save_destination_text(name : String) -> String {
  if name == "" {
    "No folder chosen yet."
  } else {
    "Destination: " + name
  }
}

///|
/// Look up a candidate's previous checked state by path (a refresh keeps the person's choices).
fn previous_checked(
  previous : Array[SaveCandidate],
  path : String,
  default : Bool,
) -> Bool {
  for candidate in previous {
    if candidate.path == path {
      return candidate.checked
    }
  }
  default
}

///|
/// Build the Save-to-folder candidates in the contract's order: artifacts first (checked by
/// default), then changed workspace files from the diff (unchecked by default). Paths are
/// deduped; the first occurrence wins, so an artifact that is also in the diff appears once as
/// the artifact. A refresh passes the old list as `previous` so checks survive by path.
fn build_save_candidates(
  artifacts : Array[ArtifactInfo],
  changed : Array[String],
  previous : Array[SaveCandidate],
) -> Array[SaveCandidate] {
  let out : Array[SaveCandidate] = []
  let seen : Array[String] = []
  for artifact in artifacts {
    let path = artifact.path
    if path != "" && !seen.contains(path) {
      seen.push(path)
      out.push({
        path,
        kind: "artifact",
        artifact_id: artifact.id,
        bytes: artifact.bytes,
        checked: previous_checked(previous, path, true),
      })
    }
  }
  for path in changed {
    if path != "" && !seen.contains(path) {
      seen.push(path)
      out.push({
        path,
        kind: "changed",
        artifact_id: "",
        bytes: 0.0,
        checked: previous_checked(previous, path, false),
      })
    }
  }
  out
}

///|
/// The checked candidates, in display order.
fn selected_save_candidates(
  candidates : Array[SaveCandidate],
) -> Array[SaveCandidate] {
  let out : Array[SaveCandidate] = []
  for candidate in candidates {
    if candidate.checked {
      out.push(candidate)
    }
  }
  out
}

///|
/// The checked candidate paths, in display order.
fn selected_save_paths(candidates : Array[SaveCandidate]) -> Array[String] {
  let out : Array[String] = []
  for candidate in candidates {
    if candidate.checked {
      out.push(candidate.path)
    }
  }
  out
}

///|
/// A JSON `{"paths":[...]}` body for `POST /grants/{id}/plan`.
fn save_plan_body(paths : Array[String]) -> String {
  let rows : Array[Json] = []
  for path in paths {
    rows.push(Json::string(path))
  }
  Json::object(Map::Map([("paths", Json::array(rows))])).stringify()
}

///|
/// The string-array field `key` from a JSON object, skipping non-string entries.
fn json_string_array(data : Json, key : String) -> Array[String] {
  let out : Array[String] = []
  match json_field(data, key) {
    Array(items) =>
      for item in items {
        match item {
          String(text) => out.push(text)
          _ => ()
        }
      }
    _ => ()
  }
  out
}

///|
/// Append every path of `extra` that `base` does not already have.
fn merge_paths(base : Array[String], extra : Array[String]) -> Array[String] {
  let out : Array[String] = []
  for path in base {
    out.push(path)
  }
  for path in extra {
    if !out.contains(path) {
      out.push(path)
    }
  }
  out
}

///|
/// Parse a plan answer (`files`, `overwrites`, `changed_since_snapshot`, `requires_confirmation`)
/// or a `409` conflict answer (`error`, `conflicts`, `changed_since_snapshot`). `conflicts` is
/// read as the overwrite list on a 409 so both answers share one warning path. `None` when the
/// body is not an object at all.
fn parse_save_plan(body : String) -> SavePlan? {
  let data = parse_json(body)
  match data {
    Object(_) => {
      let listed_overwrites = merge_paths(
        json_string_array(data, "overwrites"),
        json_string_array(data, "conflicts"),
      )
      let listed_changed = json_string_array(data, "changed_since_snapshot")
      // Fall back to the per-file facts when a plan lists only `files`: `exists` is an
      // overwrite and `changed_since_snapshot` is a changed target.
      let file_overwrites : Array[String] = []
      let file_changed : Array[String] = []
      match json_field(data, "files") {
        Array(items) =>
          for row in items {
            let path = json_string(row, "path")
            if path != "" {
              if json_bool(row, "exists") && !file_overwrites.contains(path) {
                file_overwrites.push(path)
              }
              if json_bool(row, "changed_since_snapshot") &&
                !file_changed.contains(path) {
                file_changed.push(path)
              }
            }
          }
        _ => ()
      }
      let overwrites = merge_paths(listed_overwrites, file_overwrites)
      let changed = merge_paths(listed_changed, file_changed)
      let listed = json_bool(data, "requires_confirmation")
      let derived = overwrites.length() > 0 || changed.length() > 0
      Some({ overwrites, changed, requires_confirmation: listed || derived, })
    }
    _ => None
  }
}

///|
/// The explicit warning shown before an overwrite or a changed-since-snapshot write: one line
/// per fact, naming every affected path. Empty only when the plan asks for no confirmation.
fn save_warning_text(plan : SavePlan) -> String {
  let parts : Array[String] = []
  if plan.overwrites.length() > 0 {
    parts.push(
      "Overwrite: " +
      plan.overwrites.join(", ") +
      " (already in the destination; confirming will overwrite these files)",
    )
  }
  if plan.changed.length() > 0 {
    parts.push(
      "Changed since snapshot: " +
      plan.changed.join(", ") +
      " (the destination file changed since it was snapshotted)",
    )
  }
  parts.join("; ")
}

///|
/// The result facts shown after a save attempt (or while a confirmation is pending): which
/// files were written, and which selected files were skipped because they are no longer in
/// the workspace. Empty when there is nothing to report.
fn save_result_text(written : Array[String], skipped : Array[String]) -> String {
  let parts : Array[String] = []
  if written.length() > 0 {
    parts.push("Written: " + written.join(", "))
  }
  if skipped.length() > 0 {
    parts.push("Skipped (no longer in the workspace): " + skipped.join(", "))
  }
  parts.join(". ")
}

///|
/// The failed-files line: `Failed: path — message; path2 — message2`.
fn save_failure_text(failures : Array[SaveFailure]) -> String {
  let parts : Array[String] = []
  for failure in failures {
    parts.push(failure.path + " — " + failure.message)
  }
  "Failed: " + parts.join("; ")
}

///|
/// Map a non-2xx bridge answer to a person-readable fact. The bridge's own `{"error":...}`
/// sentence is kept verbatim; the status is always shown. The token is never echoed (the
/// bridge never sends it back, and nothing here adds it).
fn bridge_error_message(status : Int32, body : String) -> String {
  let detail = api_error(body)
  let suffix = if detail != "" { detail } else { "no error details" }
  if status == 401 {
    "the host bridge rejected the bridge token (HTTP 401): " +
    suffix +
    "; restart the console to refresh the bridge token"
  } else if status == 403 {
    "the host bridge refused the request (HTTP 403): " + suffix
  } else {
    "the host bridge returned HTTP " + status.to_string() + ": " + suffix
  }
}

///|
/// A picker failure (`POST /grants`): the bridge's own sentence (no native picker, picker
/// already open, directory no longer valid) is the fact shown; a network failure is mapped by
/// the caller. The prefix is the contract's `could not open the folder picker: ...`.
fn picker_error_text(status : Int32, body : String) -> String {
  "could not open the folder picker: " + bridge_error_message(status, body)
}

// ---------------------------------------------------------------------------------------
// Bridge URL / header helpers
// ---------------------------------------------------------------------------------------

///|
/// The absolute bridge URL for `path`: the bridge base URL without a trailing slash plus a
/// leading-slash path. The token is never part of any URL.
fn bridge_url(bridge : BridgeInfo, path : String) -> String {
  let base = bridge.url.trim_end(chars="/").to_owned()
  if path.has_prefix("/") {
    base + path
  } else {
    base + "/" + path
  }
}

///|
/// The `Authorization` header sent to the bridge. Only bridge requests use this value; console
/// requests use the console token.
fn bridge_auth_header(bridge : BridgeInfo) -> String {
  "Bearer " + bridge.token
}

// ---------------------------------------------------------------------------------------
// Bridge fetch helpers. One async fetch per call; callbacks run on the JS microtask queue and
// set signals (the same shape as `request`/`fetch_blob` in `files.mbt`). Only the bridge token
// is sent here.
// ---------------------------------------------------------------------------------------

///|
/// JSON request to the bridge with the bearer token. `body` is a JSON string when present.
fn bridge_fetch_json(
  bridge : BridgeInfo,
  http_method : String,
  path : String,
  body : String?,
  on_done : (Int32, String) -> Unit,
  on_fail : (String) -> Unit,
) -> Unit {
  @js.run_async(async fn() noraise {
    try {
      let headers : Map[String, String] = {
        "Authorization": bridge_auth_header(bridge),
      }
      let url = bridge_url(bridge, path)
      let response = match body {
        Some(payload) => {
          headers.set("Content-Type", "application/json")
          @http.fetch(url, method_=http_method, headers~, body=@js.any(payload))
        }
        None => @http.fetch(url, method_=http_method, headers~)
      }
      on_done(response.status, response.text())
    } catch {
      error => on_fail(error.to_string())
    }
  })
}

///|
/// `GET` JSON from the bridge.
fn bridge_get_json(
  bridge : BridgeInfo,
  path : String,
  on_done : (Int32, String) -> Unit,
  on_fail : (String) -> Unit,
) -> Unit {
  bridge_fetch_json(bridge, "GET", path, None, on_done, on_fail)
}

///|
/// `POST` a JSON body to the bridge.
fn bridge_post_json(
  bridge : BridgeInfo,
  path : String,
  body : String,
  on_done : (Int32, String) -> Unit,
  on_fail : (String) -> Unit,
) -> Unit {
  bridge_fetch_json(bridge, "POST", path, Some(body), on_done, on_fail)
}

///|
/// `GET` raw bytes from the bridge: `200` hands the blob to `on_done` (with status 200); any
/// other status hands the error body text so the caller can show `api_error`.
fn bridge_get_blob(
  bridge : BridgeInfo,
  path : String,
  on_done : (Int32, @js.Any, String) -> Unit,
  on_fail : (String) -> Unit,
) -> Unit {
  @js.run_async(async fn() noraise {
    try {
      let headers : Map[String, String] = {
        "Authorization": bridge_auth_header(bridge),
      }
      let response = @http.fetch(
        bridge_url(bridge, path),
        method_="GET",
        headers~,
      )
      if response.status == 200 {
        let promise : @js.Promise[@js.Any] = response
          .as_any()
          ._call("blob", [])
          .cast()
        let blob = promise.wait()
        on_done(200, blob, "")
      } else {
        on_done(response.status, @js.undefined(), response.text())
      }
    } catch {
      error => on_fail(error.to_string())
    }
  })
}

///|
/// `POST` raw bytes (`application/octet-stream`) to the bridge with the bearer token. The body
/// is the blob fetched from the console, so bytes never round-trip through base64.
fn bridge_post_blob(
  bridge : BridgeInfo,
  path : String,
  blob : @js.Any,
  on_done : (Int32, String) -> Unit,
  on_fail : (String) -> Unit,
) -> Unit {
  @js.run_async(async fn() noraise {
    try {
      let headers : Map[String, String] = {
        "Authorization": bridge_auth_header(bridge),
        "Content-Type": "application/octet-stream",
      }
      let response = @http.fetch(
        bridge_url(bridge, path),
        method_="POST",
        headers~,
        body=@js.any(blob),
      )
      on_done(response.status, response.text())
    } catch {
      error => on_fail(error.to_string())
    }
  })
}

// ---------------------------------------------------------------------------------------
// App state resets
// ---------------------------------------------------------------------------------------

///|
/// Forget the snapshot grant, summary, progress and error, and invalidate any in-flight picker
/// or upload callback (the signature seq moves on). The existing staged files are untouched.
fn App::reset_folder_snapshot(self : App) -> Unit {
  self.folder_seq.val = self.folder_seq.val + 1
  self.folder_grant.set(None)
  self.folder_busy.set(false)
  self.folder_uploading.set(false)
  self.folder_progress.set("")
  self.folder_error.set("")
}

///|
/// Forget the Save-to-folder panel: candidates, destination/grant, warning and results, and
/// invalidate any in-flight picker/plan/write callback. Used by `#save-cancel`, closing the
/// Files view, switching sessions, disconnect and 401.
fn App::reset_save_folder(self : App) -> Unit {
  self.save_seq.val = self.save_seq.val + 1
  self.save_open.set(false)
  self.save_candidates.set([])
  self.save_loading.set(false)
  self.save_picking.set(false)
  self.save_busy.set(false)
  self.save_grant.set(None)
  self.save_destination.set("")
  self.save_warning.set("")
  self.save_force.set(false)
  self.save_error.set("")
  self.save_result.set("")
  self.save_load_pending.val = 0
  self.save_load_artifacts.val = []
  self.save_load_changed.val = []
  self.save_load_error.val = ""
}

// ---------------------------------------------------------------------------------------
// Open a folder… (New session)
// ---------------------------------------------------------------------------------------

///|
/// Report a snapshot failure inside the summary panel (and the page notice), keeping the grant
/// so the person can retry with `#folder-snapshot-confirm`. Any uploads this attempt created
/// are deleted best-effort by the caller.
fn App::fail_folder_snapshot(self : App, message : String) -> Unit {
  self.folder_busy.set(false)
  self.folder_uploading.set(false)
  self.folder_progress.set("")
  self.folder_error.set(message)
  self.notice.set(message)
}

///|
/// Clean up the uploads a failed snapshot attempt created (best-effort `DELETE /api/uploads`),
/// then report the error. Existing staged entries are never touched.
fn App::folder_upload_abort(
  self : App,
  seq : Int32,
  created : Array[String],
  message : String,
) -> Unit {
  if self.folder_seq.val != seq {
    return
  }
  for upload_id in created {
    self.delete_upload(upload_id)
  }
  self.fail_folder_snapshot(message)
}

///|
/// `#open-folder`: ask the bridge for a snapshot grant by opening the host-owned picker. A
/// cancel changes nothing; an error is shown as a fact (`could not open the folder picker: …`).
/// No file is read or uploaded until the person confirms the summary.
fn App::open_folder_snapshot(self : App) -> Unit {
  if self.folder_busy.get() || self.creating.get() {
    return
  }
  let bridge = match self.host_bridge.get() {
    Some(found) => found
    None => {
      let fact = self.host_bridge_note.get()
      let message = if fact != "" { fact } else { bridge_unavailable_text() }
      self.fail_folder_snapshot(message)
      return
    }
  }
  let token = self.token.get()
  if token == "" {
    return
  }
  self.folder_seq.val = self.folder_seq.val + 1
  let seq = self.folder_seq.val
  self.folder_grant.set(None)
  self.folder_error.set("")
  self.folder_progress.set("Opening the folder picker…")
  self.folder_busy.set(true)
  self.folder_uploading.set(false)
  self.clear_notice()
  bridge_post_json(
    bridge,
    "/grants",
    "{\"purpose\":\"snapshot\"}",
    fn(status, body) {
      if self.folder_seq.val != seq || self.token.get() != token {
        return
      }
      if status == 200 || status == 201 {
        if bridge_cancelled(body) {
          // Cancelled at the picker: no change and no error.
          self.folder_busy.set(false)
          self.folder_progress.set("")
          return
        }
        match parse_folder_grant(body) {
          Some(grant) => {
            self.folder_busy.set(false)
            self.folder_progress.set("")
            self.folder_error.set("")
            self.folder_grant.set(Some(grant))
          }
          None => {
            self.folder_busy.set(false)
            self.folder_progress.set("")
            let message = "could not open the folder picker: the host bridge returned an unexpected answer"
            self.folder_error.set(message)
            self.notice.set(message)
          }
        }
        return
      }
      let message = picker_error_text(status, body)
      self.folder_busy.set(false)
      self.folder_progress.set("")
      self.folder_error.set(message)
      self.notice.set(message)
    },
    fn(message) {
      if self.folder_seq.val != seq || self.token.get() != token {
        return
      }
      self.folder_busy.set(false)
      self.folder_progress.set("")
      let text_value = "could not open the folder picker: could not reach the host bridge: " +
        message
      self.folder_error.set(text_value)
      self.notice.set(text_value)
    },
  )
}

///|
/// `#folder-snapshot-cancel`: close the summary and forget the grant; nothing is uploaded.
/// While the upload is running the cancel button is disabled, so this is a no-op then.
fn App::cancel_folder_snapshot(self : App) -> Unit {
  if self.folder_uploading.get() || self.creating.get() {
    return
  }
  self.reset_folder_snapshot()
  self.clear_notice()
}

///|
/// `#folder-snapshot-confirm`: read the grant's manifest, then fetch each manifest file from
/// the bridge and stage it through the existing console upload API under its relative path.
/// The confirm/cancel controls are disabled while this runs. On success the new entries are
/// appended to the existing staged list; on any failure every upload created by this attempt
/// is deleted best-effort, the error is kept in the panel, and the existing staged entries are
/// left exactly as they were. Run commands is never ticked here.
fn App::confirm_folder_snapshot(self : App) -> Unit {
  if self.folder_busy.get() || self.creating.get() {
    return
  }
  let bridge = match self.host_bridge.get() {
    Some(found) => found
    None => {
      self.fail_folder_snapshot(
        "could not snapshot the folder: " + bridge_unavailable_text(),
      )
      return
    }
  }
  let token = self.token.get()
  let grant = match self.folder_grant.get() {
    Some(found) => found
    None => return
  }
  if token == "" || grant.files == 0 {
    return
  }
  let seq = self.folder_seq.val
  self.folder_busy.set(true)
  self.folder_uploading.set(true)
  self.folder_error.set("")
  self.clear_notice()
  self.folder_progress.set("Reading the folder manifest…")
  bridge_get_json(
    bridge,
    "/grants/" + encode_component(grant.id),
    fn(status, body) {
      if self.folder_seq.val != seq || self.token.get() != token {
        return
      }
      if status != 200 {
        self.fail_folder_snapshot(
          "could not read the folder manifest: " +
          bridge_error_message(status, body),
        )
        return
      }
      match parse_folder_manifest(body) {
        None =>
          self.fail_folder_snapshot(
            "could not read the folder manifest: the host bridge returned an unexpected answer",
          )
        Some(files) =>
          if files.length() == 0 {
            self.fail_folder_snapshot(
              "could not snapshot the folder: the folder is empty",
            )
          } else {
            let created : Array[String] = []
            let entries : Array[StagedFile] = []
            self.folder_upload_next(
              bridge,
              token,
              seq,
              grant.id,
              files,
              0,
              created,
              entries,
            )
          }
      }
    },
    fn(message) {
      if self.folder_seq.val != seq || self.token.get() != token {
        return
      }
      self.fail_folder_snapshot(
        "could not read the folder manifest: could not reach the host bridge: " +
        message,
      )
    },
  )
}

///|
/// Snapshot upload step: read one manifest file from the bridge (`GET /grants/{id}/files`).
/// The bridge re-verifies the file's size/SHA-256 and answers `409` if it changed since the
/// snapshot; that sentence is shown as a fact and the attempt is cleaned up.
fn App::folder_upload_next(
  self : App,
  bridge : BridgeInfo,
  token : String,
  seq : Int32,
  grant_id : String,
  files : Array[FolderFile],
  index : Int32,
  created : Array[String],
  entries : Array[StagedFile],
) -> Unit {
  if self.folder_seq.val != seq || self.token.get() != token {
    return
  }
  if index >= files.length() {
    self.finish_folder_snapshot(entries)
    return
  }
  let file = files[index]
  self.folder_progress.set(
    snapshot_progress_text(index + 1, files.length(), file.path),
  )
  let path = "/grants/" +
    encode_component(grant_id) +
    "/files?path=" +
    encode_component(file.path)
  bridge_get_blob(
    bridge,
    path,
    fn(status, blob, body) {
      if self.folder_seq.val != seq || self.token.get() != token {
        return
      }
      if status != 200 {
        self.folder_upload_abort(
          seq,
          created,
          "could not read " +
          file.path +
          " from the folder: " +
          bridge_error_message(status, body),
        )
        return
      }
      self.folder_upload_stage(
        bridge, token, seq, grant_id, files, index, created, entries, file, blob,
      )
    },
    fn(message) {
      if self.folder_seq.val != seq || self.token.get() != token {
        return
      }
      self.folder_upload_abort(
        seq,
        created,
        "could not read " +
        file.path +
        " from the folder: could not reach the host bridge: " +
        message,
      )
    },
  )
}

///|
/// Snapshot upload step: `POST /api/uploads {name: relpath, size, sha256}` then
/// `PUT /api/uploads/{id}/content` with the bridge bytes. The manifest SHA-256 is sent so the
/// console can verify what was staged; the relative path is preserved as the staged name.
fn App::folder_upload_stage(
  self : App,
  bridge : BridgeInfo,
  token : String,
  seq : Int32,
  grant_id : String,
  files : Array[FolderFile],
  index : Int32,
  created : Array[String],
  entries : Array[StagedFile],
  file : FolderFile,
  blob : @js.Any,
) -> Unit {
  let payload = new_upload_body(file.path, file.size, sha256=file.sha256)
  request(
    "POST",
    "/api/uploads",
    token,
    Some(payload),
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.folder_seq.val != seq || self.token.get() != token {
        return
      }
      if status != 200 && status != 201 {
        self.folder_upload_abort(
          seq,
          created,
          "could not upload " +
          file.path +
          " (HTTP " +
          status.to_string() +
          "): " +
          api_error(body),
        )
        return
      }
      let upload_id = json_string(parse_json(body), "upload_id")
        .trim()
        .to_owned()
      if upload_id == "" {
        self.folder_upload_abort(
          seq,
          created,
          "could not upload " +
          file.path +
          ": the console did not return an upload id",
        )
        return
      }
      // Remember the staging id before the PUT so a failed upload is cleaned up best-effort.
      created.push(upload_id)
      put_file(
        "/api/uploads/" + encode_component(upload_id) + "/content",
        token,
        blob,
        fn(put_status, put_body) {
          if put_status == 401 {
            self.reject_token()
            return
          }
          if self.folder_seq.val != seq || self.token.get() != token {
            return
          }
          if put_status != 200 && put_status != 201 {
            self.folder_upload_abort(
              seq,
              created,
              "could not upload " +
              file.path +
              " (HTTP " +
              put_status.to_string() +
              "): " +
              api_error(put_body),
            )
            return
          }
          entries.push({
            name: file.path,
            size: file.size,
            file: blob,
            upload_id,
            state: "uploaded",
            error: "",
          })
          self.folder_upload_next(
            bridge,
            token,
            seq,
            grant_id,
            files,
            index + 1,
            created,
            entries,
          )
        },
        fn(message) {
          if self.folder_seq.val != seq || self.token.get() != token {
            return
          }
          self.folder_upload_abort(
            seq,
            created,
            "could not upload " + file.path + ": " + message,
          )
        },
      )
    },
    fn(message) {
      if self.folder_seq.val != seq || self.token.get() != token {
        return
      }
      self.folder_upload_abort(
        seq,
        created,
        "could not upload " + file.path + ": " + message,
      )
    },
  )
}

///|
/// Snapshot success: append the uploaded entries (name = relative path, `uploaded` state) to
/// the existing staged list, clear the summary panel, and clear any repository/project source
/// selection (files are a source mode of their own, exactly as with Attach files). The Run
/// commands tick is never set here; Create still requires the person's explicit tick.
fn App::finish_folder_snapshot(self : App, entries : Array[StagedFile]) -> Unit {
  let next : Array[StagedFile] = []
  for item in self.staged.get() {
    next.push(item)
  }
  for item in entries {
    next.push(item)
  }
  @resource.batch(fn() {
    if self.new_project.get() != "" {
      self.new_project.set("")
    }
    if self.new_repo_url.val != "" || self.new_repo_selected.get() {
      self.new_repo_url.val = ""
      self.new_repo_ref.val = ""
      self.new_repo_selected.set(false)
    }
    self.sync_new_form_drafts()
    self.staged.set(next)
    self.upload_progress.set("")
    self.folder_grant.set(None)
    self.folder_busy.set(false)
    self.folder_uploading.set(false)
    self.folder_progress.set("")
    self.folder_error.set("")
    self.folder_seq.val = self.folder_seq.val + 1
  })
}

// ---------------------------------------------------------------------------------------
// Save to folder… (Files view)
// ---------------------------------------------------------------------------------------

///|
/// The console download URL for one selected candidate: an artifact uses the audited artifact
/// download endpoint; a changed workspace file uses the download form of the workspace file
/// endpoint. Both are workspace-relative paths.
fn candidate_console_url(
  session_id : String,
  candidate : SaveCandidate,
) -> String {
  let base = "/api/sessions/" + encode_component(session_id)
  if candidate.kind == "artifact" {
    base + "/artifacts/" + encode_component(candidate.artifact_id)
  } else {
    base +
    "/workspace/file?path=" +
    encode_component(candidate.path) +
    "&download=1"
  }
}

///|
/// Open the Save-to-folder panel for the selected session and load its candidates from the
/// console (`GET .../artifacts` and `GET .../diff`). Clicking the button again reloads the
/// candidates while keeping the person's checks (by path), the destination and the grant.
fn App::open_save_folder(self : App) -> Unit {
  let session_id = self.selected.get()
  if session_id == "" || self.show_files.get() == false {
    return
  }
  match self.host_bridge.get() {
    Some(_) => ()
    None => return
  }
  if self.save_busy.get() || self.save_picking.get() {
    return
  }
  if !self.save_open.get() {
    self.save_open.set(true)
    self.save_grant.set(None)
    self.save_destination.set("")
    self.save_warning.set("")
    self.save_force.set(false)
    self.save_error.set("")
    self.save_result.set("")
    self.save_candidates.set([])
    self.save_load_artifacts.val = []
    self.save_load_changed.val = []
  }
  self.save_seq.val = self.save_seq.val + 1
  self.load_save_candidates(session_id)
}

///|
/// Load the two candidate sources for `session_id`. The pending counter on `App` makes the
/// pair finish once; both answers are checked against the panel's seq and the selected session
/// so a late answer for a previous session is dropped. A missing diff (404) is "no changed
/// files", not an error; any other failure is kept as a fact while the other list still shows.
fn App::load_save_candidates(self : App, session_id : String) -> Unit {
  let token = self.token.get()
  if token == "" || session_id == "" {
    return
  }
  let seq = self.save_seq.val
  self.save_loading.set(true)
  self.save_load_pending.val = 2
  self.save_load_artifacts.val = []
  self.save_load_changed.val = []
  self.save_load_error.val = ""
  self.save_error.set("")
  self.save_result.set("")
  self.save_warning.set("")
  self.save_force.set(false)
  request(
    "GET",
    "/api/sessions/" + encode_component(session_id) + "/artifacts",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.save_seq.val != seq ||
        self.files_session.get() != session_id ||
        self.selected.get() != session_id {
        return
      }
      if status == 200 {
        self.save_load_artifacts.val = parse_artifacts(body)
      } else if self.save_load_error.val == "" {
        self.save_load_error.val = "could not load artifacts (HTTP " +
          status.to_string() +
          "): " +
          api_error(body)
      }
      self.save_load_done(session_id, seq)
    },
    fn(message) {
      if self.save_seq.val != seq || self.files_session.get() != session_id {
        return
      }
      if self.save_load_error.val == "" {
        self.save_load_error.val = "could not load artifacts: " + message
      }
      self.save_load_done(session_id, seq)
    },
  )
  request(
    "GET",
    "/api/sessions/" + encode_component(session_id) + "/diff",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.save_seq.val != seq ||
        self.files_session.get() != session_id ||
        self.selected.get() != session_id {
        return
      }
      if status == 200 {
        self.save_load_changed.val = parse_changed_paths(body)
      } else if status != 404 && self.save_load_error.val == "" {
        self.save_load_error.val = "could not load the diff (HTTP " +
          status.to_string() +
          "): " +
          api_error(body)
      }
      self.save_load_done(session_id, seq)
    },
    fn(message) {
      if self.save_seq.val != seq || self.files_session.get() != session_id {
        return
      }
      if self.save_load_error.val == "" {
        self.save_load_error.val = "could not load the diff: " + message
      }
      self.save_load_done(session_id, seq)
    },
  )
}

///|
/// One candidate source answered: decrement the pending counter and, when both are in, build
/// the candidate list (preserving the previous checks by path).
fn App::save_load_done(self : App, session_id : String, seq : Int32) -> Unit {
  if self.save_seq.val != seq ||
    self.files_session.get() != session_id ||
    self.selected.get() != session_id {
    return
  }
  let pending = self.save_load_pending.val - 1
  self.save_load_pending.val = pending
  if pending > 0 {
    return
  }
  self.save_loading.set(false)
  let previous = self.save_candidates.get()
  let candidates = build_save_candidates(
    self.save_load_artifacts.val,
    self.save_load_changed.val,
    previous,
  )
  self.save_candidates.set(candidates)
  if self.save_load_error.val != "" {
    self.save_error.set(self.save_load_error.val)
  }
}

///|
/// Toggle one candidate's checkbox. A changed selection invalidates any pending overwrite
/// warning: the next confirm runs a fresh plan (nothing is auto-overwritten).
fn App::set_save_candidate(self : App, index : Int32, checked : Bool) -> Unit {
  let list = self.save_candidates.get()
  if index < 0 || index >= list.length() {
    return
  }
  let next : Array[SaveCandidate] = []
  for i, candidate in list {
    if i == index {
      next.push({
        path: candidate.path,
        kind: candidate.kind,
        artifact_id: candidate.artifact_id,
        bytes: candidate.bytes,
        checked,
      })
    } else {
      next.push(candidate)
    }
  }
  @resource.batch(fn() {
    self.save_candidates.set(next)
    self.save_warning.set("")
    self.save_force.set(false)
    self.save_error.set("")
    self.save_result.set("")
  })
}

///|
/// `#save-refresh`: reload the candidates. The destination and grant stay (they belong to the
/// bridge's folder choice); the person's checks survive by path.
fn App::refresh_save_candidates(self : App) -> Unit {
  if !self.save_open.get() || self.save_busy.get() || self.save_picking.get() {
    return
  }
  let session_id = self.selected.get()
  if session_id == "" {
    return
  }
  self.save_seq.val = self.save_seq.val + 1
  self.load_save_candidates(session_id)
}

///|
/// `#save-pick-folder`: ask the bridge for a save grant by opening the host-owned picker. A
/// cancel leaves the previous destination and state untouched; a picker error is shown as a
/// fact (`could not open the folder picker: …`). The destination name is the only folder fact
/// shown; no path is ever displayed or stored in a URL.
fn App::pick_save_folder(self : App) -> Unit {
  if self.save_busy.get() || self.save_picking.get() {
    return
  }
  let bridge = match self.host_bridge.get() {
    Some(found) => found
    None => {
      self.save_error.set(bridge_unavailable_text())
      return
    }
  }
  if self.selected.get() == "" {
    return
  }
  self.save_seq.val = self.save_seq.val + 1
  let seq = self.save_seq.val
  self.save_picking.set(true)
  bridge_post_json(
    bridge,
    "/grants",
    "{\"purpose\":\"save\"}",
    fn(status, body) {
      if self.save_seq.val != seq {
        return
      }
      self.save_picking.set(false)
      if status == 200 || status == 201 {
        if bridge_cancelled(body) {
          // Cancelled at the picker: no change and no error.
          return
        }
        match parse_bridge_grant(body) {
          Some(grant) => {
            self.save_grant.set(Some(grant))
            self.save_destination.set(grant.name)
            self.save_warning.set("")
            self.save_force.set(false)
            self.save_error.set("")
            self.save_result.set("")
          }
          None =>
            self.save_error.set(
              "could not open the folder picker: the host bridge returned an unexpected answer",
            )
        }
        return
      }
      self.save_error.set(picker_error_text(status, body))
    },
    fn(message) {
      if self.save_seq.val != seq {
        return
      }
      self.save_picking.set(false)
      self.save_error.set(
        "could not open the folder picker: could not reach the host bridge: " +
        message,
      )
    },
  )
}

///|
/// `#save-cancel`: close the panel and forget the grant/destination and every draft. Disabled
/// while a write is in flight.
fn App::cancel_save_folder(self : App) -> Unit {
  if self.save_busy.get() {
    return
  }
  self.reset_save_folder()
}

///|
/// `#save-confirm` (`force=false`) or `#save-confirm-overwrite` (`force=true`): fetch the
/// selected console bytes, plan (normal path) or write with `confirm=1` (after an explicit
/// overwrite confirmation), then report written/failed files. Nothing is exported until this
/// action; `force=true` is only reachable after the person pressed Overwrite and save.
fn App::save_run(self : App, force : Bool) -> Unit {
  if self.save_busy.get() || self.save_picking.get() {
    return
  }
  let bridge = match self.host_bridge.get() {
    Some(found) => found
    None => {
      self.save_error.set(bridge_unavailable_text())
      return
    }
  }
  let grant = match self.save_grant.get() {
    Some(found) => found
    None => {
      self.save_error.set("Choose a destination folder first.")
      return
    }
  }
  let session_id = self.selected.get()
  let token = self.token.get()
  if session_id == "" || token == "" {
    return
  }
  let chosen = selected_save_candidates(self.save_candidates.get())
  if chosen.length() == 0 {
    self.save_error.set("Select at least one file to save.")
    return
  }
  let seq = self.save_seq.val
  self.save_busy.set(true)
  self.save_error.set("")
  self.save_result.set("")
  self.save_warning.set("")
  self.save_force.set(false)
  let blobs : Array[@js.Any] = []
  let paths : Array[String] = []
  let skipped : Array[String] = []
  self.save_fetch_next(
    bridge, token, session_id, grant, seq, chosen, force, 0, blobs, paths, skipped,
  )
}

///|
/// Fetch one selected file's bytes from the console (artifact download or workspace-file
/// download). A changed workspace file that is now 404/deleted is skipped with a fact; any
/// other failure keeps the panel and reports the error. `blobs`/`paths`/`skipped` are parallel
/// accumulators for the write phase.
fn App::save_fetch_next(
  self : App,
  bridge : BridgeInfo,
  token : String,
  session_id : String,
  grant : BridgeGrant,
  seq : Int32,
  chosen : Array[SaveCandidate],
  force : Bool,
  index : Int32,
  blobs : Array[@js.Any],
  paths : Array[String],
  skipped : Array[String],
) -> Unit {
  if self.save_seq.val != seq || self.token.get() != token {
    return
  }
  if index >= chosen.length() {
    self.save_after_fetch(
      bridge, token, session_id, grant, seq, force, paths, blobs, skipped,
    )
    return
  }
  let candidate = chosen[index]
  let url = candidate_console_url(session_id, candidate)
  fetch_blob(
    url,
    token,
    fn(status, blob, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.save_seq.val != seq || self.token.get() != token {
        return
      }
      if status == 200 {
        blobs.push(blob)
        paths.push(candidate.path)
        self.save_fetch_next(
          bridge,
          token,
          session_id,
          grant,
          seq,
          chosen,
          force,
          index + 1,
          blobs,
          paths,
          skipped,
        )
        return
      }
      if status == 404 && candidate.kind == "changed" {
        // A diff can name a file the workspace no longer has: that is a fact, not a failure.
        skipped.push(candidate.path)
        self.save_fetch_next(
          bridge,
          token,
          session_id,
          grant,
          seq,
          chosen,
          force,
          index + 1,
          blobs,
          paths,
          skipped,
        )
        return
      }
      self.save_busy.set(false)
      let skipped_text = save_result_text([], skipped)
      self.save_result.set(
        if skipped_text == "" {
          "No files were written."
        } else {
          skipped_text
        },
      )
      self.save_error.set(
        "could not fetch " +
        candidate.path +
        " from the console (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      if self.save_seq.val != seq || self.token.get() != token {
        return
      }
      self.save_busy.set(false)
      let skipped_text = save_result_text([], skipped)
      self.save_result.set(
        if skipped_text == "" {
          "No files were written."
        } else {
          skipped_text
        },
      )
      self.save_error.set(
        "could not fetch " + candidate.path + " from the console: " + message,
      )
    },
  )
}

///|
/// All console bytes are fetched: if nothing remains (every selected changed file was deleted),
/// report that fact and write nothing; otherwise plan (normal path) or write with `confirm=1`
/// (the person pressed Overwrite and save).
fn App::save_after_fetch(
  self : App,
  bridge : BridgeInfo,
  token : String,
  session_id : String,
  grant : BridgeGrant,
  seq : Int32,
  force : Bool,
  paths : Array[String],
  blobs : Array[@js.Any],
  skipped : Array[String],
) -> Unit {
  if paths.length() == 0 {
    // Every selected changed file was deleted since the diff was written: that is a fact, not
    // a failure; report the skip and send no plan or write.
    self.save_busy.set(false)
    let skipped_text = save_result_text([], skipped)
    self.save_result.set(
      if skipped_text == "" {
        "No files were written."
      } else {
        "No files were written. " + skipped_text
      },
    )
    self.save_error.set("")
    return
  }
  if force {
    self.save_write_next(
      bridge,
      token,
      session_id,
      grant,
      seq,
      paths,
      blobs,
      1,
      0,
      [],
      [],
      skipped,
    )
    return
  }
  self.save_plan_then_write(
    bridge, token, session_id, grant, seq, paths, blobs, skipped,
  )
}

///|
/// Ask the bridge for a plan (`POST /grants/{id}/plan {paths}`). The plan writes nothing.
/// `requires_confirmation` shows the overwrite / changed-since-snapshot facts and waits for an
/// explicit Overwrite and save; otherwise the write starts with `confirm=0`.
fn App::save_plan_then_write(
  self : App,
  bridge : BridgeInfo,
  token : String,
  session_id : String,
  grant : BridgeGrant,
  seq : Int32,
  paths : Array[String],
  blobs : Array[@js.Any],
  skipped : Array[String],
) -> Unit {
  bridge_post_json(
    bridge,
    "/grants/" + encode_component(grant.id) + "/plan",
    save_plan_body(paths),
    fn(status, body) {
      if self.save_seq.val != seq || self.token.get() != token {
        return
      }
      if status != 200 {
        self.save_busy.set(false)
        let skipped_text = save_result_text([], skipped)
        self.save_result.set(
          if skipped_text == "" {
            "No files were written."
          } else {
            skipped_text
          },
        )
        self.save_error.set(
          "could not check the destination: " +
          bridge_error_message(status, body),
        )
        return
      }
      match parse_save_plan(body) {
        None => {
          self.save_busy.set(false)
          let skipped_text = save_result_text([], skipped)
          self.save_result.set(
            if skipped_text == "" {
              "No files were written."
            } else {
              skipped_text
            },
          )
          self.save_error.set(
            "could not check the destination: the host bridge returned an unexpected plan",
          )
        }
        Some(plan) =>
          if plan.requires_confirmation {
            self.save_busy.set(false)
            let warning = save_warning_text(plan)
            self.save_warning.set(
              if warning == "" {
                "The destination needs confirmation."
              } else {
                warning
              },
            )
            self.save_force.set(true)
            self.save_result.set(save_result_text([], skipped))
            self.save_error.set("")
          } else {
            self.save_write_next(
              bridge,
              token,
              session_id,
              grant,
              seq,
              paths,
              blobs,
              0,
              0,
              [],
              [],
              skipped,
            )
          }
      }
    },
    fn(message) {
      if self.save_seq.val != seq || self.token.get() != token {
        return
      }
      self.save_busy.set(false)
      let skipped_text = save_result_text([], skipped)
      self.save_result.set(
        if skipped_text == "" {
          "No files were written."
        } else {
          skipped_text
        },
      )
      self.save_error.set(
        "could not check the destination: could not reach the host bridge: " +
        message,
      )
    },
  )
}

///|
/// Write selected files one at a time (`POST /grants/{id}/files?path=...&confirm=...`, raw
/// bytes). A `409` stops the run and re-plans to show the warning for an explicit overwrite
/// (never an automatic retry); other per-file failures are collected so the report says which
/// files were written and which failed. Success closes the panel and says `Saved N file(s) to
/// <name>`; any failure keeps the panel and the destination.
fn App::save_write_next(
  self : App,
  bridge : BridgeInfo,
  token : String,
  session_id : String,
  grant : BridgeGrant,
  seq : Int32,
  paths : Array[String],
  blobs : Array[@js.Any],
  confirm : Int32,
  index : Int32,
  written : Array[String],
  failures : Array[SaveFailure],
  skipped : Array[String],
) -> Unit {
  if self.save_seq.val != seq || self.token.get() != token {
    return
  }
  if index >= paths.length() {
    if failures.length() == 0 {
      self.finish_save_success(seq, written, grant.name, skipped)
      return
    }
    self.save_busy.set(false)
    let result = save_result_text(written, skipped)
    self.save_result.set(
      if result == "" {
        "No files were written."
      } else {
        result
      },
    )
    self.save_error.set(save_failure_text(failures))
    return
  }
  let path = paths[index]
  let blob = blobs[index]
  let confirm_text = if confirm == 1 { "1" } else { "0" }
  let write_path = "/grants/" +
    encode_component(grant.id) +
    "/files?path=" +
    encode_component(path) +
    "&confirm=" +
    confirm_text
  bridge_post_blob(
    bridge,
    write_path,
    blob,
    fn(status, body) {
      if self.save_seq.val != seq || self.token.get() != token {
        return
      }
      if status == 200 {
        written.push(path)
        self.save_write_next(
          bridge,
          token,
          session_id,
          grant,
          seq,
          paths,
          blobs,
          confirm,
          index + 1,
          written,
          failures,
          skipped,
        )
        return
      }
      let message = if status == 409 {
        api_error(body)
      } else {
        bridge_error_message(status, body)
      }
      failures.push({ path, message, })
      if status == 409 {
        self.save_conflict_replan(
          bridge, token, grant, seq, index, body, paths, written, failures, skipped,
        )
        return
      }
      if status == 401 || status == 403 {
        // A bridge auth/refusal failure cannot be fixed by confirming an overwrite: stop here.
        self.save_busy.set(false)
        let result = save_result_text(written, skipped)
        self.save_result.set(
          if result == "" {
            "No files were written."
          } else {
            result
          },
        )
        self.save_error.set(save_failure_text(failures))
        return
      }
      // A per-file refusal (too large, bad target, ...): keep going so the report covers every
      // selected file that was attempted.
      self.save_write_next(
        bridge,
        token,
        session_id,
        grant,
        seq,
        paths,
        blobs,
        confirm,
        index + 1,
        written,
        failures,
        skipped,
      )
    },
    fn(message) {
      if self.save_seq.val != seq || self.token.get() != token {
        return
      }
      failures.push({
        path,
        message: "could not reach the host bridge: " + message,
      })
      self.save_busy.set(false)
      let result = save_result_text(written, skipped)
      self.save_result.set(
        if result == "" {
          "No files were written."
        } else {
          result
        },
      )
      self.save_error.set(save_failure_text(failures))
    },
  )
}

///|
/// A write returned `409` (an overwrite or changed-since-snapshot conflict, or a target that
/// appeared between plan and write). Stop writing, re-plan the remaining paths, and show the
/// overwrite / changed-since-snapshot facts so the person can press Overwrite and save. The
/// `409` body's own conflict lists are folded into the warning if the re-plan does not mention
/// the same path.
fn App::save_conflict_replan(
  self : App,
  bridge : BridgeInfo,
  token : String,
  grant : BridgeGrant,
  seq : Int32,
  index : Int32,
  conflict_body : String,
  paths : Array[String],
  written : Array[String],
  failures : Array[SaveFailure],
  skipped : Array[String],
) -> Unit {
  let conflict_plan = match parse_save_plan(conflict_body) {
    Some(plan) => plan
    None => { overwrites: [], changed: [], requires_confirmation: true, }
  }
  let remaining : Array[String] = []
  for i in index..<paths.length() {
    remaining.push(paths[i])
  }
  let base_warning = save_warning_text(conflict_plan)
  let fallback_warning = if base_warning != "" {
    base_warning
  } else {
    "The destination changed while saving; confirm to overwrite."
  }
  let finish = fn(plan_opt : SavePlan?) {
    let plan = match plan_opt {
      Some(found) =>
        {
          overwrites: merge_paths(conflict_plan.overwrites, found.overwrites),
          changed: merge_paths(conflict_plan.changed, found.changed),
          requires_confirmation: true,
        }
      None => conflict_plan
    }
    let warning = save_warning_text(plan)
    self.save_busy.set(false)
    self.save_force.set(true)
    self.save_warning.set(
      if warning == "" {
        fallback_warning
      } else {
        warning
      },
    )
    let result = save_result_text(written, skipped)
    self.save_result.set(
      if result == "" {
        "No files were written."
      } else {
        result
      },
    )
    self.save_error.set(save_failure_text(failures))
  }
  bridge_post_json(
    bridge,
    "/grants/" + encode_component(grant.id) + "/plan",
    save_plan_body(remaining),
    fn(status, body) {
      if self.save_seq.val != seq || self.token.get() != token {
        return
      }
      if status == 200 {
        finish(parse_save_plan(body))
      } else {
        finish(None)
      }
    },
    fn(_message) {
      if self.save_seq.val != seq || self.token.get() != token {
        return
      }
      finish(None)
    },
  )
}

///|
/// Export success: close the panel and forget the grant/destination, then show the confirming
/// notice `Saved N file(s) to <name>` (with a skipped suffix only when a deleted changed file
/// was left out).
fn App::finish_save_success(
  self : App,
  seq : Int32,
  written : Array[String],
  destination : String,
  skipped : Array[String],
) -> Unit {
  if self.save_seq.val != seq {
    return
  }
  let message = "Saved " +
    written.length().to_string() +
    " file(s) to " +
    destination +
    (if skipped.length() > 0 {
      "; skipped " +
      skipped.length().to_string() +
      " file(s) no longer in the workspace"
    } else {
      ""
    })
  self.reset_save_folder()
  self.say(message, ok=true)
}

// ---------------------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------------------

///|
/// Whether the Open-a-folder summary/error panel should be shown: on a grant (the summary) or
/// while a picker/upload error is waiting to be read. The picker itself only disables the
/// button and shows its "Opening…" progress, so no summary panel exists before a grant.
fn folder_panel_visible(app : App) -> Bool {
  match app.folder_grant.get() {
    Some(_) => true
    None => app.folder_error.get() != ""
  }
}

///|
/// The grant summary body of the Open-a-folder panel: name/counts, empty/skipped facts and
/// the Freehand statement. Mounted only while a grant is present; every part is reactive so
/// a replacement grant patches the existing panel.
fn folder_grant_details(app : App) -> DomNode {
  let grant = fn() {
    match app.folder_grant.get() {
      Some(found) => found
      None =>
        {
          id: "",
          name: "",
          files: 0,
          bytes: 0.0,
          skipped: [],
          truncated: false,
        }
    }
  }
  let files = fn() { grant().files }
  let skipped = fn() { grant().skipped }
  let skipped_lines = fn() { skipped_entry_lines(grant().skipped) }
  fragment([
    p(id="folder-summary", class=snapshot_summary_class()) <| [
      reactive_text(fn() {
        let current = grant()
        snapshot_summary_text(
          current.files,
          current.bytes,
          current.skipped.length(),
        )
      }),
    ],
    show(fn() { files() == 0 }, fn() {
      p(id="folder-empty", class=panel_hint_class()) <| [
        text("The folder is empty"),
      ]
    }),
    show(fn() { skipped().length() > 0 }, fn() {
      ul(id="folder-skipped", class=snapshot_skipped_class()) <| [
        index_each(skipped_lines, fn(line, index) {
          li(
            class=snapshot_skipped_item_class(),
            dyn_attrs=[
              (
                "data-kind",
                attr_dynamic(fn() {
                  let current = skipped()
                  if index >= 0 && index < current.length() {
                    current[index].kind
                  } else {
                    ""
                  }
                }),
              ),
            ],
          ) <| [
            reactive_text(line),
          ]
        }),
      ]
    }),
    show(fn() { grant().truncated }, fn() {
      p(id="folder-skipped-truncated", class=panel_hint_class()) <| [
        text("The skipped list is truncated; only the first entries are shown."),
      ]
    }),
    p(id="folder-freehand", class=panel_hint_class()) <| [
      text(snapshot_freehand_text()),
    ],
  ])
}

///|
/// The New-session **Open a folder…** summary panel: folder name, summary line, skipped list
/// (bounded scroll; path — reason), the Freehand statement, progress and error lines, and the
/// explicit Snapshot/Cancel actions. Empty folders disable confirm and say so. The panel's
/// body reads the grant/busy/progress/error signals only inside reactive callbacks, so a
/// picker answer or upload progress patches the mounted panel in place.
fn folder_snapshot_panel(app : App) -> DomNode {
  let grant = fn() { app.folder_grant.get() }
  let busy = fn() { app.folder_busy.get() }
  let uploading = fn() { app.folder_uploading.get() }
  let creating = fn() { app.creating.get() }
  let error = fn() { app.folder_error.get() }
  let progress = fn() { app.folder_progress.get() }
  let has_grant = fn() {
    match grant() {
      Some(_) => true
      None => false
    }
  }
  div(
    id="folder-snapshot",
    class=snapshot_panel_class(),
    dyn_attrs=[
      (
        "data-busy",
        attr_dynamic(fn() { if busy() { "true" } else { "false" } }),
      ),
    ],
  ) <| [
    div(class=snapshot_head_class()) <| [
      span(id="folder-name", class=snapshot_name_class()) <| [
        reactive_text(fn() {
          match grant() {
            Some(found) => found.name
            None => "Choose a folder"
          }
        }),
      ],
    ],
    show(has_grant, fn() { folder_grant_details(app) }),
    show(fn() { !has_grant() && busy() }, fn() {
      p(class=panel_hint_class()) <| [
        text("Waiting for the folder picker…"),
      ]
    }),
    show(fn() { progress() != "" }, fn() {
      p(id="folder-progress", class=panel_hint_class()) <| [
        reactive_text(progress),
      ]
    }),
    show(fn() { error() != "" }, fn() {
      p(id="folder-error", class=notice_class(false)) <| [
        reactive_text(error),
      ]
    }),
    div(class=snapshot_actions_class()) <| [
      show(has_grant, fn() {
        reactive_button(
          "folder-snapshot-confirm",
          fn() { snapshot_confirm_class() },
          fn() {
            match grant() {
              Some(found) => snapshot_confirm_label(found.files)
              None => "Snapshot"
            }
          },
          fn() {
            match grant() {
              Some(found) => found.files == 0 || busy() || creating()
              None => true
            }
          },
          fn() { app.confirm_folder_snapshot() },
          title=fn() {
            match grant() {
              Some(found) =>
                if found.files == 0 {
                  "The folder is empty"
                } else if busy() {
                  "Reading the folder…"
                } else {
                  "Upload the folder's files as session sources"
                }
              None => "The folder is empty"
            }
          },
        )
      }),
      reactive_button(
        "folder-snapshot-cancel",
        fn() { snapshot_cancel_class() },
        fn() { "Cancel" },
        fn() { uploading() || creating() },
        fn() { app.cancel_folder_snapshot() },
      ),
    ],
  ]
}

///|
/// The Save-to-folder panel: candidate checkboxes (artifacts first, then changed files), the
/// destination chooser and line, overwrite/changed warning, result/error facts, and the
/// Save / Overwrite and save / Cancel actions. Every value is rendered as text.
fn save_candidate_row(
  app : App,
  index : Int32,
  candidate : SaveCandidate,
  interactive_disabled : () -> Bool,
) -> DomNode {
  let kind_text = if candidate.kind == "artifact" {
    "artifact"
  } else {
    "changed file"
  }
  li(
    class=save_candidate_class(candidate.checked),
    dyn_attrs=[
      ("data-path", attr_static(candidate.path)),
      ("data-kind", attr_static(candidate.kind)),
    ],
  ) <| [
    input(
      id="save-file-" + index.to_string(),
      class=save_check_class(),
      type_="checkbox",
      checked=candidate.checked,
      dyn_attrs=[
        ("disabled", attr_dynamic_bool(interactive_disabled)),
        ("aria-label", attr_static("Save " + candidate.path)),
      ],
      on=events().change(fn(ev) {
        let value = ev.target().as_any()._get("checked").to_string()
        app.set_save_candidate(index, value == "true")
      }),
    ),
    label(
      for_="save-file-" + index.to_string(),
      class=save_candidate_label_class(),
    ) <| [
      span(class=save_candidate_path_class()) <| [
        text(candidate.path),
      ],
      span(class=file_kind_class()) <| [
        text(kind_text),
      ],
    ],
  ]
}

///|
/// The Files view's Save-to-folder panel. Its candidates, checks, destination, overwrite
/// warning/result/error and button states are reactive, so a candidate toggle, picker answer or
/// plan result patches the same `#save-folder-panel` in place.
fn save_folder_panel(app : App) -> DomNode {
  let bridge_present = fn() {
    match app.host_bridge.get() {
      Some(_) => true
      None => false
    }
  }
  let candidates = fn() { app.save_candidates.get() }
  let selected_count = fn() { selected_save_paths(candidates()).length() }
  let loading = fn() { app.save_loading.get() }
  let picking = fn() { app.save_picking.get() }
  let busy = fn() { app.save_busy.get() }
  let interactive_disabled = fn() { busy() || picking() }
  let destination = fn() { app.save_destination.get() }
  let has_destination = fn() {
    match app.save_grant.get() {
      Some(_) => true
      None => false
    }
  }
  let warning = fn() { app.save_warning.get() }
  let force = fn() { app.save_force.get() }
  let error = fn() { app.save_error.get() }
  let result = fn() { app.save_result.get() }
  let save_disabled = fn() {
    interactive_disabled() ||
    !has_destination() ||
    selected_count() == 0 ||
    loading() ||
    force()
  }
  let save_title = fn() {
    if !has_destination() {
      "Choose a destination folder first"
    } else if selected_count() == 0 {
      "Select at least one file"
    } else if loading() {
      "Loading files…"
    } else if force() {
      "Confirm the overwrite warning first"
    } else {
      "Save the selected files to the destination folder"
    }
  }
  let children : Array[DomNode] = [
    div(class=save_panel_head_class()) <| [
      span(id="save-panel-title", class=save_panel_title_class()) <| [
        text("Save to folder"),
      ],
      div(class=save_panel_actions_class()) <| [
        action_button(
          "save-refresh",
          cancel_button_class(),
          fn() { "Refresh" },
          fn() { interactive_disabled() || loading() || !bridge_present() },
          fn() { app.refresh_save_candidates() },
          title=fn() { "Reload artifacts and changed workspace files" },
        ),
        action_button(
          "save-pick-folder",
          cancel_button_class(),
          fn() { "Choose folder…" },
          fn() { interactive_disabled() || !bridge_present() },
          fn() { app.pick_save_folder() },
          title=fn() {
            "Choose the destination folder on this host with the native picker"
          },
        ),
      ],
    ],
    p(id="save-freehand", class=panel_hint_class()) <| [
      text(save_freehand_text()),
    ],
    state_hint(
      "save-loading",
      fn() { loading() && candidates().length() == 0 },
      fn() { "Loading artifacts and changed files…" },
      class_=panel_hint_class(),
    ),
    state_hint(
      "save-empty",
      fn() { candidates().length() == 0 && !loading() },
      fn() {
        "Nothing to save yet — pin or produce an artifact, or change workspace files."
      },
      class_=panel_hint_class(),
    ),
    card_list(
      "save-candidates",
      save_candidates_class(),
      fn() { candidates().length() > 0 },
      candidates,
      fn(candidate, index) {
        save_candidate_row(app, index, candidate, interactive_disabled)
      },
    ),
    div(class=save_dest_row_class()) <| [
      span(id="save-destination", class=save_destination_class()) <| [
        reactive_text(fn() { save_destination_text(destination()) }),
      ],
      show(picking, fn() {
        span(class=panel_hint_class()) <| [
          text("Waiting for the folder picker…"),
        ]
      }),
    ],
    dynamic_hint(
      "save-warning",
      save_warning_class(),
      fn() { warning() != "" },
      warning,
    ),
    dynamic_hint(
      "save-result",
      panel_hint_class(),
      fn() { result() != "" },
      result,
    ),
    dynamic_hint(
      "save-error",
      notice_class(false),
      fn() { error() != "" },
      error,
    ),
    div(class=save_actions_class()) <| [
      action_button(
        "save-confirm",
        save_action_create_class(),
        fn() { save_confirm_label(selected_count()) },
        save_disabled,
        fn() { app.save_run(false) },
        title=save_title,
      ),
      show(force, fn() {
        action_button(
          "save-confirm-overwrite",
          save_action_create_class(),
          fn() { "Overwrite and save" },
          fn() {
            interactive_disabled() ||
            !has_destination() ||
            selected_count() == 0
          },
          fn() { app.save_run(true) },
          title=fn() {
            "Write the selected files, overwriting the existing targets"
          },
        )
      }),
      action_button(
        "save-cancel",
        save_action_cancel_class(),
        fn() { "Cancel" },
        busy,
        fn() { app.cancel_save_folder() },
      ),
    ],
  ]
  div(id="save-folder-panel", class=save_folder_panel_class()) <| children
}
