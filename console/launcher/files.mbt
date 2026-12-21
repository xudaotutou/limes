///|
/// Session file store for the console launcher (ADR 0031, P0/P1a): upload staging,
/// source materialization, bounded workspace reads, artifact snapshots (including
/// model-declared artifacts from `outputs/artifacts.json`) and the shared human-file
/// helpers (`human_files.mbt`, blob writes under `<home>/human/<session>/files/`).
///
/// Everything under `console/launcher` writes only under the console's `<home>`
/// (`uploads/`, `files/`, `workspaces/`, `human/`), reads `ephemeral/` read-only, never
/// spawns a process in the store and never names a provider key. Host file facts (the
/// `file_sessions`, `sources`, `human_files` and `artifacts` rows in
/// `<home>/console.db`, plus artifact snapshots under `<home>/files/<session>/`)
/// live outside the agent-writable session record directory
/// `<home>/sessions/<session>/` (which this module only reads for `meta.json` and launch
/// scoping). The legacy `<home>/files/<session>/{sources,artifacts}.json` files are
/// imported once by `console/db` and never written here. The HTTP server streams upload
/// bytes into this module and reads files back; all byte writes stay in
/// `console/launcher` (see `scripts/check-console-security.sh`).
///
/// Error markers (stable prefixes; helpers at the bottom):
/// - `invalid path: ` — bad relative path (400)
/// - `conflict: ` — duplicate target/name, count limits, already-complete upload, non-empty
///   seed (409)
/// - `too large: ` / `preview-too-large: ` — byte limits (413)
/// - `not found: ` — missing upload/session/source/artifact/file (404)
/// - `unsupported-preview: ` — preview type is not allowed (415)
/// - `human files need a running session: ` — human-file attach on a non-running session
///   (409; `is_human_file_not_running`)

// --- environment / limits -------------------------------------------------------------

///|
pub let max_upload_bytes_var : String = "LIMES_MAX_UPLOAD_BYTES"

///|
pub let max_session_source_bytes_var : String = "LIMES_MAX_SESSION_SOURCE_BYTES"

///|
pub let max_sources_var : String = "LIMES_MAX_SOURCES"

///|
pub let max_artifact_bytes_var : String = "LIMES_MAX_ARTIFACT_BYTES"

///|
pub let max_artifacts_var : String = "LIMES_MAX_ARTIFACTS"

///|
pub let upload_ttl_seconds_var : String = "LIMES_UPLOAD_TTL_SECONDS"

///|
pub let max_preview_bytes_var : String = "LIMES_MAX_PREVIEW_BYTES"

///|
pub let max_tree_entries_var : String = "LIMES_MAX_TREE_ENTRIES"

///|
pub let max_tree_depth_var : String = "LIMES_MAX_TREE_DEPTH"

///|
pub let default_max_upload_bytes : Int64 = 33554432

///|
pub let default_max_session_source_bytes : Int64 = 134217728

///|
pub let default_max_sources : Int32 = 200

///|
pub let default_max_artifact_bytes : Int64 = 33554432

///|
pub let default_max_artifacts : Int32 = 200

///|
pub let default_upload_ttl_seconds : Int64 = 3600

///|
pub let default_max_preview_bytes : Int64 = 2097152

///|
pub let default_max_tree_entries : Int32 = 2000

///|
pub let default_max_tree_depth : Int32 = 8

///|
/// Operator knobs for the session file store, parsed from `LIMES_*` environment
/// variables (`FileLimits::from_env`). Every value must be a positive integer; unset or
/// empty means the default in the table above.
#derive(Eq, Debug)
pub(all) struct FileLimits {
  mut max_upload_bytes : Int64
  mut max_session_source_bytes : Int64
  mut max_sources : Int32
  mut max_artifact_bytes : Int64
  mut max_artifacts : Int32
  mut upload_ttl_seconds : Int64
  mut max_preview_bytes : Int64
  mut max_tree_entries : Int32
  mut max_tree_depth : Int32
}

///|
pub fn FileLimits::default() -> FileLimits {
  {
    max_upload_bytes: default_max_upload_bytes,
    max_session_source_bytes: default_max_session_source_bytes,
    max_sources: default_max_sources,
    max_artifact_bytes: default_max_artifact_bytes,
    max_artifacts: default_max_artifacts,
    upload_ttl_seconds: default_upload_ttl_seconds,
    max_preview_bytes: default_max_preview_bytes,
    max_tree_entries: default_max_tree_entries,
    max_tree_depth: default_max_tree_depth,
  }
}

///|
pub impl Default for FileLimits with fn default() -> FileLimits {
  FileLimits::default()
}

///|
fn env_positive_int64(
  get : (String) -> String?,
  name : String,
  fallback : Int64,
) -> Result[Int64, String] {
  match get(name) {
    None => Ok(fallback)
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() == 0 {
        return Ok(fallback)
      }
      let parsed = @string.parse_int64(trimmed) catch {
        _ =>
          return Err(
            "\{name} must be a positive integer, got \{debug_quote(raw)}",
          )
      }
      if parsed <= 0 {
        return Err(
          "\{name} must be a positive integer, got \{debug_quote(raw)}",
        )
      }
      Ok(parsed)
    }
  }
}

///|
fn env_positive_int32(
  get : (String) -> String?,
  name : String,
  fallback : Int32,
) -> Result[Int32, String] {
  match get(name) {
    None => Ok(fallback)
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() == 0 {
        return Ok(fallback)
      }
      let parsed = @string.parse_int(trimmed) catch {
        _ =>
          return Err(
            "\{name} must be a positive integer, got \{debug_quote(raw)}",
          )
      }
      if parsed <= 0 {
        return Err(
          "\{name} must be a positive integer, got \{debug_quote(raw)}",
        )
      }
      Ok(parsed)
    }
  }
}

