///|
/// Session file I/O on the browser side (ADR 0031, P0): attachments on the New-session form
/// and the Files view (Sources | Workspace | Outputs | Diff) of a session.
///
/// Everything here follows the same rules as `main.mbt`: the API and every file are untrusted,
/// so values are rendered through `text()` (never as HTML), bytes are fetched with the bearer
/// token in an `Authorization` header (never in a URL), and a download is a blob URL plus a
/// temporary `<a download>` click. The server owns every policy decision (paths, preview
/// allow-list, size limits, read-only workspace); this file only presents what it answers.
///
/// Screens and states are signals on `App`; the helpers below are pure where they can be, so
/// the parsers and formatting live in `files_wbtest.mbt` and the wiring in
/// `ui/test/wire.test.mjs`.

// ---------------------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------------------

///|
/// One file chosen in the New form. `file` is the browser `File` object (a `Blob`), kept so the
/// PUT body can be the bytes themselves; `upload_id` is the staging id once `POST /api/uploads`
/// answered; `state` is `"ready"`, `"uploading"`, `"uploaded"` or `"failed"`.
struct StagedFile {
  name : String
  size : Double
  file : @js.Any
  upload_id : String
  state : String
  error : String
}

///|
/// One row of `GET /api/sessions/{id}/sources`. `path` is the workspace-relative seed path
/// (`sources/<relpath>`); the bytes live behind the per-source content endpoint.
struct SourceInfo {
  id : String
  title : String
  path : String
  bytes : Double
  original_name : String
  kind : String
  /// P1b git sources: the sanitized repository URL, requested ref ("" when none) and resolved
  /// 40-hex commit. Upload sources leave these empty.
  url : String
  git_ref : String
  commit : String
}

///|
/// One row of the bounded workspace tree.
struct WorkspaceEntry {
  path : String
  kind : String
  bytes : Double
}

///|
/// `GET /api/sessions/{id}/workspace`: the working copy when the session has started, else the
/// seed, plus whether the host has written a diff and whether the listing was cut short.
struct WorkspaceTree {
  root : String
  running : Bool
  diff : Bool
  entries : Array[WorkspaceEntry]
  skipped : Array[String]
  truncated : Bool
}

///|
/// One video-free deliverable from `GET /api/sessions/{id}/artifacts`: an output collected from
/// `outputs/` or a workspace file the person kept. `path` is workspace-relative.
struct ArtifactInfo {
  id : String
  title : String
  path : String
  bytes : Double
  from : String
  created_at : String
}

///|
/// What the preview pane is showing. `kind` is `"none"`, `"loading"`, `"text"`, `"image"`,
/// `"info"` (a download-only or too-large notice) or `"error"`; `origin` is `"workspace"` or
/// `"artifact"` so the Download (and for workspace files the Keep) action knows what to call.
struct PreviewState {
  kind : String
  title : String
  path : String
  origin : String
  artifact_id : String
  text : String
  src : String
  message : String
}

///|
fn empty_preview() -> PreviewState {
  {
    kind: "none",
    title: "",
    path: "",
    origin: "",
    artifact_id: "",
    text: "",
    src: "",
    message: "",
  }
}

// ---------------------------------------------------------------------------------------
// Static copy
// ---------------------------------------------------------------------------------------

///|
/// The one-line explanation shown wherever file sources are unavailable (the console's
/// `GET /api/host` reported `files: false`: a backend without a shared state root, or
/// Kubernetes without `LIMES_LAUNCHER_STATE_PVC`).
fn files_unavailable_text() -> String {
  "File sources are not available on this console; Kubernetes needs shared session storage."
}

///|
/// The explanation under "Run commands", by state: files attached with the box unticked need
/// an explicit tick; a ticked box says what it grants; without files the default is explained.
fn shell_hint_for(files_attached : Bool, allow_shell : Bool) -> String {
  if files_attached {
    if allow_shell {
      "Run commands is on: files are read through shell commands; the agent works in a throwaway copy."
    } else {
      "Files are read through shell commands; tick Run commands to continue, or remove the files. The agent works in a throwaway copy."
    }
  } else {
    "Off by default: the agent cannot run shell commands in a tool-first session."
  }
}

///|
/// Whether the form is blocked because a selected source needs a shell grant the person has not
/// ticked. Selecting files, a repository or a project never grants shell on its own: it is an
/// explicit person decision. (`source_needs_shell_grant` is the P1b name for the same test;
/// this one stays for the files-only callers and tests.)
fn files_need_shell_grant(files_attached : Bool, allow_shell : Bool) -> Bool {
  files_attached && !allow_shell
}

///|
/// The refusal shown if a Create is tried (Ctrl/⌘+Enter or a programmatic click) while files
/// are attached and Run commands is unticked. The form stays as it is.
fn shell_consent_error() -> String {
  "Files are read through shell commands: tick Run commands to continue, or remove the files."
}

// ---------------------------------------------------------------------------------------
// Pure parsing and formatting
// ---------------------------------------------------------------------------------------

///|
/// Whether `GET /api/host` says this console can serve file sources.
fn parse_host_files(body : String) -> Bool {
  json_bool(parse_json(body), "files")
}

///|
/// The last component of a `/`-separated path, ignoring trailing slashes.
fn path_basename(path : String) -> String {
  let trimmed = path.trim_end(chars="/").to_owned()
  if trimmed == "" {
    return ""
  }
  let parts = trimmed.split("/").to_array()
  parts[parts.length() - 1].to_owned()
}

///|
/// The lowercase extension of a path (`""` when there is none).
fn file_extension(path : String) -> String {
  let base = path_basename(path)
  let parts = base.split(".").to_array()
  if parts.length() < 2 {
    ""
  } else {
    parts[parts.length() - 1].to_owned().to_lower()
  }
}

///|
/// Whether the preview should be fetched as an image blob. Mirrors the server's preview
/// allow-list: only raster images are previewed as bytes; everything else is read as text (and
/// the server turns a non-text file into `415`, which the pane reports as download-only).
fn is_image_path(path : String) -> Bool {
  let ext = file_extension(path)
  ext == "png" || ext == "jpg" || ext == "jpeg" || ext == "gif" || ext == "webp"
}

///|
/// A human-readable size (`512 B`, `1.5 KB`, `2.0 MB`).
fn size_text(bytes : Double) -> String {
  if bytes < 1024.0 {
    bytes.to_int().to_string() + " B"
  } else if bytes < 1048576.0 {
    one_decimal(bytes / 1024.0) + " KB"
  } else if bytes < 1073741824.0 {
    one_decimal(bytes / 1048576.0) + " MB"
  } else {
    one_decimal(bytes / 1073741824.0) + " GB"
  }
}

///|
fn one_decimal(value : Double) -> String {
  let tenths = (value * 10.0 + 0.5).to_int()
  (tenths / 10).to_string() + "." + (tenths % 10).to_string()
}

///|
/// Format Unix seconds as `YYYY-MM-DD HH:MM UTC` (the store records `created_at` as Unix
/// seconds; `sources.json` and the API carry the integer, not an ISO string).
fn epoch_text(seconds : Int64) -> String {
  let days = if seconds >= 0L {
    seconds / 86400L
  } else {
    (seconds - 86399L) / 86400L
  }
  let rem = seconds - days * 86400L
  let hour = rem / 3600L
  let minute = rem % 3600L / 60L
  // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
  let z = days + 719468L
  let era = if z >= 0L { z / 146097L } else { (z - 146096L) / 146097L }
  let doe = z - era * 146097L
  let yoe = (doe - doe / 1460L + doe / 36524L - doe / 146096L) / 365L
  let y = yoe + era * 400L
  let doy = doe - (365L * yoe + yoe / 4L - yoe / 100L)
  let mp = (5L * doy + 2L) / 153L
  let day = doy - (153L * mp + 2L) / 5L + 1L
  let month = mp + (if mp < 10L { 3L } else { -9L })
  let year = y + (if month <= 2L { 1L } else { 0L })
  pad4(year) +
  "-" +
  pad2(month) +
  "-" +
  pad2(day) +
  " " +
  pad2(hour) +
  ":" +
  pad2(minute) +
  " UTC"
}

///|
fn pad2(value : Int64) -> String {
  if value >= 0L && value < 10L {
    "0" + value.to_string()
  } else {
    value.to_string()
  }
}

///|
fn pad4(value : Int64) -> String {
  let text = value.to_string()
  if text.length() >= 4 {
    text
  } else if text.length() == 3 {
    "0" + text
  } else if text.length() == 2 {
    "00" + text
  } else {
    "000" + text
  }
}

///|
/// A row's `created_at`: Unix seconds become `YYYY-MM-DD HH:MM UTC`; a string value (a newer
/// console sending ISO-8601) is shown as sent, and anything else is blank.
fn created_at_text(row : Json) -> String {
  time_field_text(row, "created_at")
}

///|
/// The chip's short state word for one staged file.
fn staged_state_text(state : String) -> String {
  if state == "uploading" {
    "uploading…"
  } else if state == "uploaded" {
    "uploaded"
  } else if state == "failed" {
    "upload failed"
  } else {
    "ready"
  }
}

///|
/// The row/indicator text for the workspace root: whether the listing came from the working
/// copy (`work`) or the seed, and whether the session is still running.
fn workspace_root_text(tree : WorkspaceTree) -> String {
  if tree.root == "seed" {
    "seed copy — the session has not started yet"
  } else if tree.running {
    "working copy — session is running"
  } else {
    "working copy — session is not running"
  }
}

///|
/// The label on an artifact card saying where the deliverable came from.
fn artifact_from_text(from : String) -> String {
  if from == "pinned" {
    "kept from workspace"
  } else if from == "outputs" {
    "from outputs/"
  } else if from == "declared" {
    "declared by the agent"
  } else {
    from
  }
}

///|
/// `POST /api/uploads` body: the relative name and the exact byte size the two-step upload will
/// send. A browser-picked file has no digest yet, so `sha256` is omitted there and the server
/// records the digest on finish; a bridge snapshot already knows the manifest SHA-256 and sends
/// it so the console verifies what was staged (`{name,size,sha256}`).
fn new_upload_body(
  name : String,
  size : Double,
  sha256~ : String = "",
) -> String {
  let entries : Array[(String, Json)] = [
    ("name", Json::string(name)),
    ("size", Json::number(size)),
  ]
  if sha256 != "" {
    entries.push(("sha256", Json::string(sha256)))
  }
  Json::object(Map::Map(entries)).stringify()
}

///|
/// `POST /api/sessions/{id}/artifacts` body: the workspace-relative path to keep.
fn pin_body(path : String) -> String {
  let entries : Array[(String, Json)] = [("path", Json::string(path))]
  Json::object(Map::Map(entries)).stringify()
}

///|
/// One `Source` row; any missing or mistyped field becomes `""` or `0`, so an older or newer
/// console still renders a row.
fn parse_source_row(row : Json) -> SourceInfo {
  {
    id: json_string(row, "id"),
    title: json_string(row, "title"),
    path: json_string(row, "path"),
    bytes: json_double(row, "bytes"),
    original_name: json_string(row, "original_name"),
    kind: json_string(row, "kind"),
    url: json_string(row, "url"),
    git_ref: json_string(row, "ref"),
    commit: json_string(row, "commit"),
  }
}

///|
/// `GET /api/sessions/{id}/sources`: either the bare array or `{session, sources: [...]}` is
/// accepted, so the UI is insensitive to which spelling the handler chooses.
fn parse_sources(body : String) -> Array[SourceInfo] {
  let out : Array[SourceInfo] = []
  let data = parse_json(body)
  let rows : Array[Json] = match data {
    Array(items) => items
    Object(_) =>
      match json_field(data, "sources") {
        Array(items) => items
        _ => []
      }
    _ => []
  }
  for row in rows {
    out.push(parse_source_row(row))
  }
  out
}

///|
/// `GET /api/sessions/{id}/workspace`: the bounded tree. `None` when the body is not an object;
/// absent arrays/booleans fall back to the empty/false shape.
fn parse_workspace(body : String) -> WorkspaceTree? {
  let data = parse_json(body)
  match data {
    Object(_) => {
      let entries : Array[WorkspaceEntry] = []
      match json_field(data, "entries") {
        Array(items) =>
          for row in items {
            entries.push({
              path: json_string(row, "path"),
              kind: json_string(row, "kind"),
              bytes: json_double(row, "bytes"),
            })
          }
        _ => ()
      }
      let skipped : Array[String] = []
      match json_field(data, "skipped") {
        Array(items) =>
          for row in items {
            match row {
              String(s) => skipped.push(s)
              _ => ()
            }
          }
        _ => ()
      }
      let root = json_string(data, "root")
      Some({
        root: if root == "" {
          "work"
        } else {
          root
        },
        running: json_bool(data, "running"),
        diff: json_bool(data, "diff"),
        entries,
        skipped,
        truncated: json_bool(data, "truncated"),
      })
    }
    _ => None
  }
}

///|
/// One `Artifact` row.
fn parse_artifact_row(row : Json) -> ArtifactInfo {
  {
    id: json_string(row, "id"),
    title: json_string(row, "title"),
    path: json_string(row, "path"),
    bytes: json_double(row, "bytes"),
    from: json_string(row, "from"),
    created_at: created_at_text(row),
  }
}

///|
/// `GET /api/sessions/{id}/artifacts`: `{session, artifacts: [...]}` (a bare array is tolerated).
fn parse_artifacts(body : String) -> Array[ArtifactInfo] {
  let out : Array[ArtifactInfo] = []
  let data = parse_json(body)
  let rows : Array[Json] = match data {
    Array(items) => items
    Object(_) =>
      match json_field(data, "artifacts") {
        Array(items) => items
        _ => []
      }
    _ => []
  }
  for row in rows {
    out.push(parse_artifact_row(row))
  }
  out
}

///|
/// The artifact id of a `POST .../artifacts` answer (`{artifact: {id}}`), or `""`.
fn parse_pin_artifact_id(body : String) -> String {
  let data = parse_json(body)
  match json_field(data, "artifact") {
    Object(_) => json_string(json_field(data, "artifact"), "id")
    _ => ""
  }
}

// ---------------------------------------------------------------------------------------
// Browser interop: object URLs and downloads. The token is never part of a URL; these helpers
// only ever see a blob (or the object URL created from it) and a file name.
// ---------------------------------------------------------------------------------------

///|
extern "js" fn js_object_url(blob : @js.Any) -> String =
  #| (blob) => {
  #|   try { return URL.createObjectURL(blob); } catch (_) { return ""; }
  #| }

///|
extern "js" fn js_revoke_object_url(url : String) -> Unit =
  #| (url) => {
  #|   if (!url) return;
  #|   try { URL.revokeObjectURL(url); } catch (_) {}
  #| }

///|
/// Download a blob under `filename`: create an object URL, click a temporary `<a download>`,
/// then revoke the URL. A short delay before revoking lets the browser start the download.
extern "js" fn js_download_blob(blob : @js.Any, filename : String) -> Unit =
  #| (blob, filename) => {
  #|   let url = "";
  #|   try { url = URL.createObjectURL(blob); } catch (_) { return; }
  #|   const anchor = document.createElement("a");
  #|   anchor.href = url;
  #|   anchor.download = filename || "download";
  #|   anchor.rel = "noopener";
  #|   document.body.appendChild(anchor);
  #|   anchor.click();
  #|   anchor.remove();
  #|   setTimeout(() => {
  #|     try { URL.revokeObjectURL(url); } catch (_) {}
  #|   }, 1000);
  #| }

