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
/// Whether the form is blocked because files need a shell grant the person has not ticked.
/// Attaching files never grants shell on its own: it is an explicit operator decision.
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
  match row {
    Object(m) =>
      match m.get("created_at") {
        Some(Number(n, ..)) => epoch_text(n.to_int64())
        Some(String(s)) => s
        _ => ""
      }
    _ => ""
  }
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
/// send. The optional `sha256` is left to the server in P0 (it records the digest on finish).
fn new_upload_body(name : String, size : Double) -> String {
  let entries : Array[(String, Json)] = [
    ("name", Json::string(name)),
    ("size", Json::number(size)),
  ]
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
/// `GET /api/host` — whether this console can serve session file sources. Fetched on connect
/// (and on every list load/retry). Anything other than `200 {files: true}` — a 404 from an older
/// console, a 500, or an unreachable console — leaves file sources off, and no file endpoint is
/// called while they are off.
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
      if status == 200 {
        self.host_files.set(parse_host_files(body))
      } else {
        self.host_files.set(false)
      }
      self.host_loaded.set(true)
    },
    fn(_message) {
      if self.token.get() != token {
        return
      }
      self.host_files.set(false)
      self.host_loaded.set(true)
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
    // Fail-closed: removing the last attached file resets Run commands to off, so the next
    // session starts from the default even if this one was ticked for the files.
    if next.length() == 0 {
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
  self.staged.set([])
  self.upload_progress.set("")
  self.new_allow_shell.set(false)
  self.creating.set(false)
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
/// `POST /api/sessions` for the files path: the task, optional model, `allow_shell: true` (only
/// when the person ticked Run commands) and `sources: [{kind:"upload", upload_id}]` for the
/// attached files. Files without the tick are refused here before any request: attaching files
/// never grants shell by itself. The server errors are shown in the console's own words; the
/// form and its staged ids stay so Create can be pressed again.
fn App::submit_create(self : App) -> Unit {
  let token = self.token.get()
  if token == "" {
    self.creating.set(false)
    self.upload_progress.set("")
    return
  }
  let task = self.new_task.val.trim().to_owned()
  let model = self.new_model.val.trim().to_owned()
  let staged = self.staged.get()
  let upload_ids : Array[String] = []
  for item in staged {
    if item.upload_id != "" {
      upload_ids.push(item.upload_id)
    }
  }
  if staged.length() > 0 && upload_ids.length() != staged.length() {
    self.creating.set(false)
    self.upload_progress.set("")
    self.notice.set(
      "Some files are not uploaded yet; press Create to try again.",
    )
    return
  }
  let allow_shell = self.new_allow_shell.get()
  if files_need_shell_grant(staged.length() > 0, allow_shell) {
    self.creating.set(false)
    self.upload_progress.set("")
    self.notice.set(shell_consent_error())
    return
  }
  self.creating.set(true)
  self.upload_progress.set("")
  request(
    "POST",
    "/api/sessions",
    token,
    Some(new_session_body(task, model~, allow_shell~, sources=upload_ids)),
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
}

///|
/// The detail pane's Files button. Disabled (with the reason in its title) when `/api/host`
/// reported no file sources; the hint below the header says so in words too.
fn files_toggle_button(app : App) -> DomNode {
  let enabled = app.host_files.get()
  let title = if enabled {
    "Browse this session's sources, workspace, outputs and diff"
  } else {
    files_unavailable_text()
  }
  button(
    id="files-toggle",
    class="files-toggle",
    disabled=!enabled,
    dyn_attrs=[
      ("title", attr_static(title)),
      ("aria-label", attr_static("Files")),
    ],
    on=events().click(fn(_) { app.toggle_files() }),
  ) <| [
    text("Files"),
  ]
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
/// One staged-file chip: name, size, state and Remove. Remove is disabled while the upload or
/// create is in flight (the request in flight owns that index).
fn staged_row(app : App, index : Int32, item : StagedFile) -> DomNode {
  let busy = app.creating.get() || item.state == "uploading"
  li(
    id="staged-file-" + index.to_string(),
    class="staged-file state-" + item.state,
    dyn_attrs=[
      ("data-file", attr_static(item.name)),
      ("data-state", attr_static(item.state)),
      (
        "title",
        attr_static(if item.error != "" { item.error } else { item.name }),
      ),
    ],
  ) <| [
    span(class="staged-name") <| [
      text(item.name),
    ],
    span(class="staged-size") <| [
      text(size_text(item.size)),
    ],
    span(class="staged-state") <| [
      text(staged_state_text(item.state)),
    ],
    button(
      id="staged-remove-" + index.to_string(),
      class="staged-remove",
      disabled=busy,
      dyn_attrs=[
        ("aria-label", attr_static("Remove " + item.name)),
        ("data-remove", attr_static(index.to_string())),
      ],
      on=events().click(fn(_) { app.remove_staged(index) }),
    ) <| [
      text("Remove"),
    ],
  ]
}

///|
/// The attachment and "Run commands" controls of the New form. When `/api/host` says file
/// sources are unavailable, the attach control is hidden and the one-line explanation takes its
/// place; the Run commands checkbox stays, because shell tasks still work without files.
fn files_attach_zone(app : App) -> Array[DomNode] {
  let parts : Array[DomNode] = []
  let staged = app.staged.get()
  let files_attached = staged.length() > 0
  if !app.host_files.get() {
    parts.push(
      p(id="new-files-unavailable", class="hint") <| [
        text(files_unavailable_text()),
      ],
    )
  } else {
    parts.push(
      div(class="attach-row") <| [
        label(for_="new-files", id="attach-files", class="attach-button") <| [
          text("Attach files"),
        ],
        input(
          id="new-files",
          class="new-files",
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
        span(class="attach-hint") <| [
          text("or drop files on this form"),
        ],
      ],
    )
  }
  if files_attached {
    let rows : Array[DomNode] = []
    for i, item in staged {
      rows.push(staged_row(app, i, item))
    }
    parts.push(ul(id="new-files-list", class="staged-files") <| rows)
  }
  let progress = app.upload_progress.get()
  if progress != "" {
    parts.push(
      p(id="new-upload-status", class="hint") <| [
        text(progress),
      ],
    )
  }
  // The grant is the person's explicit decision: attaching files never ticks or locks the box.
  let checked = app.new_allow_shell.get()
  let shell_blocked = files_need_shell_grant(files_attached, checked)
  parts.push(
    div(class="shell-toggle") <| [
      input(
        id="new-allow-shell",
        class="allow-shell",
        type_="checkbox",
        checked~,
        // While a create/upload is in flight the request owns the form; the box is otherwise
        // always the person's to tick (attaching files never locks it).
        disabled=app.creating.get(),
        dyn_attrs=[("aria-label", attr_static("Run commands"))],
        on=events().change(fn(ev) {
          let value = ev.target().as_any()._get("checked").to_string()
          app.new_allow_shell.set(value == "true")
        }),
      ),
      label(for_="new-allow-shell", class="shell-label") <| [
        text("Run commands"),
      ],
    ],
  )
  parts.push(
    p(
      id="new-shell-hint",
      class=if shell_blocked { "hint shell-needed" } else { "hint" },
    ) <| [
      text(shell_hint_for(files_attached, checked)),
    ],
  )
  parts
}

// ---------------------------------------------------------------------------------------
// Rendering: Files view
// ---------------------------------------------------------------------------------------

///|
fn files_tab_button(app : App, key : String, label : String) -> DomNode {
  let active = app.files_tab.get() == key
  let class_name = if active { "files-tab active" } else { "files-tab" }
  button(
    id="files-tab-" + key,
    class=class_name,
    dyn_attrs=[
      ("role", attr_static("tab")),
      ("aria-selected", attr_static(if active { "true" } else { "false" })),
      ("aria-current", attr_static(if active { "true" } else { "false" })),
    ],
    on=events().click(fn(_) { app.choose_files_tab(key) }),
  ) <| [
    text(label),
  ]
}

///|
fn sources_body(app : App) -> Array[DomNode] {
  let parts : Array[DomNode] = []
  if !app.sources_loaded.get() {
    if app.files_error.get() == "" {
      parts.push(
        p(id="sources-loading", class="hint") <| [
          text("Loading sources…"),
        ],
      )
    }
    return parts
  }
  let list = app.sources.get()
  if list.length() == 0 {
    parts.push(
      p(id="sources-empty", class="hint") <| [
        text("No files were attached to this session."),
      ],
    )
    return parts
  }
  let rows : Array[DomNode] = []
  for source in list {
    let title = if source.title != "" {
      source.title
    } else {
      path_basename(source.path)
    }
    let shown = if title == "" { source.path } else { title }
    rows.push(
      li(
        id="source-row-" + source.id,
        class="source-row",
        dyn_attrs=[
          ("data-source", attr_static(source.id)),
          ("data-path", attr_static(source.path)),
          ("data-kind", attr_static(source.kind)),
        ],
      ) <| [
        div(class="file-main") <| [
          span(class="file-name") <| [
            text(shown),
          ],
          span(class="file-meta") <| [
            text(size_text(source.bytes) + " · " + source.path),
          ],
        ],
        button(
          id="source-download-" + source.id,
          class="download",
          dyn_attrs=[
            ("aria-label", attr_static("Download " + shown)),
            ("data-source", attr_static(source.id)),
          ],
          on=events().click(fn(_) { app.download_source(source) }),
        ) <| [
          text("Download"),
        ],
      ],
    )
  }
  parts.push(ul(id="sources", class="file-list") <| rows)
  parts
}

///|
/// One workspace tree row: a directory is a label, a file is a focusable control that opens the
/// preview. The full relative path is the label (with `/` on dirs), so a flat list stays
/// readable without relying on indentation.
fn workspace_row(
  app : App,
  index : Int32,
  entry : WorkspaceEntry,
  selected_path : String,
) -> DomNode {
  let is_dir = entry.kind == "dir"
  let is_selected = !is_dir && entry.path == selected_path
  let class_name = if is_dir {
    "tree-entry tree-dir"
  } else if is_selected {
    "tree-entry tree-file selected"
  } else {
    "tree-entry tree-file"
  }
  let label = if is_dir { entry.path + "/" } else { entry.path }
  let id = "workspace-entry-" + index.to_string()
  if is_dir {
    li(
      id~,
      class=class_name,
      dyn_attrs=[
        ("data-path", attr_static(entry.path)),
        ("data-kind", attr_static("dir")),
      ],
    ) <| [
      span(class="file-name") <| [
        text(label),
      ],
      span(class="file-kind") <| [
        text("dir"),
      ],
    ]
  } else {
    li(
      id~,
      class=class_name,
      dyn_attrs=[
        ("data-path", attr_static(entry.path)),
        ("data-kind", attr_static("file")),
        ("tabindex", attr_static("0")),
        ("role", attr_static("button")),
        ("title", attr_static(entry.path)),
        (
          "aria-current",
          attr_static(if is_selected { "true" } else { "false" }),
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
      span(class="file-name") <| [
        text(label),
      ],
      span(class="file-meta") <| [
        text(size_text(entry.bytes)),
      ],
    ]
  }
}

///|
fn workspace_body(app : App) -> Array[DomNode] {
  let parts : Array[DomNode] = []
  if !app.workspace_loaded.get() {
    if app.files_error.get() == "" {
      parts.push(
        p(id="workspace-loading", class="hint") <| [
          text("Loading the workspace…"),
        ],
      )
    }
    return parts
  }
  match app.workspace.get() {
    Some(tree) => {
      parts.push(
        div(class="workspace-meta") <| [
          span(id="workspace-root", class="pill") <| [
            text(workspace_root_text(tree)),
          ],
          span(id="workspace-diff-state", class="pill") <| [
            text(if tree.diff { "diff available" } else { "no diff yet" }),
          ],
          span(id="workspace-count", class="count") <| [
            text(tree.entries.length().to_string() + " entries"),
          ],
        ],
      )
      if tree.truncated {
        parts.push(
          p(id="workspace-truncated", class="hint") <| [
            text(
              "The tree is larger than this listing: only the first " +
              tree.entries.length().to_string() +
              " entries are shown.",
            ),
          ],
        )
      }
      if tree.skipped.length() > 0 {
        parts.push(
          p(id="workspace-skipped", class="hint") <| [
            text("Skipped: " + tree.skipped.join(", ")),
          ],
        )
      }
      if tree.entries.length() == 0 {
        parts.push(
          p(id="workspace-empty", class="hint") <| [
            text("The workspace is empty."),
          ],
        )
      } else {
        let rows : Array[DomNode] = []
        let selected_path = app.preview.get().path
        let mut index = 0
        for entry in tree.entries {
          rows.push(workspace_row(app, index, entry, selected_path))
          index += 1
        }
        parts.push(ul(id="workspace-tree", class="file-list") <| rows)
      }
      parts.push(preview_panel(app))
    }
    None => ()
  }
  parts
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
    class="artifact-card",
    dyn_attrs=[
      ("data-artifact", attr_static(artifact.id)),
      ("data-from", attr_static(artifact.from)),
    ],
  ) <| [
    div(class="artifact-head") <| [
      span(class="artifact-title") <| [
        text(shown),
      ],
      span(class="artifact-from") <| [
        text(from),
      ],
    ],
    span(class="file-meta") <| [
      text(
        size_text(artifact.bytes) +
        " · " +
        artifact.path +
        " · " +
        artifact.created_at,
      ),
    ],
    div(class="artifact-actions") <| [
      button(
        id="artifact-preview-" + artifact.id,
        class="download",
        dyn_attrs=[
          ("aria-label", attr_static("Preview " + shown)),
          ("data-artifact", attr_static(artifact.id)),
        ],
        on=events().click(fn(_) { app.open_artifact_preview(artifact) }),
      ) <| [
        text("Preview"),
      ],
      button(
        id="artifact-download-" + artifact.id,
        class="download",
        dyn_attrs=[
          ("aria-label", attr_static("Download " + shown)),
          ("data-artifact", attr_static(artifact.id)),
        ],
        on=events().click(fn(_) { app.download_artifact(artifact) }),
      ) <| [
        text("Download"),
      ],
    ],
  ]
}

///|
fn outputs_body(app : App) -> Array[DomNode] {
  let parts : Array[DomNode] = []
  if !app.artifacts_loaded.get() {
    if app.files_error.get() == "" {
      parts.push(
        p(id="outputs-loading", class="hint") <| [
          text("Loading outputs…"),
        ],
      )
    }
    return parts
  }
  parts.push(
    p(id="outputs-note", class="hint") <| [
      text(
        "Outputs are collected once the session is no longer running. Files the agent writes under outputs/ appear here, and files you keep are pinned.",
      ),
    ],
  )
  // The optional model manifest: the agent can declare deliverables (with titles) in
  // outputs/artifacts.json, including files outside outputs/.
  parts.push(
    p(id="outputs-declared-hint", class="hint") <| [
      text(
        "The agent may also declare artifacts in the optional model manifest outputs/artifacts.json.",
      ),
    ],
  )
  let list = app.artifacts.get()
  if list.length() == 0 {
    parts.push(
      p(id="outputs-empty", class="hint") <| [
        text(
          "No outputs yet. Ask the agent to write deliverables under outputs/.",
        ),
      ],
    )
  } else {
    let rows : Array[DomNode] = []
    for artifact in list {
      rows.push(artifact_card(app, artifact))
    }
    parts.push(ul(id="artifacts", class="artifact-list") <| rows)
  }
  parts.push(preview_panel(app))
  parts
}

///|
fn diff_body(app : App) -> Array[DomNode] {
  let parts : Array[DomNode] = []
  if !app.diff_loaded.get() {
    if app.files_error.get() == "" {
      parts.push(
        p(id="diff-loading", class="hint") <| [
          text("Loading the diff…"),
        ],
      )
    }
    return parts
  }
  let text_value = app.diff_text.get()
  if text_value == "" {
    parts.push(
      p(id="diff-empty", class="hint") <| [
        text("No diff has been written yet."),
      ],
    )
  } else {
    parts.push(
      pre(id="diff-text", class="diff-text") <| [
        text(text_value),
      ],
    )
  }
  parts
}

///|
/// The preview pane shared by Workspace and Outputs. Every state keeps the Download action (and
/// Workspace keeps Keep) available once a file is picked, so an unsupported or oversized file is
/// one click from being downloaded.
fn preview_panel(app : App) -> DomNode {
  let preview = app.preview.get()
  let parts : Array[DomNode] = []
  if preview.kind == "none" {
    parts.push(
      p(id="preview-empty", class="hint") <| [
        text("Select a file to preview it."),
      ],
    )
  } else {
    parts.push(
      div(class="preview-head") <| [
        span(id="preview-title", class="preview-title") <| [
          text(preview.title),
        ],
        span(id="preview-origin", class="file-meta") <| [
          text(
            if preview.origin == "artifact" {
              "artifact"
            } else {
              "workspace"
            },
          ),
        ],
      ],
    )
    match preview.kind {
      "loading" =>
        parts.push(
          p(id="preview-loading", class="hint") <| [
            text("Loading preview…"),
          ],
        )
      "text" =>
        parts.push(
          pre(id="preview-text", class="preview-text") <| [
            text(preview.text),
          ],
        )
      "image" =>
        parts.push(
          img(
            id="preview-image",
            class="preview-image",
            src=preview.src,
            alt="Preview of " + preview.title,
          ),
        )
      "info" =>
        parts.push(
          p(id="preview-info", class="hint preview-message") <| [
            text(preview.message),
          ],
        )
      "error" =>
        parts.push(
          p(id="preview-error", class="notice preview-message") <| [
            text(preview.message),
          ],
        )
      _ => ()
    }
    if preview.origin != "" {
      let actions : Array[DomNode] = []
      actions.push(
        button(
          id="preview-download",
          class="download",
          on=events().click(fn(_) { app.download_preview() }),
        ) <| [
          text("Download"),
        ],
      )
      if preview.origin == "workspace" {
        actions.push(
          button(
            id="preview-pin",
            class="download",
            dyn_attrs=[
              (
                "title",
                attr_static("Copy this file into the session's artifact store"),
              ),
            ],
            on=events().click(fn(_) { app.pin_preview() }),
          ) <| [
            text("Keep as output"),
          ],
        )
      }
      parts.push(div(class="preview-actions") <| actions)
    }
  }
  div(id="preview-panel", class="preview") <| parts
}

///|
/// The right pane's Files view: header with Refresh/Close, the four tabs, the error line and the
/// active tab's body. The session list and the page notice stay visible around it.
fn files_view(app : App) -> DomNode {
  let selected = app.selected.get()
  let tab = app.files_tab.get()
  let children : Array[DomNode] = []
  children.push(
    div(class="files-head") <| [
      h2() <| [
        text("Files"),
      ],
      span(id="files-session", class="session-ref") <| [
        text(selected),
      ],
      div(class="files-actions") <| [
        button(
          id="files-refresh",
          class="cancel",
          disabled=app.files_loading.get(),
          on=events().click(fn(_) { app.refresh_files() }),
        ) <| [
          text("Refresh"),
        ],
        button(
          id="files-close",
          class="cancel",
          on=events().click(fn(_) { app.close_files() }),
        ) <| [
          text("Close"),
        ],
      ],
    ],
  )
  children.push(
    div(class="files-tabs") <| [
      files_tab_button(app, "sources", "Sources"),
      files_tab_button(app, "workspace", "Workspace"),
      files_tab_button(app, "outputs", "Outputs"),
      files_tab_button(app, "diff", "Diff"),
    ],
  )
  let error = app.files_error.get()
  if error != "" {
    children.push(
      p(id="files-error", class="notice") <| [
        text(error),
      ],
    )
  }
  let body : Array[DomNode] = match tab {
    "sources" => sources_body(app)
    "workspace" => workspace_body(app)
    "outputs" => outputs_body(app)
    "diff" => diff_body(app)
    _ => []
  }
  children.push(div(id="files-body", class="files-body") <| body)
  section(id="files-view", class="files-view") <| children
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
/// One staged human file chip: name, size, state and Remove (plus Retry when failed).
fn human_staged_row(app : App, index : Int32, item : HumanStaged) -> DomNode {
  let busy = app.human_attaching.get() ||
    item.state == "uploading" ||
    item.state == "attaching"
  let actions : Array[DomNode] = []
  if item.state == "failed" {
    actions.push(
      button(
        id="human-staged-retry-" + index.to_string(),
        class="human-retry",
        disabled=busy,
        dyn_attrs=[
          ("aria-label", attr_static("Retry " + item.name)),
          (
            "title",
            attr_static(if item.error != "" { item.error } else { "Retry" }),
          ),
        ],
        on=events().click(fn(_) { app.retry_human_staged(index) }),
      ) <| [
        text("Retry"),
      ],
    )
  }
  actions.push(
    button(
      id="human-staged-remove-" + index.to_string(),
      class="staged-remove",
      disabled=busy,
      dyn_attrs=[("aria-label", attr_static("Remove " + item.name))],
      on=events().click(fn(_) { app.remove_human_staged(index) }),
    ) <| [
      text("Remove"),
    ],
  )
  li(
    id="human-staged-item-" + index.to_string(),
    class="staged-file human-staged state-" + item.state,
    dyn_attrs=[
      ("data-file", attr_static(item.name)),
      ("data-state", attr_static(item.state)),
      (
        "title",
        attr_static(if item.error != "" { item.error } else { item.name }),
      ),
    ],
  ) <| [
    span(class="staged-name") <| [
      text(item.name),
    ],
    span(class="staged-size") <| [
      text(size_text(item.size)),
    ],
    span(class="staged-state") <| [
      text(human_staged_text(item.state)),
    ],
    div(class="human-staged-actions") <| actions,
  ]
}

///|
/// One human-file row: name, the agent-visible `/human/files/<name>` path and the byte size.
fn human_file_row(index : Int32, file : HumanFileInfo) -> DomNode {
  let name = if file.name != "" { file.name } else { path_basename(file.path) }
  let path = if file.path != "" { file.path } else { human_agent_path(name) }
  li(
    id="human-file-" + index.to_string(),
    class="source-row human-file",
    dyn_attrs=[
      ("data-file", attr_static(name)),
      ("data-path", attr_static(path)),
      ("data-id", attr_static(file.id)),
    ],
  ) <| [
    div(class="file-main") <| [
      span(class="file-name") <| [
        text(name),
      ],
      span(class="file-meta") <| [
        text(path + " · " + size_text(file.bytes)),
      ],
    ],
  ]
}

///|
/// The composer's human-channel area: staged chips (while uploading/attaching/failed) and the
/// session's attached human files with the agent path hint. Empty when there is nothing to show,
/// so the composer stays as it was on sessions without human files.
fn human_files_view(app : App) -> DomNode {
  let parts : Array[DomNode] = []
  let staged = app.human_staged.get()
  if staged.length() > 0 {
    let rows : Array[DomNode] = []
    for i, item in staged {
      rows.push(human_staged_row(app, i, item))
    }
    parts.push(ul(id="human-staged", class="human-file-list") <| rows)
    let progress = app.human_progress.get()
    if progress != "" {
      parts.push(
        p(id="human-staged-status", class="hint") <| [
          text(progress),
        ],
      )
    }
  }
  let files = app.human_files.get()
  if files.length() > 0 {
    let rows : Array[DomNode] = []
    for i, file in files {
      rows.push(human_file_row(i, file))
    }
    parts.push(ul(id="human-files", class="human-file-list") <| rows)
    parts.push(
      p(id="human-files-hint", class="hint") <| [
        text("The agent can read these at /human/files/… (shell sessions)."),
      ],
    )
  }
  if parts.length() == 0 {
    text("")
  } else {
    div(id="human-zone", class="human-zone") <| parts
  }
}

// ---------------------------------------------------------------------------------------
// Styles: the page shell's stylesheet lives in `ui/site/index.html` (outside this package's
// scope), so the file-I/O surface injects its own small block once at start-up.
// ---------------------------------------------------------------------------------------

///|
fn files_css() -> String {
  [
    ".attach-row{display:flex;align-items:center;gap:8px;flex-wrap:wrap}", ".attach-button{display:inline-block;padding:6px 10px;border-radius:8px;border:1px solid var(--border-strong);background:var(--panel-3);color:var(--text-soft);font-size:12px;font-weight:600;cursor:pointer}",
    ".attach-button:hover{color:var(--text);background:#202838}", ".new-files{max-width:100%;font-size:11px;color:var(--muted)}",
    ".attach-hint{font-size:11px;color:var(--faint)}", ".staged-files{display:flex;flex-direction:column;gap:4px}",
    ".staged-file{display:flex;align-items:center;gap:8px;padding:5px 8px;border:1px solid var(--border);border-radius:7px;background:var(--bg);min-width:0}",
    ".staged-name{min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-size:12px;color:var(--text-soft)}",
    ".staged-size{font-size:11px;color:var(--muted);flex:none}", ".staged-state{font-size:10.5px;color:var(--muted);flex:none}",
    ".staged-file.state-failed .staged-state{color:var(--danger)}", ".staged-file.state-uploaded .staged-state{color:var(--ok)}",
    ".staged-remove{margin-left:auto;flex:none;padding:2px 7px;border-radius:6px;border:1px solid var(--border-strong);background:transparent;color:var(--muted);font-size:11px}",
    ".staged-remove:hover{color:var(--danger);border-color:var(--danger-border);background:var(--danger-bg)}",
    ".staged-remove:disabled{opacity:.4}", ".shell-toggle{display:flex;align-items:center;gap:8px}",
    ".allow-shell{accent-color:var(--accent)}", ".shell-label{font-size:12.5px;color:var(--text-soft);font-weight:550}",
    ".shell-needed{color:var(--warn)}", ".files-toggle{padding:7px 11px;border-radius:8px;background:transparent;border:1px solid var(--border-strong);color:var(--text-soft);font-size:12px;flex:none}",
    ".files-toggle:hover:not(:disabled){background:var(--panel-2);color:var(--text)}",
    ".files-toggle:disabled{opacity:.45}", ".detail-actions{display:flex;gap:8px;align-items:center;flex:none}",
    ".files-view{flex:1;min-height:0;overflow:auto;padding-right:4px;scrollbar-gutter:stable}",
    ".files-head{display:flex;align-items:center;gap:8px;padding:0 0 10px;border-bottom:1px solid var(--border);margin-bottom:10px;flex-wrap:wrap}",
    ".files-head h2{margin:0;font-size:20px;line-height:1.3;font-weight:650}", ".files-actions{display:flex;gap:6px;margin-left:auto}",
    ".files-tabs{display:flex;gap:4px;border-bottom:1px solid var(--border);margin-bottom:10px;flex-wrap:wrap}",
    ".files-tab{padding:7px 12px;border:1px solid transparent;border-bottom:none;border-radius:8px 8px 0 0;background:transparent;color:var(--muted);font-size:12.5px;font-weight:600}",
    ".files-tab:hover{color:var(--text)}", ".files-tab.active{background:var(--panel-2);border-color:var(--border);color:#cfe3ff}",
    ".files-body{min-height:0}", ".file-list{display:flex;flex-direction:column;gap:4px;margin:8px 0}",
    ".source-row,.tree-entry,.artifact-card{display:flex;align-items:center;gap:10px;padding:7px 9px;border:1px solid var(--border);border-radius:8px;background:var(--panel);min-width:0}",
    ".tree-entry.tree-file{cursor:pointer}", ".tree-dir{background:transparent;border-color:transparent;padding-top:4px;padding-bottom:4px}",
    ".tree-file:hover,.tree-file:focus-visible{background:var(--panel-2);border-color:var(--border-strong)}",
    ".tree-file.selected{background:var(--accent-soft);border-color:#2c4f7d}", ".file-main{display:flex;flex-direction:column;gap:2px;min-width:0;flex:1}",
    ".file-name{font-size:12.5px;color:var(--text);overflow-wrap:anywhere;min-width:0}",
    ".tree-dir .file-name{color:var(--muted);font-family:var(--mono);font-size:11.5px}",
    ".file-meta{font-size:11px;color:var(--muted);overflow-wrap:anywhere}", ".file-kind{font-size:10px;color:var(--faint);text-transform:uppercase;letter-spacing:.06em;flex:none}",
    ".download{flex:none;padding:4px 9px;border-radius:7px;border:1px solid var(--border-strong);background:var(--panel-2);color:var(--text-soft);font-size:11.5px;font-weight:600}",
    ".download:hover{background:var(--panel-3);color:var(--text)}", ".download:disabled{opacity:.4}",
    ".workspace-meta{display:flex;align-items:center;gap:6px;flex-wrap:wrap;margin:8px 0 6px}",
    ".pill{font-size:10.5px;line-height:1.5;padding:1px 8px;border-radius:999px;border:1px solid var(--border-strong);color:var(--text-soft);background:var(--panel-2)}",
    ".preview{margin-top:14px;border:1px solid var(--border);border-radius:10px;padding:10px 12px;background:var(--panel)}",
    ".preview-head{display:flex;align-items:baseline;gap:8px;margin-bottom:6px}",
    ".preview-title{font-size:12.5px;font-weight:650;color:var(--text);overflow-wrap:anywhere}",
    ".preview-text{margin:6px 0 0;padding:10px;max-height:420px;min-height:80px;overflow:auto;resize:vertical;background:var(--bg);border:1px solid var(--border);border-radius:8px;color:var(--text-soft);font-family:var(--mono);font-size:11.5px;line-height:1.5;white-space:pre-wrap;overflow-wrap:anywhere}",
    ".preview-image{display:block;max-width:100%;max-height:420px;margin:6px 0 0;border:1px solid var(--border);border-radius:8px;background:var(--panel-2)}",
    ".preview-message{margin:6px 0 0}", ".preview-actions{display:flex;gap:6px;margin-top:10px;flex-wrap:wrap}",
    ".artifact-list{display:flex;flex-direction:column;gap:8px;margin:8px 0}", ".artifact-card{flex-wrap:wrap}",
    ".artifact-head{display:flex;align-items:center;gap:8px;min-width:0;flex:1}",
    ".artifact-title{font-size:12.5px;font-weight:650;color:var(--text);overflow-wrap:anywhere}",
    ".artifact-from{font-size:10.5px;color:var(--muted);border:1px solid var(--border-strong);border-radius:999px;padding:1px 7px;flex:none}",
    ".artifact-card .file-meta{flex-basis:100%}", ".artifact-actions{display:flex;gap:6px;flex:none}",
    ".diff-text{margin:8px 0;padding:10px;min-height:120px;overflow:auto;resize:vertical;background:var(--panel);border:1px solid var(--border);border-radius:8px;color:var(--text-soft);font-family:var(--mono);font-size:11.5px;line-height:1.5;white-space:pre;overflow-wrap:normal}",
    ".human-attach{padding:9px 11px;border-radius:8px;border:1px solid var(--border-strong);background:transparent;color:var(--text-soft);font-size:12px;font-weight:600;flex:none}",
    ".human-attach:hover:not(:disabled){background:var(--panel-2);color:var(--text)}",
    ".human-attach:disabled{opacity:.45;cursor:default}", ".human-file-input{position:absolute;width:1px;height:1px;opacity:0;pointer-events:none}",
    ".human-zone{display:flex;flex-direction:column;gap:6px;margin-top:2px}", ".human-file-list{display:flex;flex-direction:column;gap:4px}",
    ".human-staged-actions{margin-left:auto;display:flex;gap:4px;flex:none;align-items:center}",
    ".human-staged-actions .staged-remove{margin-left:0}", ".human-retry{flex:none;padding:2px 7px;border-radius:6px;border:1px solid var(--border-strong);background:var(--panel-2);color:var(--text-soft);font-size:11px;font-weight:600}",
    ".human-retry:hover:not(:disabled){background:var(--panel-3);color:var(--text)}",
    ".human-retry:disabled{opacity:.4}", ".human-file .file-meta{font-family:var(--mono);font-size:10.5px}",
  ].join("\n")
}

///|
/// Add the file-I/O stylesheet to the page head once. `render_to` owns `#app` only, so a
/// `<style>` in the head survives every repaint.
fn install_files_styles() -> Unit {
  let doc = @doc.document()
  match doc.getElementById("files-styles") {
    Some(_) => ()
    None =>
      match doc.head() {
        Some(head) => {
          let style = doc.createElement("style")
          style.as_any()._set("id", @js.any("files-styles"))
          style.as_any()._set("textContent", @js.any(files_css()))
          head.as_any()._call("appendChild", [style.as_any()]) |> ignore
        }
        None => ()
      }
  }
}