///|
/// Parse the file-store limits from an environment lookup. A clear error names the
/// offending variable; unset or empty uses the default.
pub fn FileLimits::from_env(
  get : (String) -> String?,
) -> Result[FileLimits, String] {
  let max_upload_bytes = match
    env_positive_int64(get, max_upload_bytes_var, default_max_upload_bytes) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let max_session_source_bytes = match
    env_positive_int64(
      get, max_session_source_bytes_var, default_max_session_source_bytes,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let max_sources = match
    env_positive_int32(get, max_sources_var, default_max_sources) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let max_artifact_bytes = match
    env_positive_int64(get, max_artifact_bytes_var, default_max_artifact_bytes) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let max_artifacts = match
    env_positive_int32(get, max_artifacts_var, default_max_artifacts) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let upload_ttl_seconds = match
    env_positive_int64(get, upload_ttl_seconds_var, default_upload_ttl_seconds) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let max_preview_bytes = match
    env_positive_int64(get, max_preview_bytes_var, default_max_preview_bytes) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let max_tree_entries = match
    env_positive_int32(get, max_tree_entries_var, default_max_tree_entries) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let max_tree_depth = match
    env_positive_int32(get, max_tree_depth_var, default_max_tree_depth) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  Ok({
    max_upload_bytes,
    max_session_source_bytes,
    max_sources,
    max_artifact_bytes,
    max_artifacts,
    upload_ttl_seconds,
    max_preview_bytes,
    max_tree_entries,
    max_tree_depth,
  })
}

///|
/// Parse the file-store limits from the current process environment.
pub fn FileLimits::from_env_default() -> Result[FileLimits, String] {
  FileLimits::from_env(@env.get_env_var)
}

// --- path, id and hash helpers --------------------------------------------------------

///|
pub let invalid_path_prefix : String = "invalid path: "

///|
pub let not_found_prefix : String = "not found: "

///|
pub let conflict_prefix : String = "conflict: "

///|
pub let too_large_prefix : String = "too large: "

///|
pub let preview_unsupported_prefix : String = "unsupported-preview:"

///|
pub let preview_too_large_prefix : String = "preview-too-large:"

///|
pub let max_relative_segment_bytes : Int32 = 255

///|
pub let max_relative_path_bytes : Int32 = 1024

///|
pub let max_relative_path_depth : Int32 = 16

///|
pub let upload_id_prefix : String = "up_"

///|
pub let source_id_prefix : String = "src_"

///|
pub let artifact_id_prefix : String = "art_"

///|
/// Validate a relative path used for upload names, source paths, workspace `?path=`
/// and artifact pin paths. The path must be non-empty, `/`-separated, with no leading or
/// trailing `/`, no empty segment, no `.` or `..`, no `\`, no control character and no
/// `:`; each segment is at most 255 bytes, the whole path at most 1024 bytes and at
/// most 16 segments deep. The normalized string is returned unchanged (nothing is
/// rewritten or cleaned up; bad input is rejected).
pub fn normalize_relative_path(raw : String) -> Result[String, String] {
  if raw.length() == 0 {
    return Err(invalid_path_prefix + "a relative path must not be empty")
  }
  if raw.has_prefix("/") {
    return Err(
      invalid_path_prefix +
      debug_quote(raw) +
      " must be relative (no leading \"/\")",
    )
  }
  if raw.has_suffix("/") {
    return Err(
      invalid_path_prefix + debug_quote(raw) + " must not end with \"/\"",
    )
  }
  if raw.contains("\\") {
    return Err(
      invalid_path_prefix +
      debug_quote(raw) +
      " must use \"/\" separators (\"\\\\\" is not allowed)",
    )
  }
  if raw.contains(":") {
    return Err(
      invalid_path_prefix + debug_quote(raw) + " must not contain \":\"",
    )
  }
  for c in raw {
    if c.is_control() {
      return Err(
        invalid_path_prefix +
        debug_quote(raw) +
        " must not contain control characters",
      )
    }
  }
  if bytes_len(raw) > max_relative_path_bytes {
    return Err(
      invalid_path_prefix +
      debug_quote(raw) +
      " is too long (\{bytes_len(raw)} bytes; at most \{max_relative_path_bytes})",
    )
  }
  if raw.contains("//") {
    return Err(
      invalid_path_prefix +
      debug_quote(raw) +
      " must not contain empty segments",
    )
  }
  let segments : Array[String] = []
  for part in raw.split("/") {
    segments.push(part.to_owned())
  }
  if segments.length() > max_relative_path_depth {
    return Err(
      invalid_path_prefix +
      debug_quote(raw) +
      " is too deep (\{segments.length()} segments; at most \{max_relative_path_depth})",
    )
  }
  for segment in segments {
    if segment == "." {
      return Err(
        invalid_path_prefix +
        debug_quote(raw) +
        " must not contain a \".\" segment",
      )
    }
    if segment == ".." {
      return Err(
        invalid_path_prefix +
        debug_quote(raw) +
        " must not contain a \"..\" segment",
      )
    }
    if bytes_len(segment) > max_relative_segment_bytes {
      return Err(
        invalid_path_prefix +
        debug_quote(raw) +
        " has a segment longer than \{max_relative_segment_bytes} bytes: " +
        debug_quote(segment),
      )
    }
  }
  Ok(raw)
}

///|
/// SHA-256 of `bytes` as 64 lowercase hex characters.
pub fn sha256_hex(bytes : Bytes) -> String {
  @crypto.bytes_to_hex_string(@crypto.sha256(bytes))
}

///|
/// A fresh id with the given prefix (`up_`, `src_`, `art_`) followed by 24 lowercase
/// hex characters (96 random bits). Collision retry belongs to the callers that create
/// a directory or metadata entry.
pub fn random_id(prefix : String) -> String {
  prefix + random_hex(12)
}

///|
/// True when `id` is `prefix` followed by exactly 24 lowercase hex characters.
pub fn is_valid_prefixed_id(id : String, prefix : String) -> Bool {
  if !id.has_prefix(prefix) {
    return false
  }
  let rest = id[prefix.length():].to_owned()
  if rest.length() != 24 {
    return false
  }
  for c in rest {
    let digit = c >= '0' && c <= '9'
    let lowercase_hex = c >= 'a' && c <= 'f'
    if !(digit || lowercase_hex) {
      return false
    }
  }
  true
}

///|
pub fn is_valid_upload_id(id : String) -> Bool {
  is_valid_prefixed_id(id, upload_id_prefix)
}

///|
pub fn is_valid_source_id(id : String) -> Bool {
  is_valid_prefixed_id(id, source_id_prefix)
}

///|
pub fn is_valid_artifact_id(id : String) -> Bool {
  is_valid_prefixed_id(id, artifact_id_prefix)
}

// --- data types and JSON shapes -------------------------------------------------------

///|
/// What `upload_begin` returns: the new staging id and its declared size/expiry.
#derive(Eq, Debug)
pub(all) struct UploadTicket {
  upload_id : String
  name : String
  size : Int64
  expires_at : Int64
}

///|
pub fn UploadTicket::to_json(self : UploadTicket) -> Json {
  Json::object({
    "upload_id": Json::string(self.upload_id),
    "name": Json::string(self.name),
    "size": json_int(self.size),
    "expires_at": json_int(self.expires_at),
  })
}

///|
/// One staged upload's metadata. `state` is `"pending"` or `"complete"`; `sha256` is
/// the declared hash before finish and the verified hash afterwards.
#derive(Eq, Debug)
pub(all) struct UploadInfo {
  upload_id : String
  name : String
  size : Int64
  bytes : Int64
  state : String
  sha256 : String?
  created_at : Int64
  expires_at : Int64
}

///|
pub fn UploadInfo::to_json(self : UploadInfo) -> Json {
  Json::object({
    "upload_id": Json::string(self.upload_id),
    "name": Json::string(self.name),
    "size": json_int(self.size),
    "bytes": json_int(self.bytes),
    "state": Json::string(self.state),
    "sha256": json_opt_string(self.sha256),
    "created_at": json_int(self.created_at),
    "expires_at": json_int(self.expires_at),
  })
}

///|
/// One source requested at session creation: an upload id and the relative name it
/// should get in the seed (the handler normally fills `name` from `upload_get`; an
/// empty `name` falls back to the upload's own normalized name).
#derive(Eq, Debug)
pub(all) struct SourceRequest {
  upload_id : String
  name : String
}

///|
/// One attached source as recorded in the `sources` table and returned by `GET /sources`.
/// Uploads have a workspace-relative `path` (`sources/<relpath>`) and `original_name` =
/// the normalized upload name. A git repository source (`kind = "git"`) has `path = ""`,
/// `bytes = 0`, `sha256 = ""`, `original_name = url`, and `url` plus the resolved `commit`
/// (and `ref` when one was requested).
#derive(Eq, Debug)
pub(all) struct Source {
  id : String
  kind : String
  title : String
  path : String
  bytes : Int64
  sha256 : String
  original_name : String
  created_at : Int64
  url : String?
  ref : String?
  commit : String?
}

///|
pub fn Source::to_json(self : Source) -> Json {
  let fields : Map[String, Json] = {
    "id": Json::string(self.id),
    "kind": Json::string(self.kind),
    "title": Json::string(self.title),
    "path": Json::string(self.path),
    "bytes": json_int(self.bytes),
    "sha256": Json::string(self.sha256),
    "original_name": Json::string(self.original_name),
    "created_at": json_int(self.created_at),
  }
  match self.url {
    Some(url) => fields.set("url", Json::string(url))
    None => ()
  }
  match self.ref {
    Some(ref_value) => fields.set("ref", Json::string(ref_value))
    None => ()
  }
  match self.commit {
    Some(commit) => fields.set("commit", Json::string(commit))
    None => ()
  }
  Json::object(fields)
}

///|
/// One entry of the bounded workspace tree. `kind` is `"file"` or `"dir"`; `bytes` is
/// 0 for directories; `mtime` is Unix seconds.
#derive(Eq, Debug)
pub(all) struct TreeEntry {
  path : String
  kind : String
  bytes : Int64
  mtime : Int64
}

///|
pub fn TreeEntry::to_json(self : TreeEntry) -> Json {
  Json::object({
    "path": Json::string(self.path),
    "kind": Json::string(self.kind),
    "bytes": json_int(self.bytes),
    "mtime": json_int(self.mtime),
  })
}

///|
/// The bounded workspace tree. `root` is `"work"` when `<ephemeral>/<session>/work`
/// exists (the agent's copy) and `"seed"` otherwise; `skipped` holds the relative paths
/// of heavy directories that were not descended into; `truncated` is true when an entry
/// or depth bound stopped the walk.
#derive(Eq, Debug)
pub(all) struct WorkspaceTree {
  root : String
  running : Bool
  diff : Bool
  entries : Array[TreeEntry]
  skipped : Array[String]
  truncated : Bool
}

///|
pub fn WorkspaceTree::to_json(self : WorkspaceTree) -> Json {
  let entries : Array[Json] = []
  for entry in self.entries {
    entries.push(entry.to_json())
  }
  let skipped : Array[Json] = []
  for path in self.skipped {
    skipped.push(Json::string(path))
  }
  Json::object({
    "root": Json::string(self.root),
    "running": Json::boolean(self.running),
    "diff": Json::boolean(self.diff),
    "entries": Json::array(entries),
    "skipped": Json::array(skipped),
    "truncated": Json::boolean(self.truncated),
  })
}

///|
/// One preview or download response body. `disposition` is `"inline"` for a safe
/// preview and `"attachment"` for a download; `content_type` is `text/plain;
/// charset=utf-8`, a raster image type, or `application/octet-stream` for downloads.
/// `truncated_preview` is `Some(false)` for previews (oversize previews are rejected,
/// never truncated) and `None` for downloads.
#derive(Eq, Debug)
pub(all) struct WorkspaceFile {
  bytes : Bytes
  content_type : String
  disposition : String
  filename : String
  size : Int64
  truncated_preview : Bool?
}

///|
/// Metadata for `HEAD` on a workspace file: size, the preview content type when the
/// file is previewable (text by extension; raster image by extension and magic), and
/// the download filename.
#derive(Eq, Debug)
pub(all) struct FileStat {
  size : Int64
  content_type_for_preview : String?
  filename : String
}

///|
pub fn FileStat::to_json(self : FileStat) -> Json {
  Json::object({
    "size": json_int(self.size),
    "content_type_for_preview": json_opt_string(self.content_type_for_preview),
    "filename": Json::string(self.filename),
  })
}

///|
/// A source file download (attachment), same shape as a workspace download.
#derive(Eq, Debug)
pub(all) struct SourceFile {
  bytes : Bytes
  content_type : String
  disposition : String
  filename : String
  size : Int64
  truncated_preview : Bool?
}

///|
/// One immutable deliverable snapshot. `path` is workspace-relative (`outputs/<rel>`
/// for files collected under `outputs/`; the declared or pinned workspace-relative path);
/// `from` is `"outputs"`, `"pinned"` or `"declared"`; `created_at` is Unix seconds.
#derive(Eq, Debug)
pub(all) struct Artifact {
  id : String
  title : String
  path : String
  bytes : Int64
  sha256 : String
  from : String
  created_at : Int64
}

///|
pub fn Artifact::to_json(self : Artifact) -> Json {
  Json::object({
    "id": Json::string(self.id),
    "title": Json::string(self.title),
    "path": Json::string(self.path),
    "bytes": json_int(self.bytes),
    "sha256": Json::string(self.sha256),
    "from": Json::string(self.from),
    "created_at": json_int(self.created_at),
  })
}

// --- internal metadata types ----------------------------------------------------------

///|
priv struct UploadMeta {
  upload_id : String
  name : String
  size : Int64
  sha256 : String?
  state : String
  bytes : Int64
  created_at : Int64
  expires_at : Int64
}

///|
fn upload_info_from_meta(meta : UploadMeta) -> UploadInfo {
  {
    upload_id: meta.upload_id,
    name: meta.name,
    size: meta.size,
    bytes: meta.bytes,
    state: meta.state,
    sha256: meta.sha256,
    created_at: meta.created_at,
    expires_at: meta.expires_at,
  }
}

///|
fn upload_meta_to_json(meta : UploadMeta) -> Json {
  let fields : Map[String, Json] = {
    "version": json_int(1),
    "upload_id": Json::string(meta.upload_id),
    "name": Json::string(meta.name),
    "size": json_int(meta.size),
    "state": Json::string(meta.state),
    "bytes": json_int(meta.bytes),
    "created_at": json_int(meta.created_at),
    "expires_at": json_int(meta.expires_at),
  }
  match meta.sha256 {
    Some(value) => fields.set("sha256", Json::string(value))
    None => ()
  }
  Json::object(fields)
}

///|
fn field_string(
  map : Map[String, Json],
  key : String,
  what : String,
) -> Result[String, String] {
  match map.get(key) {
    Some(String(value)) => Ok(value)
    _ => Err("\{what} is missing a string \"\{key}\" field")
  }
}

///|
fn field_int64(
  map : Map[String, Json],
  key : String,
  what : String,
) -> Result[Int64, String] {
  match map.get(key) {
    Some(value) =>
      match json_int64(value) {
        Some(number) => Ok(number)
        None => Err("\{what} has a non-integer \"\{key}\" field")
      }
    None => Err("\{what} is missing an integer \"\{key}\" field")
  }
}

///|
fn field_opt_string(
  map : Map[String, Json],
  key : String,
  what : String,
) -> Result[String?, String] {
  match map.get(key) {
    None => Ok(None)
    Some(Null) => Ok(None)
    Some(String(value)) => Ok(Some(value))
    Some(_) => Err("\{what} has a non-string \"\{key}\" field")
  }
}

///|
fn parse_upload_meta(text : String) -> Result[UploadMeta, String] {
  let parsed = @json.parse(text) catch {
    error => return Err("invalid JSON: \{error}")
  }
  let map = match parsed {
    Object(fields) => fields
    _ => return Err("upload metadata is not a JSON object")
  }
  let what = "upload metadata"
  let upload_id = match field_string(map, "upload_id", what) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let name = match field_string(map, "name", what) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let size = match field_int64(map, "size", what) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let sha256 = match field_opt_string(map, "sha256", what) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let state = match field_string(map, "state", what) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let bytes = match field_int64(map, "bytes", what) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let created_at = match field_int64(map, "created_at", what) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let expires_at = match field_int64(map, "expires_at", what) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if state != "pending" && state != "complete" {
    return Err("upload metadata has an unknown state \{debug_quote(state)}")
  }
  if size < 0 || bytes < 0 {
    return Err("upload metadata has a negative size")
  }
  Ok(UploadMeta::{
    upload_id,
    name,
    sha256,
    size,
    state,
    bytes,
    created_at,
    expires_at,
  })
}

///|
/// Convert one `sources` row into a `Source`, re-validating the id and path before
/// anything derives a file path from them (a tampered DB must not escape the seed).
fn source_from_row(row : @db.SourceRow) -> Result[Source, String] {
  if !is_valid_source_id(row.id) {
    return Err("source row has an invalid id " + debug_quote(row.id))
  }
  if row.kind == "git" {
    if row.path != "" || row.bytes != 0L || row.sha256 != "" {
      return Err(
        "git source row " +
        debug_quote(row.id) +
        " must have an empty path, zero bytes and an empty sha256",
      )
    }
    let url = match row.url {
      Some(value) => value
      None => return Err("git source row has no repository URL")
    }
    match validate_git_url(url) {
      Ok(_) => ()
      Err(error) => return Err("git source row has an invalid URL: " + error)
    }
    let ref_value = match row.ref {
      Some(value) =>
        match validate_git_ref(value) {
          Ok(Some(normalized)) => Some(normalized)
          Ok(None) => None
          Err(error) =>
            return Err("git source row has an invalid ref: " + error)
        }
      None => None
    }
    let commit = match row.commit {
      Some(value) => value
      None => return Err("git source row has no resolved commit")
    }
    if !is_git_commit_sha(commit) {
      return Err(
        "git source row commit " +
        debug_quote(commit) +
        " must be 40 lowercase hex characters",
      )
    }
    return Ok(Source::{
      id: row.id,
      kind: "git",
      title: row.title,
      path: "",
      bytes: 0L,
      sha256: "",
      original_name: row.original_name,
      created_at: row.created_at,
      url: Some(url),
      ref: ref_value,
      commit: Some(commit),
    })
  }
  match normalize_relative_path(row.path) {
    Ok(_) => ()
    Err(_) =>
      return Err("source row has an invalid path " + debug_quote(row.path))
  }
  if !row.path.has_prefix(files_sources_dir + "/") {
    return Err(
      "source row path " +
      debug_quote(row.path) +
      " is not under the seed's sources directory",
    )
  }
  Ok(Source::{
    id: row.id,
    kind: row.kind,
    title: row.title,
    path: row.path,
    bytes: row.bytes,
    sha256: row.sha256,
    original_name: row.original_name,
    created_at: row.created_at,
    url: None,
    ref: None,
    commit: None,
  })
}

///|
/// Convert one `artifacts` row into an `Artifact`, re-validating the id and path before
/// anything derives a snapshot path from them (a tampered DB must not escape the store).
fn artifact_from_row(row : @db.ArtifactRow) -> Result[Artifact, String] {
  if !is_valid_artifact_id(row.id) {
    return Err("artifact row has an invalid id " + debug_quote(row.id))
  }
  match normalize_relative_path(row.path) {
    Ok(_) => ()
    Err(_) =>
      return Err("artifact row has an invalid path " + debug_quote(row.path))
  }
  if row.from != "outputs" && row.from != "pinned" && row.from != "declared" {
    return Err(
      "artifact row has an unknown from value " + debug_quote(row.from),
    )
  }
  Ok(Artifact::{
    id: row.id,
    title: row.title,
    path: row.path,
    bytes: row.bytes,
    sha256: row.sha256,
    from: row.from,
    created_at: row.created_at,
  })
}

///|
/// Open `<home>/console.db` for a file-facts operation, prefixing any open error with
/// the caller's message.
fn open_facts_db(home : String, what : String) -> Result[@db.ControlDb, String] {
  match @db.open_control_db(home) {
    Ok(value) => Ok(value)
    Err(error) => Err(what + ": " + error)
  }
}

// --- path constants and low-level file helpers ----------------------------------------

///|
pub let files_uploads_dir : String = "uploads"

///|
/// Root of host-only per-session file state: `<home>/files/<session>/` holds the
/// artifact snapshot bytes (`artifacts/<artifact-id>/...`). File metadata (sources and
/// artifacts rows) lives in `<home>/console.db`; the old `sources.json`/`artifacts.json`
/// files under here are legacy-import-only. It is deliberately outside the
/// agent-writable `<home>/sessions/<session>/` record directory (Freehand: the agent must
/// not be able to rewrite the console's record of attached/published files).
pub let files_root_dir : String = "files"

///|
/// The session record directory (`meta.json`, memory, transcript, exec records). This
/// module only reads `meta.json` there and uses the directory for scope checks; file
/// facts live under `files_session_dir_path`.
pub let files_sessions_dir : String = "sessions"

///|
pub let files_workspaces_dir : String = "workspaces"

///|
pub let files_ephemeral_dir : String = "ephemeral"

///|
pub let files_artifacts_dir : String = "artifacts"

///|
/// Legacy pre-SQLite sources metadata file name, imported once by `console/db` and never
/// written for new sessions.
pub let files_sources_meta : String = "sources.json"

///|
/// Legacy pre-SQLite artifacts metadata file name, imported once by `console/db` and
/// never written for new sessions.
pub let files_artifacts_meta : String = "artifacts.json"

///|
pub let files_work_dir : String = "work"

///|
pub let files_diff_file : String = "workspace.diff"

///|
pub let files_sources_dir : String = "sources"

///|
pub let text_preview_content_type : String = "text/plain; charset=utf-8"

///|
pub let download_content_type : String = "application/octet-stream"

///|
/// Safety cap for workspace downloads (application/octet-stream bodies). The effective
/// cap is `max(this, limits.max_upload_bytes)` so an operator who raises the upload limit
/// past 256 MiB can still download the files they allowed.
pub let max_workspace_download_bytes : Int64 = 268435456

///|
/// Safety cap for source and artifact downloads, which take no `FileLimits`.
pub let max_blob_download_bytes : Int64 = 536870912

///|
/// `diff` reads are bounded to 16 MiB.
pub let max_diff_bytes : Int64 = 16777216

///|
fn uploads_root(home : String) -> String {
  join_path(home, files_uploads_dir)
}

///|
fn upload_dir(home : String, upload_id : String) -> String {
  join_path(uploads_root(home), upload_id)
}

///|
fn sessions_root(home : String) -> String {
  join_path(home, files_sessions_dir)
}

///|
fn session_dir_path(home : String, session : String) -> String {
  join_path(sessions_root(home), session)
}

///|
/// The host-only per-session file-state directory: `<home>/files/<session>/`. Holds the
/// artifact snapshots `artifacts/<artifact-id>/<relpath>` (legacy `sources.json` /
/// `artifacts.json` may remain as `.imported` after migration); created with mode 0700
/// and never shared with the session record directory.
pub fn files_session_dir_path(home : String, session : String) -> String {
  join_path(join_path(home, files_root_dir), session)
}

///|
fn workspaces_root(home : String) -> String {
  join_path(home, files_workspaces_dir)
}

///|
fn seed_dir(home : String, session : String) -> String {
  join_path(workspaces_root(home), session)
}

///|
fn ephemeral_root(home : String) -> String {
  join_path(home, files_ephemeral_dir)
}

///|
fn ephemeral_dir(home : String, session : String) -> String {
  join_path(ephemeral_root(home), session)
}

///|
fn work_dir(home : String, session : String) -> String {
  join_path(ephemeral_dir(home, session), files_work_dir)
}

///|
fn diff_file_path(home : String, session : String) -> String {
  join_path(ephemeral_dir(home, session), files_diff_file)
}

///|
/// `<home>/files/<session>/artifacts/` — the immutable artifact snapshot root.
fn artifacts_root(home : String, session : String) -> String {
  join_path(files_session_dir_path(home, session), files_artifacts_dir)
}

///|
async fn path_is_dir(path : String) -> Bool {
  try (@fs.kind(path, follow_symlink=false) is Directory) catch {
    _ => false
  }
}

///|
async fn path_is_regular(path : String) -> Bool {
  try (@fs.kind(path, follow_symlink=false) is Regular) catch {
    _ => false
  }
}

///|
async fn remove_dir_best_effort(path : String) -> Unit {
  @fs.remove(path, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}

///|
/// The last path segment of a `/`-separated relative path.
fn basename_of(relpath : String) -> String {
  let mut start = 0
  let mut index = 0
  for c in relpath {
    if c == '/' {
      start = index + 1
    }
    index += 1
  }
  relpath[start:].to_owned()
}

///|
fn compare_utf8(left : String, right : String) -> Int32 {
  let a = @utf8.encode(left)
  let b = @utf8.encode(right)
  let shared = if a.length() < b.length() { a.length() } else { b.length() }
  let mut index = 0
  while index < shared {
    let x = a[index].to_int()
    let y = b[index].to_int()
    if x < y {
      return -1
    }
    if x > y {
      return 1
    }
    index += 1
  }
  if a.length() < b.length() {
    -1
  } else if a.length() > b.length() {
    1
  } else {
    0
  }
}

///|
async fn ensure_private_dir(path : String) -> Result[Unit, String] {
  let exists = @fs.exists(path) catch { _ => false }
  if exists {
    let kind = @fs.kind(path, follow_symlink=false) catch {
      error =>
        return Err(
          "could not inspect \{debug_quote(path)}: \{error.to_string()}",
        )
    }
    match kind {
      Directory => Ok(())
      SymLink =>
        Err(
          conflict_prefix + debug_quote(path) + " is a symlink, not a directory",
        )
      _ =>
        Err(
          conflict_prefix + debug_quote(path) + " exists but is not a directory",
        )
    }
  } else {
    @fs.mkdir(path, permission=0o700, recursive=true, allow_existing=true) catch {
      error =>
        return Err(
          "could not create \{debug_quote(path)}: \{error.to_string()}",
        )
    }
    @fs.chmod(path, 0o700) catch {
      _ => ()
    }
    Ok(())
  }
}

///|
/// Write a metadata file atomically (0600): a sibling `.tmp` file is written, chmodded
/// and renamed over the destination.
async fn write_text_private_atomic(
  path : String,
  content : String,
) -> Result[Unit, String] {
  let temp = path + ".tmp"
  @fs.write_text(temp, content, create_mode=CreateOrTruncate, permission=0o600) catch {
    error => {
      @fs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      return Err("could not write \{debug_quote(path)}: \{error.to_string()}")
    }
  }
  @fs.chmod(temp, 0o600) catch {
    _ => ()
  }
  @fs.rename(temp, path, replace=true) catch {
    error => {
      @fs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      return Err("could not write \{debug_quote(path)}: \{error.to_string()}")
    }
  }
  Ok(())
}

///|
/// Create a fresh file (0600). An existing target is an error.
async fn write_new_private_file(
  path : String,
  bytes : Bytes,
) -> Result[Unit, String] {
  @fs.write_binary(path, bytes, create_mode=CreateNew, permission=0o600) catch {
    error =>
      return Err("could not write \{debug_quote(path)}: \{error.to_string()}")
  }
  @fs.chmod(path, 0o600) catch {
    _ => ()
  }
  Ok(())
}

///|
/// Write `bytes` at `<root>/<relpath>`, creating private (0700) parent directories and
/// the file with mode 0600. `relpath` must already be normalized.
async fn write_private_file_under(
  root : String,
  relpath : String,
  bytes : Bytes,
) -> Result[Unit, String] {
  match ensure_private_dir(root) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let parts : Array[String] = []
  for part in relpath.split("/") {
    parts.push(part.to_owned())
  }
  let mut current = root
  for index in 0..<parts.length() {
    current = join_path(current, parts[index])
    if index == parts.length() - 1 {
      match write_new_private_file(current, bytes) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else {
      match ensure_private_dir(current) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    }
  }
  Ok(())
}

///|
/// Read at most `limit` bytes from the start of a file (used only to check image
/// magic). A missing or unreadable file yields empty bytes.
async fn read_prefix(path : String, limit : Int32) -> Bytes {
  let file = @fs.open(path, mode=ReadOnly) catch { _ => return b"" }
  defer file.close()
  let buffer = FixedArray::make(limit, b'\x00')
  let got = file.read_into(buffer.mut_view()) catch { _ => 0 }
  if got <= 0 {
    return b""
  }
  buffer.unsafe_reinterpret_as_bytes().exact_view(start=0, end=got).data()
}

///|
/// Resolve `<root>/<relpath>` (relpath normalized) to a regular file, refusing to
/// traverse any symlink or non-directory component. `label` names the thing in errors
/// (for example `workspace file "notes.txt" in session "s-1"`).
async fn resolve_regular_under(
  root : String,
  relpath : String,
  label : String,
) -> Result[String, String] {
  let parts : Array[String] = []
  for part in relpath.split("/") {
    parts.push(part.to_owned())
  }
  let mut current = root
  for index in 0..<parts.length() {
    current = join_path(current, parts[index])
    let is_last = index == parts.length() - 1
    let kind = @fs.kind(current, follow_symlink=false) catch {
      _ => return Err(not_found_prefix + label)
    }
    match kind {
      SymLink =>
        return Err(
          invalid_path_prefix +
          label +
          " traverses a symlink, which is not followed",
        )
      Directory =>
        if is_last {
          return Err(invalid_path_prefix + label + " is not a regular file")
        }
      Regular =>
        if !is_last {
          return Err(
            invalid_path_prefix + label + " traverses a file, not a directory",
          )
        }
      _ => return Err(invalid_path_prefix + label + " is not a regular file")
    }
  }
  Ok(current)
}

// --- upload staging -------------------------------------------------------------------

///|
async fn load_upload_meta(
  home : String,
  upload_id : String,
) -> Result[UploadMeta?, String] {
  let meta_path = join_path(upload_dir(home, upload_id), "meta.json")
  let exists = @fs.exists(meta_path) catch { _ => false }
  if !exists {
    return Ok(None)
  }
  let text = @fs.read_text(meta_path) catch {
    error =>
      return Err(
        "could not read upload metadata \{debug_quote(meta_path)}: \{error.to_string()}",
      )
  }
  match parse_upload_meta(text) {
    Ok(meta) =>
      if meta.upload_id != upload_id {
        Err(
          "upload metadata \{debug_quote(meta_path)} does not match upload id \{debug_quote(upload_id)}",
        )
      } else {
        Ok(Some(meta))
      }
    Err(error) =>
      Err("could not read upload metadata \{debug_quote(meta_path)}: \{error}")
  }
}

///|
/// Current size of an upload's blob, 0 when it does not exist yet. A non-regular blob
/// (symlink, directory) is a conflict.
async fn existing_blob_size(blob : String) -> Result[Int64, String] {
  let exists = @fs.exists(blob) catch { _ => false }
  if !exists {
    return Ok(0)
  }
  let kind = @fs.kind(blob, follow_symlink=false) catch {
    error =>
      return Err(
        "could not inspect upload blob \{debug_quote(blob)}: \{error.to_string()}",
      )
  }
  match kind {
    Regular => {
      let size = @fs.file_size(blob) catch {
        error =>
          return Err(
            "could not inspect upload blob \{debug_quote(blob)}: \{error.to_string()}",
          )
      }
      Ok(size)
    }
    _ => Err(conflict_prefix + "the staged upload blob is not a regular file")
  }
}

///|
async fn staged_uploads(home : String) -> Result[Array[UploadMeta], String] {
  let root = uploads_root(home)
  if !(try (@fs.kind(root, follow_symlink=false) is Directory) catch {
      _ => false
    }) {
    return Ok([])
  }
  let names = @fs.readdir(root, sort=true) catch {
    error =>
      return Err("could not read \{debug_quote(root)}: \{error.to_string()}")
  }
  let metas : Array[UploadMeta] = []
  for name in names {
    if !is_valid_upload_id(name) {
      continue
    }
    let dir = join_path(root, name)
    let is_dir = try (@fs.kind(dir, follow_symlink=false) is Directory) catch {
      _ => false
    }
    if !is_dir {
      continue
    }
    match load_upload_meta(home, name) {
      Ok(Some(meta)) => metas.push(meta)
      Ok(None) => ()
      Err(_) => ()
    }
  }
  Ok(metas)
}

///|
/// The most recent modification time of a staging directory (the blob's when present,
/// else the directory's), in Unix seconds; used as the fallback expiry for staging
/// whose metadata is missing or unreadable.
async fn staging_mtime(dir : String) -> Int64 {
  let blob = join_path(dir, "blob")
  let blob_exists = @fs.exists(blob) catch { _ => false }
  let target = if blob_exists { blob } else { dir }
  @fs.mtime(target, follow_symlink=false).sec() catch {
    _ => 0L
  }
}

///|
/// Begin a staged upload. Validates the relative name, declared size and optional
/// sha256 (`64 lowercase hex`), enforces the per-file limit and the staged count/byte
/// limits, sweeps expired staging first, and creates `<home>/uploads/<id>/` with a fresh
/// id, an empty `blob` and a `pending` `meta.json` (0700/0600). Duplicate names are
/// allowed; the target conflict is checked at session creation.
pub async fn upload_begin(
  home : String,
  name : String,
  size : Int64,
  sha256 : String?,
  limits : FileLimits,
) -> Result[UploadTicket, String] {
  let normalized = match normalize_relative_path(name) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if size < 0 {
    return Err("the upload size must not be negative")
  }
  if size > limits.max_upload_bytes {
    return Err(
      too_large_prefix +
      "the upload is \{size} bytes; the limit is \{limits.max_upload_bytes} bytes",
    )
  }
  let declared_sha = match sha256 {
    None => None
    Some(value) => {
      let trimmed = value.trim().to_owned()
      if trimmed.length() != 64 {
        return Err(
          "the upload sha256 must be 64 lowercase hex characters, got " +
          debug_quote(value),
        )
      }
      for c in trimmed {
        if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
          return Err(
            "the upload sha256 must be 64 lowercase hex characters, got " +
            debug_quote(value),
          )
        }
      }
      Some(trimmed)
    }
  }
  // Opportunistic sweep: expired staging must not count against the quota.
  let _ = prune_uploads(home, now_seconds(), limits)
  let staged = match staged_uploads(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if staged.length() >= limits.max_sources {
    return Err(
      conflict_prefix +
      "too many staged uploads (\{staged.length()}); the limit is \{limits.max_sources}",
    )
  }
  let mut staged_bytes : Int64 = 0
  for meta in staged {
    staged_bytes += meta.size
  }
  if staged_bytes + size > limits.max_session_source_bytes {
    return Err(
      too_large_prefix +
      "staged uploads would total \{staged_bytes + size} bytes; the limit is \{limits.max_session_source_bytes} bytes",
    )
  }
  let root = uploads_root(home)
  match ensure_private_dir(root) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let created_at = now_seconds()
  let expires_at = created_at + limits.upload_ttl_seconds
  let mut allocated : (String, String)? = None
  let mut attempts = 0
  while attempts < 32 {
    let id = random_id(upload_id_prefix)
    let dir = upload_dir(home, id)
    let dir_exists = @fs.exists(dir) catch { _ => true }
    if !dir_exists {
      match ensure_private_dir(dir) {
        Ok(_) => {
          allocated = Some((id, dir))
          break
        }
        Err(_) => ()
      }
    }
    attempts += 1
  }
  let (upload_id, dir) = match allocated {
    Some(value) => value
    None => return Err("could not allocate a fresh upload id")
  }
  let blob = join_path(dir, "blob")
  match write_new_private_file(blob, b"") {
    Ok(_) => ()
    Err(error) => {
      remove_dir_best_effort(dir)
      return Err(error)
    }
  }
  let meta = UploadMeta::{
    upload_id,
    name: normalized,
    size,
    sha256: declared_sha,
    state: "pending",
    bytes: 0L,
    created_at,
    expires_at,
  }
  match
    write_text_private_atomic(
      join_path(dir, "meta.json"),
      upload_meta_to_json(meta).stringify(),
    ) {
    Ok(_) => ()
    Err(error) => {
      remove_dir_best_effort(dir)
      return Err(error)
    }
  }
  Ok(UploadTicket::{ upload_id, name: meta.name, size, expires_at, })
}

///|
/// Append bytes to a pending, unexpired upload. The total may never exceed the declared
/// `size` or `limits.max_upload_bytes`; an over-limit append returns an error without
/// writing. The blob is append-only while pending; `meta.bytes` is updated afterwards
/// (the actual blob size is the authority on finish, so a failed metadata write stays
/// recoverable). Returns the total bytes staged so far.
pub async fn upload_append(
  home : String,
  upload_id : String,
  bytes : Bytes,
  limits : FileLimits,
) -> Result[Int64, String] {
  if !is_valid_upload_id(upload_id) {
    return Err(not_found_prefix + "upload " + debug_quote(upload_id))
  }
  let meta = match load_upload_meta(home, upload_id) {
    Ok(Some(value)) => value
    Ok(None) =>
      return Err(not_found_prefix + "upload " + debug_quote(upload_id))
    Err(error) => return Err(error)
  }
  if meta.state != "pending" {
    return Err(
      conflict_prefix +
      "upload " +
      debug_quote(upload_id) +
      " is already complete",
    )
  }
  let now = now_seconds()
  if meta.expires_at <= now {
    return Err(
      "upload " + debug_quote(upload_id) + " has expired; upload the file again",
    )
  }
  let blob = join_path(upload_dir(home, upload_id), "blob")
  let current = match existing_blob_size(blob) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let incoming = bytes.length().to_int64()
  let total = current + incoming
  if total > meta.size {
    return Err(
      too_large_prefix +
      "upload " +
      debug_quote(upload_id) +
      " would exceed its declared size of \{meta.size} bytes",
    )
  }
  if total > limits.max_upload_bytes {
    return Err(
      too_large_prefix +
      "upload " +
      debug_quote(upload_id) +
      " would exceed the upload limit of \{limits.max_upload_bytes} bytes",
    )
  }
  if incoming > 0 {
    @fs.write_binary(
      blob,
      bytes,
      append=true,
      create_mode=OpenOrCreate,
      permission=0o600,
    ) catch {
      error =>
        return Err(
          "could not append to upload " +
          debug_quote(upload_id) +
          ": " +
          error.to_string(),
        )
    }
  }
  let updated = UploadMeta::{
    upload_id: meta.upload_id,
    name: meta.name,
    size: meta.size,
    sha256: meta.sha256,
    state: meta.state,
    bytes: total,
    created_at: meta.created_at,
    expires_at: meta.expires_at,
  }
  match
    write_text_private_atomic(
      join_path(upload_dir(home, upload_id), "meta.json"),
      upload_meta_to_json(updated).stringify(),
    ) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  Ok(total)
}

///|
/// Finish a pending upload: the blob must hold exactly the declared `size` bytes and,
/// when a sha256 was declared at begin, match it; the actual hash is always computed
/// and recorded, the state becomes `complete`, and expiry is `created_at + ttl`.
/// Finishing a complete upload again returns the existing info (idempotent).
pub async fn upload_finish(
  home : String,
  upload_id : String,
  limits : FileLimits,
) -> Result[UploadInfo, String] {
  if !is_valid_upload_id(upload_id) {
    return Err(not_found_prefix + "upload " + debug_quote(upload_id))
  }
  let meta = match load_upload_meta(home, upload_id) {
    Ok(Some(value)) => value
    Ok(None) =>
      return Err(not_found_prefix + "upload " + debug_quote(upload_id))
    Err(error) => return Err(error)
  }
  if meta.state == "complete" {
    return Ok(upload_info_from_meta(meta))
  }
  if meta.state != "pending" {
    return Err(
      conflict_prefix + "upload " + debug_quote(upload_id) + " is not pending",
    )
  }
  let now = now_seconds()
  if meta.expires_at <= now {
    return Err(
      "upload " + debug_quote(upload_id) + " has expired; upload the file again",
    )
  }
  let blob = join_path(upload_dir(home, upload_id), "blob")
  let actual = match existing_blob_size(blob) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if actual != meta.size {
    return Err(
      "upload " +
      debug_quote(upload_id) +
      " is incomplete: received \{actual} of \{meta.size} bytes",
    )
  }
  if actual > limits.max_upload_bytes {
    return Err(
      too_large_prefix +
      "upload " +
      debug_quote(upload_id) +
      " is " +
      actual.to_string() +
      " bytes; the upload limit is " +
      limits.max_upload_bytes.to_string() +
      " bytes",
    )
  }
  let bytes = @fs.read_binary(blob) catch {
    error =>
      return Err(
        "could not read upload " +
        debug_quote(upload_id) +
        " bytes: " +
        error.to_string(),
      )
  }
  let hash = sha256_hex(bytes)
  match meta.sha256 {
    Some(expected) =>
      if expected != hash {
        return Err(
          "upload " +
          debug_quote(upload_id) +
          " does not match its declared sha256: declared " +
          debug_quote(expected) +
          ", got " +
          debug_quote(hash),
        )
      }
    None => ()
  }
  let complete = UploadMeta::{
    upload_id: meta.upload_id,
    name: meta.name,
    size: meta.size,
    sha256: Some(hash),
    state: "complete",
    bytes: actual,
    created_at: meta.created_at,
    expires_at: meta.created_at + limits.upload_ttl_seconds,
  }
  match
    write_text_private_atomic(
      join_path(upload_dir(home, upload_id), "meta.json"),
      upload_meta_to_json(complete).stringify(),
    ) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  Ok(upload_info_from_meta(complete))
}

///|
/// Read an upload's metadata. Returns `None` for an unknown or malformed id; an
/// expired upload is still reported (callers decide whether expiry matters).
pub async fn upload_get(
  home : String,
  upload_id : String,
) -> Result[UploadInfo?, String] {
  if !is_valid_upload_id(upload_id) {
    return Ok(None)
  }
  match load_upload_meta(home, upload_id) {
    Ok(Some(meta)) => Ok(Some(upload_info_from_meta(meta)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// Delete one staging directory. Idempotent: an unknown or invalid id is a no-op.
/// Only `<home>/uploads/<id>/` is ever touched.
pub async fn upload_delete(
  home : String,
  upload_id : String,
) -> Result[Unit, String] {
  if !is_valid_upload_id(upload_id) {
    return Ok(())
  }
  let dir = upload_dir(home, upload_id)
  @fs.remove(dir, recursive=true, allow_missing=true) catch {
    error =>
      return Err(
        "could not delete upload " +
        debug_quote(upload_id) +
        ": " +
        error.to_string(),
      )
  }
  Ok(())
}

///|
/// Remove expired staging directories. A directory is expired when its metadata's
/// `expires_at <= now`, or when `meta.json` is missing/unreadable or the upload is still
/// pending and its newest mtime is older than `upload_ttl_seconds`. Only valid
/// `<home>/uploads/up_<24 hex>/` directories are considered.
pub async fn prune_uploads(
  home : String,
  now : Int64,
  limits : FileLimits,
) -> Result[Unit, String] {
  let root = uploads_root(home)
  let is_dir = try (@fs.kind(root, follow_symlink=false) is Directory) catch {
    _ => false
  }
  if !is_dir {
    return Ok(())
  }
  let names = @fs.readdir(root, sort=true) catch {
    error =>
      return Err("could not read \{debug_quote(root)}: \{error.to_string()}")
  }
  let mut first_error : String? = None
  for name in names {
    if !is_valid_upload_id(name) {
      continue
    }
    let dir = join_path(root, name)
    let dir_is_dir = try (@fs.kind(dir, follow_symlink=false) is Directory) catch {
      _ => false
    }
    if !dir_is_dir {
      continue
    }
    let mtime = staging_mtime(dir)
    let mut expired = false
    match load_upload_meta(home, name) {
      Ok(Some(meta)) => {
        if meta.expires_at <= now {
          expired = true
        }
        if meta.state == "pending" && mtime + limits.upload_ttl_seconds <= now {
          expired = true
        }
      }
      Ok(None) => if mtime + limits.upload_ttl_seconds <= now { expired = true }
      Err(_) => if mtime + limits.upload_ttl_seconds <= now { expired = true }
    }
    if expired {
      @fs.remove(dir, recursive=true, allow_missing=true) catch {
        error =>
          if first_error is None {
            first_error = Some(
              "could not remove expired upload " +
              debug_quote(name) +
              ": " +
              error.to_string(),
            )
          }
      }
    }
  }
  match first_error {
    Some(error) => Err(error)
    None => Ok(())
  }
}

// --- source validation, materialization and reads -------------------------------------

///|
/// Load one staged upload for attachment (by a source or a human file): valid id, known
/// upload, complete and unexpired. `label` names the upload in the not-found message
/// (`source upload` / `human file upload`) and `finish_hint` completes the not-complete
/// message (`before creating the session` / `before attaching the human file`).
async fn load_attach_upload(
  home : String,
  upload_id : String,
  label : String,
  finish_hint : String,
) -> Result[UploadInfo, String] {
  if !is_valid_upload_id(upload_id) {
    return Err(not_found_prefix + label + " " + debug_quote(upload_id))
  }
  let info = match upload_get(home, upload_id) {
    Ok(Some(value)) => value
    Ok(None) =>
      return Err(not_found_prefix + label + " " + debug_quote(upload_id))
    Err(error) => return Err(error)
  }
  if info.state != "complete" {
    return Err(
      "upload " +
      debug_quote(upload_id) +
      " is not complete yet; finish the upload " +
      finish_hint,
    )
  }
  if info.expires_at <= now_seconds() {
    return Err(
      "upload " + debug_quote(upload_id) + " has expired; upload the file again",
    )
  }
  Ok(info)
}

///|
/// Read and verify the blob of a completed staging upload: it must be a regular
/// non-symlink file of exactly `info.size` bytes whose SHA-256 matches a declared hash
/// when there was one. Returns `(bytes, sha256)`. The upload must already have passed
/// `load_attach_upload`.
async fn verified_staged_bytes(
  home : String,
  info : UploadInfo,
) -> Result[(Bytes, String), String] {
  let blob = join_path(upload_dir(home, info.upload_id), "blob")
  let blob_kind = @fs.kind(blob, follow_symlink=false) catch {
    _ =>
      return Err(
        not_found_prefix + "staged upload " + debug_quote(info.upload_id),
      )
  }
  match blob_kind {
    Regular => ()
    _ =>
      return Err(
        not_found_prefix + "staged upload " + debug_quote(info.upload_id),
      )
  }
  let size = @fs.file_size(blob) catch {
    error =>
      return Err(
        "could not inspect staged upload " +
        debug_quote(info.upload_id) +
        ": " +
        error.to_string(),
      )
  }
  if size != info.size {
    return Err(
      conflict_prefix +
      "staged upload " +
      debug_quote(info.upload_id) +
      " changed after it was finished",
    )
  }
  let bytes = @fs.read_binary(blob) catch {
    error =>
      return Err(
        "could not read staged upload " +
        debug_quote(info.upload_id) +
        ": " +
        error.to_string(),
      )
  }
  let hash = sha256_hex(bytes)
  match info.sha256 {
    Some(expected) =>
      if expected != hash {
        return Err(
          conflict_prefix +
          "staged upload " +
          debug_quote(info.upload_id) +
          " changed after it was finished",
        )
      }
    None => ()
  }
  Ok((bytes, hash))
}

///|
/// Validate the requested sources without touching the seed: each upload must exist,
/// be complete and not expired; the requested count and total bytes must be within
/// `limits`; every name must normalize and be unique (an empty requested name falls
/// back to the upload's normalized name). Returns the upload info in request order.
pub async fn validate_sources(
  home : String,
  requests : Array[SourceRequest],
  limits : FileLimits,
) -> Result[Array[UploadInfo], String] {
  let validated = match validate_sources_internal(home, requests, limits) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let infos : Array[UploadInfo] = []
  for item in validated {
    let (_, info) = item
    infos.push(info)
  }
  Ok(infos)
}

///|
async fn validate_sources_internal(
  home : String,
  requests : Array[SourceRequest],
  limits : FileLimits,
) -> Result[Array[(String, UploadInfo)], String] {
  if requests.length() > limits.max_sources {
    return Err(
      conflict_prefix +
      "too many sources (\{requests.length()}); the limit is \{limits.max_sources}",
    )
  }
  let seen : Map[String, Bool] = Map([])
  let validated : Array[(String, UploadInfo)] = []
  let mut total : Int64 = 0
  for request in requests {
    let info = match
      load_attach_upload(
        home,
        request.upload_id,
        "source upload",
        "before creating the session",
      ) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    let raw_name = if request.name.length() == 0 {
      info.name
    } else {
      request.name
    }
    let normalized = match normalize_relative_path(raw_name) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    match seen.get(normalized) {
      Some(_) =>
        return Err(
          conflict_prefix +
          "a source named " +
          debug_quote(normalized) +
          " is attached more than once",
        )
      None => seen.set(normalized, true)
    }
    if info.size > limits.max_upload_bytes {
      return Err(
        too_large_prefix +
        "source " +
        debug_quote(normalized) +
        " is " +
        info.size.to_string() +
        " bytes; the upload limit is " +
        limits.max_upload_bytes.to_string() +
        " bytes",
      )
    }
    total += info.size
    if total > limits.max_session_source_bytes {
      return Err(
        too_large_prefix +
        "attached sources would total " +
        total.to_string() +
        " bytes; the limit is " +
        limits.max_session_source_bytes.to_string() +
        " bytes",
      )
    }
    validated.push((normalized, info))
  }
  Ok(validated)
}

///|
fn unique_source_id(taken : Map[String, Bool]) -> String {
  let mut attempts = 0
  while attempts < 32 {
    let id = random_id(source_id_prefix)
    match taken.get(id) {
      Some(_) => ()
      None => return id
    }
    attempts += 1
  }
  random_id(source_id_prefix)
}

///|
async fn write_materialized_sources(
  sources_root : String,
  loaded : Array[(String, Bytes, String)],
) -> Result[Array[Source], String] {
  let created_at = now_seconds()
  let taken : Map[String, Bool] = Map([])
  let sources : Array[Source] = []
  for item in loaded {
    let (relpath, bytes, hash) = item
    match write_private_file_under(sources_root, relpath, bytes) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
    let id = unique_source_id(taken)
    taken.set(id, true)
    sources.push(Source::{
      id,
      kind: "upload",
      title: basename_of(relpath),
      path: files_sources_dir + "/" + relpath,
      bytes: bytes.length().to_int64(),
      sha256: hash,
      original_name: relpath,
      created_at,
      url: None,
      ref: None,
      commit: None,
    })
  }
  Ok(sources)
}

///|
/// Undo the directories a failed materialization created: the seed (or only the
/// `sources/` subdirectory when the seed already existed) and the host-only
/// `<home>/files/<session>/` directory when this call created it.
async fn materialize_cleanup(
  files_dir : String,
  files_existed : Bool,
  seed : String,
  seed_sources : String,
  created_workspace : Bool,
) -> Unit {
  if created_workspace {
    remove_dir_best_effort(seed)
  } else {
    remove_dir_best_effort(seed_sources)
  }
  if !files_existed {
    remove_dir_best_effort(files_dir)
  }
}

///|
/// Remove the host-only `<home>/files/<session>/` directory when it is empty, and its
/// `artifacts/` subdirectory when that is empty too. Used by failed artifact writes so a
/// failure leaves no empty host-facts directory behind; non-empty directories (pinned
/// artifacts, other metadata) are never touched.
async fn prune_empty_files_dirs(home : String, session : String) -> Unit {
  let files_dir = files_session_dir_path(home, session)
  let artifacts_dir = artifacts_root(home, session)
  let artifacts_remaining = @fs.readdir(artifacts_dir, sort=true) catch {
    _ => ["<unreadable>"]
  }
  if artifacts_remaining.length() == 0 {
    @fs.remove(artifacts_dir, allow_missing=true) catch {
      _ => ()
    }
  }
  let files_remaining = @fs.readdir(files_dir, sort=true) catch {
    _ => ["<unreadable>"]
  }
  if files_remaining.length() == 0 {
    @fs.remove(files_dir, allow_missing=true) catch {
      _ => ()
    }
  }
}

///|
/// Materialize the requested sources into the session seed before launch:
/// `<home>/workspaces/<session>/sources/<relpath>`, metadata rows in the `file_sessions`
/// and `sources` tables of `<home>/console.db`, and returned as `Source` values. The
/// session record directory `<home>/sessions/<session>/` is neither created nor written
/// here; host file facts live outside the agent-writable record directory. Refuses a
/// session that already has a `file_sessions` row, a workspace seed that exists and is
/// not empty, duplicate names, and uploads that changed after finish. On failure any
/// directories/files this call created are removed again. Staging uploads are NOT
/// deleted here; `cleanup_uploads` runs after a successful launch and the server calls
/// `rollback_materialized_sources` when launch fails.
pub async fn materialize_sources(
  home : String,
  session : String,
  requests : Array[SourceRequest],
  limits : FileLimits,
) -> Result[Array[Source], String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let validated = match validate_sources_internal(home, requests, limits) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let files_dir = files_session_dir_path(home, session)
  let seed = seed_dir(home, session)
  let seed_sources = join_path(seed, files_sources_dir)
  let db = match open_facts_db(home, "could not read sources metadata") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let existing_mode = match db.file_facts_mode(session) {
    Ok(value) => value
    Err(error) => return Err("could not read sources metadata: " + error)
  }
  match existing_mode {
    Some(mode) => {
      let suffix = if mode == "repo" {
        " already has a repository source"
      } else {
        " already has attached sources"
      }
      return Err(conflict_prefix + "session " + debug_quote(session) + suffix)
    }
    None => ()
  }
  let seed_exists = @fs.exists(seed) catch { _ => false }
  let workspace_existed = try (
    @fs.kind(seed, follow_symlink=false) is Directory
  ) catch {
    _ => false
  }
  if seed_exists && !workspace_existed {
    return Err(
      conflict_prefix +
      "workspace seed for session " +
      debug_quote(session) +
      " exists and is not a directory",
    )
  }
  if workspace_existed {
    let entries = @fs.readdir(seed, sort=true) catch {
      error =>
        return Err(
          "could not read workspace seed " +
          debug_quote(seed) +
          ": " +
          error.to_string(),
        )
    }
    if entries.length() > 0 {
      return Err(
        conflict_prefix +
        "workspace seed for session " +
        debug_quote(session) +
        " already exists and is not empty",
      )
    }
  }
  let created_workspace = !workspace_existed
  if validated.length() == 0 {
    let files_existed = path_is_dir(files_dir)
    match ensure_private_dir(files_dir) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
    match db.save_sources(session, "empty", []) {
      Ok(_) => Ok([])
      Err(error) => {
        if !files_existed {
          remove_dir_best_effort(files_dir)
        }
        Err("could not save sources metadata: " + error)
      }
    }
  } else {
    // Read and verify every blob before touching the seed or files/, so a conflict or a
    // corrupt staging upload leaves both untouched.
    let loaded : Array[(String, Bytes, String)] = []
    for item in validated {
      let (relpath, info) = item
      let (bytes, hash) = match verified_staged_bytes(home, info) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      loaded.push((relpath, bytes, hash))
    }
    let files_existed = path_is_dir(files_dir)
    match ensure_private_dir(files_dir) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
    match ensure_private_dir(seed) {
      Ok(_) => ()
      Err(error) => {
        materialize_cleanup(
          files_dir, files_existed, seed, seed_sources, created_workspace,
        )
        return Err(error)
      }
    }
    match ensure_private_dir(seed_sources) {
      Ok(_) => ()
      Err(error) => {
        materialize_cleanup(
          files_dir, files_existed, seed, seed_sources, created_workspace,
        )
        return Err(error)
      }
    }
    let sources = match write_materialized_sources(seed_sources, loaded) {
      Ok(value) => value
      Err(error) => {
        materialize_cleanup(
          files_dir, files_existed, seed, seed_sources, created_workspace,
        )
        return Err(error)
      }
    }
    let rows : Array[@db.SourceRow] = []
    for source in sources {
      rows.push(@db.SourceRow::{
        id: source.id,
        session,
        kind: source.kind,
        title: source.title,
        path: source.path,
        bytes: source.bytes,
        sha256: source.sha256,
        original_name: source.original_name,
        created_at: source.created_at,
        url: None,
        ref: None,
        commit: None,
      })
    }
    match db.save_sources(session, "files", rows) {
      Ok(_) => Ok(sources)
      Err(error) => {
        materialize_cleanup(
          files_dir, files_existed, seed, seed_sources, created_workspace,
        )
        Err("could not save sources metadata: " + error)
      }
    }
  }
}

///|
/// Delete the given staging directories (missing/invalid ids are ignored). Called after
/// a launch succeeds; a failure is reported but does not undo the launch.
pub async fn cleanup_uploads(
  home : String,
  upload_ids : Array[String],
) -> Result[Unit, String] {
  let mut first_error : String? = None
  for upload_id in upload_ids {
    match upload_delete(home, upload_id) {
      Ok(_) => ()
      Err(error) => if first_error is None { first_error = Some(error) }
    }
  }
  match first_error {
    Some(error) => Err(error)
    None => Ok(())
  }
}

///|
/// Best-effort rollback after a failed launch: delete the session's `sources` and
/// `file_sessions` rows, remove `<home>/files/<session>/` when it is then empty
/// (artifact snapshots, if any, are kept), and remove the seed directory this create
/// materialized (or just `<seed>/sources` when the workspace already existed). Missing
/// paths/rows are ignored, so a retry that reuses the session id works; the session
/// record directory `<home>/sessions/<session>/` is untouched.
pub async fn rollback_materialized_sources(
  home : String,
  session : String,
  created_workspace : Bool,
) -> Result[Unit, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let errors : Array[String] = []
  let files_dir = files_session_dir_path(home, session)
  match open_facts_db(home, "could not remove sources metadata") {
    Ok(db) => {
      defer db.close()
      match db.delete_sources(session) {
        Ok(_) => ()
        Err(error) => errors.push("could not remove sources metadata: " + error)
      }
    }
    Err(error) => errors.push(error)
  }
  if path_is_dir(files_dir) {
    let remaining = @fs.readdir(files_dir, sort=true) catch {
      _ => ["<unreadable>"]
    }
    let removable = remaining.length() == 0
    if removable {
      @fs.remove(files_dir, allow_missing=true) catch {
        error =>
          errors.push("could not remove files directory: " + error.to_string())
      }
    }
  }
  let seed = seed_dir(home, session)
  if created_workspace {
    @fs.remove(seed, recursive=true, allow_missing=true) catch {
      error =>
        errors.push("could not remove workspace seed: " + error.to_string())
    }
  } else {
    let seed_sources = join_path(seed, files_sources_dir)
    @fs.remove(seed_sources, recursive=true, allow_missing=true) catch {
      error =>
        errors.push("could not remove seed sources: " + error.to_string())
    }
  }
  if errors.length() > 0 {
    Err(errors.join("; "))
  } else {
    Ok(())
  }
}

///|
/// Read a session's attached sources from the `sources` table; `[]` when the session has
/// no rows.
pub fn session_sources(
  home : String,
  session : String,
) -> Result[Array[Source], String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let db = match open_facts_db(home, "could not read sources metadata") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let rows = match db.list_sources(session) {
    Ok(value) => value
    Err(error) => return Err("could not read sources metadata: " + error)
  }
  let sources : Array[Source] = []
  for row in rows {
    match source_from_row(row) {
      Ok(source) => sources.push(source)
      Err(error) => return Err("could not read sources metadata: " + error)
    }
  }
  Ok(sources)
}

///|
async fn resolve_source_file(
  home : String,
  session : String,
  source : Source,
) -> Result[String, String] {
  if source.kind == "git" {
    return Err(
      invalid_path_prefix +
      "source " +
      debug_quote(source.id) +
      " is a git repository, not a downloadable file",
    )
  }
  let label = "source file " +
    debug_quote(source.path) +
    " in session " +
    debug_quote(session)
  let normalized = match normalize_relative_path(source.path) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if !normalized.has_prefix(files_sources_dir + "/") {
    return Err(
      invalid_path_prefix + label + " is not under the seed's sources directory",
    )
  }
  resolve_regular_under(seed_dir(home, session), normalized, label)
}

///|
/// The absolute seed path of a source, or `None` when the id is unknown/invalid or the
/// seed file is missing. The caller supplies only the id; the path comes from the
/// `sources` table and is validated again here.
pub async fn source_path(
  home : String,
  session : String,
  source_id : String,
) -> Result[String?, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  if !is_valid_source_id(source_id) {
    return Ok(None)
  }
  let sources = match session_sources(home, session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let mut found : Source? = None
  for source in sources {
    if source.id == source_id {
      found = Some(source)
    }
  }
  let source = match found {
    Some(value) => value
    None => return Ok(None)
  }
  if source.kind == "git" {
    return Err(
      invalid_path_prefix +
      "source " +
      debug_quote(source_id) +
      " is a git repository, not a downloadable file",
    )
  }
  match resolve_source_file(home, session, source) {
    Ok(path) => Ok(Some(path))
    Err(_) => Ok(None)
  }
}

///|
/// Download one attached source from the seed as an attachment.
pub async fn read_source_file(
  home : String,
  session : String,
  source_id : String,
) -> Result[SourceFile, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  if !is_valid_source_id(source_id) {
    return Err(
      not_found_prefix +
      "source " +
      debug_quote(source_id) +
      " in session " +
      debug_quote(session),
    )
  }
  let sources = match session_sources(home, session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let mut found : Source? = None
  for source in sources {
    if source.id == source_id {
      found = Some(source)
    }
  }
  let source = match found {
    Some(value) => value
    None =>
      return Err(
        not_found_prefix +
        "source " +
        debug_quote(source_id) +
        " in session " +
        debug_quote(session),
      )
  }
  if source.kind == "git" {
    return Err(
      invalid_path_prefix +
      "source " +
      debug_quote(source_id) +
      " is a git repository, not a downloadable file",
    )
  }
  let abs = match resolve_source_file(home, session, source) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let size = @fs.file_size(abs) catch {
    error =>
      return Err(
        "could not inspect source file " +
        debug_quote(source.path) +
        ": " +
        error.to_string(),
      )
  }
  if size > max_blob_download_bytes {
    return Err(
      too_large_prefix +
      "source " +
      debug_quote(source.path) +
      " is " +
      size.to_string() +
      " bytes; downloads are capped at " +
      max_blob_download_bytes.to_string() +
      " bytes",
    )
  }
  let bytes = @fs.read_binary(abs) catch {
    error =>
      return Err(
        "could not read source file " +
        debug_quote(source.path) +
        ": " +
        error.to_string(),
      )
  }
  let filename = if source.title.length() > 0 {
    source.title
  } else {
    basename_of(source.original_name)
  }
  Ok(SourceFile::{
    bytes,
    content_type: download_content_type,
    disposition: "attachment",
    filename,
    size: bytes.length().to_int64(),
    truncated_preview: None,
  })
}

// --- preview policy -------------------------------------------------------------------

///|
priv enum ImageKind {
  Png
  Jpeg
  Gif
  Webp
}

///|
priv enum PreviewKind {
  PreviewText
  PreviewImage(ImageKind)
  PreviewNone
}

///|
fn image_mime(kind : ImageKind) -> String {
  match kind {
    ImageKind::Png => "image/png"
    ImageKind::Jpeg => "image/jpeg"
    ImageKind::Gif => "image/gif"
    ImageKind::Webp => "image/webp"
  }
}

///|
fn byte_at(bytes : Bytes, index : Int32) -> Int32 {
  if index < 0 || index >= bytes.length() {
    -1
  } else {
    bytes.at(index).to_int()
  }
}

///|
fn image_magic_ok(bytes : Bytes, kind : ImageKind) -> Bool {
  match kind {
    ImageKind::Png =>
      bytes.length() >= 8 &&
      byte_at(bytes, 0) == 0x89 &&
      byte_at(bytes, 1) == 0x50 &&
      byte_at(bytes, 2) == 0x4e &&
      byte_at(bytes, 3) == 0x47 &&
      byte_at(bytes, 4) == 0x0d &&
      byte_at(bytes, 5) == 0x0a &&
      byte_at(bytes, 6) == 0x1a &&
      byte_at(bytes, 7) == 0x0a
    ImageKind::Jpeg =>
      bytes.length() >= 3 &&
      byte_at(bytes, 0) == 0xff &&
      byte_at(bytes, 1) == 0xd8 &&
      byte_at(bytes, 2) == 0xff
    ImageKind::Gif =>
      bytes.length() >= 4 &&
      byte_at(bytes, 0) == 0x47 &&
      byte_at(bytes, 1) == 0x49 &&
      byte_at(bytes, 2) == 0x46 &&
      byte_at(bytes, 3) == 0x38
    ImageKind::Webp =>
      bytes.length() >= 12 &&
      byte_at(bytes, 0) == 0x52 &&
      byte_at(bytes, 1) == 0x49 &&
      byte_at(bytes, 2) == 0x46 &&
      byte_at(bytes, 3) == 0x46 &&
      byte_at(bytes, 8) == 0x57 &&
      byte_at(bytes, 9) == 0x45 &&
      byte_at(bytes, 10) == 0x42 &&
      byte_at(bytes, 11) == 0x50
  }
}

///|
fn classify_preview(filename : String) -> PreviewKind {
  let lower = filename.to_lower()
  if lower == "dockerfile" ||
    lower == "makefile" ||
    lower == "justfile" ||
    lower == "containerfile" {
    return PreviewKind::PreviewText
  }
  let extension = match lower.rev_find(".") {
    Some(index) => lower[index:].to_owned()
    None => ""
  }
  match extension {
    ".txt"
    | ".md"
    | ".markdown"
    | ".json"
    | ".jsonl"
    | ".yaml"
    | ".yml"
    | ".toml"
    | ".csv"
    | ".tsv"
    | ".log"
    | ".xml"
    | ".html"
    | ".htm"
    | ".svg"
    | ".css"
    | ".js"
    | ".mjs"
    | ".cjs"
    | ".ts"
    | ".tsx"
    | ".jsx"
    | ".py"
    | ".rs"
    | ".mbt"
    | ".sh"
    | ".bash"
    | ".c"
    | ".h"
    | ".cc"
    | ".cpp"
    | ".go"
    | ".java"
    | ".kt"
    | ".rb"
    | ".php"
    | ".sql"
    | ".diff"
    | ".patch"
    | ".ini"
    | ".cfg"
    | ".conf"
    | ".env"
    | ".gitignore"
    | ".dockerfile" => PreviewKind::PreviewText
    ".png" => PreviewKind::PreviewImage(ImageKind::Png)
    ".jpg" | ".jpeg" => PreviewKind::PreviewImage(ImageKind::Jpeg)
    ".gif" => PreviewKind::PreviewImage(ImageKind::Gif)
    ".webp" => PreviewKind::PreviewImage(ImageKind::Webp)
    _ => PreviewKind::PreviewNone
  }
}

///|
fn unsupported_preview_error() -> String {
  preview_unsupported_prefix +
  " preview is not available for this file type; use download"
}

///|
fn preview_too_large_error() -> String {
  preview_too_large_prefix + " file is too large to preview; download it"
}

///|
/// Preview content type for a regular file, using the extension allow-list and, for
/// raster images, the magic bytes (only a 12-byte prefix is read). `None` means the file
/// is download-only.
async fn preview_content_type_for(abs : String, filename : String) -> String? {
  match classify_preview(filename) {
    PreviewKind::PreviewText => Some(text_preview_content_type)
    PreviewKind::PreviewImage(kind) => {
      let prefix = read_prefix(abs, 12)
      if image_magic_ok(prefix, kind) {
        Some(image_mime(kind))
      } else {
        None
      }
    }
    PreviewKind::PreviewNone => None
  }
}

///|
/// Build a safe inline preview for a regular file. The type allow-list decides what is
/// previewable (before the size check, so a big binary is "unsupported" rather than
/// "too large"); previews larger than `limits.max_preview_bytes` are rejected, never
/// truncated. Text must be valid UTF-8; raster images must match their magic. Everything
/// else returns an error starting with `unsupported-preview:`.
async fn preview_file(
  abs : String,
  filename : String,
  size : Int64,
  limits : FileLimits,
) -> Result[WorkspaceFile, String] {
  let kind = classify_preview(filename)
  match kind {
    PreviewKind::PreviewNone => return Err(unsupported_preview_error())
    _ => ()
  }
  if size > limits.max_preview_bytes {
    return Err(preview_too_large_error())
  }
  let bytes = @fs.read_binary(abs) catch {
    error =>
      return Err(
        "could not read " + debug_quote(filename) + ": " + error.to_string(),
      )
  }
  let actual = bytes.length().to_int64()
  if actual > limits.max_preview_bytes {
    return Err(preview_too_large_error())
  }
  match kind {
    PreviewKind::PreviewText => {
      let _decoded = @utf8.decode(bytes) catch {
        _ =>
          return Err(
            preview_unsupported_prefix +
            " the file is not valid UTF-8 text; use download",
          )
      }
      Ok(WorkspaceFile::{
        bytes,
        content_type: text_preview_content_type,
        disposition: "inline",
        filename,
        size: actual,
        truncated_preview: Some(false),
      })
    }
    PreviewKind::PreviewImage(image_kind) =>
      if !image_magic_ok(bytes, image_kind) {
        Err(
          preview_unsupported_prefix +
          " the file contents do not match its image extension; use download",
        )
      } else {
        Ok(WorkspaceFile::{
          bytes,
          content_type: image_mime(image_kind),
          disposition: "inline",
          filename,
          size: actual,
          truncated_preview: Some(false),
        })
      }
    PreviewKind::PreviewNone => Err(unsupported_preview_error())
  }
}

// --- workspace reads ------------------------------------------------------------------

///|
/// Pick the workspace root for reads: `<home>/ephemeral/<session>/work` when it exists
/// (the agent's working copy), else `<home>/workspaces/<session>` (the read-only seed).
async fn resolve_workspace_root(
  home : String,
  session : String,
) -> Result[(String, String), String] {
  let work = work_dir(home, session)
  if path_is_dir(work) {
    return Ok((work, "work"))
  }
  let seed = seed_dir(home, session)
  if path_is_dir(seed) {
    return Ok((seed, "seed"))
  }
  Err(
    not_found_prefix +
    "workspace for session " +
    debug_quote(session) +
    " (neither the working copy nor the seed exists)",
  )
}

///|
/// True when `<home>/sessions/<session>/meta.json` records a terminal status. The launch
/// record alone cannot tell a naturally finished socket session from a running one
/// (only an explicit stop writes `stopped_at`), so the session's own metadata is the
/// terminal signal; missing or unreadable metadata falls back to the record.
async fn session_meta_terminal(home : String, session : String) -> Bool {
  let path = join_path(session_dir_path(home, session), "meta.json")
  let exists = @fs.exists(path) catch { _ => false }
  if !exists {
    return false
  }
  let text = @fs.read_text(path) catch { _ => return false }
  let parsed = @json.parse(text) catch { _ => return false }
  match parsed {
    Object(fields) =>
      match fields.get("status") {
        Some(String(status)) =>
          status == "done" ||
          status == "failed" ||
          status == "cancelled" ||
          status == "interrupted"
        _ => false
      }
    _ => false
  }
}

///|
/// Whether a session is still running, for the file store: a launch record exists,
/// `stopped_at` is unset, and the session metadata is not terminal. A session that
/// finished on its own (the host wrote a terminal `meta.json`) is not running even
/// though no stop marker was appended; a session whose launch was recorded but whose
/// metadata is not there yet counts as running.
pub async fn session_running(home : String, session : String) -> Bool {
  if !is_valid_session_id(session) {
    return false
  }
  let record = match read_launch(home, session) {
    Ok(Some(value)) => value
    _ => return false
  }
  if record.stopped_at is Some(_) {
    return false
  }
  !session_meta_terminal(home, session)
}

///|
fn is_skipped_tree_dir(name : String) -> Bool {
  name == ".git" ||
  name == "target" ||
  name == "node_modules" ||
  name == "_build" ||
  name == ".mooncakes" ||
  name == "__pycache__" ||
  name == ".jj"
}

///|
priv struct TreeWalk {
  entries : Array[TreeEntry]
  skipped : Array[String]
  mut truncated : Bool
}

///|
/// Depth-first, name-sorted walk bounded by entries and depth. Symlinks and special
/// files are skipped without being followed; heavy directories are recorded in
/// `skipped` and not descended into.
async fn tree_walk(
  dir_abs : String,
  dir_rel : String,
  depth : Int32,
  limits : FileLimits,
  state : TreeWalk,
) -> Result[Unit, String] {
  let entry_depth = depth + 1
  if entry_depth > limits.max_tree_depth {
    let children = @fs.readdir(dir_abs, sort=true) catch { _ => [] }
    if children.length() > 0 {
      state.truncated = true
    }
    return Ok(())
  }
  let names = @fs.readdir(dir_abs, sort=true) catch {
    error =>
      return Err(
        "could not read workspace directory " +
        (if dir_rel.length() == 0 { "." } else { debug_quote(dir_rel) }) +
        ": " +
        error.to_string(),
      )
  }
  for name in names {
    if state.entries.length() >= limits.max_tree_entries {
      state.truncated = true
      return Ok(())
    }
    let rel = if dir_rel.length() == 0 { name } else { dir_rel + "/" + name }
    let abs = join_path(dir_abs, name)
    let kind = @fs.kind(abs, follow_symlink=false) catch { _ => continue }
    match kind {
      Directory =>
        if is_skipped_tree_dir(name) {
          state.skipped.push(rel)
        } else {
          let mtime = @fs.mtime(abs, follow_symlink=false).sec() catch {
            _ => 0L
          }
          state.entries.push(TreeEntry::{
            path: rel,
            kind: "dir",
            bytes: 0L,
            mtime,
          })
          match tree_walk(abs, rel, entry_depth, limits, state) {
            Ok(_) => ()
            Err(error) => return Err(error)
          }
        }
      Regular => {
        let size = @fs.file_size(abs) catch { _ => 0L }
        let mtime = @fs.mtime(abs, follow_symlink=false).sec() catch { _ => 0L }
        state.entries.push(TreeEntry::{
          path: rel,
          kind: "file",
          bytes: size,
          mtime,
        })
      }
      _ => ()
    }
  }
  Ok(())
}

///|
/// The bounded workspace tree for a session. The root is the working copy when it
/// exists, else the seed; symlinks are never followed; `.git`, `target`,
/// `node_modules`, `_build`, `.mooncakes`, `__pycache__` and `.jj` directories are
/// skipped and reported in `skipped` (as root-relative paths); `truncated` is set when
/// an entry or depth bound stopped the walk; `diff` reports whether
/// `<ephemeral>/<session>/workspace.diff` exists.
pub async fn workspace_tree(
  home : String,
  session : String,
  limits : FileLimits,
) -> Result[WorkspaceTree, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let (root_abs, root_kind) = match resolve_workspace_root(home, session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let state = TreeWalk::{ entries: [], skipped: [], truncated: false, }
  match tree_walk(root_abs, "", 0, limits, state) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  state.entries.sort_by(fn(left, right) { compare_utf8(left.path, right.path) })
  state.skipped.sort_by(compare_utf8)
  let running = session_running(home, session)
  let has_diff = path_is_regular(diff_file_path(home, session))
  Ok(WorkspaceTree::{
    root: root_kind,
    running,
    diff: has_diff,
    entries: state.entries,
    skipped: state.skipped,
    truncated: state.truncated,
  })
}

///|
/// Read, preview or download one workspace file. Resolves under the same root as
/// `workspace_tree`; the relative path must normalize; no path component may be a
/// symlink and the final entry must be a regular file.
///
/// - `download = true`: returns the whole file as `application/octet-stream` with
///   `disposition = "attachment"`; the safety cap is
///   `max(256 MiB, limits.max_upload_bytes)` and a larger file is a `too large: ` error.
/// - `download = false`: returns a safe inline preview (`text/plain; charset=utf-8` for
///   the text/code allow-list, `image/png|jpeg|gif|webp` for raster images whose magic
///   matches) no larger than `limits.max_preview_bytes`; unsupported types are
///   `unsupported-preview:` and oversize previews are `preview-too-large:`.
pub async fn read_workspace_file(
  home : String,
  session : String,
  relpath : String,
  limits : FileLimits,
  download : Bool,
) -> Result[WorkspaceFile, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let normalized = match normalize_relative_path(relpath) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let (root_abs, _root_kind) = match resolve_workspace_root(home, session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let label = "workspace file " +
    debug_quote(normalized) +
    " in session " +
    debug_quote(session)
  let abs = match resolve_regular_under(root_abs, normalized, label) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let filename = basename_of(normalized)
  if download {
    let size = @fs.file_size(abs) catch {
      error =>
        return Err(
          "could not inspect workspace file " +
          debug_quote(normalized) +
          ": " +
          error.to_string(),
        )
    }
    let cap = if limits.max_upload_bytes > max_workspace_download_bytes {
      limits.max_upload_bytes
    } else {
      max_workspace_download_bytes
    }
    if size > cap {
      return Err(
        too_large_prefix +
        "workspace file " +
        debug_quote(normalized) +
        " is " +
        size.to_string() +
        " bytes; downloads are capped at " +
        cap.to_string() +
        " bytes",
      )
    }
    let bytes = @fs.read_binary(abs) catch {
      error =>
        return Err(
          "could not read workspace file " +
          debug_quote(normalized) +
          ": " +
          error.to_string(),
        )
    }
    Ok(WorkspaceFile::{
      bytes,
      content_type: download_content_type,
      disposition: "attachment",
      filename,
      size: bytes.length().to_int64(),
      truncated_preview: None,
    })
  } else {
    let size = @fs.file_size(abs) catch {
      error =>
        return Err(
          "could not inspect workspace file " +
          debug_quote(normalized) +
          ": " +
          error.to_string(),
        )
    }
    preview_file(abs, filename, size, limits)
  }
}

///|
/// Metadata for `HEAD` on a workspace file (no bytes returned). `size` is the file
/// size; `content_type_for_preview` is the preview type when the file is previewable
/// (text allow-list by extension; raster image by extension and magic — only a 12-byte
/// prefix is read), else `None`.
pub async fn workspace_file_stat(
  home : String,
  session : String,
  relpath : String,
) -> Result[FileStat, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let normalized = match normalize_relative_path(relpath) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let (root_abs, _root_kind) = match resolve_workspace_root(home, session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let label = "workspace file " +
    debug_quote(normalized) +
    " in session " +
    debug_quote(session)
  let abs = match resolve_regular_under(root_abs, normalized, label) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let size = @fs.file_size(abs) catch {
    error =>
      return Err(
        "could not inspect workspace file " +
        debug_quote(normalized) +
        ": " +
        error.to_string(),
      )
  }
  let filename = basename_of(normalized)
  let content_type_for_preview = preview_content_type_for(abs, filename)
  Ok(FileStat::{ size, content_type_for_preview, filename, })
}

///|
/// Read `<home>/ephemeral/<session>/workspace.diff` as text: `None` when it has not been
/// written yet; at most 16 MiB (a larger diff is a `too large: ` error). Decoding is
/// lossy so a binary hunk cannot fail the read.
pub async fn read_diff(
  home : String,
  session : String,
) -> Result[String?, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let path = diff_file_path(home, session)
  let is_regular = try (@fs.kind(path, follow_symlink=false) is Regular) catch {
    _ => false
  }
  if !is_regular {
    return Ok(None)
  }
  let size = @fs.file_size(path) catch {
    error =>
      return Err("could not inspect workspace diff: \{error.to_string()}")
  }
  if size > max_diff_bytes {
    return Err(
      too_large_prefix +
      "the workspace diff is " +
      size.to_string() +
      " bytes; the limit is " +
      max_diff_bytes.to_string() +
      " bytes",
    )
  }
  let bytes = @fs.read_binary(path) catch {
    error => return Err("could not read workspace diff: \{error.to_string()}")
  }
  Ok(Some(@utf8.decode_lossy(bytes)))
}

// --- artifacts ------------------------------------------------------------------------

///|
fn artifact_compare(left : Artifact, right : Artifact) -> Int32 {
  let by_time = if left.created_at < right.created_at {
    -1
  } else if left.created_at > right.created_at {
    1
  } else {
    0
  }
  if by_time != 0 {
    by_time
  } else {
    compare_utf8(left.id, right.id)
  }
}

///|
fn load_artifacts(
  home : String,
  session : String,
) -> Result[Array[Artifact], String] {
  let db = match open_facts_db(home, "could not read artifact metadata") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let rows = match db.list_artifacts(session) {
    Ok(value) => value
    Err(error) => return Err("could not read artifact metadata: " + error)
  }
  let artifacts : Array[Artifact] = []
  for row in rows {
    match artifact_from_row(row) {
      Ok(artifact) => artifacts.push(artifact)
      Err(error) => return Err("could not read artifact metadata: " + error)
    }
  }
  artifacts.sort_by(artifact_compare)
  Ok(artifacts)
}

///|
async fn fresh_artifact_id(
  artifacts_root_dir : String,
  taken : Map[String, Bool],
) -> Result[String, String] {
  let mut attempts = 0
  while attempts < 32 {
    let id = random_id(artifact_id_prefix)
    let free_in_batch = match taken.get(id) {
      Some(_) => false
      None => true
    }
    if free_in_batch {
      let dir = join_path(artifacts_root_dir, id)
      let exists = @fs.exists(dir) catch { _ => true }
      if !exists {
        return Ok(id)
      }
    }
    attempts += 1
  }
  Err("could not allocate a fresh artifact id")
}

///|
/// True when the snapshot file at `<artifacts_root>/<id>/<relpath>` exists as a regular
/// non-symlink file.
async fn snapshot_exists(
  artifacts_root_dir : String,
  id : String,
  relpath : String,
) -> Bool {
  let label = "artifact snapshot " + debug_quote(id) + "/" + relpath
  match resolve_regular_under(artifacts_root_dir, id + "/" + relpath, label) {
    Ok(_) => true
    Err(_) => false
  }
}

///|
/// Write a snapshot, or verify an existing one is present. Used when keeping an
/// existing artifact whose snapshot directory was removed; the bytes are the same.
async fn write_snapshot_if_missing(
  artifacts_root_dir : String,
  id : String,
  relpath : String,
  bytes : Bytes,
) -> Result[Unit, String] {
  if snapshot_exists(artifacts_root_dir, id, relpath) {
    return Ok(())
  }
  write_private_file_under(join_path(artifacts_root_dir, id), relpath, bytes)
}

///|
/// Walk `<work>/outputs/` for regular non-symlink files, returning their paths relative
/// to `outputs/` (sorted). Names that cannot be represented as normalized relative paths
/// are skipped. The top-level manifest `outputs/artifacts.json` is excluded from the
/// outputs collection; a declared path under `outputs/` defers its per-file size check to
/// the declared-artifact path. Enforces `limits.max_artifact_bytes` per non-declared
/// output file and stops when more than `limits.max_artifacts` files are found.
async fn collect_output_files(
  dir_abs : String,
  dir_rel : String,
  limits : FileLimits,
  declared_paths : Map[String, Bool],
  out : Array[String],
) -> Result[Unit, String] {
  let names = @fs.readdir(dir_abs, sort=true) catch {
    error =>
      return Err("could not read outputs directory: \{error.to_string()}")
  }
  for name in names {
    if out.length() > limits.max_artifacts {
      return Err(
        conflict_prefix +
        "more than " +
        limits.max_artifacts.to_string() +
        " files under outputs/; the artifact limit is " +
        limits.max_artifacts.to_string(),
      )
    }
    // The model-written manifest is never an artifact and is excluded from outputs/.
    if dir_rel.length() == 0 && name == artifacts_manifest_file {
      continue
    }
    let rel = if dir_rel.length() == 0 { name } else { dir_rel + "/" + name }
    let abs = join_path(dir_abs, name)
    let kind = @fs.kind(abs, follow_symlink=false) catch { _ => continue }
    match kind {
      Directory =>
        match collect_output_files(abs, rel, limits, declared_paths, out) {
          Ok(_) => ()
          Err(error) => return Err(error)
        }
      Regular => {
        let artifact_path = "outputs/" + rel
        match normalize_relative_path(artifact_path) {
          Ok(_) => {
            if declared_paths.get(artifact_path) is None {
              let size = @fs.file_size(abs) catch {
                error =>
                  return Err(
                    "could not inspect output " +
                    debug_quote(artifact_path) +
                    ": " +
                    error.to_string(),
                  )
              }
              if size > limits.max_artifact_bytes {
                return Err(
                  too_large_prefix +
                  "output " +
                  debug_quote(artifact_path) +
                  " is " +
                  size.to_string() +
                  " bytes; the artifact limit is " +
                  limits.max_artifact_bytes.to_string() +
                  " bytes",
                )
              }
            }
            out.push(rel)
          }
          Err(_) => ()
        }
      }
      _ => ()
    }
  }
  Ok(())
}

///|
/// Snapshot the session's deliverables. Only a session that is not running is
/// snapshotted; a running session returns its current artifacts unchanged. The session
/// record directory `<home>/sessions/<session>/` is only checked for scope; metadata rows
/// are written to the `artifacts` table in `<home>/console.db` and snapshot bytes under
/// host-only `<home>/files/<session>/artifacts/<artifact-id>/<workspace-relative path>`.
///
/// When the session is not running, the current deliverables are:
/// - every regular file under `<work>/outputs/` (except the `outputs/artifacts.json`
///   manifest itself), as `from: "outputs"` with a basename title; and
/// - every valid declaration in the optional `<work>/outputs/artifacts.json`, as
///   `from: "declared"` with the declared title (or the basename). A declaration for a
///   path under `outputs/` replaces the convention `from: "outputs"` entry for that path
///   (declared wins, no duplicate); a declaration elsewhere is an additional artifact.
///
/// For each current path, same bytes reuse the existing artifact id (updating `from` and
/// `title` when they changed); changed bytes get a new artifact id and remove the old
/// snapshot; a path no longer output or declared keeps its old artifact as history.
/// Pinned artifacts are always kept. Manifest entries that are malformed, missing,
/// non-regular, symlinks or outside the workspace are skipped; an unreadable or oversize
/// declared file fails the snapshot (`could not read declared artifact ...` /
/// `too_large: artifact "<path>" ...`). The artifact rows are saved in one transaction and
/// ordered by `created_at`, then `id`. `limits.max_artifact_bytes` and
/// `limits.max_artifacts` are enforced (per-file byte limit and total count).
pub async fn snapshot_outputs(
  home : String,
  session : String,
  limits : FileLimits,
) -> Result[Array[Artifact], String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let record = match read_launch(home, session) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "could not read the launch record for session " +
        debug_quote(session) +
        ": " +
        error,
      )
  }
  let running = match record {
    Some(launch) =>
      if launch.stopped_at is Some(_) {
        false
      } else {
        !session_meta_terminal(home, session)
      }
    None => false
  }
  if running {
    return list_artifacts(home, session)
  }
  // Scoping still requires the session record directory; the metadata and snapshots
  // written below live under host-only `<home>/files/<session>/`.
  let session_record_dir = session_dir_path(home, session)
  if !(try (@fs.kind(session_record_dir, follow_symlink=false) is Directory) catch {
      _ => false
    }) {
    return Err(not_found_prefix + "session " + debug_quote(session))
  }
  let existing = match load_artifacts(home, session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // Read the optional model-declared manifest first: its valid paths shape the outputs
  // collection (a declared `outputs/...` path defers its per-file check to the declared
  // path) and the candidate set below.
  let declared = read_declared_artifacts(home, session, limits)
  let declared_map : Map[String, DeclaredArtifact] = Map([])
  let declared_paths : Map[String, Bool] = Map([])
  for item in declared {
    declared_map.set(item.path, item)
    declared_paths.set(item.path, true)
  }
  let outputs_dir = join_path(work_dir(home, session), "outputs")
  let rels : Array[String] = []
  let outputs_are_dir = try (
    @fs.kind(outputs_dir, follow_symlink=false) is Directory
  ) catch {
    _ => false
  }
  if outputs_are_dir {
    match collect_output_files(outputs_dir, "", limits, declared_paths, rels) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
  }
  rels.sort_by(compare_utf8)
  let output_rel : Map[String, String] = Map([])
  let candidate_paths : Map[String, Bool] = Map([])
  for rel in rels {
    let path = "outputs/" + rel
    output_rel.set(path, rel)
    candidate_paths.set(path, true)
  }
  for item in declared {
    candidate_paths.set(item.path, true)
  }
  let paths : Array[String] = []
  for path, _ in candidate_paths {
    paths.push(path)
  }
  paths.sort_by(compare_utf8)
  let kept : Array[Artifact] = []
  let matched : Map[String, Artifact] = Map([])
  for artifact in existing {
    let replaceable = (
        artifact.from == "outputs" || artifact.from == "declared"
      ) &&
      candidate_paths.get(artifact.path) is Some(_)
    if replaceable {
      match matched.get(artifact.path) {
        Some(_) => ()
        None => matched.set(artifact.path, artifact)
      }
    } else {
      kept.push(artifact)
    }
  }
  let final_count = kept.length() + paths.length()
  if final_count > limits.max_artifacts {
    return Err(
      conflict_prefix +
      "this snapshot would create " +
      final_count.to_string() +
      " artifacts; the limit is " +
      limits.max_artifacts.to_string(),
    )
  }
  let artifacts_root_dir = artifacts_root(home, session)
  let created_at = now_seconds()
  let new_entries : Array[Artifact] = []
  let created_ids : Array[String] = []
  let taken : Map[String, Bool] = Map([])
  let old_ids_to_delete : Array[String] = []
  let mut failure : String? = None
  for path in paths {
    let declared_item = declared_map.get(path)
    let from = match declared_item {
      Some(_) => "declared"
      None => "outputs"
    }
    let title = match declared_item {
      Some(item) => item.title
      None => basename_of(path)
    }
    let source_abs = match declared_item {
      Some(item) => item.abs
      None => join_path(outputs_dir, output_rel.get(path).unwrap())
    }
    // Check the declared file's size before reading it, so an oversized declaration is
    // rejected without loading the whole file into memory.
    if from == "declared" {
      let declared_size = @fs.file_size(source_abs) catch {
        error => {
          failure = Some(
            "could not read declared artifact " +
            debug_quote(path) +
            ": " +
            error.to_string(),
          )
          break
        }
      }
      if declared_size > limits.max_artifact_bytes {
        failure = Some(
          too_large_prefix +
          "artifact " +
          debug_quote(path) +
          " is " +
          declared_size.to_string() +
          " bytes; the artifact limit is " +
          limits.max_artifact_bytes.to_string() +
          " bytes",
        )
        break
      }
    }
    let bytes = @fs.read_binary(source_abs) catch {
      error => {
        failure = Some(
          if from == "declared" {
            "could not read declared artifact " +
            debug_quote(path) +
            ": " +
            error.to_string()
          } else {
            "could not read output " +
            debug_quote(path) +
            ": " +
            error.to_string()
          },
        )
        break
      }
    }
    let size = bytes.length().to_int64()
    if size > limits.max_artifact_bytes {
      failure = Some(
        too_large_prefix +
        (if from == "declared" { "artifact " } else { "output " }) +
        debug_quote(path) +
        " is " +
        size.to_string() +
        " bytes; the artifact limit is " +
        limits.max_artifact_bytes.to_string() +
        " bytes",
      )
      break
    }
    let hash = sha256_hex(bytes)
    match matched.get(path) {
      Some(old) if old.sha256 == hash =>
        match
          write_snapshot_if_missing(artifacts_root_dir, old.id, path, bytes) {
          Ok(_) =>
            new_entries.push(Artifact::{
              id: old.id,
              title,
              path,
              bytes: size,
              sha256: hash,
              from,
              created_at: old.created_at,
            })
          Err(error) => {
            failure = Some(error)
            break
          }
        }
      Some(old) => {
        let id = match fresh_artifact_id(artifacts_root_dir, taken) {
          Ok(value) => value
          Err(error) => {
            failure = Some(error)
            break
          }
        }
        taken.set(id, true)
        match
          write_private_file_under(
            join_path(artifacts_root_dir, id),
            path,
            bytes,
          ) {
          Ok(_) => ()
          Err(error) => {
            remove_dir_best_effort(join_path(artifacts_root_dir, id))
            failure = Some(error)
            break
          }
        }
        created_ids.push(id)
        old_ids_to_delete.push(old.id)
        new_entries.push(Artifact::{
          id,
          title,
          path,
          bytes: size,
          sha256: hash,
          from,
          created_at,
        })
      }
      None => {
        let id = match fresh_artifact_id(artifacts_root_dir, taken) {
          Ok(value) => value
          Err(error) => {
            failure = Some(error)
            break
          }
        }
        taken.set(id, true)
        match
          write_private_file_under(
            join_path(artifacts_root_dir, id),
            path,
            bytes,
          ) {
          Ok(_) => ()
          Err(error) => {
            remove_dir_best_effort(join_path(artifacts_root_dir, id))
            failure = Some(error)
            break
          }
        }
        created_ids.push(id)
        new_entries.push(Artifact::{
          id,
          title,
          path,
          bytes: size,
          sha256: hash,
          from,
          created_at,
        })
      }
    }
  }
  match failure {
    Some(error) => {
      for id in created_ids {
        remove_dir_best_effort(join_path(artifacts_root_dir, id))
      }
      prune_empty_files_dirs(home, session)
      Err(error)
    }
    None => {
      let updated : Array[Artifact] = []
      for artifact in kept {
        updated.push(artifact)
      }
      for artifact in new_entries {
        updated.push(artifact)
      }
      updated.sort_by(artifact_compare)
      match ensure_private_dir(files_session_dir_path(home, session)) {
        Ok(_) => ()
        Err(error) => {
          for id in created_ids {
            remove_dir_best_effort(join_path(artifacts_root_dir, id))
          }
          prune_empty_files_dirs(home, session)
          return Err(error)
        }
      }
      let rows : Array[@db.ArtifactRow] = []
      for artifact in updated {
        rows.push(@db.ArtifactRow::{
          id: artifact.id,
          session,
          title: artifact.title,
          path: artifact.path,
          bytes: artifact.bytes,
          sha256: artifact.sha256,
          from: artifact.from,
          created_at: artifact.created_at,
        })
      }
      let save_result = match
        open_facts_db(home, "could not write artifact metadata") {
        Ok(db) => {
          defer db.close()
          db.save_artifacts(session, rows)
        }
        Err(error) => Err(error)
      }
      match save_result {
        Ok(_) => ()
        Err(error) => {
          for id in created_ids {
            remove_dir_best_effort(join_path(artifacts_root_dir, id))
          }
          prune_empty_files_dirs(home, session)
          return Err(
            if error.has_prefix("could not write artifact metadata") {
              error
            } else {
              "could not write artifact metadata: " + error
            },
          )
        }
      }
      for id in old_ids_to_delete {
        remove_dir_best_effort(join_path(artifacts_root_dir, id))
      }
      Ok(updated)
    }
  }
}

///|
/// List a session's artifacts without snapshotting (metadata rows only). Returns `[]`
/// when the session has no artifact rows; the order is `created_at`, then `id`.
pub fn list_artifacts(
  home : String,
  session : String,
) -> Result[Array[Artifact], String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  load_artifacts(home, session)
}

///|
/// One artifact's metadata, or `None` for an unknown/invalid id.
pub fn artifact_info(
  home : String,
  session : String,
  artifact_id : String,
) -> Result[Artifact?, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  if !is_valid_artifact_id(artifact_id) {
    return Ok(None)
  }
  let db = match open_facts_db(home, "could not read artifact metadata") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let row = match db.get_artifact(session, artifact_id) {
    Ok(value) => value
    Err(error) => return Err("could not read artifact metadata: " + error)
  }
  match row {
    Some(value) =>
      match artifact_from_row(value) {
        Ok(artifact) => Ok(Some(artifact))
        Err(error) => Err("could not read artifact metadata: " + error)
      }
    None => Ok(None)
  }
}

///|
async fn resolve_artifact_file(
  home : String,
  session : String,
  artifact : Artifact,
) -> Result[String, String] {
  let label = "artifact file " +
    debug_quote(artifact.path) +
    " in session " +
    debug_quote(session)
  let normalized = match normalize_relative_path(artifact.path) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if !is_valid_artifact_id(artifact.id) {
    return Err(not_found_prefix + label)
  }
  resolve_regular_under(
    artifacts_root(home, session),
    artifact.id + "/" + normalized,
    label,
  )
}

///|
/// Pin one workspace file as an immutable artifact: it must be a regular non-symlink
/// file under the workspace root (working copy preferred, else seed); the snapshot is
/// copied to host-only `<home>/files/<session>/artifacts/<new-id>/<path>` with
/// `from: "pinned"` and the workspace-relative path as given. The session record
/// directory is neither required nor created. Same path + same sha returns the existing
/// artifact with `created = false`; a changed file gets a new id and replaces the old
/// pinned entry for that path (the old snapshot directory is removed after the artifact
/// rows are saved). Enforces `limits.max_artifact_bytes` and `limits.max_artifacts`.
/// Returns `(artifact, created)`.
pub async fn pin_artifact(
  home : String,
  session : String,
  relpath : String,
  title : String?,
  limits : FileLimits,
) -> Result[(Artifact, Bool), String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let normalized = match normalize_relative_path(relpath) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let (root_abs, _root_kind) = match resolve_workspace_root(home, session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let label = "workspace file " +
    debug_quote(normalized) +
    " in session " +
    debug_quote(session)
  let abs = match resolve_regular_under(root_abs, normalized, label) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let file_size = @fs.file_size(abs) catch {
    error =>
      return Err(
        "could not inspect workspace file " +
        debug_quote(normalized) +
        ": " +
        error.to_string(),
      )
  }
  if file_size > limits.max_artifact_bytes {
    return Err(
      too_large_prefix +
      "workspace file " +
      debug_quote(normalized) +
      " is " +
      file_size.to_string() +
      " bytes; the artifact limit is " +
      limits.max_artifact_bytes.to_string() +
      " bytes",
    )
  }
  let bytes = @fs.read_binary(abs) catch {
    error =>
      return Err(
        "could not read workspace file " +
        debug_quote(normalized) +
        ": " +
        error.to_string(),
      )
  }
  let size = bytes.length().to_int64()
  if size > limits.max_artifact_bytes {
    return Err(
      too_large_prefix +
      "workspace file " +
      debug_quote(normalized) +
      " is " +
      size.to_string() +
      " bytes; the artifact limit is " +
      limits.max_artifact_bytes.to_string() +
      " bytes",
    )
  }
  let hash = sha256_hex(bytes)
  let existing = match load_artifacts(home, session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let artifacts_root_dir = artifacts_root(home, session)
  let mut previous : Artifact? = None
  for artifact in existing {
    if artifact.from == "pinned" &&
      artifact.path == normalized &&
      previous is None {
      previous = Some(artifact)
    }
  }
  match previous {
    Some(old) if old.sha256 == hash =>
      match
        write_snapshot_if_missing(artifacts_root_dir, old.id, normalized, bytes) {
        Ok(_) => return Ok((old, false))
        Err(error) => return Err(error)
      }
    _ => ()
  }
  let replacing = previous is Some(_)
  let final_count = if replacing {
    existing.length()
  } else {
    existing.length() + 1
  }
  if final_count > limits.max_artifacts {
    return Err(
      conflict_prefix +
      "too many artifacts (" +
      final_count.to_string() +
      "); the limit is " +
      limits.max_artifacts.to_string(),
    )
  }
  let taken : Map[String, Bool] = Map([])
  let id = match fresh_artifact_id(artifacts_root_dir, taken) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match
    write_private_file_under(
      join_path(artifacts_root_dir, id),
      normalized,
      bytes,
    ) {
    Ok(_) => ()
    Err(error) => {
      remove_dir_best_effort(join_path(artifacts_root_dir, id))
      prune_empty_files_dirs(home, session)
      return Err(error)
    }
  }
  let resolved_title = match title {
    Some(value) => {
      let trimmed = value.trim().to_owned()
      if trimmed.length() == 0 {
        basename_of(normalized)
      } else {
        trimmed
      }
    }
    None => basename_of(normalized)
  }
  let artifact = Artifact::{
    id,
    title: resolved_title,
    path: normalized,
    bytes: size,
    sha256: hash,
    from: "pinned",
    created_at: now_seconds(),
  }
  let updated : Array[Artifact] = []
  for item in existing {
    if item.from == "pinned" && item.path == normalized {
      ()
    } else {
      updated.push(item)
    }
  }
  updated.push(artifact)
  updated.sort_by(artifact_compare)
  match ensure_private_dir(files_session_dir_path(home, session)) {
    Ok(_) => ()
    Err(error) => {
      remove_dir_best_effort(join_path(artifacts_root_dir, id))
      prune_empty_files_dirs(home, session)
      return Err(error)
    }
  }
  let rows : Array[@db.ArtifactRow] = []
  for item in updated {
    rows.push(@db.ArtifactRow::{
      id: item.id,
      session,
      title: item.title,
      path: item.path,
      bytes: item.bytes,
      sha256: item.sha256,
      from: item.from,
      created_at: item.created_at,
    })
  }
  let save_result = match
    open_facts_db(home, "could not write artifact metadata") {
    Ok(db) => {
      defer db.close()
      db.save_artifacts(session, rows)
    }
    Err(error) => Err(error)
  }
  match save_result {
    Ok(_) => ()
    Err(error) => {
      remove_dir_best_effort(join_path(artifacts_root_dir, id))
      prune_empty_files_dirs(home, session)
      return Err(
        if error.has_prefix("could not write artifact metadata") {
          error
        } else {
          "could not write artifact metadata: " + error
        },
      )
    }
  }
  match previous {
    Some(old) => remove_dir_best_effort(join_path(artifacts_root_dir, old.id))
    None => ()
  }
  Ok((artifact, true))
}

///|
/// The absolute snapshot path of an artifact
/// (`<home>/files/<session>/artifacts/<artifact-id>/<workspace-relative path>`), or `None`
/// for an unknown/invalid id or a missing snapshot file. The stored path is validated
/// again; it is never taken from the caller.
pub async fn artifact_path(
  home : String,
  session : String,
  artifact_id : String,
) -> Result[String?, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let artifact = match artifact_info(home, session, artifact_id) {
    Ok(Some(value)) => value
    Ok(None) => return Ok(None)
    Err(error) => return Err(error)
  }
  match resolve_artifact_file(home, session, artifact) {
    Ok(path) => Ok(Some(path))
    Err(_) => Ok(None)
  }
}

///|
/// Safe inline preview of an artifact, using the same policy and magic checks as
/// workspace previews and the artifact's stored path for the extension. Uses
/// `limits.max_preview_bytes`; unsupported types are `unsupported-preview:` and
/// oversize previews are `preview-too-large:`.
pub async fn artifact_preview(
  home : String,
  session : String,
  artifact_id : String,
  limits : FileLimits,
) -> Result[WorkspaceFile, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let artifact = match artifact_info(home, session, artifact_id) {
    Ok(Some(value)) => value
    Ok(None) =>
      return Err(
        not_found_prefix +
        "artifact " +
        debug_quote(artifact_id) +
        " in session " +
        debug_quote(session),
      )
    Err(error) => return Err(error)
  }
  let abs = match resolve_artifact_file(home, session, artifact) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let size = @fs.file_size(abs) catch {
    error =>
      return Err(
        "could not inspect artifact " +
        debug_quote(artifact_id) +
        ": " +
        error.to_string(),
      )
  }
  preview_file(abs, basename_of(artifact.path), size, limits)
}

///|
/// The raw bytes of an artifact snapshot (for download). The caller already has the
/// metadata from `list_artifacts`/`artifact_info` for the filename. Capped at 512 MiB.
pub async fn artifact_bytes(
  home : String,
  session : String,
  artifact_id : String,
) -> Result[Bytes, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let artifact = match artifact_info(home, session, artifact_id) {
    Ok(Some(value)) => value
    Ok(None) =>
      return Err(
        not_found_prefix +
        "artifact " +
        debug_quote(artifact_id) +
        " in session " +
        debug_quote(session),
      )
    Err(error) => return Err(error)
  }
  let abs = match resolve_artifact_file(home, session, artifact) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let size = @fs.file_size(abs) catch {
    error =>
      return Err(
        "could not inspect artifact " +
        debug_quote(artifact_id) +
        ": " +
        error.to_string(),
      )
  }
  if size > max_blob_download_bytes {
    return Err(
      too_large_prefix +
      "artifact " +
      debug_quote(artifact_id) +
      " is " +
      size.to_string() +
      " bytes; downloads are capped at " +
      max_blob_download_bytes.to_string() +
      " bytes",
    )
  }
  let bytes = @fs.read_binary(abs) catch {
    error =>
      return Err(
        "could not read artifact " +
        debug_quote(artifact_id) +
        ": " +
        error.to_string(),
      )
  }
  Ok(bytes)
}

// --- error classification helpers -----------------------------------------------------

///|
/// True for a validation error from `normalize_relative_path` (or a path that traverses
/// a symlink/is not a regular file). The server maps these to 400.
pub fn is_invalid_path_error(error : String) -> Bool {
  error.has_prefix(invalid_path_prefix)
}

///|
/// True for a conflict: duplicate source name, completed upload, non-empty seed,
/// count limit (`max_sources`/`max_artifacts`). The server maps these to 409.
pub fn is_conflict_error(error : String) -> Bool {
  error.has_prefix(conflict_prefix)
}

///|
/// True for a byte-limit error (upload/source/artifact/download/preview too large).
/// The server maps these to 413.
pub fn is_too_large_error(error : String) -> Bool {
  error.has_prefix(too_large_prefix) ||
  error.has_prefix(preview_too_large_prefix)
}

///|
/// True for a missing upload/session/source/artifact/file. The server maps these to 404.
pub fn is_not_found_error(error : String) -> Bool {
  error.has_prefix(not_found_prefix)
}

///|
/// True when a preview request must be answered with 415: the file type is not
/// previewable (or its content does not match a previewable type).
pub fn is_preview_unsupported(error : String) -> Bool {
  error.has_prefix(preview_unsupported_prefix)
}

///|
/// True when a preview request must be answered with 413: the file is larger than the
/// preview limit.
pub fn is_preview_too_large(error : String) -> Bool {
  error.has_prefix(preview_too_large_prefix)
}