///|
/// `GET` a binary body with the bearer header. `200` hands the blob to `on_done` (status 200);
/// any other status hands the error body text so the caller can show `api_error`.
fn fetch_blob(
  url : String,
  token : String,
  on_done : (Int32, @js.Any, String) -> Unit,
  on_fail : (String) -> Unit,
) -> Unit {
  @js.run_async(async fn() noraise {
    try {
      let headers : Map[String, String] = { "Authorization": "Bearer " + token }
      let response = @http.fetch(url, method_="GET", headers~)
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
/// `PUT` the staged bytes (`application/octet-stream`) with the bearer header. The body is the
/// browser `File` object itself, so the bytes stream without a base64 round-trip.
fn put_file(
  url : String,
  token : String,
  file : @js.Any,
  on_done : (Int32, String) -> Unit,
  on_fail : (String) -> Unit,
) -> Unit {
  @js.run_async(async fn() noraise {
    try {
      let headers : Map[String, String] = {
        "Authorization": "Bearer " + token,
        "Content-Type": "application/octet-stream",
      }
      let response = @http.fetch(
        url,
        method_="PUT",
        headers~,
        body=@js.any(file),
      )
      on_done(response.status, response.text())
    } catch {
      error => on_fail(error.to_string())
    }
  })
}

// ---------------------------------------------------------------------------------------
// Host capability
// ---------------------------------------------------------------------------------------

///|
/// `GET /api/host` — whether this console can serve session file sources, plus the P2 local
/// host bridge capability (`host_bridge: {"url","token"} | null`). Fetched on connect (and on
/// every list load/retry); nothing calls the bridge on connect — the bridge is only exercised
/// by an explicit Open a folder / Save to folder action. Anything other than `200 {files: true}`
/// — a 404 from an older console, a 500, or an unreachable console — leaves file sources off,
/// and no file endpoint is called while they are off. A missing/null `host_bridge` is the
/// normal no-bridge state (K8s/remote, or an older console); a malformed bridge object is
/// treated as no bridge and its invalid-bridge fact is shown where folder actions would be.
fn App::load_host(self : App) -> Unit {
  let token = self.token.get()
  if token == "" {
    return
  }
  request(
    "GET",
    "/api/host",
    token,
    None,
    fn(status, body) {
      if self.token.get() != token {
        return
      }
      if status == 401 {
        self.reject_token()
        return
      }
      let had_bridge = match self.host_bridge.get() {
        Some(_) => true
        None => false
      }
      let capabilities = if status == 200 {
        parse_host_capabilities(body)
      } else {
        { files: false, bridge: None, bridge_error: "", }
      }
      let has_bridge = match capabilities.bridge {
        Some(_) => true
        None => false
      }
      let note = if !capabilities.files {
        ""
      } else if capabilities.bridge_error != "" {
        capabilities.bridge_error
      } else if has_bridge {
        ""
      } else {
        bridge_unavailable_text()
      }
      @resource.batch(fn() {
        self.host_files.set(capabilities.files)
        self.host_bridge.set(capabilities.bridge)
        self.host_bridge_note.set(note)
        // A capability that disappeared (a reconnect to a K8s console, or a lost bridge) closes
        // any open local-folder UI so a stale panel cannot outlive the capability.
        if !capabilities.files || (had_bridge && !has_bridge) {
          self.reset_folder_snapshot()
          self.reset_save_folder()
        }
        self.host_loaded.set(true)
      })
    },
    fn(_message) {
      if self.token.get() != token {
        return
      }
      @resource.batch(fn() {
        self.host_files.set(false)
        self.host_bridge.set(None)
        self.host_bridge_note.set("")
        self.reset_folder_snapshot()
        self.reset_save_folder()
        self.host_loaded.set(true)
      })
    },
  )
}

// ---------------------------------------------------------------------------------------
// New-session attachments
// ---------------------------------------------------------------------------------------

///|
/// Append browser `File` objects to the staged list. No upload starts here: files are uploaded
/// when Create is pressed, so removing or re-picking a chip costs no staging request.
fn App::add_files(self : App, files : Array[@js.Any]) -> Unit {
  let next : Array[StagedFile] = []
  for item in self.staged.get() {
    next.push(item)
  }
  let mut added = false
  for file in files {
    let name = file._get("name").to_string()
    if name != "" {
      let size = match @js.parseFloat(file._get("size").to_string()) {
        Some(value) => value
        None => 0.0
      }
      next.push({ name, size, file, upload_id: "", state: "ready", error: "", })
      added = true
    }
  }
  if added {
    @resource.batch(fn() {
      // Files are a source mode of their own: choosing files clears a repository/project.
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
    })
  }
}

///|
/// Replace one staged entry. Keeps the browser `File` and the other fields, so an upload state
/// change never drops the bytes a retry needs.
fn App::patch_staged(
  self : App,
  index : Int32,
  upload_id : String,
  state : String,
  error : String,
) -> Unit {
  let list = self.staged.get()
  if index < 0 || index >= list.length() {
    return
  }
  let next : Array[StagedFile] = []
  for i, item in list {
    if i == index {
      next.push({
        name: item.name,
        size: item.size,
        file: item.file,
        upload_id,
        state,
        error,
      })
    } else {
      next.push(item)
    }
  }
  self.staged.set(next)
}

///|
/// Best-effort `DELETE /api/uploads/{id}` for a staged chip that was removed (or a form that was
/// cancelled). A failure is ignored: staging is pruned by its TTL anyway.
fn App::delete_upload(self : App, upload_id : String) -> Unit {
  let token = self.token.get()
  if token == "" || upload_id == "" {
    return
  }
  request(
    "DELETE",
    "/api/uploads/" + encode_component(upload_id),
    token,
    None,
    fn(status, _body) { if status == 401 { self.reject_token() } },
    fn(_message) { () },
  )
}

///|
/// Remove one staged file. An already-uploaded one is dropped from the console's staging area;
/// the staged ids of the remaining files stay valid for the next Create.
fn App::remove_staged(self : App, index : Int32) -> Unit {
  if self.creating.get() {
    return
  }
  let list = self.staged.get()
  if index < 0 || index >= list.length() {
    return
  }
  let removed = list[index]
  if removed.state == "uploading" {
    return
  }
  let next : Array[StagedFile] = []
  for i, item in list {
    if i != index {
      next.push(item)
    }
  }
  @resource.batch(fn() {
    self.staged.set(next)
    // Fail-closed: removing the last attached file resets Run commands to off when no other
    // source is selected, so the next session starts from the default even if this one was
    // ticked for its source.
    if next.length() == 0 &&
      !self.new_repo_selected.get() &&
      self.new_project.get() == "" {
      self.new_allow_shell.set(false)
    }
  })
  if removed.upload_id != "" {
    self.delete_upload(removed.upload_id)
  }
}

///|
/// Whether the form's explicit "Run commands" grant is ticked. Attaching files never turns it
/// on; only the person does. The server still refuses sources without `allow_shell: true`, so
/// this is the single value the create body derives `allow_shell` from.
fn App::effective_allow_shell(self : App) -> Bool {
  self.new_allow_shell.get()
}

///|
/// Reset the New form (after a successful create, or when it is reopened/cancelled). Staged
/// uploads are not deleted here: a successful create consumes them and a cancel deletes them
/// before calling this.
fn App::clear_new_form(self : App) -> Unit {
  self.new_open.set(false)
  self.new_task.val = ""
  self.new_model.val = ""
  self.new_provider.set("")
  self.new_providers_error.set("")
  self.new_repo_url.val = ""
  self.new_repo_ref.val = ""
  self.new_repo_selected.set(false)
  self.new_project.set("")
  self.staged.set([])
  self.upload_progress.set("")
  self.new_allow_shell.set(false)
  self.creating.set(false)
  self.reset_folder_snapshot()
}

///|
/// Drop upload ids after the console reported staging expired, so the next Create re-uploads
/// the same browser files instead of failing on a stale id.
fn App::reset_staged_uploads(self : App) -> Unit {
  let next : Array[StagedFile] = []
  for item in self.staged.get() {
    next.push({
      name: item.name,
      size: item.size,
      file: item.file,
      upload_id: "",
      state: "ready",
      error: "",
    })
  }
  self.staged.set(next)
}

///|
/// Stop after a failed upload with the console's (or the network's) sentence, keeping the form,
/// the task and every already-uploaded staged id.
fn App::fail_upload(self : App, name : String, message : String) -> Unit {
  self.creating.set(false)
  self.upload_progress.set("")
  self.notice.set("could not upload " + name + ": " + message)
}

///|
/// Upload the staged files that are not complete yet, then create the session. `POST
/// /api/uploads` reserves the staging entry (validating name and size before bytes move), then
/// `PUT /api/uploads/{id}/content` sends the bytes. Already-uploaded files are skipped, so a
/// retry after a later failure reuses their ids. On any failure the form stays open for a retry.
fn App::upload_next(self : App, index : Int32) -> Unit {
  let token = self.token.get()
  let list = self.staged.get()
  if token == "" || self.creating.get() == false {
    return
  }
  if index >= list.length() {
    self.upload_progress.set("")
    self.submit_create()
    return
  }
  let item = list[index]
  if item.state == "uploaded" && item.upload_id != "" {
    self.upload_next(index + 1)
    return
  }
  self.patch_staged(index, item.upload_id, "uploading", "")
  self.upload_progress.set(
    "Uploading… " + (index + 1).to_string() + "/" + list.length().to_string(),
  )
  request(
    "POST",
    "/api/uploads",
    token,
    Some(new_upload_body(item.name, item.size)),
    fn(status, body) {
      if status == 401 {
        self.creating.set(false)
        self.upload_progress.set("")
        self.reject_token()
        return
      }
      if self.token.get() != token {
        return
      }
      if status != 200 && status != 201 {
        self.patch_staged(index, "", "failed", api_error(body))
        self.fail_upload(
          item.name,
          "(HTTP " + status.to_string() + ") " + api_error(body),
        )
        return
      }
      let upload_id = json_string(parse_json(body), "upload_id")
        .trim()
        .to_owned()
      if upload_id == "" {
        self.patch_staged(index, "", "failed", "no upload id")
        self.fail_upload(item.name, "the console did not return an upload id")
        return
      }
      self.patch_staged(index, upload_id, "uploading", "")
      put_file(
        "/api/uploads/" + encode_component(upload_id) + "/content",
        token,
        item.file,
        fn(put_status, put_body) {
          if put_status == 401 {
            self.creating.set(false)
            self.upload_progress.set("")
            self.reject_token()
            return
          }
          if self.token.get() != token {
            return
          }
          if put_status != 200 && put_status != 201 {
            // Drop the id: a failed PUT may have removed the partial staging on the server, so
            // the retry starts a fresh POST rather than reusing a possibly dead ticket.
            self.patch_staged(index, "", "failed", api_error(put_body))
            self.fail_upload(
              item.name,
              "(HTTP " + put_status.to_string() + ") " + api_error(put_body),
            )
            return
          }
          self.patch_staged(index, upload_id, "uploaded", "")
          self.upload_next(index + 1)
        },
        fn(message) {
          if self.token.get() != token {
            return
          }
          self.patch_staged(index, "", "failed", message)
          self.fail_upload(item.name, message)
        },
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.patch_staged(index, "", "failed", message)
      self.fail_upload(item.name, message)
    },
  )
}

///|
/// `POST /api/sessions` from the New form. One source mode at a time: a project sends
/// `{project_id}` (no sources); a repository sends `sources:[{kind:"git",url,ref?}]`; attached
/// files send `sources:[{kind:"upload",upload_id}]` after their staged uploads complete; a plain
/// session sends just the task. Any source without the explicit Run commands tick is refused
/// here before a request (selecting a source never grants shell), and a mixed state is refused
/// defensively even though the controls clear each other. The server's errors are shown in its
/// own words; the form and its staged ids stay so Create can be pressed again.
fn App::submit_create(self : App) -> Unit {
  let token = self.token.get()
  if token == "" {
    self.creating.set(false)
    self.upload_progress.set("")
    return
  }
  let task = self.new_task.val.trim().to_owned()
  let model = self.new_model.val.trim().to_owned()
  let provider = self.new_provider.get().trim().to_owned()
  let staged = self.staged.get()
  let repo_url = self.new_repo_url.val.trim().to_owned()
  let repo_ref = self.new_repo_ref.val.trim().to_owned()
  let project_id = self.new_project.get()
  let repo_selected = repo_source_selected(repo_url)
  let project_selected = project_id != ""
  let files_selected = staged.length() > 0
  if source_mode_count(files_selected, repo_selected, project_selected) > 1 {
    self.creating.set(false)
    self.upload_progress.set("")
    self.notice.set(mixed_sources_error())
    return
  }
  let mode = source_mode(files_selected, repo_selected, project_selected)
  let allow_shell = self.new_allow_shell.get()
  if source_needs_shell_grant(
      source_selected(files_selected, repo_selected, project_selected),
      allow_shell,
    ) {
    self.creating.set(false)
    self.upload_progress.set("")
    self.notice.set(source_shell_consent_error(mode))
    return
  }
  let upload_ids : Array[String] = []
  for item in staged {
    if item.upload_id != "" {
      upload_ids.push(item.upload_id)
    }
  }
  if files_selected && upload_ids.length() != staged.length() {
    self.creating.set(false)
    self.upload_progress.set("")
    self.notice.set(
      "Some files are not uploaded yet; press Create to try again.",
    )
    return
  }
  let payload = if project_selected {
    new_session_body(task, model~, allow_shell~, project_id~, provider~)
  } else if repo_selected {
    new_session_body(
      task,
      model~,
      allow_shell~,
      repo_url~,
      repo_ref~,
      provider~,
    )
  } else {
    new_session_body(task, model~, allow_shell~, sources=upload_ids, provider~)
  }
  self.creating.set(true)
  self.upload_progress.set("")
  request(
    "POST",
    "/api/sessions",
    token,
    Some(payload),
    fn(status, body) {
      self.creating.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 201 {
        let id = json_string(parse_json(body), "session")
        self.clear_new_form()
        if id == "" {
          self.load_sessions()
        } else {
          self.after_create(id)
        }
        return
      }
      if status == 501 {
        self.notice.set("read-only deployment: " + api_error(body))
        return
      }
      let message = api_error(body)
      // An expired staging ticket cannot be reused; drop the ids so Create re-uploads the
      // same browser files. Other refusals (e.g. a duplicate name) keep the ids and the form.
      if message.to_lower().contains("expir") {
        self.reset_staged_uploads()
      }
      self.notice.set(
        "could not start a session (HTTP " +
        status.to_string() +
        "): " +
        message,
      )
    },
    fn(message) {
      self.creating.set(false)
      self.notice.set("could not reach the console: " + message)
    },
  )
}

// ---------------------------------------------------------------------------------------
// Files view: opening/closing, tab loading
// ---------------------------------------------------------------------------------------

///|
/// Revoke the preview's object URL, if any, and forget the preview.
fn App::reset_preview(self : App) -> Unit {
  if self.preview_url.val != "" {
    js_revoke_object_url(self.preview_url.val)
    self.preview_url.val = ""
  }
  self.preview.set(empty_preview())
}

///|
/// Close the Files view (Close button, selecting another session, or switching to Tools). The
/// loaded data is kept until the next open, which reloads from scratch.
fn App::close_files(self : App) -> Unit {
  self.reset_preview()
  // Closing the Files view also forgets any open Save-to-folder panel, its destination grant
  // and its drafts (the same "cancel forgets" rule), and invalidates its late callbacks.
  self.reset_save_folder()
  self.show_files.set(false)
  self.files_session.set("")
  self.files_error.set("")
  self.files_loading.set(false)
}

///|
/// Forget every file-view list so reopening starts clean (and a late response for the previous
/// open is ignored through the empty `files_session`).
fn App::clear_files_data(self : App) -> Unit {
  self.sources.set([])
  self.sources_loaded.set(false)
  self.workspace.set(None)
  self.workspace_loaded.set(false)
  self.artifacts.set([])
  self.artifacts_loaded.set(false)
  self.diff_text.set("")
  self.diff_loaded.set(false)
  self.files_error.set("")
  self.files_loading.set(false)
  self.files_tab_user.val = false
  self.reset_save_folder()
  self.reset_git_actions()
}

///|
/// The detail pane's Files button. Disabled (with the reason in its title) when `/api/host`
/// reported no file sources; the hint below the header says so in words too.
fn files_toggle_button(app : App) -> DomNode {
  let enabled = fn() { app.host_files.get() }
  let title = fn() {
    if enabled() {
      "Browse this session's sources, workspace, outputs and diff"
    } else {
      files_unavailable_text()
    }
  }
  action_button(
    "files-toggle",
    files_toggle_class(),
    fn() { "Files" },
    fn() { !enabled() },
    fn() { app.toggle_files() },
    title~,
    aria_label="Files",
  )
}

///|
/// The Files button: open the Files view on the selected session, or close it when open.
fn App::toggle_files(self : App) -> Unit {
  if self.show_files.get() {
    self.close_files()
    return
  }
  let id = self.selected.get()
  if id == "" || !self.host_files.get() {
    return
  }
  self.close_files()
  self.clear_files_data()
  self.show_tools.set(false)
  self.show_projects.set(false)
  self.show_proposals.set(false)
  self.close_registry_views()
  self.files_session.set(id)
  self.files_tab.set("sources")
  self.files_tab_user.val = false
  self.show_files.set(true)
  self.load_sources(id, true)
}

///|
/// Load `GET /api/sessions/{id}/sources`. When `auto` and the list is empty while the person
/// has not picked a tab, the view falls through to the Workspace tab (the "Sources if any, else
/// Workspace" default).
fn App::load_sources(self : App, id : String, auto : Bool) -> Unit {
  let token = self.token.get()
  if token == "" || id == "" {
    return
  }
  self.files_loading.set(true)
  self.files_error.set("")
  request(
    "GET",
    "/api/sessions/" + encode_component(id) + "/sources",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.files_session.get() != id || self.selected.get() != id {
        return
      }
      self.files_loading.set(false)
      if status == 200 {
        let list = parse_sources(body)
        self.sources.set(list)
        self.sources_loaded.set(true)
        if auto &&
          list.length() == 0 &&
          !self.files_tab_user.val &&
          self.files_tab.get() == "sources" {
          self.files_tab.set("workspace")
          self.load_workspace(id)
        }
        return
      }
      self.files_error.set(
        "could not load sources (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      if self.files_session.get() != id {
        return
      }
      self.files_loading.set(false)
      self.files_error.set("could not load sources: " + message)
    },
  )
}

///|
/// Load `GET /api/sessions/{id}/workspace`.
fn App::load_workspace(self : App, id : String) -> Unit {
  let token = self.token.get()
  if token == "" || id == "" {
    return
  }
  self.files_loading.set(true)
  self.files_error.set("")
  request(
    "GET",
    "/api/sessions/" + encode_component(id) + "/workspace",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.files_session.get() != id || self.selected.get() != id {
        return
      }
      self.files_loading.set(false)
      if status == 200 {
        match parse_workspace(body) {
          Some(tree) => {
            self.workspace.set(Some(tree))
            self.workspace_loaded.set(true)
          }
          None =>
            self.files_error.set(
              "could not read the workspace listing: the console returned an unexpected body",
            )
        }
        return
      }
      self.files_error.set(
        "could not load the workspace (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      if self.files_session.get() != id {
        return
      }
      self.files_loading.set(false)
      self.files_error.set("could not load the workspace: " + message)
    },
  )
}

///|
/// Load `GET /api/sessions/{id}/artifacts` (the server lazily snapshots `outputs/` for a
/// stopped session on this request).
fn App::load_outputs(self : App, id : String) -> Unit {
  let token = self.token.get()
  if token == "" || id == "" {
    return
  }
  self.files_loading.set(true)
  self.files_error.set("")
  request(
    "GET",
    "/api/sessions/" + encode_component(id) + "/artifacts",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.files_session.get() != id || self.selected.get() != id {
        return
      }
      self.files_loading.set(false)
      if status == 200 {
        self.artifacts.set(parse_artifacts(body))
        self.artifacts_loaded.set(true)
        return
      }
      self.files_error.set(
        "could not load outputs (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      if self.files_session.get() != id {
        return
      }
      self.files_loading.set(false)
      self.files_error.set("could not load outputs: " + message)
    },
  )
}

///|
/// Load `GET /api/sessions/{id}/diff`. A `404` is the normal "no diff yet" answer, not an
/// error; anything else is shown above the pane.
fn App::load_diff(self : App, id : String) -> Unit {
  let token = self.token.get()
  if token == "" || id == "" {
    return
  }
  self.files_loading.set(true)
  self.files_error.set("")
  request(
    "GET",
    "/api/sessions/" + encode_component(id) + "/diff",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.files_session.get() != id || self.selected.get() != id {
        return
      }
      self.files_loading.set(false)
      if status == 200 {
        self.diff_text.set(body)
        self.diff_loaded.set(true)
        return
      }
      if status == 404 {
        self.diff_text.set("")
        self.diff_loaded.set(true)
        return
      }
      self.files_error.set(
        "could not load the diff (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      if self.files_session.get() != id {
        return
      }
      self.files_loading.set(false)
      self.files_error.set("could not load the diff: " + message)
    },
  )
}

///|
/// Reload the active tab.
fn App::load_active_files_tab(self : App) -> Unit {
  let id = self.files_session.get()
  if id == "" {
    return
  }
  match self.files_tab.get() {
    "sources" => self.load_sources(id, false)
    "workspace" => self.load_workspace(id)
    "outputs" => self.load_outputs(id)
    "diff" => self.load_diff(id)
    _ => ()
  }
}

///|
/// Switch tabs: close any preview, then load the chosen tab's list (so Outputs picks up a
/// lazily snapshotted `outputs/` folder even if the tab was already visited).
fn App::choose_files_tab(self : App, tab : String) -> Unit {
  if !self.show_files.get() {
    return
  }
  self.files_tab_user.val = true
  self.files_tab.set(tab)
  self.reset_preview()
  self.files_error.set("")
  self.load_active_files_tab()
}

///|
/// Refresh button: reload the active tab and clear any preview.
fn App::refresh_files(self : App) -> Unit {
  if !self.show_files.get() {
    return
  }
  self.reset_preview()
  self.files_error.set("")
  self.load_active_files_tab()
}

// ---------------------------------------------------------------------------------------
// Downloads, previews and pinning
// ---------------------------------------------------------------------------------------

///|
/// Fetch a binary endpoint with the bearer header and hand the blob to the browser's download
/// helper. Errors become the page's notice; a 401 returns to the token form.
fn App::download_blob(
  self : App,
  url : String,
  filename : String,
  label : String,
) -> Unit {
  let token = self.token.get()
  if token == "" {
    return
  }
  fetch_blob(
    url,
    token,
    fn(status, blob, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        let name = if filename == "" { "download" } else { filename }
        js_download_blob(blob, name)
        return
      }
      self.notice.set(
        "could not download " +
        label +
        " (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      self.notice.set("could not download " + label + ": " + message)
    },
  )
}

///|
/// Download one attached source from the seed (`GET .../sources/{sid}/content`).
fn App::download_source(self : App, source : SourceInfo) -> Unit {
  let id = self.files_session.get()
  if id == "" {
    return
  }
  let title = if source.title != "" {
    source.title
  } else if source.original_name != "" {
    source.original_name
  } else {
    source.path
  }
  let filename = path_basename(title)
  self.download_blob(
    "/api/sessions/" +
    encode_component(id) +
    "/sources/" +
    encode_component(source.id) +
    "/content",
    if filename == "" {
      "source"
    } else {
      filename
    },
    title,
  )
}

///|
/// Download one artifact by id (`GET .../artifacts/{aid}`).
fn App::download_artifact(self : App, artifact : ArtifactInfo) -> Unit {
  let id = self.files_session.get()
  if id == "" {
    return
  }
  let base = path_basename(artifact.path)
  let title = if artifact.title != "" { artifact.title } else { artifact.path }
  let filename = if base != "" { base } else { title }
  self.download_blob(
    "/api/sessions/" +
    encode_component(id) +
    "/artifacts/" +
    encode_component(artifact.id),
    filename,
    title,
  )
}

///|
/// The preview pane's Download button: the workspace endpoint with `download=1`, or the
/// artifact download endpoint, depending on what the preview came from.
fn App::download_preview(self : App) -> Unit {
  let preview = self.preview.get()
  let id = self.files_session.get()
  if id == "" || preview.origin == "" {
    return
  }
  let base = "/api/sessions/" + encode_component(id)
  let base_name = path_basename(preview.path)
  let filename = if base_name != "" { base_name } else { preview.title }
  if preview.origin == "artifact" {
    self.download_blob(
      base + "/artifacts/" + encode_component(preview.artifact_id),
      filename,
      preview.title,
    )
  } else {
    self.download_blob(
      base +
      "/workspace/file?path=" +
      encode_component(preview.path) +
      "&download=1",
      filename,
      preview.path,
    )
  }
}

///|
/// Build the preview state for a non-200 preview answer: `415` is "download only", `413` is
/// "too large to preview", `404` is the file having gone away, anything else is the console's
/// sentence. The Download (and workspace Keep) actions stay available in every case.
fn preview_failure(
  status : Int32,
  body : String,
  title : String,
  path : String,
  origin : String,
  artifact_id : String,
) -> PreviewState {
  let kind = if status == 415 || status == 413 { "info" } else { "error" }
  let message = if status == 415 {
    "Download only: this file type cannot be previewed."
  } else if status == 413 {
    "This file is too large to preview — download it instead."
  } else if status == 404 {
    "This file is no longer available."
  } else {
    "could not load the preview (HTTP " +
    status.to_string() +
    "): " +
    api_error(body)
  }
  { kind, title, path, origin, artifact_id, text: "", src: "", message, }
}

///|
fn preview_error(
  message : String,
  title : String,
  path : String,
  origin : String,
  artifact_id : String,
) -> PreviewState {
  {
    kind: "error",
    title,
    path,
    origin,
    artifact_id,
    text: "",
    src: "",
    message: "could not load the preview: " + message,
  }
}

///|
fn preview_loading(
  title : String,
  path : String,
  origin : String,
  artifact_id : String,
) -> PreviewState {
  {
    kind: "loading",
    title,
    path,
    origin,
    artifact_id,
    text: "",
    src: "",
    message: "",
  }
}

///|
/// Open (and preview) one workspace file. Raster images are fetched as a blob and shown through
/// an object URL; everything else is read as text and rendered in a `<pre>` (escaped by `text`),
/// so untrusted markup is always shown as source. The old preview's object URL is revoked first.
fn App::open_workspace_preview(self : App, path : String) -> Unit {
  let id = self.files_session.get()
  let token = self.token.get()
  if id == "" || token == "" {
    return
  }
  self.reset_preview()
  let title = path_basename(path)
  let url = "/api/sessions/" +
    encode_component(id) +
    "/workspace/file?path=" +
    encode_component(path)
  self.preview.set(preview_loading(title, path, "workspace", ""))
  if is_image_path(path) {
    fetch_blob(
      url,
      token,
      fn(status, blob, body) {
        if status == 401 {
          self.reject_token()
          return
        }
        if self.files_session.get() != id {
          return
        }
        if status == 200 {
          let object_url = js_object_url(blob)
          self.preview_url.val = object_url
          self.preview.set({
            kind: "image",
            title,
            path,
            origin: "workspace",
            artifact_id: "",
            text: "",
            src: object_url,
            message: "",
          })
          return
        }
        self.preview.set(
          preview_failure(status, body, title, path, "workspace", ""),
        )
      },
      fn(message) {
        if self.files_session.get() != id {
          return
        }
        self.preview.set(preview_error(message, title, path, "workspace", ""))
      },
    )
  } else {
    request(
      "GET",
      url,
      token,
      None,
      fn(status, body) {
        if status == 401 {
          self.reject_token()
          return
        }
        if self.files_session.get() != id {
          return
        }
        if status == 200 {
          self.preview.set({
            kind: "text",
            title,
            path,
            origin: "workspace",
            artifact_id: "",
            text: body,
            src: "",
            message: "",
          })
          return
        }
        self.preview.set(
          preview_failure(status, body, title, path, "workspace", ""),
        )
      },
      fn(message) {
        if self.files_session.get() != id {
          return
        }
        self.preview.set(preview_error(message, title, path, "workspace", ""))
      },
    )
  }
}

///|
/// Open (and preview) one artifact through `GET .../artifacts/{aid}/preview`, with the same
/// safe policy as workspace files. No Keep action: an artifact is already kept.
fn App::open_artifact_preview(self : App, artifact : ArtifactInfo) -> Unit {
  let id = self.files_session.get()
  let token = self.token.get()
  if id == "" || token == "" {
    return
  }
  self.reset_preview()
  let title = if artifact.title != "" {
    artifact.title
  } else {
    path_basename(artifact.path)
  }
  let url = "/api/sessions/" +
    encode_component(id) +
    "/artifacts/" +
    encode_component(artifact.id) +
    "/preview"
  self.preview.set(
    preview_loading(title, artifact.path, "artifact", artifact.id),
  )
  if is_image_path(artifact.path) {
    fetch_blob(
      url,
      token,
      fn(status, blob, body) {
        if status == 401 {
          self.reject_token()
          return
        }
        if self.files_session.get() != id {
          return
        }
        if status == 200 {
          let object_url = js_object_url(blob)
          self.preview_url.val = object_url
          self.preview.set({
            kind: "image",
            title,
            path: artifact.path,
            origin: "artifact",
            artifact_id: artifact.id,
            text: "",
            src: object_url,
            message: "",
          })
          return
        }
        self.preview.set(
          preview_failure(
            status,
            body,
            title,
            artifact.path,
            "artifact",
            artifact.id,
          ),
        )
      },
      fn(message) {
        if self.files_session.get() != id {
          return
        }
        self.preview.set(
          preview_error(message, title, artifact.path, "artifact", artifact.id),
        )
      },
    )
  } else {
    request(
      "GET",
      url,
      token,
      None,
      fn(status, body) {
        if status == 401 {
          self.reject_token()
          return
        }
        if self.files_session.get() != id {
          return
        }
        if status == 200 {
          self.preview.set({
            kind: "text",
            title,
            path: artifact.path,
            origin: "artifact",
            artifact_id: artifact.id,
            text: body,
            src: "",
            message: "",
          })
          return
        }
        self.preview.set(
          preview_failure(
            status,
            body,
            title,
            artifact.path,
            "artifact",
            artifact.id,
          ),
        )
      },
      fn(message) {
        if self.files_session.get() != id {
          return
        }
        self.preview.set(
          preview_error(message, title, artifact.path, "artifact", artifact.id),
        )
      },
    )
  }
}

///|
/// "Keep / Pin as output": `POST /api/sessions/{id}/artifacts {path}` copies the previewed
/// workspace file into the artifact store. On success the view switches to Outputs and reloads
/// it; on failure the console's sentence is shown and the preview stays.
fn App::pin_preview(self : App) -> Unit {
  let preview = self.preview.get()
  let id = self.files_session.get()
  let token = self.token.get()
  if preview.origin != "workspace" ||
    preview.path == "" ||
    id == "" ||
    token == "" {
    return
  }
  request(
    "POST",
    "/api/sessions/" + encode_component(id) + "/artifacts",
    token,
    Some(pin_body(preview.path)),
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.files_session.get() != id {
        return
      }
      if status == 200 || status == 201 {
        let kept = parse_pin_artifact_id(body)
        let label = if kept == "" {
          "kept " + preview.path + " as an output"
        } else {
          "kept " + preview.path + " as " + kept
        }
        self.say(label, ok=true)
        self.reset_preview()
        self.files_tab_user.val = true
        self.files_tab.set("outputs")
        self.load_outputs(id)
        return
      }
      self.notice.set(
        "could not keep " +
        preview.path +
        " (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      self.notice.set("could not keep " + preview.path + ": " + message)
    },
  )
}

// ---------------------------------------------------------------------------------------
// Rendering: New-form attachments
// ---------------------------------------------------------------------------------------

///|
/// One staged-file chip: name, size, state and Remove. The row is keyed by its index
/// (`index_each`), and every field reads the current staged entry from the list signal so an
/// upload-state change patches the chip in place. Remove is disabled while the upload or
/// create is in flight (the request in flight owns that index).
fn staged_row(app : App, index : Int32, item : () -> StagedFile) -> DomNode {
  let busy = fn() { app.creating.get() || item().state == "uploading" }
  li(
    id="staged-file-" + index.to_string(),
    dyn_class=fn() { staged_row_class(item().state) },
    dyn_attrs=[
      ("data-file", attr_dynamic(fn() { item().name })),
      ("data-state", attr_dynamic(fn() { item().state })),
      (
        "title",
        attr_dynamic(fn() {
          let current = item()
          if current.error != "" {
            current.error
          } else {
            current.name
          }
        }),
      ),
    ],
  ) <| [
    span(class=staged_name_class()) <| [
      reactive_text(fn() { item().name }),
    ],
    span(class=staged_size_class()) <| [
      reactive_text(fn() { size_text(item().size) }),
    ],
    span(dyn_class=fn() { staged_state_class(item().state) }) <| [
      reactive_text(fn() { staged_state_text(item().state) }),
    ],
    button(
      id="staged-remove-" + index.to_string(),
      class=staged_remove_class(),
      dyn_attrs=[
        ("disabled", attr_dynamic_bool(busy)),
        ("aria-label", attr_dynamic(fn() { "Remove " + item().name })),
        ("data-remove", attr_static(index.to_string())),
      ],
      on=events().click(fn(_) { app.remove_staged(index) }),
    ) <| [
      text("Remove"),
    ],
  ]
}

///|
/// The Attach-files row of the New form (picker label, hidden multi-file input, the drop
/// hint, and the optional Open-a-folder… button). Mounted only while `/api/host` reports file
/// sources; the bridge button itself appears/disappears with the bridge capability.
fn attach_row(app : App) -> DomNode {
  let bridge_present = fn() {
    match app.host_bridge.get() {
      Some(_) => true
      None => false
    }
  }
  div(class=attach_row_class()) <| [
    label(for_="new-files", id="attach-files", class=attach_button_class()) <| [
      text("Attach files"),
    ],
    input(
      id="new-files",
      class=new_files_class(),
      type_="file",
      dyn_attrs=[
        ("multiple", attr_static("multiple")),
        ("aria-label", attr_static("Attach files to the new session")),
      ],
      on=events().change(fn(ev) {
        let files : Array[@js.Any] = @core.array_from(
          ev.target().as_any()._get("files"),
        )
        app.add_files(files)
      }),
    ),
    span(class=attach_hint_class()) <| [
      text("or drop files on this form"),
    ],
    // P2: Open a folder… only exists when the console reports a usable local host bridge.
    // With no bridge the control is absent and the one-line bridge fact takes its place.
    show(bridge_present, fn() {
      reactive_button(
        "open-folder",
        fn() { open_folder_button_class() },
        fn() { "Open a folder…" },
        fn() { app.folder_busy.get() || app.creating.get() },
        fn() { app.open_folder_snapshot() },
        title=fn() {
          if app.folder_busy.get() {
            "Waiting for the folder picker…"
          } else {
            "Pick a local folder on this host and copy its files into the session as sources (nothing runs automatically)"
          }
        },
      )
    }),
  ]
}

///|
/// The attachment and "Run commands" controls of the New form. When `/api/host` says file
/// sources are unavailable, the attach control is hidden and the one-line explanation takes
/// its place; the Run commands checkbox stays, because shell tasks still work without files.
/// Every conditional region is a `show` and the staged chips are an index-keyed list, so the
/// whole zone updates in place while the form is open.
fn files_attach_zone(app : App) -> Array[DomNode] {
  let parts : Array[DomNode] = []
  let host_files = fn() { app.host_files.get() }
  let bridge_present = fn() {
    match app.host_bridge.get() {
      Some(_) => true
      None => false
    }
  }
  let staged = fn() { app.staged.get() }
  let files_attached = fn() { staged().length() > 0 }
  show_push(parts, fn() { !host_files() }, fn() {
    p(id="new-files-unavailable", class=hint_class()) <| [
      text(files_unavailable_text()),
    ]
  })
  show_push(parts, host_files, fn() { attach_row(app) })
  show_push(parts, fn() { host_files() && !bridge_present() }, fn() {
    p(id="open-folder-unavailable", class=hint_class()) <| [
      reactive_text(fn() {
        let note = app.host_bridge_note.get()
        if note != "" {
          note
        } else {
          bridge_unavailable_text()
        }
      }),
    ]
  })
  show_push(parts, fn() { host_files() && folder_panel_visible(app) }, fn() {
    folder_snapshot_panel(app)
  })
  show_push(parts, files_attached, fn() {
    ul(id="new-files-list", class=staged_files_class()) <| [
      index_each(staged, fn(item, index) { staged_row(app, index, item) }),
    ]
  })
  show_push(parts, fn() { app.upload_progress.get() != "" }, fn() {
    p(id="new-upload-status", class=hint_class()) <| [
      reactive_text(fn() { app.upload_progress.get() }),
    ]
  })
  // Repository URL/ref and the saved-project select: one source mode per session. All three
  // need the files capability, so they are hidden with the attach control when files are off.
  show_push(parts, host_files, fn() { fragment(new_repo_project_zone(app)) })
  // The grant is the person's explicit decision: selecting any source never ticks or locks the
  // box. Files, a repository and a project are all shell sessions and share the same gate.
  let checked = fn() { app.new_allow_shell.get() }
  let repo_selected = fn() { app.new_repo_selected.get() }
  let project_selected = fn() { app.new_project.get() != "" }
  let mode = fn() {
    source_mode(files_attached(), repo_selected(), project_selected())
  }
  let has_source = fn() {
    source_selected(files_attached(), repo_selected(), project_selected())
  }
  let shell_blocked = fn() { source_needs_shell_grant(has_source(), checked()) }
  parts.push(
    checkbox_row(
      "new-allow-shell",
      checked,
      fn() { app.creating.get() },
      "Run commands",
      "Run commands",
      fn(value) { app.new_allow_shell.set(value) },
      row_class=shell_toggle_class(),
      check_class=allow_shell_class(),
      label_class=shell_label_class(),
    ),
  )
  parts.push(
    p(id="new-shell-hint", dyn_class=fn() { shell_hint_class(shell_blocked()) }) <| [
      reactive_text(fn() { source_shell_hint(mode(), checked()) }),
    ],
  )
  parts
}

///|
/// Append a `show` region to a builder's parts array. Same as `parts.push(show(...))`, kept
/// as a tiny helper so the attachment zone stays readable.
fn show_push(
  parts : Array[DomNode],
  when : () -> Bool,
  render_fn : () -> DomNode,
) -> Unit {
  parts.push(show(when, render_fn))
}

// ---------------------------------------------------------------------------------------
// Rendering: Files view
// ---------------------------------------------------------------------------------------

///|
fn files_tab_button(app : App, key : String, label : String) -> DomNode {
  tab_button(
    "files-tab-" + key,
    label,
    fn() { app.files_tab.get() == key },
    fn(active) { files_tab_class(active) },
    fn() { app.choose_files_tab(key) },
  )
}

///|
/// One source row. A Git repository has no downloadable bytes: it shows the repo title, URL,
/// requested ref and resolved commit; an uploaded source shows its name, size, path and the
/// Download action.
fn source_row(app : App, source : SourceInfo) -> DomNode {
  if source.kind == "git" {
    let shown = if source.title != "" {
      source.title
    } else if source.url != "" {
      source.url
    } else {
      "repository"
    }
    li(
      id="source-row-" + source.id,
      class=source_row_class(true),
      dyn_attrs=[
        ("data-source", attr_static(source.id)),
        ("data-kind", attr_static("git")),
        ("data-url", attr_static(source.url)),
        ("data-ref", attr_static(source.git_ref)),
        ("data-commit", attr_static(source.commit)),
      ],
    ) <| [
      div(class=file_main_class()) <| [
        span(class=file_name_class()) <| [
          text(shown),
        ],
        span(class=git_url_meta_class()) <| [
          text(source.url),
        ],
        if source.git_ref != "" {
          span(class=git_ref_meta_class()) <| [
            text("ref " + source.git_ref),
          ]
        } else {
          text("")
        },
        span(class=git_commit_meta_class()) <| [
          text("commit " + source.commit),
        ],
      ],
    ]
  } else {
    let title = if source.title != "" {
      source.title
    } else {
      path_basename(source.path)
    }
    let shown = if title == "" { source.path } else { title }
    li(
      id="source-row-" + source.id,
      class=source_row_class(false),
      dyn_attrs=[
        ("data-source", attr_static(source.id)),
        ("data-path", attr_static(source.path)),
        ("data-kind", attr_static(source.kind)),
      ],
    ) <| [
      div(class=file_main_class()) <| [
        span(class=file_name_class()) <| [
          text(shown),
        ],
        span(class=file_meta_class()) <| [
          text(size_text(source.bytes) + " · " + source.path),
        ],
      ],
      action_button(
        "source-download-" + source.id,
        download_button_class(),
        fn() { "Download" },
        fn() { false },
        fn() { app.download_source(source) },
        aria_label="Download " + shown,
        data_attrs=[("data-source", source.id)],
      ),
    ]
  }
}

///|
fn sources_body(app : App) -> Array[DomNode] {
  let loaded = fn() { app.sources_loaded.get() }
  let error = fn() { app.files_error.get() }
  let list = fn() { app.sources.get() }
  [
    state_hint(
      "sources-loading",
      fn() { !loaded() && error() == "" },
      fn() { "Loading sources…" },
      class_=hint_class(),
    ),
    state_hint(
      "sources-empty",
      fn() { loaded() && list().length() == 0 },
      fn() { "No files were attached to this session." },
      class_=hint_class(),
    ),
    card_list(
      "sources",
      file_list_class(),
      fn() { loaded() && list().length() > 0 },
      list,
      fn(source, _) { source_row(app, source) },
    ),
  ]
}

///|
/// One workspace tree row: a directory is a label, a file is a focusable control that opens the
/// preview. The selected file is updated by dynamic class/attributes so picking a preview does
/// not rebuild the tree. The full relative path is the label (with `/` on dirs), so a flat list
/// stays readable without relying on indentation.
fn workspace_row(app : App, index : Int32, entry : WorkspaceEntry) -> DomNode {
  let is_dir = entry.kind == "dir"
  let label = if is_dir { entry.path + "/" } else { entry.path }
  let id = "workspace-entry-" + index.to_string()
  if is_dir {
    li(
      id~,
      class=tree_entry_class(true, false),
      dyn_attrs=[
        ("data-path", attr_static(entry.path)),
        ("data-kind", attr_static("dir")),
      ],
    ) <| [
      span(class=tree_dir_file_name_class()) <| [
        text(label),
      ],
      span(class=file_kind_class()) <| [
        text("dir"),
      ],
    ]
  } else {
    let selected = fn() { app.preview.get().path == entry.path }
    li(
      id~,
      dyn_class=fn() { tree_entry_class(false, selected()) },
      dyn_attrs=[
        ("data-path", attr_static(entry.path)),
        ("data-kind", attr_static("file")),
        ("tabindex", attr_static("0")),
        ("role", attr_static("button")),
        ("title", attr_static(entry.path)),
        (
          "aria-current",
          attr_dynamic(fn() { if selected() { "true" } else { "false" } }),
        ),
      ],
      on=events()
        .click(fn(_) { app.open_workspace_preview(entry.path) })
        .keydown(fn(ev) {
          if ev.key == "Enter" || ev.key == " " {
            ev.preventDefault()
            app.open_workspace_preview(entry.path)
          }
        }),
    ) <| [
      span(class=file_name_class()) <| [
        text(label),
      ],
      span(class=file_meta_class()) <| [
        text(size_text(entry.bytes)),
      ],
    ]
  }
}

///|
fn workspace_body(app : App) -> Array[DomNode] {
  let loaded = fn() { app.workspace_loaded.get() }
  let error = fn() { app.files_error.get() }
  let tree_opt = fn() { app.workspace.get() }
  let ready = fn() { loaded() && tree_opt() is Some(_) }
  let entries = fn() {
    match tree_opt() {
      Some(tree) => tree.entries
      None => ([] : Array[WorkspaceEntry])
    }
  }
  let truncated = fn() {
    match tree_opt() {
      Some(tree) => tree.truncated
      None => false
    }
  }
  let skipped = fn() {
    match tree_opt() {
      Some(tree) => tree.skipped
      None => ([] : Array[String])
    }
  }
  [
    state_hint(
      "workspace-loading",
      fn() { !loaded() && error() == "" },
      fn() { "Loading the workspace…" },
      class_=hint_class(),
    ),
    show(ready, fn() {
      div(class=workspace_meta_class()) <| [
        span(id="workspace-root", class=pill_class()) <| [
          reactive_text(fn() {
            match tree_opt() {
              Some(tree) => workspace_root_text(tree)
              None => ""
            }
          }),
        ],
        span(id="workspace-diff-state", class=pill_class()) <| [
          reactive_text(fn() {
            match tree_opt() {
              Some(tree) =>
                if tree.diff {
                  "diff available"
                } else {
                  "no diff yet"
                }
              None => ""
            }
          }),
        ],
        span(id="workspace-count", class=count_class()) <| [
          reactive_text(fn() { entries().length().to_string() + " entries" }),
        ],
      ]
    }),
    state_hint(
      "workspace-truncated",
      truncated,
      fn() {
        "The tree is larger than this listing: only the first " +
        entries().length().to_string() +
        " entries are shown."
      },
      class_=hint_class(),
    ),
    state_hint(
      "workspace-skipped",
      fn() { skipped().length() > 0 },
      fn() { "Skipped: " + skipped().join(", ") },
      class_=hint_class(),
    ),
    state_hint(
      "workspace-empty",
      fn() { ready() && entries().length() == 0 },
      fn() { "The workspace is empty." },
      class_=hint_class(),
    ),
    card_list(
      "workspace-tree",
      file_list_class(),
      fn() { ready() && entries().length() > 0 },
      entries,
      fn(entry, index) { workspace_row(app, index, entry) },
    ),
    show(ready, fn() { preview_panel(app) }),
  ]
}

///|
/// One artifact card: title, size, origin, created time, Preview and Download.
fn artifact_card(app : App, artifact : ArtifactInfo) -> DomNode {
  let title = if artifact.title != "" {
    artifact.title
  } else {
    path_basename(artifact.path)
  }
  let shown = if title == "" { artifact.path } else { title }
  let from = if artifact.from != "" {
    artifact_from_text(artifact.from)
  } else {
    "artifact"
  }
  li(
    id="artifact-" + artifact.id,
    class=artifact_card_class(),
    dyn_attrs=[
      ("data-artifact", attr_static(artifact.id)),
      ("data-from", attr_static(artifact.from)),
    ],
  ) <| [
    div(class=artifact_head_class()) <| [
      span(class=artifact_title_class()) <| [
        text(shown),
      ],
      span(class=artifact_from_class()) <| [
        text(from),
      ],
    ],
    span(class=artifact_meta_class()) <| [
      text(
        size_text(artifact.bytes) +
        " · " +
        artifact.path +
        " · " +
        artifact.created_at,
      ),
    ],
    div(class=artifact_actions_class()) <| [
      action_button(
        "artifact-preview-" + artifact.id,
        download_button_class(),
        fn() { "Preview" },
        fn() { false },
        fn() { app.open_artifact_preview(artifact) },
        aria_label="Preview " + shown,
        data_attrs=[("data-artifact", artifact.id)],
      ),
      action_button(
        "artifact-download-" + artifact.id,
        download_button_class(),
        fn() { "Download" },
        fn() { false },
        fn() { app.download_artifact(artifact) },
        aria_label="Download " + shown,
        data_attrs=[("data-artifact", artifact.id)],
      ),
    ],
  ]
}

///|
fn outputs_body(app : App) -> Array[DomNode] {
  let loaded = fn() { app.artifacts_loaded.get() }
  let error = fn() { app.files_error.get() }
  let list = fn() { app.artifacts.get() }
  [
    state_hint(
      "outputs-loading",
      fn() { !loaded() && error() == "" },
      fn() { "Loading outputs…" },
      class_=hint_class(),
    ),
    show(loaded, fn() {
      p(id="outputs-note", class=hint_class()) <| [
        text(
          "Outputs are collected once the session is no longer running. Files the agent writes under outputs/ appear here, and files you keep are pinned.",
        ),
      ]
    }),
    show(loaded, fn() {
      p(id="outputs-declared-hint", class=hint_class()) <| [
        text(
          "The agent may also declare artifacts in the optional model manifest outputs/artifacts.json.",
        ),
      ]
    }),
    state_hint(
      "outputs-empty",
      fn() { loaded() && list().length() == 0 },
      fn() {
        "No outputs yet. Ask the agent to write deliverables under outputs/."
      },
      class_=hint_class(),
    ),
    card_list(
      "artifacts",
      artifact_list_class(),
      fn() { loaded() && list().length() > 0 },
      list,
      fn(artifact, _) { artifact_card(app, artifact) },
    ),
    show(loaded, fn() { preview_panel(app) }),
  ]
}

///|
fn diff_body(app : App) -> Array[DomNode] {
  let loaded = fn() { app.diff_loaded.get() }
  let error = fn() { app.files_error.get() }
  let text_value = fn() { app.diff_text.get() }
  [
    state_hint(
      "diff-loading",
      fn() { !loaded() && error() == "" },
      fn() { "Loading the diff…" },
      class_=hint_class(),
    ),
    state_hint(
      "diff-empty",
      fn() { loaded() && text_value() == "" },
      fn() { "No diff has been written yet." },
      class_=hint_class(),
    ),
    show(fn() { loaded() && text_value() != "" }, fn() {
      pre(id="diff-text", class=diff_text_class()) <| [
        reactive_text(text_value),
      ]
    }),
  ]
}

///|
/// The preview pane shared by Workspace and Outputs. Every state keeps the Download action (and
/// Workspace keeps Keep) available once a file is picked, so an unsupported or oversized file is
/// one click from being downloaded. Kind/origin/title/text update inside the same panel.
fn preview_panel(app : App) -> DomNode {
  let kind = fn() { app.preview.get().kind }
  let title = fn() { app.preview.get().title }
  let origin = fn() { app.preview.get().origin }
  let preview_text = fn() { app.preview.get().text }
  let preview_src = fn() { app.preview.get().src }
  let message = fn() { app.preview.get().message }
  div(id="preview-panel", class=preview_class()) <| [
    show(fn() { kind() == "none" }, fn() {
      p(id="preview-empty", class=hint_class()) <| [
        text("Select a file to preview it."),
      ]
    }),
    show(fn() { kind() != "none" }, fn() {
      div(class=preview_head_class()) <| [
        span(id="preview-title", class=preview_title_class()) <| [
          reactive_text(title),
        ],
        span(id="preview-origin", class=file_meta_class()) <| [
          reactive_text(fn() {
            if origin() == "artifact" {
              "artifact"
            } else {
              "workspace"
            }
          }),
        ],
      ]
    }),
    show(fn() { kind() == "loading" }, fn() {
      p(id="preview-loading", class=hint_class()) <| [
        text("Loading preview…"),
      ]
    }),
    show(fn() { kind() == "text" }, fn() {
      pre(id="preview-text", class=preview_text_class()) <| [
        reactive_text(preview_text),
      ]
    }),
    show(fn() { kind() == "image" }, fn() {
      img(id="preview-image", class=preview_image_class(), dyn_attrs=[
        ("src", attr_dynamic(preview_src)),
        ("alt", attr_dynamic(fn() { "Preview of " + title() })),
      ])
    }),
    show(fn() { kind() == "info" }, fn() {
      p(id="preview-info", class=preview_hint_class()) <| [
        reactive_text(message),
      ]
    }),
    show(fn() { kind() == "error" }, fn() {
      p(id="preview-error", class=preview_notice_class()) <| [
        reactive_text(message),
      ]
    }),
    show(fn() { origin() != "" }, fn() {
      div(class=preview_actions_class()) <| [
        action_button(
          "preview-download",
          download_button_class(),
          fn() { "Download" },
          fn() { false },
          fn() { app.download_preview() },
        ),
        show(fn() { origin() == "workspace" }, fn() {
          action_button(
            "preview-pin",
            download_button_class(),
            fn() { "Keep as output" },
            fn() { false },
            fn() { app.pin_preview() },
            title=fn() { "Copy this file into the session's artifact store" },
          )
        }),
      ]
    }),
  ]
}

///|
/// The right pane's Files view: header with Refresh/Close, the four tabs, the error line and the
/// active tab's body. The session list and the page notice stay visible around it. The frame is
/// built once per open; counts, tabs, lists, preview, git actions, save panel and every state
/// line update inside their own reactive nodes.
fn files_view(app : App) -> DomNode {
  let bridge_present = fn() {
    match app.host_bridge.get() {
      Some(_) => true
      None => false
    }
  }
  let tab = fn() { app.files_tab.get() }
  let actions : Array[DomNode] = [
    show(bridge_present, fn() {
      action_button(
        "files-save-folder",
        files_save_folder_class(),
        fn() { "Save to folder…" },
        fn() { app.save_busy.get() || app.save_picking.get() },
        fn() { app.open_save_folder() },
        title=fn() {
          "Copy selected artifacts and changed workspace files to a folder on this host"
        },
      )
    }),
    action_button(
      "files-refresh",
      cancel_button_class(),
      fn() { "Refresh" },
      fn() { app.files_loading.get() },
      fn() { app.refresh_files() },
    ),
    action_button(
      "files-close",
      cancel_button_class(),
      fn() { "Close" },
      fn() { false },
      fn() { app.close_files() },
    ),
  ]
  let children : Array[DomNode] = [
    div(class=files_head_class()) <| [
      h2(class=pane_head_title_class()) <| [
        text("Files"),
      ],
      span(id="files-session", class=session_ref_class()) <| [
        reactive_text(fn() { app.selected.get() }),
      ],
      div(class=files_actions_class()) <| actions,
    ],
    git_actions_row(app),
    state_hint(
      "save-folder-unavailable",
      fn() { !bridge_present() },
      fn() {
        let note = app.host_bridge_note.get()
        if note != "" {
          note
        } else {
          bridge_unavailable_text()
        }
      },
      class_=hint_class(),
    ),
    show(fn() { app.save_open.get() && bridge_present() }, fn() {
      save_folder_panel(app)
    }),
    tab_row(files_tabs_class(), [
      files_tab_button(app, "sources", "Sources"),
      files_tab_button(app, "workspace", "Workspace"),
      files_tab_button(app, "outputs", "Outputs"),
      files_tab_button(app, "diff", "Diff"),
    ]),
    error_hint(
      "files-error",
      fn() { app.files_error.get() },
      class_=notice_class(false),
    ),
    div(id="files-body", class=files_body_class()) <| [
      show(fn() { tab() == "sources" }, fn() { fragment(sources_body(app)) }),
      show(fn() { tab() == "workspace" }, fn() { fragment(workspace_body(app)) }),
      show(fn() { tab() == "outputs" }, fn() { fragment(outputs_body(app)) }),
      show(fn() { tab() == "diff" }, fn() { fragment(diff_body(app)) }),
    ],
  ]
  pane_frame("files-view", files_view_class(), children)
}

// ---------------------------------------------------------------------------------------
// P1a: human files. A person attaches files to a *running* session's human channel; the agent
// reads them read-only at `/human/files/<name>` (inside the existing `/human` mount). The
// composer's Attach file control uploads through the same two-step staging API as sources and
// then calls `POST /api/sessions/{id}/human-files {upload_id}`. Nothing is auto-sent: the person
// tells the model the path, and the list below the composer shows it. Attaching never touches
// the sources/seed, the workspace, or the message inbox.
// ---------------------------------------------------------------------------------------

///|
/// One file chosen in the message composer for the running session's human channel. `state` is
/// `"ready"` (queued), `"uploading"`, `"attaching"` (POST /human-files in flight) or `"failed"`;
/// `upload_id` survives an attach failure so Retry can attach the already-staged bytes again.
struct HumanStaged {
  name : String
  size : Double
  file : @js.Any
  upload_id : String
  state : String
  error : String
}

///|
/// One row of `GET /api/sessions/{id}/human-files`. `path` is the agent-visible path
/// (`/human/files/<name>`), not a workspace path.
struct HumanFileInfo {
  id : String
  name : String
  path : String
  bytes : Double
}

///|
/// The agent-visible path for a human-channel file (used when the API row omits `path`).
fn human_agent_path(name : String) -> String {
  "/human/files/" + name
}

///|
/// `POST /api/sessions/{id}/human-files` body: the staged upload id only. The server derives
/// the name from the upload; the person never supplies a path.
fn human_attach_body(upload_id : String) -> String {
  let entries : Array[(String, Json)] = [("upload_id", Json::string(upload_id))]
  Json::object(Map::Map(entries)).stringify()
}

///|
/// Why "Attach file" is unavailable for a loaded session, or "" when it is available. Human
/// files are read by the agent while it runs and travel on the human channel, so the session
/// must be able to receive human input, be running, and this console must serve file sources.
/// `send_unavailable` supplies the k8s/no-channel wording.
fn human_attach_unavailable(meta : SessionDetail, host_files : Bool) -> String {
  if !meta.send_message {
    let reason = send_unavailable(meta)
    if reason != "" {
      reason
    } else {
      "This session cannot receive human input."
    }
  } else if !meta.running {
    "Human files are read while the agent runs; this session is not running."
  } else if !host_files {
    files_unavailable_text()
  } else {
    ""
  }
}

///|
/// The short state word on a staged human file's chip.
fn human_staged_text(state : String) -> String {
  if state == "uploading" {
    "uploading…"
  } else if state == "attaching" {
    "attaching…"
  } else if state == "failed" {
    "failed"
  } else {
    "ready"
  }
}

///|
/// The confirmation after one or more human files attached: `attached at /human/files/<name>`
/// for one, `attached N files; last at /human/files/<name>` for several. The agent is never
/// messaged automatically; the notice gives the person the path to quote.
fn human_attached_notice(count : Int32, last_path : String) -> String {
  if count <= 1 {
    "attached at " + last_path
  } else {
    "attached " + count.to_string() + " files; last at " + last_path
  }
}

///|
fn parse_human_file_row(row : Json) -> HumanFileInfo {
  let name = json_string(row, "name")
  let path = json_string(row, "path")
  {
    id: json_string(row, "id"),
    name,
    path: if path != "" {
      path
    } else {
      human_agent_path(name)
    },
    bytes: json_double(row, "bytes"),
  }
}

///|
/// `GET /api/sessions/{id}/human-files`: `{session, files: [...]}` (a bare array is tolerated).
fn parse_human_files(body : String) -> Array[HumanFileInfo] {
  let out : Array[HumanFileInfo] = []
  let data = parse_json(body)
  let rows : Array[Json] = match data {
    Array(items) => items
    Object(_) =>
      match json_field(data, "files") {
        Array(items) => items
        _ => []
      }
    _ => []
  }
  for row in rows {
    out.push(parse_human_file_row(row))
  }
  out
}

///|
/// The agent path from a `201 {"file": {path, ...}}` attach answer, or "" when absent.
fn parse_human_attach_path(body : String) -> String {
  let data = parse_json(body)
  match json_field(data, "file") {
    Object(_) => json_string(json_field(data, "file"), "path")
    _ => ""
  }
}

///|
/// Click the hidden file input behind an "Attach file" button. The input is a real `<input
/// type=file multiple>` so selection works with the keyboard, pointer and tests alike.
fn open_file_input(id : String) -> Unit {
  match @doc.document().getElementById(id) {
    Some(element) => element.as_any()._call("click", []) |> ignore
    None => ()
  }
}

///|
/// Forget the composer's staged human files and the session's human-files list. Called when the
/// selection changes (or the page disconnects) so a late response for the old session is ignored
/// and the new session starts clean.
fn App::reset_human_state(self : App) -> Unit {
  self.human_staged.set([])
  self.human_attaching.set(false)
  self.human_progress.set("")
  self.human_files.set([])
  self.human_batch_attached.val = 0
  self.human_batch_last.val = ""
  self.human_batch_error.val = ""
}

///|
/// Whether an in-flight human-file batch still belongs to the selected session. A session
/// switch (or disconnect) clears `human_attaching`, so a slow response can never attach a file
/// to the wrong session.
fn App::human_active(self : App, id : String) -> Bool {
  self.selected.get() == id && self.human_attaching.get()
}

///|
/// Replace one staged human entry, keeping the browser File and the other fields.
fn App::human_patch(
  self : App,
  index : Int32,
  upload_id : String,
  state : String,
  error : String,
) -> Unit {
  let list = self.human_staged.get()
  if index < 0 || index >= list.length() {
    return
  }
  let next : Array[HumanStaged] = []
  for i, item in list {
    if i == index {
      next.push({
        name: item.name,
        size: item.size,
        file: item.file,
        upload_id,
        state,
        error,
      })
    } else {
      next.push(item)
    }
  }
  self.human_staged.set(next)
}

///|
fn App::human_remove_entry(self : App, index : Int32) -> Unit {
  let list = self.human_staged.get()
  if index < 0 || index >= list.length() {
    return
  }
  let next : Array[HumanStaged] = []
  for i, item in list {
    if i != index {
      next.push(item)
    }
  }
  self.human_staged.set(next)
}

///|
/// A 401 during upload/attach: stop the batch and go back to the token form.
fn App::human_abort_auth(self : App) -> Unit {
  self.human_attaching.set(false)
  self.human_progress.set("")
  self.reject_token()
}

///|
/// Mark one staged human entry failed, keep it for Retry/Remove, remember the first error for
/// the batch's final notice, and carry on with the remaining queued files.
fn App::human_mark_failed(
  self : App,
  id : String,
  index : Int32,
  upload_id : String,
  name : String,
  message : String,
) -> Unit {
  if !self.human_active(id) {
    return
  }
  self.human_patch(index, upload_id, "failed", message)
  if self.human_batch_error.val == "" {
    self.human_batch_error.val = "could not attach " + name + ": " + message
  }
  self.human_drive(id)
}

///|
/// Settle the current batch: the attaching flag drops and the notice reports either the first
/// failure (error colour) or the attached paths (ok colour). The list was already reloaded after
/// each attached file.
fn App::human_finish(self : App, id : String) -> Unit {
  self.human_attaching.set(false)
  self.human_progress.set("")
  if self.selected.get() != id {
    return
  }
  if self.human_batch_error.val != "" {
    self.notice.set(self.human_batch_error.val)
  } else if self.human_batch_attached.val > 0 {
    let ok = human_attached_notice(
      self.human_batch_attached.val,
      self.human_batch_last.val,
    )
    self.say(ok, ok=true)
  }
}

///|
/// Find the first queued ("ready") human file and process it; when none are left, settle the
/// batch. Called after each success/failure so uploads are strictly sequential and a mid-batch
/// failure does not strand the files behind it.
fn App::human_drive(self : App, id : String) -> Unit {
  if self.selected.get() != id {
    return
  }
  let list = self.human_staged.get()
  let mut next_index = -1
  for i, item in list {
    if next_index < 0 && item.state == "ready" {
      next_index = i
    }
  }
  if next_index < 0 {
    self.human_finish(id)
    return
  }
  let item = list[next_index]
  self.human_attaching.set(true)
  self.human_progress.set("Attaching " + item.name + "…")
  self.human_process(id, next_index)
}

///|
/// Start a batch: reset the notice accumulators and drive the queue. Refuses to overlap an
/// in-flight batch (the Attach control is disabled meanwhile).
fn App::human_start(self : App, id : String) -> Unit {
  if self.human_attaching.get() || self.selected.get() != id {
    return
  }
  self.human_batch_attached.val = 0
  self.human_batch_last.val = ""
  self.human_batch_error.val = ""
  self.human_drive(id)
}

///|
/// Attach one already-staged upload (`POST /api/sessions/{id}/human-files {upload_id}`). On
/// success the entry is cleared and the list reloaded; a failure keeps the entry and its
/// upload id (staging is retained on a failed attach) so Retry can attach the same bytes again.
fn App::human_attach_upload(
  self : App,
  id : String,
  index : Int32,
  upload_id : String,
  name : String,
) -> Unit {
  let token = self.token.get()
  if token == "" || !self.human_active(id) {
    return
  }
  self.human_patch(index, upload_id, "attaching", "")
  self.human_progress.set("Attaching " + name + "…")
  request(
    "POST",
    "/api/sessions/" + encode_component(id) + "/human-files",
    token,
    Some(human_attach_body(upload_id)),
    fn(status, body) {
      if status == 401 {
        self.human_abort_auth()
        return
      }
      if !self.human_active(id) {
        return
      }
      if status == 200 || status == 201 {
        let path = parse_human_attach_path(body)
        let agent_path = if path != "" { path } else { human_agent_path(name) }
        self.human_remove_entry(index)
        self.human_batch_attached.val = self.human_batch_attached.val + 1
        self.human_batch_last.val = agent_path
        self.load_human_files(id)
        self.human_drive(id)
        return
      }
      self.human_mark_failed(
        id,
        index,
        upload_id,
        name,
        "(HTTP " + status.to_string() + ") " + api_error(body),
      )
    },
    fn(message) {
      if !self.human_active(id) {
        return
      }
      self.human_mark_failed(id, index, upload_id, name, message)
    },
  )
}

///|
/// Process one queued human file: stage it (`POST /api/uploads`, then `PUT .../content`) unless
/// its upload id is already present, then attach it. Failures keep the entry for Retry/Remove,
/// and a mid-flight session switch never attaches to the new selection (the captured `id` and
/// `human_active` gate every callback; a staging upload reserved after the switch is dropped).
fn App::human_process(self : App, id : String, index : Int32) -> Unit {
  let list = self.human_staged.get()
  if index < 0 || index >= list.length() {
    self.human_drive(id)
    return
  }
  let item = list[index]
  let token = self.token.get()
  if token == "" || !self.human_active(id) {
    return
  }
  if item.upload_id != "" {
    self.human_attach_upload(id, index, item.upload_id, item.name)
    return
  }
  self.human_patch(index, "", "uploading", "")
  self.human_progress.set("Attaching " + item.name + "…")
  request(
    "POST",
    "/api/uploads",
    token,
    Some(new_upload_body(item.name, item.size)),
    fn(status, body) {
      if status == 401 {
        self.human_abort_auth()
        return
      }
      if !self.human_active(id) {
        // The person switched sessions while the console was reserving staging: never carry
        // this file to the new selection; drop the staging entry best-effort.
        if status == 200 || status == 201 {
          let staged_id = json_string(parse_json(body), "upload_id")
            .trim()
            .to_owned()
          if staged_id != "" {
            self.delete_upload(staged_id)
          }
        }
        return
      }
      if status != 200 && status != 201 {
        self.human_mark_failed(
          id,
          index,
          "",
          item.name,
          "(HTTP " + status.to_string() + ") " + api_error(body),
        )
        return
      }
      let upload_id = json_string(parse_json(body), "upload_id")
        .trim()
        .to_owned()
      if upload_id == "" {
        self.human_mark_failed(
          id,
          index,
          "",
          item.name,
          "the console did not return an upload id",
        )
        return
      }
      self.human_patch(index, upload_id, "uploading", "")
      put_file(
        "/api/uploads/" + encode_component(upload_id) + "/content",
        token,
        item.file,
        fn(put_status, put_body) {
          if put_status == 401 {
            self.human_abort_auth()
            return
          }
          if !self.human_active(id) {
            self.delete_upload(upload_id)
            return
          }
          if put_status != 200 && put_status != 201 {
            // A failed PUT may have removed the partial staging, so drop the id: Retry
            // starts a fresh POST.
            self.human_mark_failed(
              id,
              index,
              "",
              item.name,
              "(HTTP " + put_status.to_string() + ") " + api_error(put_body),
            )
            return
          }
          self.human_attach_upload(id, index, upload_id, item.name)
        },
        fn(message) {
          if !self.human_active(id) {
            return
          }
          self.human_mark_failed(id, index, "", item.name, message)
        },
      )
    },
    fn(message) {
      if !self.human_active(id) {
        return
      }
      self.human_mark_failed(id, index, "", item.name, message)
    },
  )
}

///|
/// Queue files chosen in the composer. Selection starts the sequential upload + attach
/// immediately; a person with a session that cannot take human files (not running, no human
/// channel, files off) gets nothing queued (the control is disabled in that case).
fn App::add_human_files(self : App, files : Array[@js.Any]) -> Unit {
  let id = self.selected.get()
  if id == "" || self.human_attaching.get() {
    return
  }
  let allowed = match self.meta.get() {
    Some(meta) => human_attach_unavailable(meta, self.host_files.get()) == ""
    None => false
  }
  if !allowed {
    return
  }
  let next : Array[HumanStaged] = []
  for item in self.human_staged.get() {
    next.push(item)
  }
  let mut added = false
  for file in files {
    let name = file._get("name").to_string()
    if name != "" {
      let size = match @js.parseFloat(file._get("size").to_string()) {
        Some(value) => value
        None => 0.0
      }
      next.push({ name, size, file, upload_id: "", state: "ready", error: "", })
      added = true
    }
  }
  if added {
    self.human_staged.set(next)
    self.human_start(id)
  }
}

///|
/// Remove one staged human entry (button disabled while a batch is in flight). If the bytes
/// were already staged, drop the staging entry best-effort.
fn App::remove_human_staged(self : App, index : Int32) -> Unit {
  if self.human_attaching.get() {
    return
  }
  let list = self.human_staged.get()
  if index < 0 || index >= list.length() {
    return
  }
  let removed = list[index]
  self.human_remove_entry(index)
  if removed.upload_id != "" {
    self.delete_upload(removed.upload_id)
  }
}

///|
/// Retry one failed human entry. An entry whose upload already succeeded keeps its upload id
/// and retries only the attach; one that failed while staging starts from POST /api/uploads.
fn App::retry_human_staged(self : App, index : Int32) -> Unit {
  if self.human_attaching.get() {
    return
  }
  let id = self.selected.get()
  if id == "" {
    return
  }
  let list = self.human_staged.get()
  if index < 0 || index >= list.length() {
    return
  }
  let item = list[index]
  if item.state != "failed" {
    return
  }
  self.human_patch(index, item.upload_id, "ready", "")
  self.human_start(id)
}

///|
/// `GET /api/sessions/{id}/human-files` — the files already on this session's human channel.
/// Loaded on select and after each attach. A 400/404 (files off on an older console, or a
/// session without the human channel) hides the list quietly rather than showing an error over
/// the composer; any other failure does the same. A response for a session the person has
/// already left is ignored.
fn App::load_human_files(self : App, id : String) -> Unit {
  let token = self.token.get()
  if token == "" || id == "" {
    return
  }
  request(
    "GET",
    "/api/sessions/" + encode_component(id) + "/human-files",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.selected.get() != id {
        return
      }
      if status == 200 {
        self.human_files.set(parse_human_files(body))
      } else {
        self.human_files.set([])
      }
    },
    fn(_message) {
      if self.selected.get() != id {
        return
      }
      self.human_files.set([])
    },
  )
}

///|
/// One staged human file chip: name, size, state and Remove (plus Retry when failed). Keyed
/// by its index, with every field read from the live list so a state change patches the chip.
fn human_staged_row(
  app : App,
  index : Int32,
  item : () -> HumanStaged,
) -> DomNode {
  let busy = fn() {
    app.human_attaching.get() ||
    item().state == "uploading" ||
    item().state == "attaching"
  }
  let actions : Array[DomNode] = [
    show(fn() { item().state == "failed" }, fn() {
      button(
        id="human-staged-retry-" + index.to_string(),
        class=human_retry_class(),
        dyn_attrs=[
          ("disabled", attr_dynamic_bool(busy)),
          ("aria-label", attr_dynamic(fn() { "Retry " + item().name })),
          (
            "title",
            attr_dynamic(fn() {
              let current = item()
              if current.error != "" {
                current.error
              } else {
                "Retry"
              }
            }),
          ),
        ],
        on=events().click(fn(_) { app.retry_human_staged(index) }),
      ) <| [
        text("Retry"),
      ]
    }),
  ]
  actions.push(
    button(
      id="human-staged-remove-" + index.to_string(),
      class=human_staged_remove_class(),
      dyn_attrs=[
        ("disabled", attr_dynamic_bool(busy)),
        ("aria-label", attr_dynamic(fn() { "Remove " + item().name })),
      ],
      on=events().click(fn(_) { app.remove_human_staged(index) }),
    ) <| [
      text("Remove"),
    ],
  )
  li(
    id="human-staged-item-" + index.to_string(),
    dyn_class=fn() { human_staged_row_class(item().state) },
    dyn_attrs=[
      ("data-file", attr_dynamic(fn() { item().name })),
      ("data-state", attr_dynamic(fn() { item().state })),
      (
        "title",
        attr_dynamic(fn() {
          let current = item()
          if current.error != "" {
            current.error
          } else {
            current.name
          }
        }),
      ),
    ],
  ) <| [
    span(class=staged_name_class()) <| [
      reactive_text(fn() { item().name }),
    ],
    span(class=staged_size_class()) <| [
      reactive_text(fn() { size_text(item().size) }),
    ],
    span(dyn_class=fn() { staged_state_class(item().state) }) <| [
      reactive_text(fn() { human_staged_text(item().state) }),
    ],
    div(class=human_staged_actions_class()) <| actions,
  ]
}

///|
/// One human-file row: name, the agent-visible `/human/files/<name>` path and the byte size.
/// Keyed by its index; its content reads the current row from the list signal.
fn human_file_row(index : Int32, file : () -> HumanFileInfo) -> DomNode {
  let name = fn() {
    let current = file()
    if current.name != "" {
      current.name
    } else {
      path_basename(current.path)
    }
  }
  let path = fn() {
    let current = file()
    if current.path != "" {
      current.path
    } else {
      human_agent_path(name())
    }
  }
  li(
    id="human-file-" + index.to_string(),
    class=human_file_row_class(),
    dyn_attrs=[
      ("data-file", attr_dynamic(name)),
      ("data-path", attr_dynamic(path)),
      ("data-id", attr_dynamic(fn() { file().id })),
    ],
  ) <| [
    div(class=file_main_class()) <| [
      span(class=file_name_class()) <| [
        reactive_text(name),
      ],
      span(class=human_file_meta_class()) <| [
        reactive_text(fn() { path() + " · " + size_text(file().bytes) }),
      ],
    ],
  ]
}

///|
/// The composer's human-channel area: staged chips (while uploading/attaching/failed) and the
/// session's attached human files with the agent path hint. The zone mounts only while there
/// is something to show and its two lists are index-keyed, so a batch update patches in
/// place and an empty composer renders no element.
fn human_files_view(app : App) -> DomNode {
  let staged = fn() { app.human_staged.get() }
  let files = fn() { app.human_files.get() }
  let has_staged = fn() { staged().length() > 0 }
  let has_files = fn() { files().length() > 0 }
  show(fn() { has_staged() || has_files() }, fn() {
    div(id="human-zone", class=human_zone_class()) <| [
      show(has_staged, fn() {
        fragment([
          ul(id="human-staged", class=human_file_list_class()) <| [
            index_each(staged, fn(item, index) {
              human_staged_row(app, index, item)
            }),
          ],
          show(fn() { app.human_progress.get() != "" }, fn() {
            p(id="human-staged-status", class=hint_class()) <| [
              reactive_text(fn() { app.human_progress.get() }),
            ]
          }),
        ])
      }),
      show(has_files, fn() {
        fragment([
          ul(id="human-files", class=human_file_list_class()) <| [
            index_each(files, fn(file, index) { human_file_row(index, file) }),
          ],
          p(id="human-files-hint", class=hint_class()) <| [
            text(
              "The agent can read these at /human/files/… (shell sessions).",
            ),
          ],
        ])
      }),
    ]
  })
}

// ---------------------------------------------------------------------------------------
// P1b: Git repository sources, Projects, patch export and push branch.
//
// The New form's source mode is one of: attached files, a repository URL, or a saved project.
// The controls clear each other (typing a repository clears a project and staged files,
// choosing a project clears the repository and staged files, attaching files clears both), so
// a create body never mixes them; the submit guards still refuse a mixed state defensively.
// Repo and project sessions are shell sessions: the same explicit Run commands tick that files
// need is required, nothing auto-ticks, and clearing the last source returns the tick to off.
//
// Projects are persistent records (GET/POST /api/projects, DELETE /api/projects/{id}); the
// Projects view creates/uses/deletes them, and "Use for new session" fills the New form.
// In a repo session the Files view renders the git source (no download), exports the workspace
// diff as `limes-<session>.patch`, and pushes the finished work copy to a branch.
// ---------------------------------------------------------------------------------------

///|
/// One saved project: a repository URL, an optional ref and instructions for the agent (the
/// console writes the instructions to `/human/project.md` for sessions created from it).
struct ProjectInfo {
  id : String
  name : String
  repo_url : String
  git_ref : String
  instructions : String
  created_at : String
  updated_at : String
}

///|
/// `POST /api/projects` body: `{name, repo_url, ref?, instructions}`. A blank ref is omitted so
/// the server keeps "no ref" rather than an empty string.
fn project_body(
  name : String,
  repo_url : String,
  git_ref : String,
  instructions : String,
) -> String {
  let entries : Array[(String, Json)] = [
    ("name", Json::string(name)),
    ("repo_url", Json::string(repo_url)),
  ]
  if git_ref != "" {
    entries.push(("ref", Json::string(git_ref)))
  }
  entries.push(("instructions", Json::string(instructions)))
  Json::object(Map::Map(entries)).stringify()
}

///|
/// One `created_at`/`updated_at`-style field: Unix seconds become `YYYY-MM-DD HH:MM UTC`; a
/// string value is shown as sent; anything else is blank.
fn time_field_text(row : Json, key : String) -> String {
  match row {
    Object(m) =>
      match m.get(key) {
        Some(Number(n, ..)) => epoch_text(n.to_int64())
        Some(String(s)) => s
        _ => ""
      }
    _ => ""
  }
}

///|
/// One project row; missing or mistyped fields default so a partial answer still renders.
fn parse_project_row(row : Json) -> ProjectInfo {
  {
    id: json_string(row, "id"),
    name: json_string(row, "name"),
    repo_url: json_string(row, "repo_url"),
    git_ref: json_string(row, "ref"),
    instructions: json_string(row, "instructions"),
    created_at: time_field_text(row, "created_at"),
    updated_at: time_field_text(row, "updated_at"),
  }
}

///|
/// `GET /api/projects`: `{projects: [...]}` (a bare array is tolerated).
fn parse_projects(body : String) -> Array[ProjectInfo] {
  let out : Array[ProjectInfo] = []
  let data = parse_json(body)
  let rows : Array[Json] = match data {
    Array(items) => items
    Object(_) =>
      match json_field(data, "projects") {
        Array(items) => items
        _ => []
      }
    _ => []
  }
  for row in rows {
    out.push(parse_project_row(row))
  }
  out
}

///|
/// A short one-line excerpt of a project's instructions for the card (model/person text is
/// shown as plain text, never HTML). Empty stays empty; long text is cut with an ellipsis.
fn project_excerpt(text : String) -> String {
  let trimmed = text.trim().to_owned()
  if trimmed.length() <= 120 {
    trimmed
  } else {
    trimmed.clamped_view(end=120).to_owned() + "…"
  }
}

///|
/// The name to show for a project id: the loaded project's name when it matches, else the id
/// itself (a deleted project or one not loaded yet still identifies the session).
fn project_label(projects : Array[ProjectInfo], id : String) -> String {
  for project in projects {
    if project.id == id && project.name != "" {
      return project.name
    }
  }
  id
}

///|
/// One project by id, or None when the list no longer carries it (the option is leaving the
/// select in the same reconciliation).
fn project_for_id(projects : Array[ProjectInfo], id : String) -> ProjectInfo? {
  for project in projects {
    if project.id == id {
      return Some(project)
    }
  }
  None
}

///|
/// A project's `<option>` label: its name (plus the repository URL when both exist), or the
/// repository URL when the project has no name.
fn project_option_text(project : ProjectInfo) -> String {
  if project.name != "" {
    if project.repo_url != "" {
      project.name + " — " + project.repo_url
    } else {
      project.name
    }
  } else {
    project.repo_url
  }
}

///|
/// Which single source mode the New form is in: `"files"`, `"repo"`, `"project"` or `"none"`.
fn source_mode(
  files_attached : Bool,
  repo_selected : Bool,
  project_selected : Bool,
) -> String {
  if files_attached {
    "files"
  } else if repo_selected {
    "repo"
  } else if project_selected {
    "project"
  } else {
    "none"
  }
}

///|
/// How many source modes are selected. The controls keep this at 0 or 1; more than one is the
/// defensive mixed state the submit guards refuse.
fn source_mode_count(
  files_attached : Bool,
  repo_selected : Bool,
  project_selected : Bool,
) -> Int32 {
  (if files_attached { 1 } else { 0 }) +
  (if repo_selected { 1 } else { 0 }) +
  (if project_selected { 1 } else { 0 })
}

///|
/// Whether any source mode is selected (all of them are shell sessions).
fn source_selected(
  files_attached : Bool,
  repo_selected : Bool,
  project_selected : Bool,
) -> Bool {
  files_attached || repo_selected || project_selected
}

///|
/// Whether the form is blocked because a source is selected but Run commands is unticked.
/// Selecting files, a repository or a project never ticks the box on its own.
fn source_needs_shell_grant(has_source : Bool, allow_shell : Bool) -> Bool {
  files_need_shell_grant(has_source, allow_shell)
}

///|
/// Whether a repository URL makes the repo source mode active (whitespace alone is empty).
fn repo_source_selected(url : String) -> Bool {
  url.trim() != ""
}

///|
/// The notice when a submit is tried while more than one source mode is selected. The controls
/// clear each other, so this is only reachable defensively (or programmatically).
fn mixed_sources_error() -> String {
  "Choose one source per session: attached files, a repository, or a project. Clear the others and try again."
}

///|
/// The form-error sentence when a repo/project Create is tried without the Run commands tick.
fn source_shell_consent_error(mode : String) -> String {
  if mode == "repo" {
    "A repository is read through shell commands: tick Run commands to continue, or clear the repository."
  } else if mode == "project" {
    "A project is read through shell commands: tick Run commands to continue, or clear the project."
  } else {
    shell_consent_error()
  }
}

///|
/// The explanation under Run commands for the current source mode.
fn source_shell_hint(mode : String, allow_shell : Bool) -> String {
  if mode == "files" {
    shell_hint_for(true, allow_shell)
  } else if mode == "repo" {
    if allow_shell {
      "Run commands is on: the repository is read through shell commands; the agent works in a throwaway copy."
    } else {
      "A repository is read through shell commands; tick Run commands to continue, or clear the repository. The agent works in a throwaway copy."
    }
  } else if mode == "project" {
    if allow_shell {
      "Run commands is on: the project's repository is read through shell commands; the agent works in a throwaway copy."
    } else {
      "A project clones its repository and reads it through shell commands; tick Run commands to continue, or clear the project. The agent works in a throwaway copy."
    }
  } else {
    shell_hint_for(false, allow_shell)
  }
}

///|
/// Whether the loaded sources include a git repository (a repo session can push a branch).
fn has_git_source_in(sources : Array[SourceInfo]) -> Bool {
  for source in sources {
    if source.kind == "git" {
      return true
    }
  }
  false
}

///|
/// `POST /api/sessions/{id}/push` body: `{branch}` when a branch was typed, else `{}` so the
/// server applies its default `limes/<session>`.
fn push_body(branch : String) -> String {
  let entries : Array[(String, Json)] = []
  if branch != "" {
    entries.push(("branch", Json::string(branch)))
  }
  Json::object(Map::Map(entries)).stringify()
}

///|
/// Why Push branch is unavailable for a loaded session, or "" when it is available. Pushing is a
/// person action on a finished repo session: not while it runs, and only when a git source is
/// loaded.
fn push_unavailable_reason(
  running : Bool,
  sources_loaded : Bool,
  has_repo : Bool,
) -> String {
  if running {
    "This session is still running; stop it before pushing a branch."
  } else if !sources_loaded {
    "Loading the session's repository source…"
  } else if !has_repo {
    "This session has no git repository source to push to."
  } else {
    ""
  }
}

///|
/// Clear the New form's staged files (and their staging uploads) without closing the form.
/// Used when the person switches the source mode to a repository or a project.
fn App::clear_staged_files(self : App) -> Unit {
  for item in self.staged.get() {
    if item.upload_id != "" {
      self.delete_upload(item.upload_id)
    }
  }
  @resource.batch(fn() {
    self.staged.set([])
    self.upload_progress.set("")
  })
}

///|
/// The Repository URL input. Typing a non-empty URL switches the form to repo mode: staged files
/// and any selected project are cleared (one source per session); the explicit Run commands tick
/// is not touched while a source remains, but clearing the URL back to empty returns the tick to
/// off when no other source is selected (fail-closed).
fn App::set_repo_url(self : App, value : String) -> Unit {
  self.new_repo_url.val = value
  let selected = repo_source_selected(value)
  let was = self.new_repo_selected.get()
  if selected {
    if self.new_project.get() != "" {
      self.new_project.set("")
    }
    if self.staged.get().length() > 0 {
      self.clear_staged_files()
    }
    if !was {
      self.new_repo_selected.set(true)
    }
  } else {
    if was {
      self.new_repo_selected.set(false)
    }
    if self.staged.get().length() == 0 && self.new_project.get() == "" {
      self.new_allow_shell.set(false)
    }
  }
}

///|
fn App::set_repo_ref(self : App, value : String) -> Unit {
  self.new_repo_ref.val = value
}

///|
/// The Project select. Choosing a project switches the form to project mode: the repository
/// URL/ref and staged files are cleared; clearing the selection back to "No project" returns
/// Run commands to off when no other source remains.
fn App::set_project_selection(self : App, id : String) -> Unit {
  self.new_project.set(id)
  if id != "" {
    if self.new_repo_url.val != "" || self.new_repo_selected.get() {
      self.new_repo_url.val = ""
      self.new_repo_ref.val = ""
      self.new_repo_selected.set(false)
    }
    self.sync_new_form_drafts()
    if self.staged.get().length() > 0 {
      self.clear_staged_files()
    }
  } else if self.staged.get().length() == 0 && !self.new_repo_selected.get() {
    self.new_allow_shell.set(false)
  }
}

///|
/// "Use for new session": close the Projects view, open the New form, and select the project.
/// The person still has to tick Run commands for the project's shell session.
fn App::use_project(self : App, id : String) -> Unit {
  if id == "" || !self.host_files.get() {
    return
  }
  self.show_projects.set(false)
  self.show_tools.set(false)
  self.close_files()
  self.clear_files_data()
  self.open_new()
  self.set_project_selection(id)
  self.request_focus("new-task")
}

///|
/// Open the Projects view (closing Files/Tools, which share the right pane) and load the list.
fn App::open_projects(self : App) -> Unit {
  self.close_files()
  self.show_tools.set(false)
  self.show_proposals.set(false)
  self.close_registry_views()
  self.show_projects.set(true)
  self.load_projects()
}

///|
/// The sidebar's Projects button.
fn App::toggle_projects(self : App) -> Unit {
  if self.show_projects.get() {
    self.show_projects.set(false)
    return
  }
  self.open_projects()
}

///|
/// Forget the Projects view, its list and its create form (disconnect / token rejection).
fn App::reset_projects_state(self : App) -> Unit {
  self.show_projects.set(false)
  self.projects.set([])
  self.projects_loaded.set(false)
  self.projects_loading.set(false)
  self.projects_error.set("")
  self.project_saving.set(false)
  self.project_name.val = ""
  self.project_url.val = ""
  self.project_ref.val = ""
  self.project_instructions.val = ""
}

///|
/// Reset the per-session repo actions (push branch input, in-flight flags). Called when the
/// selection changes and when file-view data is cleared.
fn App::reset_git_actions(self : App) -> Unit {
  self.push_branch.val = ""
  self.pushing.set(false)
  self.patch_exporting.set(false)
}

///|
/// `GET /api/projects` — the saved projects (also feeds the New form's project select). A
/// selected project that no longer exists is cleared; when it was the only source, Run commands
/// returns to off. Failures stay in `projects_error` for the Projects view; the New form simply
/// shows no extra options.
fn App::load_projects(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.projects_loading.get() {
    return
  }
  self.projects_loading.set(true)
  self.projects_error.set("")
  request(
    "GET",
    "/api/projects",
    token,
    None,
    fn(status, body) {
      if self.token.get() != token {
        return
      }
      self.projects_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        let list = parse_projects(body)
        self.projects.set(list)
        self.projects_loaded.set(true)
        let selected = self.new_project.get()
        if selected != "" {
          let mut found = false
          for project in list {
            if project.id == selected {
              found = true
            }
          }
          if !found {
            self.new_project.set("")
            if self.staged.get().length() == 0 && !self.new_repo_selected.get() {
              self.new_allow_shell.set(false)
            }
          }
        }
        return
      }
      self.projects_error.set(
        "could not load projects (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.projects_loading.set(false)
      self.projects_error.set("could not load projects: " + message)
    },
  )
}

///|
/// `POST /api/projects` — create a project from the form. Success clears the form, reloads the
/// list and says so; a refusal keeps the typed values and shows the console's sentence.
fn App::create_project(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.project_saving.get() {
    return
  }
  let name = self.project_name.val.trim().to_owned()
  let url = self.project_url.val.trim().to_owned()
  let git_ref = self.project_ref.val.trim().to_owned()
  let instructions = self.project_instructions.val
  if name == "" {
    self.notice.set("Project name is required.")
    return
  }
  if url == "" {
    self.notice.set("Repository URL is required.")
    return
  }
  self.project_saving.set(true)
  self.clear_notice()
  request(
    "POST",
    "/api/projects",
    token,
    Some(project_body(name, url, git_ref, instructions)),
    fn(status, body) {
      if status == 401 {
        self.project_saving.set(false)
        self.reject_token()
        return
      }
      if status == 201 || status == 200 {
        self.project_name.val = ""
        self.project_url.val = ""
        self.project_ref.val = ""
        self.project_instructions.val = ""
        self.project_saving.set(false)
        self.say("project \"" + name + "\" created", ok=true)
        self.load_projects()
        return
      }
      self.project_saving.set(false)
      self.notice.set(
        "could not save the project (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      self.project_saving.set(false)
      self.notice.set("could not save the project: " + message)
    },
  )
}

///|
/// `DELETE /api/projects/{id}` — remove a project and reload the list. Sessions keep their own
/// repo source and project id; only the saved record goes. If the deleted project was selected
/// in the New form, that selection is cleared (and Run commands returns to off with no source).
fn App::delete_project(self : App, project : ProjectInfo) -> Unit {
  let token = self.token.get()
  if token == "" || self.project_saving.get() {
    return
  }
  self.project_saving.set(true)
  self.clear_notice()
  request(
    "DELETE",
    "/api/projects/" + encode_component(project.id),
    token,
    None,
    fn(status, body) {
      self.project_saving.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 204 || status == 200 {
        if self.new_project.get() == project.id {
          self.new_project.set("")
          if self.staged.get().length() == 0 && !self.new_repo_selected.get() {
            self.new_allow_shell.set(false)
          }
        }
        let label = if project.name != "" { project.name } else { project.id }
        self.say("project \"" + label + "\" deleted", ok=true)
        self.load_projects()
        return
      }
      self.notice.set(
        "could not delete the project (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      self.project_saving.set(false)
      self.notice.set("could not delete the project: " + message)
    },
  )
}

///|
/// `GET /api/sessions/{id}/export/patch` — download the host-written workspace diff as
/// `limes-<id>.patch` through a blob URL (the bearer token stays in the header, never in a
/// URL). A 404 is the normal "no diff yet" answer and is reported as such.
fn App::export_patch(self : App) -> Unit {
  let token = self.token.get()
  let id = self.selected.get()
  if token == "" || id == "" || self.patch_exporting.get() {
    return
  }
  self.patch_exporting.set(true)
  fetch_blob(
    "/api/sessions/" + encode_component(id) + "/export/patch",
    token,
    fn(status, blob, body) {
      self.patch_exporting.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        js_download_blob(blob, "limes-" + id + ".patch")
        return
      }
      if status == 404 {
        self.notice.set(
          "no patch to export yet: no diff has been written for this session",
        )
        return
      }
      self.notice.set(
        "could not export the patch (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      self.patch_exporting.set(false)
      self.notice.set("could not export the patch: " + message)
    },
  )
}

///|
/// `POST /api/sessions/{id}/push {branch?}` — a person action on a finished repo session. The
/// branch input is optional: blank sends `{}` and lets the server default to `limes/<session>`.
/// Success clears the input and shows the pushed branch + commit; a failure keeps whatever the
/// person typed and shows the console's sentence.
fn App::push_session(self : App) -> Unit {
  let token = self.token.get()
  let id = self.selected.get()
  if token == "" || id == "" || self.pushing.get() {
    return
  }
  let running = match self.meta.get() {
    Some(loaded) => loaded.running
    None => true
  }
  let reason = push_unavailable_reason(
    running,
    self.sources_loaded.get(),
    has_git_source_in(self.sources.get()),
  )
  if reason != "" {
    return
  }
  let branch = self.push_branch.val.trim().to_owned()
  self.pushing.set(true)
  self.clear_notice()
  request(
    "POST",
    "/api/sessions/" + encode_component(id) + "/push",
    token,
    Some(push_body(branch)),
    fn(status, body) {
      if status == 401 {
        self.pushing.set(false)
        self.reject_token()
        return
      }
      if self.selected.get() != id {
        self.pushing.set(false)
        return
      }
      if status == 200 {
        let data = parse_json(body)
        let response_branch = json_string(data, "branch")
        let commit = json_string(data, "commit")
        let shown_branch = if response_branch != "" {
          response_branch
        } else if branch != "" {
          branch
        } else {
          "limes/" + id
        }
        let shown_commit = if commit != "" { commit } else { "?" }
        self.push_branch.val = ""
        self.pushing.set(false)
        self.say("pushed " + shown_branch + " at " + shown_commit, ok=true)
        return
      }
      self.pushing.set(false)
      self.notice.set(
        "could not push the branch (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      self.pushing.set(false)
      if self.selected.get() != id {
        return
      }
      self.notice.set("could not push the branch: " + message)
    },
  )
}

///|
/// The Project `<select>`: a blank "No project" option plus one option per loaded project.
/// The native `<select>` is built through `jsx` because luna has no select/option factory; its
/// `change` handler lives on the wrapping row (change events bubble). Options are keyed by
/// project id and read the current project from the list signal, so a refresh patches the
/// existing options; the selected option follows `new_project`.

///|
/// `GET /api/providers` for the New form's optional pre-launch provider select. Only enabled
/// providers are offered (the console refuses a disabled one with 409 at create too). A
/// selected provider that disappeared/disabled resets to "Use default provider".
fn App::load_new_providers(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.new_providers_loading.get() {
    return
  }
  self.new_providers_loading.set(true)
  self.new_providers_error.set("")
  request(
    "GET",
    "/api/providers",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.new_providers_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        let names : Array[String] = []
        for provider in parse_providers(reply) {
          if provider.name != "" && provider.enabled {
            names.push(provider.name)
          }
        }
        self.new_providers.set(names)
        self.new_providers_loaded.set(true)
        self.new_providers_error.set("")
        let current = self.new_provider.get()
        if current != "" {
          let mut still_enabled = false
          for name in names {
            if name == current {
              still_enabled = true
            }
          }
          if !still_enabled {
            self.new_provider.set("")
          }
        }
        return
      }
      self.new_providers_error.set(
        registry_error_text("load providers", status, reply),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.new_providers_loading.set(false)
      self.new_providers_error.set(
        registry_network_text("load providers", message),
      )
    },
  )
}

///|
/// The New form's Provider select: "Use default provider" plus enabled provider names.
fn new_provider_select_node(app : App) -> DomNode {
  let selected = fn() { app.new_provider.get() }
  let names = fn() { app.new_providers.get() }
  let attrs = [
    ("id", attr_static("new-provider")),
    ("className", attr_static(new_project_class())),
    ("aria-label", attr_static("Provider for the new session")),
    (
      "value",
      attr_dynamic(fn() {
        let _ = names()
        selected()
      }),
    ),
  ]
  jsx("select", attrs, [
    jsx(
      "option",
      [
        ("value", attr_static("")),
        ("selected", attr_dynamic_bool(fn() { selected() == "" })),
      ],
      [text("Use default provider")],
    ),
    for_each(fn() { names() }, fn(name, _i) {
      jsx(
        "option",
        [
          ("value", attr_static(name)),
          ("selected", attr_dynamic_bool(fn() { selected() == name })),
        ],
        [text(name)],
      )
    }),
  ])
}

///|
/// The optional pre-launch Provider row, loading/error hints and the no-provider fact.
fn new_provider_zone(app : App) -> Array[DomNode] {
  [
    div(
      class=new_source_row_class("new-provider-row"),
      on=events().change(fn(ev) {
        app.new_provider.set(ev.target().as_any()._get("value").to_string())
      }),
    ) <| [
      label(for_="new-provider", class=new_source_label_class()) <| [
        text("Provider"),
      ],
      new_provider_select_node(app),
    ],
    show(fn() { app.new_providers_error.get() != "" }, fn() {
      p(id="new-provider-error", class=hint_class()) <| [
        reactive_text(fn() { app.new_providers_error.get() }),
      ]
    }),
    show(fn() { app.new_providers_loading.get() }, fn() {
      p(id="new-provider-loading", class=hint_class()) <| [
        text("Loading providers…"),
      ]
    }),
    show(
      fn() {
        app.new_providers_loaded.get() &&
        app.new_providers.get().length() == 0 &&
        app.new_providers_error.get() == ""
      },
      fn() {
        p(id="new-provider-empty", class=hint_class()) <| [
          text(
            "No enabled providers configured — add one in the Providers view. The session will use the default and cannot lease until a provider is available.",
          ),
        ]
      },
    ),
  ]
}

///|
fn project_select_node(app : App) -> DomNode {
  let selected = fn() { app.new_project.get() }
  let projects = fn() { app.projects.get() }
  let option_for = fn(id : String) {
    jsx(
      "option",
      [
        ("value", attr_static(id)),
        ("selected", attr_dynamic_bool(fn() { selected() == id })),
      ],
      [
        reactive_text(fn() {
          match project_for_id(projects(), id) {
            Some(project) => project_option_text(project)
            None => ""
          }
        }),
      ],
    )
  }
  let attrs = [
    ("id", attr_static("new-project")),
    ("className", attr_static(new_project_class())),
    ("aria-label", attr_static("Project for the new session")),
    (
      "value",
      attr_dynamic(fn() {
        let _ = projects()
        selected()
      }),
    ),
  ]
  jsx("select", attrs, [
    jsx(
      "option",
      [
        ("value", attr_static("")),
        ("selected", attr_dynamic_bool(fn() { selected() == "" })),
      ],
      [text("No project (plain session)")],
    ),
    for_each(
      fn() {
        let ids : Array[String] = []
        for project in projects() {
          ids.push(project.id)
        }
        ids
      },
      fn(id, _) { option_for(id) },
    ),
  ])
}

///|
/// The New form's repository + project controls (plus the single-source hint). Rendered only
/// when `/api/host` says file sources (uploads, git repos and projects all need the shared
/// state root) are available; `files_attach_zone` shows the explanation otherwise. The inputs
/// read their Refs once at mount (typing is never repainted); the project select and its hint
/// are reactive.
fn new_repo_project_zone(app : App) -> Array[DomNode] {
  let parts : Array[DomNode] = []
  parts.push(
    p(id="new-source-hint", class=new_source_hint_class()) <| [
      text(
        "One source per session: attached files, a repository, or a project.",
      ),
    ],
  )
  parts.push(
    div(class=new_source_row_class("new-repo-row")) <| [
      label(for_="new-repo-url", class=new_source_label_class()) <| [
        text("Repository"),
      ],
      input(
        id="new-repo-url",
        class=new_repo_url_class(),
        type_="text",
        placeholder="https://host/owner/repo.git",
        value=app.new_repo_url.val,
        dyn_attrs=[
          ("aria-label", attr_static("Repository URL for the new session")),
        ],
        on=events()
          .input(fn(ev) {
            app.set_repo_url(ev.target().as_any()._get("value").to_string())
          })
          .keydown(fn(ev) {
            if ev.key == "Enter" && (ev.ctrlKey || ev.metaKey) {
              ev.preventDefault()
              app.create_new()
            }
          }),
      ),
      input(
        id="new-repo-ref",
        class=new_repo_ref_class(),
        type_="text",
        placeholder="branch, tag, or commit (optional)",
        value=app.new_repo_ref.val,
        dyn_attrs=[
          ("aria-label", attr_static("Repository ref for the new session")),
        ],
        on=events()
          .input(fn(ev) {
            app.set_repo_ref(ev.target().as_any()._get("value").to_string())
          })
          .keydown(fn(ev) {
            if ev.key == "Enter" && (ev.ctrlKey || ev.metaKey) {
              ev.preventDefault()
              app.create_new()
            }
          }),
      ),
    ],
  )
  parts.push(
    p(id="new-repo-hint", class=hint_class()) <| [
      text(
        "Cloned by the console before launch (https://, http:// or file://; no SSH). Credentials come from the console's git token, never typed here.",
      ),
    ],
  )
  parts.push(
    div(
      class=new_source_row_class("new-project-row"),
      on=events().change(fn(ev) {
        let value = ev.target().as_any()._get("value").to_string()
        app.set_project_selection(value)
      }),
    ) <| [
      label(for_="new-project", class=new_source_label_class()) <| [
        text("Project"),
      ],
      project_select_node(app),
    ],
  )
  let project_hint = fn() {
    let selected = app.new_project.get()
    if selected != "" {
      let name = project_label(app.projects.get(), selected)
      "Project " +
      name +
      ": its repository is cloned into the session and its instructions are written to /human/project.md."
    } else if app.projects_loaded.get() && app.projects.get().length() == 0 {
      "No projects yet — create one under Projects."
    } else {
      ""
    }
  }
  parts.push(
    show(fn() { project_hint() != "" }, fn() {
      p(id="new-project-hint", class=hint_class()) <| [
        reactive_text(project_hint),
      ]
    }),
  )
  parts
}

///|
/// The Files view's repo actions: Download patch (any session with a workspace diff) and Push
/// branch (a finished session with a git source). Push is disabled with the reason in its title
/// while the session runs, while its sources are loading, or for a non-repo session. All reads
/// happen in dynamic callbacks so a sources/meta/push update patches the row in place.
fn git_actions_row(app : App) -> DomNode {
  let selected = fn() { app.selected.get() }
  let has_git = fn() { has_git_source_in(app.sources.get()) }
  let running = fn() {
    match app.meta.get() {
      Some(loaded) => loaded.running
      None => true
    }
  }
  let push_reason = fn() {
    match app.meta.get() {
      None => "Session details are still loading."
      Some(_) =>
        push_unavailable_reason(running(), app.sources_loaded.get(), has_git())
    }
  }
  let pushing = fn() { app.pushing.get() }
  let push_disabled = fn() { push_reason() != "" || pushing() }
  let push_title = fn() {
    if pushing() {
      "Pushing branch…"
    } else if push_reason() != "" {
      push_reason()
    } else {
      "Push the session's work copy to a branch on the source remote (no force)"
    }
  }
  let exporting = fn() { app.patch_exporting.get() }
  let export_title = fn() {
    if exporting() {
      "Exporting patch…"
    } else {
      "Download the workspace diff as limes-" + selected() + ".patch"
    }
  }
  div(id="git-actions", class=files_git_actions_class()) <| [
    action_button(
      "export-patch",
      download_button_class(),
      fn() { "Download patch" },
      exporting,
      fn() { app.export_patch() },
      title=export_title,
      aria_label="Download patch",
    ),
    input(
      id="push-branch-input",
      class=push_input_class(),
      type_="text",
      placeholder="limes/<session>",
      dyn_attrs=[
        (
          "value",
          attr_dynamic(fn() {
            let _ = pushing()
            app.push_branch.val
          }),
        ),
        ("disabled", attr_dynamic_bool(push_disabled)),
        ("aria-label", attr_static("Branch to push to")),
        ("title", attr_dynamic(push_title)),
      ],
      on=events()
        .input(fn(ev) {
          app.push_branch.val = ev.target().as_any()._get("value").to_string()
        })
        .keydown(fn(ev) {
          if ev.key == "Enter" {
            ev.preventDefault()
            app.push_session()
          }
        }),
    ),
    action_button(
      "push-branch",
      push_button_class(),
      fn() { "Push branch" },
      push_disabled,
      fn() { app.push_session() },
      title=push_title,
      aria_label="Push branch",
    ),
  ]
}

///|
/// One project card: name, repository URL, ref, instructions excerpt, timestamps, and the Use /
/// Delete actions. Every field is rendered as text; only the action state is dynamic.
fn project_card(app : App, index : Int32, project : ProjectInfo) -> DomNode {
  let saving = fn() { app.project_saving.get() }
  let shown_name = if project.name != "" { project.name } else { project.id }
  let ref_text = if project.git_ref != "" {
    "ref " + project.git_ref
  } else {
    "default branch"
  }
  let instructions = if project.instructions.trim() == "" {
    "No instructions"
  } else {
    project_excerpt(project.instructions)
  }
  let use_title = fn() {
    if !app.host_files.get() {
      files_unavailable_text()
    } else if saving() {
      "Saving…"
    } else {
      "Open the New form with this project selected"
    }
  }
  let children : Array[DomNode] = [
    div(class=project_head_class()) <| [
      span(class=project_name_class()) <| [
        text(shown_name),
      ],
      span(class=project_ref_class()) <| [
        text(ref_text),
      ],
    ],
    span(class=project_url_class()) <| [
      text(project.repo_url),
    ],
    p(class=project_instructions_class()) <| [
      text(instructions),
    ],
    span(class=project_times_class()) <| [
      text(
        "created " + project.created_at + " · updated " + project.updated_at,
      ),
    ],
    div(class=project_actions_class()) <| [
      action_button(
        "project-use-" + index.to_string(),
        download_button_class(),
        fn() { "Use for new session" },
        fn() { !app.host_files.get() || saving() },
        fn() { app.use_project(project.id) },
        title=use_title,
      ),
      action_button(
        "project-delete-" + index.to_string(),
        delete_button_class(),
        fn() { "Delete" },
        saving,
        fn() { app.delete_project(project) },
        title=fn() { "Delete this project record" },
      ),
    ],
  ]
  list_card(
    "project-" + index.to_string(),
    project_card_class(),
    project.name,
    [("data-id", project.id)],
    children,
  )
}

///|
/// The right pane's Projects view: header (Refresh/Close), loading/empty/error/list states and
/// the create form. The frame is built once per open; the count, states, list and form update in
/// place. The session list, notice and connection banner stay around it.
fn projects_view(app : App) -> DomNode {
  let list = fn() { app.projects.get() }
  let loading = fn() { app.projects_loading.get() }
  let loaded = fn() { app.projects_loaded.get() }
  let error = fn() { app.projects_error.get() }
  let saving = fn() { app.project_saving.get() }
  let has_rows = fn() { list().length() > 0 }
  let actions : Array[DomNode] = [
    action_button(
      "projects-refresh",
      cancel_button_class(),
      fn() { "Refresh" },
      loading,
      fn() { app.load_projects() },
    ),
    action_button(
      "projects-close",
      cancel_button_class(),
      fn() { "Close" },
      fn() { false },
      fn() { app.show_projects.set(false) },
    ),
  ]
  let field_value = fn(ref_ : Ref[String]) {
    fn() {
      let _ = saving()
      ref_.val
    }
  }
  let children : Array[DomNode] = [
    pane_header(
      "Projects",
      "projects-count",
      fn() { list().length().to_string() },
      actions,
    ),
    error_hint("projects-error", error, class_=notice_class(false)),
    state_hint(
      "projects-loading",
      fn() { error() == "" && (!loaded() || (loading() && !has_rows())) },
      fn() { "Loading projects…" },
      class_=hint_class(),
    ),
    state_hint(
      "projects-empty",
      fn() { error() == "" && loaded() && !has_rows() && !loading() },
      fn() {
        "No projects yet. Create one below, or use a repository URL in a new session."
      },
      class_=hint_class(),
    ),
    card_list(
      "projects",
      project_list_class(),
      fn() { error() == "" && loaded() && has_rows() },
      list,
      fn(project, index) { project_card(app, index, project) },
    ),
    form_shell(
      "project-form",
      [
        form_title(
          "",
          fn() { "New project" },
          class_=project_form_title_class(),
        ),
        form_field(
          "project-name",
          "text",
          fn() { "Project name" },
          field_value(app.project_name),
          saving,
          "Project name",
          fn(value) { app.project_name.val = value },
          class_=project_field_class(),
        ),
        form_field(
          "project-url",
          "text",
          fn() { "https://host/owner/repo.git" },
          field_value(app.project_url),
          saving,
          "Project repository URL",
          fn(value) { app.project_url.val = value },
          class_=project_field_class(),
        ),
        form_field(
          "project-ref",
          "text",
          fn() { "Branch, tag, or commit (optional)" },
          field_value(app.project_ref),
          saving,
          "Project ref (optional)",
          fn(value) { app.project_ref.val = value },
          class_=project_field_class(),
        ),
        form_textarea(
          "project-instructions",
          "Instructions for the agent (optional) — written to /human/project.md",
          field_value(app.project_instructions),
          saving,
          "Project instructions (optional)",
          fn(value) { app.project_instructions.val = value },
          class_=project_instructions_input_class(),
        ),
        form_actions(
          [
            action_button(
              "project-save",
              create_button_class(),
              fn() { if saving() { "Saving…" } else { "Save project" } },
              saving,
              fn() { app.create_project() },
            ),
          ],
          class_=project_form_actions_class(),
        ),
        form_hint(
          "",
          fn() {
            "A project stores a repository and optional instructions. Every session created from it gets its own clone and its own copy of the instructions at /human/project.md."
          },
          class_=project_form_hint_class(),
        ),
      ],
      class_=project_form_class(),
    ),
  ]
  pane_frame("projects-view", projects_view_class(), children)
}
